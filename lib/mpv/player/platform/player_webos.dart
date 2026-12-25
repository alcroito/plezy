import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' show max;
import 'dart:ui';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:video_player_platform_interface/video_player_platform_interface.dart';
import 'package:video_player_webos/video_player_webos.dart';
import 'package:webos_native_player/webos_native_player.dart';

import '../../../media/media_source_info.dart';
import '../../../utils/app_logger.dart';
import '../../models.dart';
import '../player.dart';
import '../player_base.dart';
import 'webos_server_subtitles.dart';
import 'webos_subtitle_engine.dart';

/// Transparent punch-through layer so the hardware NDL video plane underneath
/// the Wayland surface becomes visible inside the Flutter widget tree.
class WebosVideoHole extends LeafRenderObjectWidget {
  const WebosVideoHole({super.key});

  @override
  RenderBox createRenderObject(BuildContext context) => _WebosVideoHoleBox();
}

class _WebosVideoHoleBox extends RenderBox {
  @override
  bool get sizedByParent => true;

  @override
  bool get alwaysNeedsCompositing => true;

  @override
  bool get isRepaintBoundary => true;

  @override
  void performResize() {
    size = constraints.biggest;
  }

  @override
  bool hitTestSelf(Offset position) => true;

  @override
  void paint(PaintingContext context, Offset offset) {
    context.addLayer(_WebosHoleLayer(rect: offset & size));
  }
}

class _WebosHoleLayer extends Layer {
  _WebosHoleLayer({required this.rect});

  final Rect rect;
  Picture? _picture;

  @override
  void addToScene(SceneBuilder builder, [Offset layerOffset = Offset.zero]) {
    var pic = _picture;
    if (pic == null) {
      final recorder = PictureRecorder();
      final canvas = Canvas(recorder);
      final paint = Paint()
        ..color = Colors.transparent
        ..blendMode = BlendMode.src;
      canvas.drawRect(rect, paint);
      pic = recorder.endRecording();
      _picture = pic;
    }
    builder.addPicture(layerOffset, pic);
  }

  @override
  void dispose() {
    _picture?.dispose();
    _picture = null;
    super.dispose();
  }
}

/// Which direct-play videos [PlayerWebos] hands to the webos_native_player plugin (FFmpeg reads
/// the file and feeds LG's decoder, which keeps Dolby Vision in MKV on webOS before 10.3) instead
/// of LG's own player. Read from `appdata/native_player_mode` at each open; default [dolbyVision].
enum WebosFeedMode {
  off,

  /// Dolby Vision profiles 5, 7 and 8, as the server reports them, and any video that starts with
  /// DTS or TrueHD audio.
  dolbyVision,

  /// Also any HDR video, for metadata without the Dolby Vision fields (e.g. an unprobed file).
  hdr,

  /// Every direct-play video.
  all;

  static WebosFeedMode read() {
    try {
      final file = File('${File(Platform.resolvedExecutable).parent.path}/appdata/native_player_mode');
      if (file.existsSync()) {
        switch (file.readAsStringSync().trim()) {
          case 'off':
            return WebosFeedMode.off;
          case 'hdr':
            return WebosFeedMode.hdr;
          case 'all':
            return WebosFeedMode.all;
        }
      }
    } catch (_) {}
    return WebosFeedMode.dolbyVision;
  }
}

/// Hardware-accelerated player implementation for LG webOS (Starfish / NDL_media)
/// with built-in ASS/SRT subtitle rendering & MKV live subtitle demuxing.
class PlayerWebos extends PlayerBase implements SeekHold {
  static const _dummyMethodChannel = MethodChannel('com.plezy/webos_player_noop');
  static const _dummyEventChannel = EventChannel('com.plezy/webos_player_noop/events');
  static const _auxWebosChannel = MethodChannel('videoplayer_webos');

  final bool audioOnly;
  int? _textureId;
  StreamSubscription<VideoEvent>? _videoEventSub;
  Timer? _positionTimer;
  int _sourceCounter = 0;
  int? _currentSourceId;
  Rect _lastViewRect = const Rect.fromLTWH(0, 0, 1920, 1080);
  int _boxFitMode = 0;
  double _videoZoom = 1.0;
  String? _lastPlacementLog;

  MediaSourceInfo? _pendingMediaInfo;
  Map<String, String>? _lastHeaders;
  String? _lastResolvedUri;
  bool _subtitlesHidden = false;
  bool _videoReadyForSubtitles = false;
  int _targetResumeStartMs = 0;
  DateTime? _openStartedAt;
  String? _selectedSubTrackId;

  /// The subtitle that is part of the server's picture; nothing is drawn over it.
  String? _burnedSubTrackId;

  /// The app chose this burned stream and reloads it when the subtitle changes.
  bool _burnNegotiatedByApp = false;
  String? _subtitleReaderFailure;

  /// The `start.m3u8` request of the server session the subtitles belong to. In Direct Play it is
  /// only registered for the subtitles and never opened, so the server does not convert the video.
  String? _serverStreamUrl;
  bool _serverSessionRequested = false;
  DateTime? _serverSessionAt;

  /// Target of a seek LG's player has not reached yet. Until then it plays on from its buffer and
  /// reports the old position.
  int? _seekHoldMs;
  int _seekHoldTicks = 0;
  int _lastRawPositionMs = 0;
  final Stopwatch _sinceRawPosition = Stopwatch();

  /// LG's own buffering state, which is when picture and sound really stop.
  bool _lgBuffering = false;
  bool _bufferedSinceSeek = false;
  Timer? _bufferingSettleTimer;
  Timer? _slowSeekTimer;

  /// LG is paused for a seek while the app still counts as playing, so nothing plays between steps.
  bool _parked = false;
  Timer? _parkTimer;
  DateTime? _lastSeekPressAt;
  DateTime? _seekSentAt;
  Future<void> Function()? _unsentSeek;
  int? _rawPositionWhenLoaded;
  WebosServerSubtitleStream? _serverSubtitles;
  String? _serverSubtitleFailure;
  DateTime? _readerBehindSince;

  bool get subtitleIsBurnedIn => _burnedSubTrackId != null;
  bool _isCurrentStreamHls = false;
  bool _isHotSwapping = false;
  bool _saw702Error = false;
  bool _posQueryInFlight = false;
  bool _ndlPositionKnown = false;
  bool _disposing = false;
  int _seekGeneration = 0;
  bool _seekVerificationActive = false;
  int? _lastSeekTargetMs;
  DateTime? _lastSeekAt;

  // Cached MKV track resolution + scratch list to avoid per-tick allocations.
  String? _cachedMkvSubTrackId;
  int _cachedMkvTrackListLen = -1;
  int? _cachedMkvTrackNum;
  final List<WebosSubtitleCue> _matchingScratch = <WebosSubtitleCue>[];

  bool get _isClosed => disposed || _disposing;

  @visibleForTesting
  bool get debugSaw702Error => _saw702Error;

  @visibleForTesting
  bool get debugIsPositionTimerActive => _positionTimer != null;

  @visibleForTesting
  int get debugSeekGeneration => _seekGeneration;

  static bool _sameCueIdentityList(List<WebosSubtitleCue> a, List<WebosSubtitleCue> b) {
    if (identical(a, b)) return true;
    if (a.length != b.length) return false;
    for (int i = 0; i < a.length; i++) {
      if (!identical(a[i], b[i])) return false;
    }
    return true;
  }

  /// Precomputes monotonic prefix-max endMs for sorted external subtitle cues
  /// so window queries can run in O(log N) via binary search.
  @visibleForTesting
  static List<int> buildPrefixMaxEndMs(List<WebosSubtitleCue> sortedCues) {
    final len = sortedCues.length;
    if (len == 0) return const <int>[];
    final prefix = List<int>.filled(len, 0);
    int maxEnd = sortedCues[0].endMs;
    prefix[0] = maxEnd;
    for (int i = 1; i < len; i++) {
      final end = sortedCues[i].endMs;
      if (end > maxEnd) maxEnd = end;
      prefix[i] = maxEnd;
    }
    return prefix;
  }

  /// Appends all external subtitle cues overlapping `[nowMs - 1500, nowMs + 3000]`
  /// using binary search on `startMs` and `prefixMaxEndMs`.
  @visibleForTesting
  static void collectExternalCuesBinarySearch(
    List<WebosSubtitleCue> sortedCues,
    List<int> prefixMaxEndMs,
    int nowMs,
    List<WebosSubtitleCue> out,
  ) {
    final len = sortedCues.length;
    if (len == 0) return;
    final int windowStart = nowMs - 1500;
    final int windowEnd = nowMs + 3000;

    if (prefixMaxEndMs.length != len) {
      for (final cue in sortedCues) {
        if (cue.startMs > windowEnd) break;
        if (cue.endMs >= windowStart) out.add(cue);
      }
      return;
    }

    // Upper bound: first index where startMs > windowEnd -> hi = ub - 1.
    int loBound = 0;
    int hiBound = len;
    while (loBound < hiBound) {
      final mid = (loBound + hiBound) >> 1;
      if (sortedCues[mid].startMs <= windowEnd) {
        loBound = mid + 1;
      } else {
        hiBound = mid;
      }
    }
    final int hi = loBound - 1;
    if (hi < 0) return;

    // Lower bound in [0..hi]: smallest index where prefixMaxEndMs >= windowStart.
    int l = 0;
    int r = hi;
    int firstPossible = -1;
    while (l <= r) {
      final mid = (l + r) >> 1;
      if (prefixMaxEndMs[mid] >= windowStart) {
        firstPossible = mid;
        r = mid - 1;
      } else {
        l = mid + 1;
      }
    }
    if (firstPossible < 0) return;

    for (int i = firstPossible; i <= hi; i++) {
      final cue = sortedCues[i];
      if (cue.endMs >= windowStart) {
        out.add(cue);
      }
    }
  }

  @visibleForTesting
  static List<WebosSubtitleCue> queryExternalCuesBinarySearch(
    List<WebosSubtitleCue> sortedCues,
    List<int> prefixMaxEndMs,
    int nowMs,
  ) {
    final out = <WebosSubtitleCue>[];
    collectExternalCuesBinarySearch(sortedCues, prefixMaxEndMs, nowMs, out);
    return out;
  }

  Future<void> _disposeOrphanTexture(int? texId) async {
    if (texId == null) return;
    try {
      await _webosPlatform.dispose(texId);
    } catch (_) {}
  }

  /// Decodes raw external subtitle bytes, handling UTF-8/UTF-16 BOMs and falling
  /// back to Latin-1 for legacy Western European `.srt` files instead of throwing.
  @visibleForTesting
  static String decodeExternalSubtitleBytes(List<int> bytes) {
    if (bytes.isEmpty) return '';
    if (bytes.length >= 2 && bytes[0] == 0xFF && bytes[1] == 0xFE) {
      final codes = <int>[];
      for (var i = 2; i + 1 < bytes.length; i += 2) {
        codes.add(bytes[i] | (bytes[i + 1] << 8));
      }
      return String.fromCharCodes(codes);
    }
    if (bytes.length >= 2 && bytes[0] == 0xFE && bytes[1] == 0xFF) {
      final codes = <int>[];
      for (var i = 2; i + 1 < bytes.length; i += 2) {
        codes.add((bytes[i] << 8) | bytes[i + 1]);
      }
      return String.fromCharCodes(codes);
    }
    final payload =
        (bytes.length >= 3 && bytes[0] == 0xEF && bytes[1] == 0xBB && bytes[2] == 0xBF) ? bytes.sublist(3) : bytes;
    try {
      return utf8.decode(payload);
    } on FormatException {
      return latin1.decode(payload);
    }
  }

  @visibleForTesting
  void debugRegisterExternalSubtitleForTest(String trackId, String uri, {int? sourceId}) {
    _subIdToExternalUri[trackId] = uri;
    if (sourceId != null) {
      _currentSourceId = sourceId;
    }
  }

  @visibleForTesting
  Future<void> debugEnsureSubtitleLoaded(String trackId) => _ensureSubtitleLoaded(trackId);

  @visibleForTesting
  List<WebosSubtitleCue>? debugLoadedExternalSubtitle(String trackId) => _loadedExternalSubtitles[trackId];

  @visibleForTesting
  void debugRefreshActiveSubtitleCues() => _refreshActiveSubtitleCues();

  // Subtitle state
  final ValueNotifier<List<WebosSubtitleCue>> activeSubtitleCues = ValueNotifier<List<WebosSubtitleCue>>(const []);
  final ValueNotifier<WebosSubtitleStyleConfig> subtitleStyleNotifier =
      ValueNotifier<WebosSubtitleStyleConfig>(const WebosSubtitleStyleConfig());

  final Map<String, List<WebosSubtitleCue>> _loadedExternalSubtitles = {};
  final Map<String, List<int>> _loadedExternalPrefixMaxEndMs = {};
  final Map<String, int> _subIdToEmbeddedOrderIndex = {};
  final Map<String, String> _subIdToExternalUri = {};
  final Map<String, int> _audioIdToOrderIndex = {};
  final Map<String, int> _audioIdToStreamId = {};
  final Map<String, ({String? codec, String? title})> _audioIdToMeta = {};
  int? _activeHlsAudioStreamId;
  int? _pendingAudioHotSwapStreamId;
  WebosMkvSubtitleExtractor? _mkvExtractor;
  double _subDelaySeconds = 0.0;
  final VideoPlayerPlatform? _platformOverride;

  NativePlayerController? _native;
  VoidCallback? _nativeListener;
  Timer? _feedStatusTimer;
  final Map<String, int> _audioIdToStreamIndex = {};
  int? _initialAudioStreamIndex;
  String? _initialAudioTrackId;
  // A source the plugin failed on plays with LG's player when it is opened again.
  String? _feedFailedUri;
  String? _feedError;
  VoidCallback? _feedRearm;

  PlayerWebos({
    this.audioOnly = false,
    @visibleForTesting VideoPlayerPlatform? platformOverride,
  }) : _platformOverride = platformOverride;

  PlayerWebos.audio()
      : audioOnly = true,
        _platformOverride = null;

  int? get textureId => _textureId;
  int get currentSourcePositionMs => sourcePositionFor(currentPosition).inMilliseconds;

  /// Called by VideoPlayerScreen before open() so PlayerWebos knows all audio &
  /// subtitle tracks advertised by Plex/Jellyfin for the item.
  void setPendingMediaSourceInfo(MediaSourceInfo? info) {
    _pendingMediaInfo = info;
  }

  VideoPlayerPlatform get _webosPlatform {
    if (_platformOverride != null) return _platformOverride;
    if (VideoPlayerPlatform.instance is! VideoPlayerWebOs) {
      VideoPlayerWebOs.registerWith();
    }
    return VideoPlayerPlatform.instance;
  }

  @override
  MethodChannel get methodChannel => _dummyMethodChannel;

  @override
  EventChannel get eventChannel => _dummyEventChannel;

  @override
  String get logPrefix => audioOnly ? 'WebOS-audio' : 'WebOS-NDL';

  @override
  String get playerType => 'exoplayer';

  @override
  bool get supportsSecondarySubtitles => false;

  @override
  bool get providesNativeStats => false;

  Future<void> _ensureInitialized() async {
    if (initialized) return;
    await _webosPlatform.init();
    initialized = true;
  }

  String _resolveUrlWithHeaders(String rawUri, Map<String, String>? headers) {
    var uri = rawUri;
    if (headers != null && headers.isNotEmpty) {
      final token = headers['X-Plex-Token'];
      if (token != null && token.isNotEmpty && !uri.contains('X-Plex-Token=')) {
        final sep = uri.contains('?') ? '&' : '?';
        uri = '$uri${sep}X-Plex-Token=${Uri.encodeQueryComponent(token)}';
      }
    }
    return uri;
  }

  int? _initialAudioOrderIdx;
  String? _initialPlexSelectedSubId;
  final Map<String, String?> _subIdToLangCode = {};

  // Jellyfin tracks use id == index and may carry an ordinal fallback, so only Plex indexes are trusted.
  bool _hasRealStreamIndex(MediaAudioTrack a) => a.index != null && a.id != a.index;

  /// Audio LG's player cannot be relied on to decode; the native player converts it to E-AC-3.
  static bool isUnsupportedAudio(String? codec, String? title) {
    bool matches(String? raw) {
      final lower = raw?.trim().toLowerCase() ?? '';
      return lower.contains('dts') || lower == 'dca' || lower.contains('truehd') || lower == 'mlp';
    }

    return matches(codec) || matches(title);
  }

  /// The audio stream the Plex client resolved for this item, null for other backends.
  int? get _requestedAudioStreamId {
    final registry = WebosDirectStreamFallbackRegistry.instance;
    return registry.hasSessionFor(_lastResolvedUri) ? registry.activeAudioStreamId : null;
  }

  int _requestedAudioIndex(List<MediaAudioTrack> tracks) {
    final requestedId = _activeHlsAudioStreamId ?? _requestedAudioStreamId;
    final byId = tracks.indexWhere((a) => a.id == requestedId);
    return byId >= 0 ? byId : tracks.indexWhere((a) => a.selected);
  }

  bool get _startsWithUnsupportedAudio {
    final tracks = _pendingMediaInfo?.audioTracks ?? const <MediaAudioTrack>[];
    if (tracks.isEmpty) return false;
    final track = tracks[max(0, _requestedAudioIndex(tracks))];
    return isUnsupportedAudio(track.codec, track.displayTitle);
  }

  List<Map<String, dynamic>> _buildTrackListEntries(List<SubtitleTrack>? externalSubtitles) {
    _subIdToEmbeddedOrderIndex.clear();
    _subIdToExternalUri.clear();
    _subIdToLangCode.clear();
    _audioIdToOrderIndex.clear();
    _audioIdToStreamIndex.clear();
    _audioIdToStreamId.clear();
    _audioIdToMeta.clear();
    _cachedMkvSubTrackId = null;
    _cachedMkvTrackListLen = -1;
    _cachedMkvTrackNum = null;
    _initialAudioOrderIdx = null;
    _initialAudioStreamIndex = null;
    _initialAudioTrackId = null;
    _initialPlexSelectedSubId = null;

    final entries = <Map<String, dynamic>>[
      if (!audioOnly) {'id': '1', 'type': 'video', 'selected': true},
    ];

    final info = _pendingMediaInfo;
    final audioTracks = info?.audioTracks ?? const <MediaAudioTrack>[];
    if (audioTracks.isNotEmpty) {
      final initialIdx = _requestedAudioIndex(audioTracks);
      if (_isCurrentStreamHls) _activeHlsAudioStreamId = audioTracks[max(0, initialIdx)].id;
      for (var i = 0; i < audioTracks.length; i++) {
        final a = audioTracks[i];
        final tid = 'a_${a.id}';
        _audioIdToOrderIndex[tid] = i;
        if (_hasRealStreamIndex(a)) _audioIdToStreamIndex[tid] = a.index!;
        _audioIdToStreamId[tid] = a.id;
        if (i == initialIdx) {
          _initialAudioOrderIdx = i;
          _initialAudioStreamIndex = _hasRealStreamIndex(a) ? a.index : null;
          _initialAudioTrackId = tid;
        }
        final langCode = (a.languageCode != null && a.languageCode!.trim().isNotEmpty)
            ? a.languageCode!.trim()
            : a.language?.trim();
        final titleStr = (a.title != null && a.title!.trim().isNotEmpty)
            ? a.title!.trim()
            : ((a.displayTitle != null && a.displayTitle!.trim().isNotEmpty)
                ? a.displayTitle!.trim()
                : a.language?.trim());
        _audioIdToMeta[tid] = (codec: a.codec, title: a.displayTitle ?? titleStr);

        entries.add({
          'id': tid,
          'type': 'audio',
          'title': titleStr,
          'lang': langCode ?? a.language,
          'codec': a.codec,
          'demux-channel-count': a.channels,
          'default': a.selected,
          // NDL_media startet physisch immer auf Spur 0; dadurch erkennt TrackManager
          // zuverlässig, wenn eine andere Spur (z.B. Deutsch) gewählt werden muss!
          // A Direct Stream carries only the requested track.
          'selected': i == (_isCurrentStreamHls ? max(0, initialIdx) : 0),
        });
      }
    } else {
      entries.add({'id': '1', 'type': 'audio', 'selected': true, 'title': 'Default'});
    }

    final subTracks = info?.subtitleTracks ?? const <MediaSubtitleTrack>[];
    int embeddedTextIdx = 0;

    for (var i = 0; i < subTracks.length; i++) {
      final s = subTracks[i];
      final tid = 's_${s.id}';
      final codecUpper = (s.codec ?? '').toUpperCase();
      final isBitmapSub = codecUpper.contains('PGS') || codecUpper.contains('VOBSUB') || codecUpper.contains('DVB');
      String? extUri;

      if (s.isExternal && s.key != null && s.key!.isNotEmpty && _lastResolvedUri != null) {
        final baseUri = Uri.tryParse(_lastResolvedUri!);
        if (baseUri != null) {
          final origin = '${baseUri.scheme}://${baseUri.authority}';
          final rawSubUrl = s.key!.startsWith('http') ? s.key! : '$origin${s.key}';
          extUri = _resolveUrlWithHeaders(rawSubUrl, _lastHeaders);
        }
      }
      if (extUri == null && externalSubtitles != null) {
        for (final ext in externalSubtitles) {
          if (ext.uri != null && (ext.uri!.contains('/${s.id}') || ext.id == 's_${s.id}' || ext.id == '${s.id}')) {
            extUri = ext.uri;
            break;
          }
        }
      }

      final langCode = (s.languageCode != null && s.languageCode!.trim().isNotEmpty)
          ? s.languageCode!.trim()
          : s.language?.trim();
      _subIdToLangCode[tid] = langCode?.toLowerCase();

      if (extUri != null) {
        _subIdToExternalUri[tid] = extUri;
      } else if (!s.isExternal) {
        if (!isBitmapSub || codecUpper.contains('PGS')) {
          _subIdToEmbeddedOrderIndex[tid] = embeddedTextIdx++;
        } else {
          _subIdToEmbeddedOrderIndex[tid] = i;
        }
      }

      if (s.selected && _initialPlexSelectedSubId == null) {
        _initialPlexSelectedSubId = tid;
      }

      // Baue klaren Sprach- und Spur-Titel für das Auswahlmenü
      final langLabel = (s.language != null && s.language!.trim().isNotEmpty)
          ? s.language!.trim()
          : langCode;
      String? trackTitle = (s.title != null && s.title!.trim().isNotEmpty)
          ? s.title!.trim()
          : null;
      if (trackTitle == null && s.displayTitle != null && s.displayTitle!.trim().isNotEmpty) {
        trackTitle = s.displayTitle!.trim();
      }
      // Falls nur der Sprachname existiert, stelle sicher, dass langLabel gesetzt ist
      entries.add({
        'id': tid,
        'type': 'sub',
        'title': trackTitle ?? langLabel ?? 'Subtitle ${i + 1}',
        'lang': langCode ?? langLabel,
        'codec': s.codec,
        'default': s.selected,
        'forced': s.forced,
        'external': false,
        'container': false,
        'selected': false,
      });
    }

    if (externalSubtitles != null) {
      for (var i = 0; i < externalSubtitles.length; i++) {
        final ext = externalSubtitles[i];
        final uri = ext.uri;
        if (uri == null || uri.isEmpty) continue;
        if (_subIdToExternalUri.values.contains(uri)) continue;
        final tid = 'ext_${i + 1}';
        _subIdToExternalUri[tid] = uri;
        if (ext.isDefault && _initialPlexSelectedSubId == null) {
          _initialPlexSelectedSubId = tid;
        }
        entries.add({
          'id': tid,
          'type': 'sub',
          'title': ext.title ?? ext.language ?? 'External ${i + 1}',
          'lang': ext.language,
          'codec': ext.codec,
          'default': ext.isDefault,
          'forced': ext.isForced,
          'external': true,
          'container': false,
          'external-filename': uri,
          'selected': false,
        });
      }
    }

    _selectedSubTrackId = _initialPlexSelectedSubId;
    final burnedId = _isCurrentStreamHls ? _serverBurnedSubtitleId : null;
    _burnedSubTrackId = burnedId == null ? null : 's_$burnedId';
    return entries;
  }

  int? get _serverBurnedSubtitleId {
    final registry = WebosDirectStreamFallbackRegistry.instance;
    return registry.hasSessionFor(_lastResolvedUri) ? registry.burnSubtitleStreamId : null;
  }

  /// The selected embedded subtitle when only the server can show it, null when Plezy draws it.
  int? get _subtitleToBurn {
    final id = _selectedSubTrackId;
    if (id == null || _subIdToExternalUri.containsKey(id)) return null;
    for (final track in _pendingMediaInfo?.subtitleTracks ?? const <MediaSubtitleTrack>[]) {
      if ('s_${track.id}' != id) continue;
      final drawable =
          _serverCanSend(track) ||
          (_subtitleReaderFailure == null && WebosDirectStreamFallbackRegistry.canDrawMkvSubtitle(track.codec));
      return drawable ? null : track.id;
    }
    return null;
  }

  bool _serverCanSend(MediaSubtitleTrack track) {
    if (_serverSubtitleFailure != null || !WebosServerSubtitleStream.supports(track.codec)) return false;
    final url = _serverStreamUrl;
    if (url != null || _isCurrentStreamHls) return WebosServerSubtitleStream.servesUrl(url);
    return _textureId != null &&
        _native == null &&
        WebosDirectStreamFallbackRegistry.instance.canServeSubtitles &&
        WebosDirectStreamFallbackRegistry.instance.hasSessionFor(_lastResolvedUri);
  }

  /// Registers a session for the subtitles of a Direct Play, once the picture runs.
  Future<void> _requestServerSession() async {
    if (_serverSessionRequested || !_ndlPositionKnown) return;
    _serverSessionRequested = true;
    final sourceId = _currentSourceId;
    final url = await WebosDirectStreamFallbackRegistry.instance.obtainSubtitleSessionUrl();
    if (_isClosed || _currentSourceId != sourceId || _isCurrentStreamHls) return;
    if (WebosServerSubtitleStream.servesUrl(url)) {
      _serverStreamUrl = _resolveUrlWithHeaders(url!, _lastHeaders);
      _serverSessionAt = DateTime.now();
    } else {
      appLogger.w('[WebOS-Sub] No server session for subtitles; reading them from the file');
      _serverSubtitleFailure = 'no session';
    }
    _syncServerSubtitles();
  }

  /// Takes the selected subtitle from the server, so the TV does not have to download the original
  /// file a second time next to the video. The file reader stays idle meanwhile.
  void _syncServerSubtitles() {
    MediaSubtitleTrack? wanted;
    final id = _selectedSubTrackId;
    if (_burnedSubTrackId == null && id != null && !_subIdToExternalUri.containsKey(id)) {
      wanted = _pendingMediaInfo?.subtitleTracks.where((t) => 's_${t.id}' == id && _serverCanSend(t)).firstOrNull;
    }
    _mkvExtractor?.setSuspended(wanted != null);
    if (_serverSubtitles?.trackId == (wanted == null ? null : id)) return;
    _serverSubtitles?.dispose();
    _serverSubtitles = null;
    if (wanted == null) return;
    if (_serverStreamUrl == null) {
      unawaited(_requestServerSession());
      return;
    }
    final sourceId = _currentSourceId;
    _serverSubtitles = WebosServerSubtitleStream.open(
      startUrl: _serverStreamUrl!,
      trackId: id!,
      streamId: wanted.id,
      startMs: _targetResumeStartMs > 0 ? _targetResumeStartMs : currentSourcePositionMs,
      positionMs: () => currentSourcePositionMs,
      durationMs: () => state.duration.inMilliseconds,
      onCues: _refreshActiveSubtitleCues,
      onUnavailable: (reason) {
        if (_isClosed || _currentSourceId != sourceId) return;
        // The server drops the session when it is idle, for example after a long pause.
        final sessionAt = _serverSessionAt;
        if (!_isCurrentStreamHls &&
            sessionAt != null &&
            DateTime.now().difference(sessionAt) > const Duration(minutes: 1)) {
          appLogger.i('[WebOS-Sub] Server subtitles stopped ($reason); asking for a new session');
          _serverSubtitles?.dispose();
          _serverSubtitles = null;
          _serverStreamUrl = null;
          _serverSessionAt = null;
          _serverSessionRequested = false;
          _syncServerSubtitles();
          return;
        }
        appLogger.w('[WebOS-Sub] No subtitles from the server ($reason); reading them from the file');
        _serverSubtitleFailure = reason;
        _syncServerSubtitles();
        _refreshActiveSubtitleCues();
        unawaited(_updateServerSubtitle());
      },
    );
  }

  @visibleForTesting
  WebosServerSubtitleStream? get debugServerSubtitles => _serverSubtitles;

  @visibleForTesting
  WebosMkvSubtitleExtractor? get debugSubtitleReader => _mkvExtractor;

  /// Gives up on the file reader when it stays behind playback; only the server can help then.
  void _checkReaderKeepsUp(WebosMkvSubtitleExtractor reader, int nowMs) {
    if (!_isCurrentStreamHls || !state.playing || reader.readPositionMs + 1000 >= nowMs) {
      _readerBehindSince = null;
      return;
    }
    final since = _readerBehindSince ??= DateTime.now();
    if (_subtitleReaderFailure != null || DateTime.now().difference(since) < readerBehindLimit) return;
    _subtitleReaderFailure = 'cannot keep up with playback';
    appLogger.w('[WebOS-Sub] The file reader is at ${reader.readPositionMs}ms, playback at ${nowMs}ms; giving up');
    unawaited(_updateServerSubtitle());
  }

  @visibleForTesting
  static Duration stuckSeekLimit = const Duration(seconds: 12);

  @visibleForTesting
  static Duration readerBehindLimit = const Duration(seconds: 20);

  void _startSubtitleReader(String url, Map<String, String>? headers, {required int sourceId, bool paused = false}) {
    _cachedMkvSubTrackId = null;
    _cachedMkvTrackListLen = -1;
    _cachedMkvTrackNum = null;
    _mkvExtractor = WebosMkvSubtitleExtractor(
      url: _resolveUrlWithHeaders(url, headers),
      headers: headers,
      getCurrentPositionMs: () => sourcePositionFor(currentPosition).inMilliseconds,
      onCuesUpdated: _refreshActiveSubtitleCues,
      onUnavailable: (reason) {
        if (_isClosed || _currentSourceId != sourceId || _subtitleReaderFailure != null) return;
        _subtitleReaderFailure = reason;
        appLogger.w('[WebOS-Sub] Cannot read subtitles from the file: $reason');
        unawaited(_updateServerSubtitle());
      },
      initialPaused: paused,
    );
    unawaited(_mkvExtractor!.start());
  }

  /// Reopens the server's stream when the subtitle it burns in no longer matches the selection.
  Future<void> _updateServerSubtitle() async {
    final sourceId = _currentSourceId;
    final waited = Stopwatch()..start();
    bool outdated() =>
        _isCurrentStreamHls &&
        !_burnNegotiatedByApp &&
        !_subtitlesHidden &&
        WebosDirectStreamFallbackRegistry.instance.hasSessionFor(_lastResolvedUri) &&
        (_subtitleToBurn == null ? null : 's_$_subtitleToBurn') != _burnedSubTrackId;
    if (!outdated()) return;
    // A swap before the first stream has reported its tracks would leave the app waiting for them.
    while (!_videoReadyForSubtitles || _isHotSwapping) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
      if (_isClosed || _currentSourceId != sourceId || waited.elapsed > const Duration(seconds: 30)) return;
    }
    if (!outdated()) return;
    appLogger.i('[WebOS-Sub] Reopening the Direct Stream, burned subtitle: ${_subtitleToBurn ?? 'none'}');
    await _hotSwapToDirectStream(currentSourcePositionMs, markUnseekable: false);
  }

  @override
  Future<int?> open(
    Media media, {
    bool play = true,
    bool isLive = false,
    List<SubtitleTrack>? externalSubtitles,
    Duration? timelineDuration,
    Duration timelineOffset = Duration.zero,
  }) async {
    if (_isClosed) return null;
    final sourceId = ++_sourceCounter;
    _currentSourceId = sourceId;

    await _ensureInitialized();
    if (_isClosed || _currentSourceId != sourceId) return null;

    await _teardownActiveTexture();
    if (_isClosed || _currentSourceId != sourceId) return null;

    WebosSubtitlePreferenceStore.instance.notifyMediaOpened();

    final startPosition = media.start ?? timelineOffset;
    configureTimeline(duration: timelineDuration, offset: timelineOffset);
    final sourceStart = sourcePositionFor(startPosition);
    clearTracks();
    setExternalSubtitleMetadata(externalSubtitles);
    resetPlaybackProgress(startPosition);
    setSeekable(!isLive);

    _seekGeneration++;
    _lastSeekTargetMs = null;
    _lastSeekAt = null;
    _seekVerificationActive = false;
    _videoReadyForSubtitles = false;
    _targetResumeStartMs = sourceStart.inMilliseconds;
    _openStartedAt = DateTime.now();
    WebosSubtitleClock.instance.notifySeek(sourceStart.inMilliseconds);

    handlePlayerEvent('start-file', {'sourceId': sourceId});

    _lastHeaders = media.headers;
    var resolvedUri = _resolveUrlWithHeaders(media.uri, media.headers);
    _lastResolvedUri = resolvedUri;
    var isHls = resolvedUri.contains('.m3u8') || resolvedUri.contains('start.m3u8');
    _isCurrentStreamHls = isHls;
    _activeHlsAudioStreamId = isHls ? _requestedAudioStreamId : null;
    _pendingAudioHotSwapStreamId = null;
    _burnNegotiatedByApp = isHls && _serverBurnedSubtitleId != null;
    _saw702Error = false;
    _ndlPositionKnown = false;

    final feedReason = media.uri == _feedFailedUri ? null : _feedReason(isHls: isHls, isLive: isLive);
    if (feedReason != null) {
      appLogger.i('[WebOS-Feed] Opening sourceId=$sourceId ($feedReason) startMs=${sourceStart.inMilliseconds}');
      if (await _openFeed(
        media: media,
        uri: resolvedUri,
        sourceId: sourceId,
        sourceStart: sourceStart,
        play: play,
        externalSubtitles: externalSubtitles,
        timelineDuration: timelineDuration,
        timelineOffset: timelineOffset,
      )) {
        return sourceId;
      }
      if (disposed || _currentSourceId != sourceId) return null;
      if (_isDolbyVisionProfile5(null)) {
        _failProfile5(sourceId, _feedError);
        return sourceId;
      }
      appLogger.w('[WebOS-Feed] Falling back to the TV player for sourceId=$sourceId');
    }

    final registry = WebosDirectStreamFallbackRegistry.instance;
    if (!isHls && !isLive && !audioOnly && _startsWithUnsupportedAudio && registry.hasSessionFor(resolvedUri)) {
      final dsUrl = await registry.obtainDirectStreamUrl(markUnseekable: false);
      if (_isClosed || _currentSourceId != sourceId) return null;
      if (dsUrl != null && dsUrl.isNotEmpty) {
        appLogger.i('[WebOS-Audio] DTS/TrueHD without the native player; using Direct Stream');
        resolvedUri = _resolveUrlWithHeaders(dsUrl, media.headers);
        _lastResolvedUri = resolvedUri;
        isHls = true;
        _isCurrentStreamHls = true;
        _activeHlsAudioStreamId = registry.activeAudioStreamId;
      }
    }

    if (isHls && !isLive && !audioOnly && registry.hasSessionFor(resolvedUri)) {
      _serverStreamUrl = resolvedUri;
      resolvedUri = await resolveTopHlsLevel(resolvedUri);
      if (_isClosed || _currentSourceId != sourceId) return null;
    }

    final payloadJson = sourceStart.inMilliseconds > 0
        ? jsonEncode({
            'option': {
              'transmission': {
                'playTime': {'start': sourceStart.inMilliseconds},
              },
            },
          })
        : '';

    appLogger.i('[WebOS-NDL] Opening sourceId=$sourceId isHls=$isHls startMs=${sourceStart.inMilliseconds}');

    try {
      int? texId;
      try {
        texId = await _webosPlatform.create(
          DataSource(
            sourceType: DataSourceType.network,
            uri: resolvedUri,
            formatHint: isHls ? VideoFormat.hls : null,
            httpHeaders: payloadJson.isNotEmpty ? {'payload': payloadJson} : const <String, String>{},
          ),
        );
      } catch (createErr) {
        if (createErr.toString().contains('104')) {
          if (_isClosed || _currentSourceId != sourceId) return null;
          appLogger.w('[WebOS-NDL] create() got 104 AVProxy busy; waiting 350ms and retrying...');
          await Future<void>.delayed(const Duration(milliseconds: 350));
          if (_isClosed || _currentSourceId != sourceId) return null;
          texId = await _webosPlatform.create(
            DataSource(
              sourceType: DataSourceType.network,
              uri: resolvedUri,
              formatHint: isHls ? VideoFormat.hls : null,
              httpHeaders: payloadJson.isNotEmpty ? {'payload': payloadJson} : const <String, String>{},
            ),
          );
        } else if (!isHls && createErr.toString().contains('702')) {
          if (_isClosed || _currentSourceId != sourceId) return null;
          appLogger.w('[WebOS-NDL] create() threw 702 Resume error on Direct Play MKV; switching to Direct Stream (start.m3u8)');
          final dsUrl = await WebosDirectStreamFallbackRegistry.instance.obtainDirectStreamUrl();
          if (_isClosed || _currentSourceId != sourceId) return null;
          if (dsUrl != null && dsUrl.isNotEmpty) {
            resolvedUri = _resolveUrlWithHeaders(dsUrl, media.headers);
            _lastResolvedUri = resolvedUri;
            _serverStreamUrl = resolvedUri;
            resolvedUri = await resolveTopHlsLevel(resolvedUri);
            if (_isClosed || _currentSourceId != sourceId) return null;
            isHls = true;
            _isCurrentStreamHls = true;
            _activeHlsAudioStreamId = _requestedAudioStreamId;
            texId = await _webosPlatform.create(
              DataSource(
                sourceType: DataSourceType.network,
                uri: resolvedUri,
                formatHint: VideoFormat.hls,
                httpHeaders: payloadJson.isNotEmpty ? {'payload': payloadJson} : const <String, String>{},
              ),
            );
          } else {
            rethrow;
          }
        } else {
          rethrow;
        }
      }

      if (_isClosed || _currentSourceId != sourceId || texId == null) {
        await _disposeOrphanTexture(texId);
        return null;
      }
      _textureId = texId;
      appLogger.i('[WebOS-NDL] Created textureId=$texId for sourceId=$sourceId (isHls=$isHls)');

      final trackEntries = _buildTrackListEntries(externalSubtitles);

      // Start MKV embedded subtitle extractor (works both for Direct Play and Direct Stream via raw MKV URL!)
      final mkvUrlForSubs = !isHls
          ? resolvedUri
          : WebosDirectStreamFallbackRegistry.instance.lastRawMkvUrl;
      if (mkvUrlForSubs != null &&
          mkvUrlForSubs.isNotEmpty &&
          !isLive &&
          _burnedSubTrackId == null &&
          _subIdToEmbeddedOrderIndex.isNotEmpty) {
        _startSubtitleReader(mkvUrlForSubs, media.headers, sourceId: sourceId, paused: !play);
      }
      _syncServerSubtitles();

      // Pre-load selected subtitle if external/streamable
      if (_selectedSubTrackId != null) {
        unawaited(_ensureSubtitleLoaded(_selectedSubTrackId!));
      }

      _videoEventSub = _webosPlatform.videoEventsFor(texId).listen(
        (VideoEvent event) {
          if (_isClosed || _currentSourceId != sourceId) return;
          switch (event.eventType) {
            case VideoEventType.initialized:
              _videoReadyForSubtitles = true;
              final durSec = (event.duration?.inMilliseconds ?? 0) / 1000.0;
              if (durSec > 0) {
                handlePropertyChange('duration', durSec, sourceId: sourceId);
              }
              setSeekable(!isLive);

              unawaited(
                updateVideoViewRect(
                  _lastViewRect.left,
                  _lastViewRect.top,
                  _lastViewRect.width,
                  _lastViewRect.height,
                ),
              );

              handlePropertyChange('track-list', trackEntries, sourceId: sourceId);
              if (!_isCurrentStreamHls && _initialAudioOrderIdx != null && _initialAudioOrderIdx! > 0) {
                unawaited(_auxWebosChannel.invokeMethod<void>('selectTrack', {
                  'textureId': texId,
                  'type': 'audio',
                  'index': _initialAudioOrderIdx,
                }));
              }
              if (_initialPlexSelectedSubId != null) {
                updateSelectedSubtitleTrack(_initialPlexSelectedSubId);
              }
              handlePlayerEvent('file-loaded', {'sourceId': sourceId});
              handlePlayerEvent('playback-restart', {
                'sourceId': sourceId,
                'positionSeconds': sourceStart.inMilliseconds / 1000.0,
              });
              if (!play) {
                unawaited(pause());
              }
              _refreshActiveSubtitleCues();
              break;

            case VideoEventType.isPlayingStateUpdate:
              if (_parked) break;
              final isPlaying = event.isPlaying ?? false;
              _syncPlaybackRunningState(isPlaying, sourceId: sourceId);
              _refreshActiveSubtitleCues();
              break;

            case VideoEventType.bufferingStart:
              _onLgBuffering(true, sourceId);
              break;

            case VideoEventType.bufferingEnd:
              _onLgBuffering(false, sourceId);
              break;

            case VideoEventType.bufferingUpdate:
              if (event.buffered != null && event.buffered!.isNotEmpty) {
                final endSec = event.buffered!.last.end.inMilliseconds / 1000.0;
                handlePropertyChange('demuxer-cache-time', endSec, sourceId: sourceId);
              }
              break;

            case VideoEventType.completed:
              _syncPlaybackRunningState(false, sourceId: sourceId, emitProperty: false);
              handlePropertyChange('eof-reached', true, sourceId: sourceId);
              handlePlayerEvent('end-file', {'reason': 'eof', 'sourceId': sourceId});
              break;

            case VideoEventType.unknown:
              break;
          }
        },
        onError: (Object err) {
            if (_isClosed || _currentSourceId != sourceId) return;
            final errStr = err.toString();
            appLogger.e('[WebOS-NDL] Playback error on textureId=$texId: $errStr');
            if (errStr.contains('104')) {
              final sinceOpen = DateTime.now().difference(_openStartedAt ?? DateTime.now()).inMilliseconds;
              if (sinceOpen < 3500) {
                appLogger.w('[WebOS-NDL] Caught 104 fail to create AVProxy on startup; retrying after 400ms...');
                Future<void>.delayed(const Duration(milliseconds: 400), () {
                  if (!_isClosed && _currentSourceId == sourceId) {
                    unawaited(
                      open(
                        media,
                        play: play,
                        isLive: isLive,
                        externalSubtitles: externalSubtitles,
                        timelineDuration: timelineDuration,
                        timelineOffset: timelineOffset,
                      ),
                    );
                  }
                });
                return;
              }
            }
            if (errStr.contains('702')) {
              _saw702Error = true;
              if (_targetResumeStartMs > 0) {
                final resumeMs = _targetResumeStartMs;
                _targetResumeStartMs = 0;
                appLogger.w('[WebOS-NDL] Caught 702 Resume error on unindexed MKV at ${resumeMs}ms');
                unawaited(() async {
                  if (!_isCurrentStreamHls && !_isHotSwapping) {
                    final swapped = await _hotSwapToDirectStream(resumeMs, emitErrorOnFailure: false);
                    if (swapped) return;
                  }
                  if (!_isClosed && _currentSourceId == sourceId) {
                    appLogger.w('[WebOS-NDL] Direct Stream unavailable after startup 702; retrying open from 0ms');
                    await open(
                      Media(media.uri, headers: media.headers, start: Duration.zero),
                      play: play,
                      isLive: isLive,
                      externalSubtitles: externalSubtitles,
                      timelineDuration: timelineDuration,
                      timelineOffset: Duration.zero,
                    );
                  }
                }());
                return;
              }
              appLogger.w('[WebOS-NDL] Caught 702 seek error on unindexed stream (verifying=$_seekVerificationActive)');
              final recentSeek = _lastSeekAt != null && DateTime.now().difference(_lastSeekAt!).inMilliseconds <= 3000;
              if (!_seekVerificationActive &&
                  !_isCurrentStreamHls &&
                  !_isHotSwapping &&
                  _lastSeekTargetMs != null &&
                  recentSeek) {
                unawaited(_hotSwapToDirectStream(_lastSeekTargetMs!));
              }
              return;
            }
            handlePlayerEvent('end-file', {
              'reason': 'error',
              'message': errStr,
              'sourceId': sourceId,
            });
          },
      );

      await _webosPlatform.play(texId);
      if (_isClosed || _currentSourceId != sourceId || _textureId != texId) {
        return null;
      }
      _syncPlaybackRunningState(play, sourceId: sourceId, emitProperty: play);

      return sourceId;
    } catch (e, st) {
      appLogger.e('[WebOS-NDL] open() exception', error: e, stackTrace: st);
      if (!_isClosed && _currentSourceId == sourceId) {
        handlePlayerEvent('end-file', {
          'reason': 'error',
          'message': e.toString(),
          'sourceId': sourceId,
        });
      }
      rethrow;
    }
  }

  String? _feedReason({required bool isHls, required bool isLive}) {
    if (audioOnly || isHls || isLive) return null;
    final criteria = _pendingMediaInfo?.displayCriteria;
    final profile = criteria?.doviProfile ?? 0;
    final dolbyVision = profile == 5 || profile == 7 || profile == 8;
    final mode = WebosFeedMode.read();
    if (mode != WebosFeedMode.off && !dolbyVision && _startsWithUnsupportedAudio) return 'DTS/TrueHD audio';
    switch (mode) {
      case WebosFeedMode.off:
        return null;
      case WebosFeedMode.dolbyVision:
        return dolbyVision ? 'Dolby Vision profile $profile' : null;
      case WebosFeedMode.hdr:
        if (dolbyVision) return 'Dolby Vision profile $profile';
        return (criteria?.colorType.isHdr ?? false) ? 'HDR, mode hdr' : null;
      case WebosFeedMode.all:
        return 'mode all';
    }
  }

  /// The coordinate space of the plugin's video window: the app surface's physical size (2880x1620
  /// on the G4: 1920x1080 logical at the runner's 1.5x), which the compositor stretches over the
  /// panel. `appdata/native_player_window` (`WxH`) overrides it for tests.
  static Future<Size> _feedScreenSize() async {
    final views = PlatformDispatcher.instance.views;
    var size = views.isNotEmpty ? views.first.physicalSize : Size.zero;
    var source = 'view physical size';
    try {
      final file = File('${File(Platform.resolvedExecutable).parent.path}/appdata/native_player_window');
      final match = file.existsSync() ? RegExp(r'^(\d+)x(\d+)$').firstMatch(file.readAsStringSync().trim()) : null;
      if (match != null) {
        size = Size(double.parse(match.group(1)!), double.parse(match.group(2)!));
        source = 'native_player_window';
      }
    } catch (_) {}
    if (size.isEmpty) {
      size = const Size(1920, 1080);
      source = 'default';
    }
    appLogger.i('[WebOS-Feed] Video window space ${size.width.toInt()}x${size.height.toInt()} ($source)');
    return size;
  }

  /// Plays [uri] through the webos_native_player plugin. False when it could not start, so the
  /// caller opens the TV's own player instead.
  Future<bool> _openFeed({
    required Media media,
    required String uri,
    required int sourceId,
    required Duration sourceStart,
    required bool play,
    required List<SubtitleTrack>? externalSubtitles,
    required Duration? timelineDuration,
    required Duration timelineOffset,
  }) async {
    final trackEntries = _buildTrackListEntries(externalSubtitles);
    final controller = NativePlayerController(
      uri,
      startAt: sourceStart,
      audioStream: _initialAudioStreamIndex,
      screenSize: await _feedScreenSize(),
    );
    controller.placement = (video) => _nativePlacement(video, controller.screenSize);
    _native = controller;
    try {
      await controller.initialize();
    } catch (e) {
      appLogger.w('[WebOS-Feed] Open failed (${controller.value.errorCode ?? 'error'}): $e');
      final superseded = _native != controller;
      if (!superseded) _native = null;
      _feedError = controller.value.error ?? e.toString();
      await _disposeBounded(controller.dispose());
      if (superseded) return true;
      return false;
    }
    if (disposed || _currentSourceId != sourceId || _native != controller) {
      if (_native == controller) _native = null;
      await _disposeBounded(controller.dispose());
      return true;
    }

    final v = controller.value;
    appLogger.i(
      '[WebOS-Feed] Initialized sourceId=$sourceId ${v.videoCodec} ${v.size.width.toInt()}x${v.size.height.toInt()} '
      'audio=#${v.audioStream} ${v.audioCodec} duration=${v.duration.inMilliseconds}ms',
    );
    _videoReadyForSubtitles = true;
    if (v.duration > Duration.zero) {
      handlePropertyChange('duration', v.duration.inMilliseconds / 1000.0, sourceId: sourceId);
    }
    setSeekable(true);
    handlePropertyChange('track-list', trackEntries, sourceId: sourceId);
    if (_initialAudioTrackId != null) updateSelectedAudioTrack(_initialAudioTrackId);
    if (_initialPlexSelectedSubId != null) updateSelectedSubtitleTrack(_initialPlexSelectedSubId);

    if (_subIdToEmbeddedOrderIndex.isNotEmpty) {
      _mkvExtractor = WebosMkvSubtitleExtractor(
        url: uri,
        headers: media.headers,
        getCurrentPositionMs: () => sourcePositionFor(currentPosition).inMilliseconds,
        onCuesUpdated: _refreshActiveSubtitleCues,
      );
      unawaited(_mkvExtractor!.start());
    }
    if (_selectedSubTrackId != null) {
      unawaited(_ensureSubtitleLoaded(_selectedSubTrackId!));
    }

    bool? lastPlaying;
    var lastPositionMs = -1;
    var lastBufferedMs = -1;
    String? lastHdrType;
    var ended = false;
    var completedEnd = false;
    // end-file clears the base's active source, so after a re-arm the source-gated properties go ungated.
    int? gatedSourceId = sourceId;
    void onValue() {
      if (disposed || _currentSourceId != sourceId || _native != controller || ended) return;
      final value = controller.value;
      if (value.playing != lastPlaying) {
        lastPlaying = value.playing;
        handlePropertyChange('pause', !value.playing, sourceId: sourceId);
      }
      final positionMs = value.position.inMilliseconds;
      if (positionMs != lastPositionMs) {
        lastPositionMs = positionMs;
        handlePropertyChange('time-pos', positionMs / 1000.0, sourceId: gatedSourceId);
        _refreshActiveSubtitleCues();
      }
      final bufferedMs = value.buffered.inMilliseconds;
      if (bufferedMs != lastBufferedMs && bufferedMs > 0) {
        lastBufferedMs = bufferedMs;
        handlePropertyChange('demuxer-cache-time', bufferedMs / 1000.0, sourceId: gatedSourceId);
      }
      final hdrType = value.info['hdrType'];
      if (hdrType != null && hdrType != lastHdrType) {
        lastHdrType = hdrType;
        appLogger.i('[WebOS-Feed] Playing: ${value.info}');
      }
      if (value.completed) {
        ended = true;
        completedEnd = true;
        _logFeedStatus(controller, 'Completed');
        handlePropertyChange('eof-reached', true, sourceId: sourceId);
        handlePlayerEvent('end-file', {'reason': 'eof', 'sourceId': sourceId});
      } else if (value.errorCode != null) {
        ended = true;
        _logFeedStatus(controller, 'Failed');
        if (_isDolbyVisionProfile5(controller)) {
          _failProfile5(sourceId, value.error);
          return;
        }
        appLogger.w('[WebOS-Feed] ${value.errorCode}: ${value.error}; reopening with the TV player');
        _feedFailedUri = media.uri;
        final resumeAt = currentPosition;
        unawaited(
          open(
            Media(media.uri, headers: media.headers, start: resumeAt),
            play: true,
            externalSubtitles: externalSubtitles,
            timelineDuration: timelineDuration,
            timelineOffset: timelineOffset,
          ),
        );
      }
    }

    _nativeListener = onValue;
    _feedRearm = () {
      if (!completedEnd) return;
      completedEnd = false;
      ended = false;
      gatedSourceId = null;
      setSeekable(true);
      handlePropertyChange('eof-reached', false);
      onValue();
    };
    controller.addListener(onValue);
    _feedStatusTimer?.cancel();
    _feedStatusTimer = Timer.periodic(const Duration(seconds: 30), (_) {
      if (_native == controller && !ended) _logFeedStatus(controller, 'Status');
    });
    handlePlayerEvent('file-loaded', {'sourceId': sourceId});
    handlePlayerEvent('playback-restart', {
      'sourceId': sourceId,
      'positionSeconds': v.position.inMilliseconds / 1000.0,
    });
    if (play) {
      await controller.play();
    } else {
      await controller.pause();
    }
    onValue();
    return true;
  }

  bool _isDolbyVisionProfile5(NativePlayerController? controller) =>
      _pendingMediaInfo?.displayCriteria?.doviProfile == 5 ||
      (controller?.value.info['dolbyVision']?.toLowerCase().startsWith('profile 5') ?? false);

  void _failProfile5(int sourceId, String? message) {
    appLogger.w('[WebOS-Feed] Dolby Vision profile 5 cannot play on the TV player; not falling back');
    handlePlayerEvent('end-file', {
      'reason': 'error',
      'message': message ?? 'Dolby Vision profile 5 needs the native player, which failed to start',
      'sourceId': sourceId,
    });
  }

  /// One line with the plugin's playback state, so stalls, buffering and bitrate can be read from
  /// plezy_runtime.log afterwards.
  void _logFeedStatus(NativePlayerController controller, String label) {
    final v = controller.value;
    final info = v.info;
    appLogger.i(
      '[WebOS-Feed] $label pos=${(v.position.inMilliseconds / 1000).toStringAsFixed(1)}s '
      'buffered=${(v.buffered.inMilliseconds / 1000).toStringAsFixed(1)}s playing=${v.playing} speed=${v.speed} '
      'leadMs=${info['leadMs']} feedRetries=${info['feedRetries']} videoKbps=${info['videoKbps']} '
      'hdrType=${info['hdrType']} audio=#${v.audioStream} ${v.audioCodec}'
      '${v.errorCode != null ? ' error=${v.errorCode}: ${v.error}' : ''}',
    );
    if (label != 'Status') appLogger.i('[WebOS-Feed] $label info: $info');
  }

  Future<void> _ensureSubtitleLoaded(String trackId) async {
    if (_isClosed) return;
    if (_loadedExternalSubtitles.containsKey(trackId)) {
      _refreshActiveSubtitleCues();
      return;
    }
    final extUri = _subIdToExternalUri[trackId];
    if (extUri == null || extUri.isEmpty) return;
    final sourceId = _currentSourceId;

    HttpClient? client;
    try {
      client = HttpClient()..connectionTimeout = const Duration(seconds: 8);
      final req = await client.getUrl(Uri.parse(extUri));
      _lastHeaders?.forEach((k, v) => req.headers.set(k, v));
      final resp = await req.close().timeout(const Duration(seconds: 12));
      if (resp.statusCode == 200) {
        final bytes = await consolidateHttpClientResponseBytes(resp).timeout(const Duration(seconds: 15));
        if (_isClosed || _currentSourceId != sourceId) return;
        final content = decodeExternalSubtitleBytes(bytes);
        final cues = WebosSubtitleParser.parseAuto(content);
        if (_isClosed || _currentSourceId != sourceId) return;
        if (cues.isNotEmpty) {
          _loadedExternalSubtitles[trackId] = cues;
          _loadedExternalPrefixMaxEndMs[trackId] = buildPrefixMaxEndMs(cues);
          appLogger.i('[WebOS-Sub] Loaded ${cues.length} subtitle cues from URL for $trackId');
          _refreshActiveSubtitleCues();
        }
      } else {
        await resp.drain<void>().catchError((Object _) {});
      }
    } catch (_) {
    } finally {
      try {
        client?.close(force: true);
      } catch (_) {}
    }
  }

  void _stopPositionTimer() {
    _positionTimer?.cancel();
    _positionTimer = null;
    _posQueryInFlight = false;
  }

  void _startPositionTimer(int sourceId) {
    _positionTimer?.cancel();
    _posQueryInFlight = false;
    _positionTimer = Timer.periodic(const Duration(milliseconds: 90), (_) async {
      final activeTex = _textureId;
      if (_isClosed ||
          activeTex == null ||
          _currentSourceId != sourceId ||
          !state.playing ||
          _posQueryInFlight ||
          _isHotSwapping) {
        return;
      }
      _posQueryInFlight = true;
      try {
        final pos = await _webosPlatform.getPosition(activeTex);
        if (!_isClosed && _currentSourceId == sourceId && _textureId == activeTex && !_isHotSwapping) {
          final posMs = pos.inMilliseconds;
          if (_targetResumeStartMs > 2000 && posMs < _targetResumeStartMs - 2000) {
            final elapsedMs = DateTime.now().difference(_openStartedAt ?? DateTime.now()).inMilliseconds;
            // LG reports 0 until the resume point is loaded, which can take over 10 s.
            if (posMs == 0 || elapsedMs < 4000) {
              return;
            }
          }
          _targetResumeStartMs = 0;
          if (_holdsSeekTarget(posMs)) return;
          final firstPosition = posMs > 0 && !_ndlPositionKnown;
          if (firstPosition) _ndlPositionKnown = true;
          handlePropertyChange('time-pos', posMs / 1000.0, sourceId: sourceId);
          if (firstPosition) _syncServerSubtitles();
          _refreshActiveSubtitleCues();
        }
      } catch (_) {} finally {
        _posQueryInFlight = false;
      }
    });
  }

  /// Whether [posMs] is still the old playback while a seek loads. LG has arrived once its position
  /// jumps to around the target; a keyframe can be up to 10 s before it.
  bool _holdsSeekTarget(int posMs) {
    final previousMs = _lastRawPositionMs;
    final elapsedMs = _sinceRawPosition.elapsedMilliseconds;
    _lastRawPositionMs = posMs;
    _sinceRawPosition
      ..reset()
      ..start();
    final target = _seekHoldMs;
    if (target == null) return false;
    final jumped = posMs < previousMs - 200 || posMs > previousMs + elapsedMs * state.rate + 700;
    final nearTarget = posMs >= target - 12000 && posMs <= target + 4500;
    if (_parked) {
      if (_seekSentAt != null && jumped && nearTarget) _bufferedSinceSeek = true;
      return true;
    }
    // Between quick seeks the old position is often near the new target. It only counts once LG has
    // loaded this seek and reports something new.
    final bool arrived;
    if (_bufferedSinceSeek) {
      arrived = nearTarget && ((posMs - target).abs() <= 1500 || posMs != _rawPositionWhenLoaded);
    } else {
      arrived = _seekHoldTicks * 90 >= 1000 && ((posMs - target).abs() <= 1500 || (jumped && nearTarget));
    }
    if (!arrived && ++_seekHoldTicks * 90 < stuckSeekLimit.inMilliseconds) return true;
    appLogger.i('[WebOS-NDL] Seek to ${target}ms ${arrived ? 'arrived' : 'gave up'} at ${posMs}ms after ~${_seekHoldTicks * 90}ms');
    _endSeekHold();
    return false;
  }

  void _endSeekHold() {
    if (_seekHoldMs == null) return;
    _seekHoldMs = null;
    _slowSeekTimer?.cancel();
    if (!_lgBuffering && !(_bufferingSettleTimer?.isActive ?? false)) {
      handlePropertyChange('paused-for-cache', false, sourceId: _currentSourceId);
    }
  }

  void _onLgBuffering(bool buffering, int? sourceId) {
    _lgBuffering = buffering;
    _bufferingSettleTimer?.cancel();
    _slowSeekTimer?.cancel();
    if (buffering) {
      handlePropertyChange('paused-for-cache', true, sourceId: sourceId);
      return;
    }
    _bufferedSinceSeek = true;
    _rawPositionWhenLoaded = _lastRawPositionMs;
    if (_parked) return;
    final seekAt = _lastSeekAt;
    if (seekAt == null || DateTime.now().difference(seekAt) > const Duration(seconds: 15)) {
      handlePropertyChange('paused-for-cache', false, sourceId: sourceId);
      return;
    }
    // After a seek LG often plays for a few ms and then buffers a second time.
    _bufferingSettleTimer = Timer(const Duration(milliseconds: 300), () {
      if (_isClosed || _currentSourceId != sourceId) return;
      handlePropertyChange('paused-for-cache', false, sourceId: sourceId);
    });
  }

  @override
  void holdForSeek() {
    if (_isClosed || _native != null || !_ndlPositionKnown || !state.playing || _isHotSwapping) return;
    _lastSeekPressAt = DateTime.now();
    _park();
  }

  void _park() {
    final texId = _textureId;
    if (_parked || texId == null) return;
    _parked = true;
    _seekSentAt = null;
    _bufferingSettleTimer?.cancel();
    _slowSeekTimer?.cancel();
    unawaited(_webosPlatform.pause(texId).catchError((_) {}));
    _parkTimer?.cancel();
    _parkTimer = Timer.periodic(const Duration(milliseconds: 50), (_) => _checkParked());
  }

  void _checkParked() {
    if (!_parked || _isClosed) return;
    final now = DateTime.now();
    int since(DateTime? at) => at == null ? 1 << 30 : now.difference(at).inMilliseconds;
    final sincePress = since(_lastSeekPressAt);
    final unsent = _unsentSeek;
    if (unsent != null) {
      if (sincePress < 350) return;
      _unsentSeek = null;
      unawaited(unsent());
      return;
    }
    final sentAt = _seekSentAt;
    if (sentAt == null) {
      // The key was pressed but no seek followed.
      if (sincePress > 2500) _unpark();
      return;
    }
    final sinceSent = since(sentAt);
    // LG may not report buffering while paused, so it is not waited for without a sign of it.
    final loaded = _bufferedSinceSeek || (!_lgBuffering && sinceSent >= 1200) || sinceSent >= 12000;
    if (!loaded || sincePress < 700) return;
    appLogger.i(
      '[WebOS-NDL] Seek to ${_seekHoldMs}ms resumes after ${sinceSent}ms '
      '(${_bufferedSinceSeek ? 'loaded' : 'LG reported no loading'})',
    );
    _unpark();
  }

  void _unpark() {
    final texId = _textureId;
    _clearParked();
    if (_isClosed || texId == null) return;
    if (!_lgBuffering) handlePropertyChange('paused-for-cache', false, sourceId: _currentSourceId);
    unawaited(_webosPlatform.play(texId).catchError((_) {}));
  }

  void _clearParked() {
    _parked = false;
    _parkTimer?.cancel();
    _seekSentAt = null;
  }

  void _resetLgBuffering() {
    _clearParked();
    _unsentSeek = null;
    _lgBuffering = false;
    _bufferingSettleTimer?.cancel();
    _slowSeekTimer?.cancel();
  }

  void _syncPositionTimerState() {
    final sourceId = _currentSourceId;
    if (_isClosed || sourceId == null || _textureId == null || !state.playing) {
      _stopPositionTimer();
      return;
    }
    if (_positionTimer == null) {
      _startPositionTimer(sourceId);
    }
  }

  void _syncPlaybackRunningState(bool isPlaying, {int? sourceId, bool emitProperty = true}) {
    if (_isClosed) return;
    if (sourceId != null && _currentSourceId != sourceId) return;
    if (emitProperty) {
      handlePropertyChange('pause', !isPlaying, sourceId: sourceId ?? _currentSourceId);
    }
    if (_seekHoldMs != null) {
      handlePropertyChange('paused-for-cache', isPlaying && _lgBuffering, sourceId: sourceId ?? _currentSourceId);
    }
    WebosSubtitleClock.instance.setPlaying(isPlaying);
    _mkvExtractor?.setPaused(!isPlaying);
    if (isPlaying) {
      _syncPositionTimerState();
    } else {
      _stopPositionTimer();
    }
  }

  int? _resolveMkvTrackNumber(WebosMkvSubtitleExtractor extractor, String trackId) {
    final tracks = extractor.subtitleTracksInOrder;
    if (_cachedMkvSubTrackId == trackId && _cachedMkvTrackListLen == tracks.length) {
      return _cachedMkvTrackNum;
    }
    final textTracks = tracks
        .where((t) =>
            t.codecId.contains('ASS') ||
            t.codecId.contains('SSA') ||
            t.codecId.contains('UTF8') ||
            t.codecId.contains('TEXT') ||
            t.codecId.contains('PGS'))
        .toList();
    final candidates = textTracks.isNotEmpty ? textTracks : tracks;
    final embIdx = _subIdToEmbeddedOrderIndex[trackId];
    final wantedLang = _subIdToLangCode[trackId];

    int? chosenTrackNum;
    if (embIdx != null && embIdx < candidates.length) {
      final cand = candidates[embIdx];
      if (wantedLang == null ||
          cand.language == null ||
          cand.language!.toLowerCase().startsWith(wantedLang.substring(0, wantedLang.length.clamp(0, 2)))) {
        chosenTrackNum = cand.trackNumber;
      }
    }
    if (chosenTrackNum == null && wantedLang != null && wantedLang.length >= 2) {
      final prefix = wantedLang.substring(0, 2);
      for (final cand in candidates) {
        final cl = (cand.language ?? '').toLowerCase();
        if (cl == wantedLang || cl.startsWith(prefix) || (prefix == 'de' && cl == 'ger') || (prefix == 'ge' && cl == 'deu')) {
          chosenTrackNum = cand.trackNumber;
          break;
        }
      }
    }
    if (chosenTrackNum == null && embIdx != null && embIdx < candidates.length) {
      chosenTrackNum = candidates[embIdx].trackNumber;
    }

    _cachedMkvSubTrackId = trackId;
    _cachedMkvTrackListLen = tracks.length;
    _cachedMkvTrackNum = chosenTrackNum;
    return chosenTrackNum;
  }

  void _refreshActiveSubtitleCues() {
    if (_isClosed) return;
    if (_burnedSubTrackId != null) {
      if (activeSubtitleCues.value.isNotEmpty) activeSubtitleCues.value = const [];
      return;
    }
    if (_seekHoldMs != null && state.playing) {
      // The picture is still the old one.
      if (activeSubtitleCues.value.isNotEmpty) activeSubtitleCues.value = const [];
      return;
    }
    final autoSub = WebosSubtitlePreferenceStore.instance.checkAutoSelect<SubtitleTrack>(
      currentTrack: state.track.subtitle,
      availableTracks: state.tracks.subtitle,
      getId: (t) => t.id,
      getLanguage: (t) => t.language,
      getTitle: (t) => t.title,
    );
    if (autoSub != null) {
      unawaited(selectSubtitleTrack(autoSub));
      return;
    }

    if (!_videoReadyForSubtitles || _subtitlesHidden || _selectedSubTrackId == null || _selectedSubTrackId == 'no') {
      if (activeSubtitleCues.value.isNotEmpty) {
        activeSubtitleCues.value = const [];
      }
      if (_subtitlesHidden || _selectedSubTrackId == null || _selectedSubTrackId == 'no') {
        _mkvExtractor?.setActiveTrackNumber(null);
      }
      return;
    }

    final trackId = _selectedSubTrackId!;
    final nowMs = sourcePositionFor(currentPosition).inMilliseconds;
    WebosSubtitleClock.instance.reportPlayerPosition(
      nowMs,
      isPlaying: state.playing,
      rate: state.rate,
    );

    List<WebosSubtitleCue>? sourceCues = _loadedExternalSubtitles[trackId];
    final bool isExternalSource = sourceCues != null && sourceCues.isNotEmpty;
    if (isExternalSource) {
      if (_mkvExtractor?.activeTrackNumber != null && activeSubtitleCues.value.isNotEmpty) {
        activeSubtitleCues.value = const [];
      }
      _mkvExtractor?.setActiveTrackNumber(null);
    } else if (_serverSubtitles != null) {
      _serverSubtitles!.keepUp(nowMs);
      sourceCues = _serverSubtitles?.cues;
    } else {
      final extractor = _mkvExtractor;
      if (extractor != null && extractor.subtitleTracksInOrder.isNotEmpty) {
        final chosenTrackNum = _resolveMkvTrackNumber(extractor, trackId);
        if (chosenTrackNum != null) {
          if (extractor.activeTrackNumber != chosenTrackNum && activeSubtitleCues.value.isNotEmpty) {
            activeSubtitleCues.value = const [];
          }
          extractor.setActiveTrackNumber(chosenTrackNum);
          sourceCues = extractor.cuesByTrackNumber[chosenTrackNum];
          _checkReaderKeepsUp(extractor, nowMs);
        } else {
          if (extractor.activeTrackNumber != null && activeSubtitleCues.value.isNotEmpty) {
            activeSubtitleCues.value = const [];
          }
          extractor.setActiveTrackNumber(null);
        }
      }
    }

    if (sourceCues == null || sourceCues.isEmpty) {
      if (activeSubtitleCues.value.isNotEmpty) {
        activeSubtitleCues.value = const [];
      }
      return;
    }

    // Populate active cues in [nowMs - 1500, nowMs + 3000], keeping parallel
    // ASS/MKV dialogue lines intact (old isStandardLine cutoff stays disabled).
    _matchingScratch.clear();
    if (isExternalSource) {
      final prefixMax = _loadedExternalPrefixMaxEndMs[trackId] ?? const <int>[];
      collectExternalCuesBinarySearch(sourceCues, prefixMax, nowMs, _matchingScratch);
    } else {
      final int winStart = nowMs - 1500;
      final int winEnd = nowMs + 3000;
      for (final cue in sourceCues) {
        if (winEnd >= cue.startMs && winStart <= cue.endMs) {
          _matchingScratch.add(cue);
        }
      }
    }

    if (!_sameCueIdentityList(activeSubtitleCues.value, _matchingScratch)) {
      activeSubtitleCues.value = List<WebosSubtitleCue>.of(_matchingScratch, growable: false);
    }
    _matchingScratch.clear();
  }

  Future<void> updateVideoViewRect(double x, double y, double w, double h) async {
    if (w > 0 && h > 0) {
      _lastViewRect = Rect.fromLTWH(x, y, w, h);
    }
    final texId = _textureId;
    if (_isClosed || texId == null || audioOnly) return;
    if (_lastViewRect.width <= 0 || _lastViewRect.height <= 0) return;
    final platform = _webosPlatform;
    if (platform is VideoPlayerWebOs) {
      final video = platform.videoSize(texId);
      final rects = videoRects(video, _lastViewRect, _boxFitMode, _videoZoom, cropSource: true);
      _logPlacement('NDL', video, _lastViewRect, rects);
      try {
        await platform.viewRect(
          texId,
          rects.dst.left,
          rects.dst.top,
          rects.dst.width,
          rects.dst.height,
          src: rects.src,
        );
      } catch (e) {
        appLogger.w('[WebOS-NDL] Video window resize failed', error: e);
      }
    }
  }

  @override
  Future<void> setBoxFitMode(int mode) async {
    _boxFitMode = mode;
    await _applyVideoPlacement();
  }

  @override
  Future<void> setVideoZoom(double scale) async {
    _videoZoom = scale;
    await _applyVideoPlacement();
  }

  Future<void> _applyVideoPlacement() async {
    if (disposed) return;
    final native = _native;
    if (native != null) {
      await native.placeWindow();
    } else {
      await updateVideoViewRect(0, 0, 0, 0);
    }
  }

  Rect _nativePlacement(Size video, Size screen) {
    final view = Offset.zero & screen;
    final rects = videoRects(video, view, _boxFitMode, _videoZoom, cropSource: false);
    _logPlacement('Feed', video, view, rects);
    return rects.dst;
  }

  void _logPlacement(String tag, Size video, Rect view, ({Rect? src, Rect dst}) rects) {
    String r(Rect? x) => x == null
        ? 'full'
        : '[${x.left.round()},${x.top.round()} ${x.width.round()}x${x.height.round()}]';
    final line =
        '[WebOS-$tag] Video placement fit=$_boxFitMode zoom=$_videoZoom video=${video.width.toInt()}x${video.height.toInt()} '
        'view=${r(view)} src=${r(rects.src)} dst=${r(rects.dst)}';
    if (line == _lastPlacementLog) return;
    _lastPlacementLog = line;
    appLogger.i(line);
  }

  /// Source crop (video pixels; null shows the whole frame) and destination (in [view]'s space) for
  /// a fit mode (0 contain, 1 cover, 2 stretch) and a zoom factor. With [cropSource] the destination
  /// stays inside [view] and the source is cropped; without it the destination may extend past
  /// [view] (the native player, where a source smaller than the video breaks 4K colour).
  @visibleForTesting
  static ({Rect? src, Rect dst}) videoRects(
    Size video,
    Rect view,
    int fitMode,
    double zoom, {
    required bool cropSource,
  }) {
    if (video.isEmpty || view.isEmpty) return (src: null, dst: view);
    final videoAspect = video.width / video.height;
    final viewAspect = view.width / view.height;
    final fitWidth = videoAspect > viewAspect;
    final Size size = switch (fitMode) {
      0 => fitWidth ? Size(view.width, view.width / videoAspect) : Size(view.height * videoAspect, view.height),
      1 => fitWidth ? Size(view.height * videoAspect, view.height) : Size(view.width, view.width / videoAspect),
      _ => view.size,
    };
    final z = zoom > 0 ? zoom : 1.0;
    final full = Rect.fromCenter(center: view.center, width: size.width * z, height: size.height * z);
    if (!cropSource) return (src: null, dst: full);
    final dst = full.intersect(view);
    if (dst == full) return (src: null, dst: dst);
    final sx = video.width / full.width, sy = video.height / full.height;
    final src = Rect.fromLTWH(
      (dst.left - full.left) * sx,
      (dst.top - full.top) * sy,
      dst.width * sx,
      dst.height * sy,
    );
    return (src: src, dst: dst);
  }

  Future<void> _disposeBounded(Future<void> dispose) => dispose.timeout(
    const Duration(seconds: 8),
    onTimeout: () => appLogger.w('[WebOS-Feed] Dispose took over 8 s; continuing'),
  );

  Future<void> _teardownActiveTexture() async {
    _stopPositionTimer();
    _seekGeneration++;
    _seekVerificationActive = false;
    _lastSeekTargetMs = null;
    _lastSeekAt = null;
    WebosSubtitleClock.instance.setPlaying(false);
    final native = _native;
    _native = null;
    _feedStatusTimer?.cancel();
    _feedStatusTimer = null;
    if (native != null) {
      _logFeedStatus(native, 'Closing');
      final listener = _nativeListener;
      if (listener != null) native.removeListener(listener);
      await _disposeBounded(native.dispose());
    }
    _nativeListener = null;
    _feedRearm = null;
    activeSubtitleCues.value = const [];
    _mkvExtractor?.dispose();
    _mkvExtractor = null;
    _loadedExternalSubtitles.clear();
    _loadedExternalPrefixMaxEndMs.clear();
    _activeHlsAudioStreamId = null;
    _pendingAudioHotSwapStreamId = null;
    _burnedSubTrackId = null;
    _subtitleReaderFailure = null;
    _serverSubtitles?.dispose();
    _serverSubtitles = null;
    _serverSubtitleFailure = null;
    _serverStreamUrl = null;
    _serverSessionRequested = false;
    _serverSessionAt = null;
    _seekHoldMs = null;
    _resetLgBuffering();
    _readerBehindSince = null;
    _cachedMkvSubTrackId = null;
    _cachedMkvTrackListLen = -1;
    _cachedMkvTrackNum = null;
    final eventSub = _videoEventSub;
    _videoEventSub = null;
    await eventSub?.cancel();
    final texId = _textureId;
    _textureId = null;
    await _disposeOrphanTexture(texId);
  }

  @override
  Future<void> play() async {
    final native = _native;
    if (native != null) {
      if (!disposed) await native.play();
      return;
    }
    final texId = _textureId;
    if (_isClosed || texId == null || _parked) return;
    await _webosPlatform.play(texId);
    if (_isClosed || _textureId != texId) return;
    _syncPlaybackRunningState(true, sourceId: _currentSourceId);
    _refreshActiveSubtitleCues();
  }

  @override
  Future<void> pause() async {
    final native = _native;
    if (native != null) {
      if (!disposed) await native.pause();
      return;
    }
    final texId = _textureId;
    if (_isClosed || texId == null) return;
    if (_parked) {
      _clearParked();
      final unsent = _unsentSeek;
      _unsentSeek = null;
      if (unsent != null) unawaited(unsent());
    }
    await _webosPlatform.pause(texId);
    if (_isClosed || _textureId != texId) return;
    _syncPlaybackRunningState(false, sourceId: _currentSourceId);
    _refreshActiveSubtitleCues();
  }

  @override
  Future<void> stop() async {
    _sourceCounter++;
    _currentSourceId = null;
    await _teardownActiveTexture();
    setSeekable(false);
  }

  Future<bool> _hotSwapToDirectStream(
    int targetPosMs, {
    bool emitErrorOnFailure = true,
    int? audioStreamIdOverride,
    bool markUnseekable = true,
  }) async {
    if (_isClosed) return false;
    if (_isHotSwapping) {
      if (audioStreamIdOverride != null) _pendingAudioHotSwapStreamId = audioStreamIdOverride;
      return false;
    }
    final sourceId = _currentSourceId;
    if (sourceId == null) return false;

    _isHotSwapping = true;
    bool oldTextureDisposed = false;
    String? failureMessage;
    try {
      final audioStreamId = audioStreamIdOverride ?? _activeHlsAudioStreamId ?? _requestedAudioStreamId;
      final registry = WebosDirectStreamFallbackRegistry.instance;
      if (!_burnNegotiatedByApp) registry.burnSubtitleStreamId = _subtitleToBurn;
      final burnedId = registry.burnSubtitleStreamId;
      final dsUrl = await registry.obtainDirectStreamUrl(
        audioStreamId: audioStreamId,
        markUnseekable: markUnseekable,
      );
      if (_isClosed || dsUrl == null || dsUrl.isEmpty || _currentSourceId != sourceId) {
        return false;
      }

      final resolvedDsUri = _resolveUrlWithHeaders(dsUrl, _lastHeaders);
      _lastResolvedUri = resolvedDsUri;
      _isCurrentStreamHls = true;
      _activeHlsAudioStreamId = audioStreamId;
      _saw702Error = false;
      _resetLgBuffering();
      _endSeekHold();
      _targetResumeStartMs = targetPosMs;
      _openStartedAt = DateTime.now();
      WebosSubtitleClock.instance.notifySeek(targetPosMs, holdBlankUntilTick: true);
      _burnedSubTrackId = burnedId == null ? null : 's_$burnedId';
      _serverStreamUrl = resolvedDsUri;
      _readerBehindSince = null;
      _serverSubtitles?.dispose();
      _serverSubtitles = null;
      final rawMkvUrl = registry.lastRawMkvUrl;
      if (burnedId != null) {
        _mkvExtractor?.dispose();
        _mkvExtractor = null;
        activeSubtitleCues.value = const [];
      } else if (_mkvExtractor != null) {
        // Fed from the original file, so it keeps running across the swap.
        _mkvExtractor!.notifySeek(targetPosMs);
      } else if (_subtitleReaderFailure == null && rawMkvUrl != null && _subIdToEmbeddedOrderIndex.isNotEmpty) {
        _startSubtitleReader(rawMkvUrl, _lastHeaders, sourceId: sourceId);
      }
      final streamUri = await resolveTopHlsLevel(resolvedDsUri);
      if (_isClosed || _currentSourceId != sourceId) return false;
      _syncServerSubtitles();

      _stopPositionTimer();
      final eventSub = _videoEventSub;
      _videoEventSub = null;
      await eventSub?.cancel();
      final oldTex = _textureId;
      _textureId = null;
      await _disposeOrphanTexture(oldTex);
      oldTextureDisposed = oldTex != null;
      if (_isClosed || _currentSourceId != sourceId) return false;

      final payloadJson = targetPosMs > 0
          ? jsonEncode({
              'option': {
                'transmission': {
                  'playTime': {'start': targetPosMs},
                },
              },
            })
          : '';

      final newTexId = await _webosPlatform.create(
        DataSource(
          sourceType: DataSourceType.network,
          uri: streamUri,
          formatHint: VideoFormat.hls,
          httpHeaders: payloadJson.isNotEmpty ? {'payload': payloadJson} : const <String, String>{},
        ),
      );
      if (_isClosed || newTexId == null || _currentSourceId != sourceId) {
        await _disposeOrphanTexture(newTexId);
        failureMessage = 'Direct Stream fallback create() returned null';
        return false;
      }

      _textureId = newTexId;
      appLogger.i('[WebOS-NDL] Hot-swapped to Direct Stream textureId=$newTexId at ${targetPosMs}ms');

      _videoEventSub = _webosPlatform.videoEventsFor(newTexId).listen(
        (VideoEvent event) {
          if (_isClosed || _currentSourceId != sourceId) return;
          switch (event.eventType) {
            case VideoEventType.initialized:
              _videoReadyForSubtitles = true;
              setSeekable(true);
              unawaited(
                updateVideoViewRect(
                  _lastViewRect.left,
                  _lastViewRect.top,
                  _lastViewRect.width,
                  _lastViewRect.height,
                ),
              );
              if (targetPosMs > 2000) {
                Future<void>.delayed(const Duration(milliseconds: 250), () async {
                  if (_isClosed || _textureId != newTexId || _currentSourceId != sourceId) return;
                  try {
                    final curPos = await _webosPlatform.getPosition(newTexId);
                    if (curPos.inMilliseconds < targetPosMs - 3000) {
                      await _webosPlatform.seekTo(newTexId, Duration(milliseconds: targetPosMs));
                    }
                  } catch (_) {}
                });
              }
              _refreshActiveSubtitleCues();
              break;
            case VideoEventType.isPlayingStateUpdate:
              if (_parked) break;
              final isPlaying = event.isPlaying ?? false;
              _syncPlaybackRunningState(isPlaying, sourceId: sourceId);
              _refreshActiveSubtitleCues();
              break;
            case VideoEventType.bufferingStart:
              _onLgBuffering(true, sourceId);
              break;
            case VideoEventType.bufferingEnd:
              _onLgBuffering(false, sourceId);
              break;
            case VideoEventType.bufferingUpdate:
              if (event.buffered != null && event.buffered!.isNotEmpty) {
                final endSec = event.buffered!.last.end.inMilliseconds / 1000.0;
                handlePropertyChange('demuxer-cache-time', endSec, sourceId: sourceId);
              }
              break;
            case VideoEventType.completed:
              _syncPlaybackRunningState(false, sourceId: sourceId, emitProperty: false);
              handlePropertyChange('eof-reached', true, sourceId: sourceId);
              handlePlayerEvent('end-file', {'reason': 'eof', 'sourceId': sourceId});
              break;
            case VideoEventType.unknown:
              break;
          }
        },
        onError: (Object err) {
          if (_isClosed || _currentSourceId != sourceId) return;
          appLogger.e('[WebOS-NDL] Direct Stream playback error on textureId=$newTexId: $err');
        },
      );

      try {
        await _webosPlatform.play(newTexId);
      } catch (playErr) {
        failureMessage = playErr.toString();
        _textureId = null;
        final sub = _videoEventSub;
        _videoEventSub = null;
        await sub?.cancel();
        await _disposeOrphanTexture(newTexId);
        rethrow;
      }

      if (_isClosed || _currentSourceId != sourceId || _textureId != newTexId) return false;
      _syncPlaybackRunningState(true, sourceId: sourceId);
      handlePropertyChange('time-pos', targetPosMs / 1000.0, sourceId: sourceId);
      _refreshActiveSubtitleCues();
      return true;
    } catch (e, st) {
      failureMessage ??= e.toString();
      appLogger.e('[WebOS-NDL] Hot-swap to Direct Stream failed: $e', error: e, stackTrace: st);
      return false;
    } finally {
      _isHotSwapping = false;
      final pendingAudioId = _pendingAudioHotSwapStreamId;
      _pendingAudioHotSwapStreamId = null;
      if (oldTextureDisposed && _textureId == null && !_isClosed && _currentSourceId == sourceId) {
        _syncPlaybackRunningState(false, sourceId: sourceId, emitProperty: false);
        if (emitErrorOnFailure) {
          handlePlayerEvent('end-file', {
            'reason': 'error',
            'message': failureMessage ?? 'Direct Stream fallback failed',
            'sourceId': sourceId,
          });
        }
      } else if (!_isClosed &&
          _currentSourceId == sourceId &&
          pendingAudioId != null &&
          pendingAudioId != _activeHlsAudioStreamId) {
        unawaited(
          _hotSwapToDirectStream(
            currentSourcePositionMs,
            audioStreamIdOverride: pendingAudioId,
            markUnseekable: false,
          ),
        );
      }
    }
  }

  @override
  Future<void> seek(Duration position) async {
    final target = sourcePositionFor(position);
    final targetMs = target.inMilliseconds;
    final preSeekMs = _seekHoldMs != null ? _lastRawPositionMs : sourcePositionFor(currentPosition).inMilliseconds;
    WebosSubtitleClock.instance.notifySeek(targetMs, holdBlankUntilTick: state.playing);

    final native = _native;
    if (native != null) {
      if (disposed) return;
      appLogger.i('[WebOS-Feed] Seek ${preSeekMs}ms -> ${targetMs}ms');
      await runSeek(position, () async {
        await native.seekTo(target);
        _feedRearm?.call();
        _refreshActiveSubtitleCues();
      });
      return;
    }

    final texId = _textureId;
    final sourceId = _currentSourceId;
    if (_isClosed || texId == null || sourceId == null) return;

    final seekGen = ++_seekGeneration;
    _lastSeekTargetMs = targetMs;
    _lastSeekAt = DateTime.now();

    if (_ndlPositionKnown) {
      if (_seekHoldMs == null) _lastRawPositionMs = preSeekMs;
      _seekHoldMs = targetMs;
      _seekHoldTicks = 0;
      if (state.playing && !_isHotSwapping) {
        _park();
        handlePropertyChange('paused-for-cache', true, sourceId: sourceId);
      }
      _refreshActiveSubtitleCues();
    }

    await runSeek(position, () async {
      if (_isClosed || _currentSourceId != sourceId || _seekGeneration != seekGen || _textureId != texId) {
        return;
      }
      Future<void> send() => _sendSeek(target, preSeekMs: preSeekMs, seekGen: seekGen, sourceId: sourceId, texId: texId);
      final pressedAt = _lastSeekPressAt;
      if (_parked && pressedAt != null && DateTime.now().difference(pressedAt).inMilliseconds < 350) {
        // More steps may follow; [_checkParked] sends only the last target.
        _unsentSeek = send;
        return;
      }
      _unsentSeek = null;
      await send();
    });
  }

  Future<void> _sendSeek(
    Duration target, {
    required int preSeekMs,
    required int seekGen,
    required int sourceId,
    required int texId,
  }) async {
    final targetMs = target.inMilliseconds;
    bool isCurrent() =>
        !_isClosed && _currentSourceId == sourceId && _seekGeneration == seekGen && _textureId == texId;
    if (!isCurrent()) return;
    _mkvExtractor?.notifySeek(targetMs);
    _serverSubtitles?.seek(targetMs);
    _readerBehindSince = null;
    _saw702Error = false;
    _seekVerificationActive = true;
    _bufferedSinceSeek = false;
    _rawPositionWhenLoaded = null;
    _seekHoldTicks = 0;
    _lastSeekAt = DateTime.now();
    if (_parked) _seekSentAt = _lastSeekAt;
    bool seekFailed = false;
    try {
      await _webosPlatform.seekTo(texId, target);
    } catch (e) {
      appLogger.w('[WebOS-NDL] seekTo(${targetMs}ms) threw exception: $e');
      seekFailed = true;
    }

    // Normal hardware decoders snap backward up to one GOP (~2-8 s) to the nearest
    // preceding keyframe; allow up to 10 s backward snap-back without treating it
    // as an unseekable MKV. Error 702 and seekTo exceptions still hot-swap immediately.
    if (!seekFailed && !_saw702Error && !_isCurrentStreamHls && (targetMs - preSeekMs).abs() > 10000) {
      if (_ndlPositionKnown) {
        // Not awaited: the app sends the next seek only once this one has returned.
        unawaited(_watchForStuckSeek(targetMs, preSeekMs: preSeekMs, isCurrent: isCurrent));
        return;
      }
      // Before the first real position (still loading or resuming) LG reports 0, which is not a stuck seek.
      appLogger.i('[WebOS-NDL] Seek to ${targetMs}ms before playback reported a position; not checking for a stuck playhead');
    }
    await _finishSeek(targetMs, failed: seekFailed, isCurrent: isCurrent);
  }

  Future<void> _watchForStuckSeek(int targetMs, {required int preSeekMs, required bool Function() isCurrent}) async {
    // LG keeps reporting the old position until it has buffered at the target, on Wi-Fi for over 3 s.
    final attempts = stuckSeekLimit.inMilliseconds ~/ 120;
    var failed = false;
    for (int i = 0; i < attempts; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 120));
      // While paused LG keeps the old position, which says nothing about the seek.
      if (!isCurrent() || _saw702Error || _isHotSwapping || !state.playing) break;
      try {
        final curMs = (await _webosPlatform.getPosition(_textureId!)).inMilliseconds;
        if (curMs >= targetMs - 10000 && curMs <= targetMs + 4500 && (curMs - preSeekMs).abs() >= 2000) {
          break; // Seek landed (allowing preceding-keyframe snap-back).
        }
        if (_parked) {
          i--;
          continue;
        }
        if (i == attempts - 1 && (curMs - preSeekMs).abs() < 2000) {
          appLogger.w('[WebOS-NDL] Playhead stuck at ${curMs}ms after seekTo(${targetMs}ms) on MKV');
          failed = true;
        }
      } catch (posErr) {
        if (!isCurrent()) break;
        appLogger.w('[WebOS-NDL] getPosition failed during seek verify: $posErr');
        failed = true;
        break;
      }
    }
    await _finishSeek(targetMs, failed: failed, isCurrent: isCurrent);
  }

  Future<void> _finishSeek(int targetMs, {required bool failed, required bool Function() isCurrent}) async {
    if (!isCurrent()) return;
    if ((failed || _saw702Error) && !_isCurrentStreamHls && !_isHotSwapping) {
      appLogger.i('[WebOS-NDL] Unseekable MKV detected during seek; hot-swapping to Direct Stream at ${targetMs}ms');
      await _hotSwapToDirectStream(targetMs);
      if (_isClosed) return;
    }
    _refreshActiveSubtitleCues();
    _seekVerificationActive = false;
  }

  @override
  Future<void> selectAudioTrack(AudioTrack track) async {
    if (_isClosed) return;
    updateSelectedAudioTrack(track.id);
    final streamId = _audioIdToStreamId[track.id];
    final registry = WebosDirectStreamFallbackRegistry.instance;
    final hasDirectStream = streamId != null && registry.hasSessionFor(_lastResolvedUri);
    if (hasDirectStream) registry.activeAudioStreamId = streamId;
    final native = _native;
    if (native != null) {
      final index = _audioIdToStreamIndex[track.id];
      appLogger.i('[WebOS-Feed] Audio track ${track.id} -> stream #$index (${track.codec})');
      if (index != null) await native.setAudioStream(index);
      return;
    }
    final meta = _audioIdToMeta[track.id];
    final needsDirectStream = _isCurrentStreamHls
        ? _isHotSwapping || streamId != _activeHlsAudioStreamId
        : isUnsupportedAudio(meta?.codec ?? track.codec, meta?.title ?? track.title);
    if (hasDirectStream && needsDirectStream) {
      appLogger.i('[WebOS-Audio] Switching to Direct Stream audio streamId=$streamId (${meta?.codec}, ${meta?.title})');
      final swapped = await _hotSwapToDirectStream(
        currentSourcePositionMs,
        audioStreamIdOverride: streamId,
        markUnseekable: false,
      );
      if (swapped) return;
    }
    if (hasDirectStream && _isCurrentStreamHls) return;
    final texId = _textureId;
    final orderIdx = _audioIdToOrderIndex[track.id];
    if (texId != null && orderIdx != null) {
      try {
        await _auxWebosChannel.invokeMethod<void>('selectTrack', {
          'textureId': texId,
          'type': 'audio',
          'index': orderIdx,
        });
      } catch (_) {}
    }
  }

  @override
  Future<void> selectSubtitleTrack(SubtitleTrack track) async {
    if (_isClosed) return;
    WebosSubtitlePreferenceStore.instance.onSelectSubtitleTrack(id: track.id, language: track.language, title: track.title);
    if (track.id == SubtitleTrack.off.id || track.id == 'no') {
      _selectedSubTrackId = null;
      updateSelectedSubtitleTrack('no');
      _syncServerSubtitles();
      unawaited(_updateServerSubtitle());
      _refreshActiveSubtitleCues();
      return;
    }
    _selectedSubTrackId = track.id;
    updateSelectedSubtitleTrack(track.id);
    if (track.uri != null && track.uri!.isNotEmpty) {
      _subIdToExternalUri[track.id] = _resolveUrlWithHeaders(track.uri!, _lastHeaders);
    }
    unawaited(_ensureSubtitleLoaded(track.id));
    _syncServerSubtitles();
    unawaited(_updateServerSubtitle());
    _refreshActiveSubtitleCues();
  }

  @override
  Future<void> setSubtitleStyle({
    required double fontSize,
    required String textColor,
    required double borderSize,
    required String borderColor,
    required String bgColor,
    required int bgOpacity,
    int subtitlePosition = 100,
    bool bold = false,
    bool italic = false,
    bool anchorToScreen = false,
  }) async {
    subtitleStyleNotifier.value = WebosSubtitleStyleConfig(
      fontSize: fontSize,
      textColor: WebosSubtitleStyleConfig.parseHexColor(textColor, Colors.white),
      borderSize: borderSize,
      borderColor: WebosSubtitleStyleConfig.parseHexColor(borderColor, Colors.black),
      bgColor: WebosSubtitleStyleConfig.parseHexColor(bgColor, Colors.black),
      bgOpacity: bgOpacity,
      subtitlePosition: subtitlePosition,
      bold: bold,
      italic: italic,
    );
  }

  @override
  Future<void> setVolume(double volume) async {
    if (disposed) return;
    setVolumeState(volume);
  }

  @override
  Future<void> setRate(double rate) async {
    final texId = _textureId;
    if (_isClosed) return;
    final native = _native;
    if (native != null) {
      appLogger.i('[WebOS-Feed] Speed $rate (max ${native.value.maxSpeed})');
      await native.setSpeed(rate);
    } else if (texId != null) {
      try {
        await _webosPlatform.setPlaybackSpeed(texId, rate);
      } catch (_) {}
    }
    setRateState(rate);
    WebosSubtitleClock.instance.reportPlayerPosition(
      sourcePositionFor(currentPosition).inMilliseconds,
      isPlaying: state.playing,
      rate: rate,
    );
    _refreshActiveSubtitleCues();
  }

  @override
  Future<void> setProperty(String name, String value) async {
    if (disposed) return;
    switch (name) {
      case 'pause':
        if (value == 'yes') {
          await pause();
        } else {
          await play();
        }
        break;
      case 'volume':
        await setVolume(double.tryParse(value) ?? 100.0);
        break;
      case 'speed':
        await setRate(double.tryParse(value) ?? 1.0);
        break;
      case 'sub-visibility':
        _subtitlesHidden = (value == 'no');
        unawaited(_updateServerSubtitle());
        _refreshActiveSubtitleCues();
        break;
      case 'sub-delay':
        final delaySec = double.tryParse(value) ?? 0.0;
        _subDelaySeconds = delaySec.isFinite ? delaySec : 0.0;
        WebosSubtitleClock.instance.setSubDelayMs((_subDelaySeconds * 1000).round());
        _refreshActiveSubtitleCues();
        break;
    }
  }

  @override
  Future<String?> getProperty(String name) async {
    if (disposed) return null;
    switch (name) {
      case 'pause':
        return state.playing ? 'no' : 'yes';
      case 'volume':
        return state.volume.toString();
      case 'speed':
        return state.rate.toString();
      case 'time-pos':
        return (state.position.inMilliseconds / 1000.0).toString();
      case 'duration':
        return (state.duration.inMilliseconds / 1000.0).toString();
      case 'seekable':
        return state.seekable ? 'yes' : 'no';
      case 'sub-delay':
        return _subDelaySeconds.toString();
      case 'hwdec-current':
        return _native != null ? 'webos-feed-hw' : 'webos-ndl-hw';
      default:
        return null;
    }
  }

  @override
  Future<void> command(List<String> args) async {
    if (disposed || args.isEmpty) return;
    if (args.first == 'stop') {
      await stop();
    } else if (args.first == 'seek' && args.length >= 2) {
      final sec = double.tryParse(args[1]) ?? 0.0;
      await seek(Duration(milliseconds: (sec * 1000).round()));
    }
  }

  @override
  Future<bool> setVisible(bool visible, {bool restoreOnWindowVisible = false}) async {
    return true;
  }

  @override
  Future<bool> isHdrOutputSupported() async => true;

  @override
  Future<void> dispose({bool preserveDisplayMode = false}) async {
    if (_disposing || disposed) return;
    _disposing = true;
    _sourceCounter++;
    _currentSourceId = null;
    _subDelaySeconds = 0.0;
    WebosSubtitleClock.instance.setSubDelayMs(0);
    await _teardownActiveTexture();
    await super.dispose(preserveDisplayMode: preserveDisplayMode);
  }
}
