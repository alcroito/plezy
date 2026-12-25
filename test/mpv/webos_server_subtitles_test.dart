import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' show Rect;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:plezy/media/media_source_info.dart';
import 'package:plezy/mpv/mpv.dart';
import 'package:plezy/mpv/player/platform/player_webos.dart';
import 'package:plezy/mpv/player/platform/webos_server_subtitles.dart';
import 'package:plezy/mpv/player/platform/webos_subtitle_engine.dart';
import 'package:video_player_platform_interface/video_player_platform_interface.dart';

class _RealHttpOverrides extends HttpOverrides {}

class _FakeVideoPlayerPlatform extends VideoPlayerPlatform {
  int _nextTexId = 1;
  final Map<int, StreamController<VideoEvent>> _events = {};
  final List<DataSource> createdDataSources = [];
  final List<int> disposedTextureIds = [];
  final List<(int texId, Duration pos)> seeks = [];

  int playCount = 0;
  int pauseCount = 0;
  int getPositionCount = 0;
  Duration currentPosition = Duration.zero;
  bool failNextCreate = false;
  Future<void> Function(int texId, Duration pos)? onSeekTo;
  Future<Duration> Function(int texId)? onGetPosition;

  @override
  Future<void> init() async {}

  @override
  Future<int?> create(DataSource dataSource) async {
    createdDataSources.add(dataSource);
    if (failNextCreate) {
      failNextCreate = false;
      throw PlatformException(code: 'create_failed', message: 'Direct Stream create failed');
    }
    final texId = _nextTexId++;
    _events[texId] = StreamController<VideoEvent>.broadcast(sync: true);
    return texId;
  }

  @override
  Future<void> dispose(int textureId) async {
    disposedTextureIds.add(textureId);
    await _events.remove(textureId)?.close();
  }

  @override
  Future<void> play(int textureId) async {
    playCount++;
  }

  @override
  Future<void> pause(int textureId) async {
    pauseCount++;
  }

  @override
  Future<void> seekTo(int textureId, Duration position) async {
    seeks.add((textureId, position));
    if (onSeekTo != null) {
      await onSeekTo!(textureId, position);
      return;
    }
    currentPosition = position;
  }

  @override
  Future<Duration> getPosition(int textureId) async {
    getPositionCount++;
    if (onGetPosition != null) {
      return onGetPosition!(textureId);
    }
    return currentPosition;
  }

  @override
  Future<void> setVolume(int textureId, double volume) async {}

  @override
  Future<void> setPlaybackSpeed(int textureId, double speed) async {}

  @override
  Future<void> setLooping(int textureId, bool looping) async {}

  @override
  Future<void> setMixWithOthers(bool mixWithOthers) async {}

  @override
  Stream<VideoEvent> videoEventsFor(int textureId) =>
      _events[textureId]?.stream ?? const Stream<VideoEvent>.empty();

  @override
  Widget buildView(int textureId) => const SizedBox.shrink();

  void emitEvent(int textureId, VideoEvent event) {
    _events[textureId]?.add(event);
  }

  void emitError(int textureId, Object error) {
    _events[textureId]?.addError(error);
  }

  Future<void> disposeAll() async {
    for (final c in _events.values) {
      await c.close();
    }
    _events.clear();
  }
}

List<int> _ebmlElement(List<int> idBytes, List<int> body) {
  final len = body.length;
  final sizeBytes = [
    0x10 | ((len >> 24) & 0x0F),
    (len >> 16) & 0xFF,
    (len >> 8) & 0xFF,
    len & 0xFF,
  ];
  return [...idBytes, ...sizeBytes, ...body];
}

List<int> _vintSize(int len) {
  if (len < 0x7F) return [0x80 | len];
  if (len < 0x3FFF) return [0x40 | ((len >> 8) & 0x3F), len & 0xFF];
  return [
    0x10 | ((len >> 24) & 0x0F),
    (len >> 16) & 0xFF,
    (len >> 8) & 0xFF,
    len & 0xFF,
  ];
}

List<int> _uintBytes(int value, int width) => [
      for (int i = width - 1; i >= 0; i--) (value >> (i * 8)) & 0xFF,
    ];

/// One UTF-8 subtitle track, an index and one cluster with a line at 1-3 s.
Uint8List _buildIndexedMkv() {
  final info = _ebmlElement([0x15, 0x49, 0xA9, 0x66], [0x2A, 0xD7, 0xB1, 0x84, ..._uintBytes(1000000, 4)]);
  final tracks = _ebmlElement(
    [0x16, 0x54, 0xAE, 0x6B],
    _ebmlElement([0xAE], [0xD7, 0x81, 0x01, 0x83, 0x81, 0x11, ..._ebmlElement([0x86], utf8.encode('S_TEXT/UTF8'))]),
  );
  List<int> cues(int position) => _ebmlElement(
    [0x1C, 0x53, 0xBB, 0x6B],
    _ebmlElement([0xBB], [
      0xB3, 0x81, 0x00, //
      ..._ebmlElement([0xB7], [0xF7, 0x81, 0x01, 0xF1, 0x84, ..._uintBytes(position, 4)]),
    ]),
  );
  final clusterAt = info.length + tracks.length + cues(0).length;
  final block = [0x81, 0x03, 0xE8, 0x00, ...utf8.encode('From the file')];
  final group = [0xA1, ..._vintSize(block.length), ...block, 0x9B, 0x84, ..._uintBytes(2000, 4)];
  final cluster = [0xE7, 0x84, ..._uintBytes(0, 4), 0xA0, ..._vintSize(group.length), ...group];
  return Uint8List.fromList([
    ..._ebmlElement([0x1A, 0x45, 0xDF, 0xA3], [0x42, 0x86, 0x81, 0x01]),
    0x18, 0x53, 0x80, 0x67, 0x01, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, //
    ...info,
    ...tracks,
    ...cues(clusterAt),
    ..._ebmlElement([0x1F, 0x43, 0xB6, 0x75], cluster),
  ]);
}

const _start = '/video/:/transcode/universal/start.m3u8';
const _header =
    '[Script Info]\nPlayResX: 1920\nPlayResY: 1080\n\n[V4+ Styles]\n'
    'Format: Name, Fontname, Fontsize, PrimaryColour, Alignment\nStyle: Default,Arial,60,&H00FFFFFF,2\n\n'
    '[Events]\nFormat: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text\n';

String _line(int second, String text) {
  String at(int s) => '0:${(s ~/ 60).toString().padLeft(2, '0')}:${(s % 60).toString().padLeft(2, '0')}.00';
  return 'Dialogue: 0,${at(second)},${at(second + 2)},Default,,0,0,0,,$text\n';
}

class _Server {
  _Server(this._http) {
    _http.listen(_answer);
  }

  final HttpServer _http;
  final requests = <Uri>[];
  Future<void> Function(HttpRequest request, int fromMs)? subtitles;
  Uint8List? file;
  bool stallClusters = false;

  String get origin => 'http://127.0.0.1:${_http.port}';
  List<Uri> get subtitleRequests => requests.where((u) => u.path.startsWith('/subtitles/')).toList();

  Future<void> _answer(HttpRequest request) async {
    requests.add(request.uri);
    final response = request.response;
    try {
      if (request.uri.path == _start) {
        response.write(
          '#EXTM3U\n#EXT-X-STREAM-INF:PROGRAM-ID=1,BANDWIDTH=800000\nsession/s1/360p/index.m3u8?t=1\n'
          '#EXT-X-STREAM-INF:PROGRAM-ID=1,BANDWIDTH=50000000,AVERAGE-BANDWIDTH=40000000\nsession/s1/base/index.m3u8?t=1\n',
        );
      } else if (request.uri.path.startsWith('/subtitles/') && subtitles != null) {
        response.bufferOutput = false;
        await subtitles!(request, (double.parse(request.uri.queryParameters['offset']!) * 1000).round());
      } else if (file != null && request.uri.path == '/movie.mkv') {
        final range = RegExp(r'bytes=(\d+)-(\d*)').firstMatch(request.headers.value('range')!)!;
        final from = int.parse(range.group(1)!);
        if (stallClusters && from > 0) return;
        final to = (int.tryParse(range.group(2)!) ?? file!.length - 1).clamp(from, file!.length - 1);
        response.statusCode = 206;
        response.add(file!.sublist(from, to + 1));
      } else {
        response.statusCode = 503;
      }
      await response.close();
    } catch (_) {}
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;
  late _FakeVideoPlayerPlatform platform;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('webos_server_subs_');
    WebosDirectStreamFallbackRegistry.instance.debugReset();
    WebosSubtitlePreferenceStore.debugStorageDirOverride = tempDir.path;
    WebosSubtitlePreferenceStore.instance.debugReset();
    WebosSubtitleClock.instance.reset();
    WebosServerSubtitleStream.retryDelay = const Duration(milliseconds: 20);
    platform = _FakeVideoPlayerPlatform();
  });

  tearDown(() async {
    WebosServerSubtitleStream.retryDelay = const Duration(seconds: 1);
    PlayerWebos.readerBehindLimit = const Duration(seconds: 20);
    WebosSubtitlePreferenceStore.debugStorageDirOverride = null;
    await platform.disposeAll();
    await tempDir.delete(recursive: true);
  });

  Future<T> real<T>(Future<T> Function() body) => HttpOverrides.runWithHttpOverrides(body, _RealHttpOverrides());

  Future<_Server> serve() async {
    final http = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => http.close(force: true));
    return _Server(http);
  }

  Future<void> until(bool Function() done, String what, {int seconds = 4}) async {
    for (var i = 0; i < seconds * 50; i++) {
      if (done()) return;
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    fail('timed out waiting for $what');
  }

  Future<(PlayerWebos, List<int?>)> play(
    _Server server, {
    Duration position = const Duration(seconds: 1),
    bool directPlay = false,
  }) async {
    final burned = <int?>[];
    WebosDirectStreamFallbackRegistry.instance.registerActiveSession(
      ratingKey: 'rk',
      rawMkvUrl: '${server.origin}/movie.mkv',
      headers: null,
      buildDirectStreamUrl: (_, burnId) async {
        burned.add(burnId);
        return '${server.origin}$_start?session=s2&burn=$burnId';
      },
      buildSubtitleSessionUrl: () async {
        burned.add(null);
        return '${server.origin}$_start?session=subs';
      },
    );
    final player = PlayerWebos(platformOverride: platform);
    addTearDown(() async => player.dispose());
    player.setPendingMediaSourceInfo(
      MediaSourceInfo(
        videoUrl: '${server.origin}/movie.mkv',
        audioTracks: const [],
        subtitleTracks: [MediaSubtitleTrack(id: 401, codec: 'srt', selected: true, forced: false)],
        chapters: const [],
      ),
    );
    platform.currentPosition = position;
    await player.open(
      Media(directPlay ? '${server.origin}/movie.mkv' : '${server.origin}$_start?session=s1&subtitles=none'),
    );
    platform.emitEvent(1, VideoEvent(eventType: VideoEventType.initialized, duration: const Duration(minutes: 20)));
    platform.emitEvent(1, VideoEvent(eventType: VideoEventType.isPlayingStateUpdate, isPlaying: true));
    return (player, burned);
  }

  test('the top level is picked, unless there is one level or separate audio', () {
    final base = Uri.parse('http://s$_start?session=1');
    const levels =
        '#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=900\nlow/index.m3u8\n'
        '#EXT-X-STREAM-INF:AVERAGE-BANDWIDTH=1,BANDWIDTH=5000\nsession/a/base/index.m3u8?t=1\n';
    expect(topHlsLevel(levels, base)!.uri.toString(), 'http://s/video/:/transcode/universal/session/a/base/index.m3u8?t=1');
    expect(topHlsLevel('#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=900\nlow/index.m3u8\n', base), isNull);
    expect(topHlsLevel('$levels#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="a"\n', base), isNull);
  });

  test('subtitles come from the server, the file is not read and nothing is burned in', () => real(() async {
    final server = await serve();
    server.file = _buildIndexedMkv();
    server.subtitles = (request, _) async {
      request.response.write('$_header${_line(1, 'From the server')}');
      await request.response.flush();
      await Completer<void>().future;
    };
    final (player, burned) = await play(server);
    await until(() => player.activeSubtitleCues.value.isNotEmpty, 'the server cue');
    expect(player.activeSubtitleCues.value.single.text, contains('From the server'));
    expect(player.debugSubtitleReader!.debugIsSuspended, isTrue);
    expect(platform.createdDataSources.single.uri, contains('/session/s1/base/index.m3u8'));
    final query = server.subtitleRequests.single.queryParameters;
    expect(query, containsPair('session', 's1'));
    expect(query, containsPair('subtitleStreamID', '401'));
    expect(query, containsPair('format', 'ass'));
    expect(burned, isEmpty);

    // Off within 2.5 s of opening is taken for the app's default and undone.
    await Future<void>.delayed(const Duration(milliseconds: 2600));
    await player.selectSubtitleTrack(SubtitleTrack.off);
    expect(player.debugServerSubtitles, isNull);
    expect(player.activeSubtitleCues.value, isEmpty);
    expect(burned, isEmpty);
  }));

  test('the file is read when the server has no subtitles, without burning them in', () => real(() async {
    final server = await serve();
    server.file = _buildIndexedMkv();
    final (player, burned) = await play(server);
    await until(() => player.activeSubtitleCues.value.isNotEmpty, 'the cue from the file');
    expect(player.activeSubtitleCues.value.single.text, contains('From the file'));
    expect(server.subtitleRequests, hasLength(3));
    expect(player.debugServerSubtitles, isNull);
    expect(burned, isEmpty);
  }));

  test('they are burned in when the server has none and the file cannot be read', () => real(() async {
    final server = await serve();
    final (player, burned) = await play(server);
    await until(() => burned.isNotEmpty, 'the burned stream');
    await until(() => player.subtitleIsBurnedIn, 'the swap');
    expect(burned, [401]);
  }));

  test('they are burned in when the file reader stays behind playback', () => real(() async {
    PlayerWebos.readerBehindLimit = const Duration(milliseconds: 300);
    final server = await serve();
    server
      ..file = _buildIndexedMkv()
      ..stallClusters = true;
    final (_, burned) = await play(server, position: const Duration(seconds: 30));
    await until(() => burned.isNotEmpty, 'the burned stream');
    expect(burned, [401]);
  }));

  test('Direct Play takes subtitles from the server once the picture runs, without opening its stream', () => real(() async {
    final server = await serve();
    server.file = _buildIndexedMkv();
    server.subtitles = (request, _) async {
      request.response.write('$_header${_line(1, 'From the server')}');
      await request.response.flush();
      await Completer<void>().future;
    };
    final (player, sessions) = await play(server, position: Duration.zero, directPlay: true);
    await Future<void>.delayed(const Duration(milliseconds: 500));
    expect(sessions, isEmpty);
    expect(player.debugSubtitleReader!.debugIsSuspended, isTrue);

    platform.currentPosition = const Duration(seconds: 1);
    await until(() => player.activeSubtitleCues.value.isNotEmpty, 'the server cue');
    expect(player.activeSubtitleCues.value.single.text, contains('From the server'));
    expect(sessions, [null]);
    expect(server.requests.where((u) => u.path == _start), isEmpty);
    expect(platform.createdDataSources.single.uri, contains('/movie.mkv'));
  }));

  test('Direct Play reads the file when the server has no subtitles', () => real(() async {
    final server = await serve();
    server.file = _buildIndexedMkv();
    final (player, sessions) = await play(server, directPlay: true);
    await until(() => player.activeSubtitleCues.value.isNotEmpty, 'the cue from the file');
    expect(player.activeSubtitleCues.value.single.text, contains('From the file'));
    expect(player.debugSubtitleReader!.debugIsSuspended, isFalse);
    expect(sessions, [null]);
    expect(platform.createdDataSources, hasLength(1));
  }));

  test('a slow seek in Direct Play is not taken for a stuck one', () => real(() async {
    final server = await serve();
    server.file = _buildIndexedMkv();
    final (player, _) = await play(server, position: const Duration(seconds: 60), directPlay: true);
    await until(() => player.state.position == const Duration(seconds: 60), 'the first position');
    platform.onSeekTo = (_, target) async {
      Timer(const Duration(seconds: 5), () => platform.currentPosition = target);
    };
    final seek = player.seek(const Duration(seconds: 40));
    // LG plays on from its buffer and reports the old position meanwhile.
    platform.currentPosition = const Duration(seconds: 61);
    await Future<void>.delayed(const Duration(seconds: 1));
    expect(player.state.position, const Duration(seconds: 40));
    expect(player.currentPosition, const Duration(seconds: 40));
    expect(player.state.buffering, isTrue);
    expect(player.activeSubtitleCues.value, isEmpty);

    await until(() => platform.currentPosition == const Duration(seconds: 40), 'the seek', seconds: 6);
    platform.currentPosition = const Duration(seconds: 36);
    await until(() => player.state.position == const Duration(seconds: 36), 'the keyframe before the target');
    await seek;
    expect(player.state.buffering, isFalse);
    expect(platform.createdDataSources, hasLength(1));
    expect(WebosDirectStreamFallbackRegistry.instance.isKnownUnseekable('rk'), isFalse);
  }));

  test('quick steps freeze the picture, send one seek and resume once LG has loaded it', () => real(() async {
    final server = await serve();
    server.file = _buildIndexedMkv();
    final (player, _) = await play(server, position: const Duration(seconds: 60), directPlay: true);
    await until(() => player.state.position == const Duration(seconds: 60), 'the first position');
    void lg(VideoEventType type) => platform.emitEvent(1, VideoEvent(eventType: type));
    platform.onSeekTo = (_, _) async {};
    final plays = platform.playCount;
    final positions = <Duration>[];
    final sub = player.streams.position.listen(positions.add);

    for (final target in const [50, 40, 30]) {
      player.holdForSeek();
      await player.seek(Duration(seconds: target));
      await Future<void>.delayed(const Duration(milliseconds: 150));
    }
    expect(platform.pauseCount, 1);
    expect(platform.seeks, isEmpty);
    platform.emitEvent(1, VideoEvent(eventType: VideoEventType.isPlayingStateUpdate, isPlaying: false));
    expect(player.state.playing, isTrue, reason: 'only LG is paused, not the playback');

    await until(() => platform.seeks.isNotEmpty, 'the seek');
    lg(VideoEventType.bufferingStart);
    await Future<void>.delayed(const Duration(milliseconds: 1500));
    expect(platform.playCount, plays);
    expect(player.state.buffering, isTrue);

    lg(VideoEventType.bufferingEnd);
    await until(() => platform.playCount == plays + 1, 'playback', seconds: 1);
    expect(player.state.buffering, isFalse);
    // LG still reports the old position for a moment.
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(player.state.position, const Duration(seconds: 30));
    platform.currentPosition = const Duration(seconds: 29);
    await until(() => player.state.position == const Duration(seconds: 29), 'the new position');
    expect(platform.seeks.map((s) => s.$2), [const Duration(seconds: 30)]);
    expect(positions.where((p) => p.inSeconds >= 60), isEmpty);
    await sub.cancel();
  }));

  test('an old position near the next target does not end that seek', () => real(() async {
    final server = await serve();
    server.file = _buildIndexedMkv();
    final (player, _) = await play(server, position: const Duration(seconds: 90), directPlay: true);
    await until(() => player.state.position == const Duration(seconds: 90), 'the first position');
    platform.onSeekTo = (_, _) async {};
    await player.seek(const Duration(seconds: 100));
    platform.emitEvent(1, VideoEvent(eventType: VideoEventType.bufferingStart));
    platform.emitEvent(1, VideoEvent(eventType: VideoEventType.bufferingEnd));
    await Future<void>.delayed(const Duration(milliseconds: 600));
    expect(player.state.position, const Duration(seconds: 100));
  }));

  test('playback resumes when a press is not followed by a seek', () => real(() async {
    final server = await serve();
    server.file = _buildIndexedMkv();
    final (player, _) = await play(server, position: const Duration(seconds: 60), directPlay: true);
    await until(() => player.state.position == const Duration(seconds: 60), 'the first position');
    final plays = platform.playCount;
    player.holdForSeek();
    expect(platform.pauseCount, 1);
    await until(() => platform.playCount == plays + 1, 'playback', seconds: 4);
    expect(player.state.playing, isTrue);
  }));

  test('pausing while a seek loads does not switch to the server stream', () => real(() async {
    PlayerWebos.stuckSeekLimit = const Duration(seconds: 1);
    addTearDown(() => PlayerWebos.stuckSeekLimit = const Duration(seconds: 12));
    final server = await serve();
    server.file = _buildIndexedMkv();
    final (player, _) = await play(server, position: const Duration(seconds: 60), directPlay: true);
    await until(() => player.state.position == const Duration(seconds: 60), 'the first position');
    platform.onSeekTo = (_, _) async {};
    final seek = player.seek(const Duration(seconds: 40));
    await player.pause();
    await seek;
    await Future<void>.delayed(const Duration(milliseconds: 1500));
    expect(platform.createdDataSources, hasLength(1));
    expect(player.state.position, const Duration(seconds: 40));
    expect(player.state.buffering, isFalse);
  }));

  test('the resume position is kept while the TV player still reports 0', () => real(() async {
    final player = PlayerWebos(platformOverride: platform);
    addTearDown(() async => player.dispose());
    platform.currentPosition = Duration.zero;
    await player.open(Media('http://127.0.0.1:1/movie.mp4', start: const Duration(seconds: 106)));
    platform.emitEvent(1, VideoEvent(eventType: VideoEventType.initialized, duration: const Duration(minutes: 20)));
    platform.emitEvent(1, VideoEvent(eventType: VideoEventType.isPlayingStateUpdate, isPlaying: true));
    await Future<void>.delayed(const Duration(milliseconds: 4500));
    expect(player.state.position, const Duration(seconds: 106));
    platform.currentPosition = const Duration(seconds: 107);
    await until(() => player.state.position == const Duration(seconds: 107), 'the real position');

    // A player that ignored the resume point and plays from the start is still followed.
    await player.open(Media('http://127.0.0.1:1/movie.mp4', start: const Duration(seconds: 106)));
    platform.currentPosition = const Duration(seconds: 3);
    platform.emitEvent(2, VideoEvent(eventType: VideoEventType.initialized, duration: const Duration(minutes: 20)));
    platform.emitEvent(2, VideoEvent(eventType: VideoEventType.isPlayingStateUpdate, isPlaying: true));
    await Future<void>.delayed(const Duration(milliseconds: 4200));
    await until(() => player.state.position == const Duration(seconds: 3), 'the position from the start');
  }));

  group('WebosServerSubtitleStream', () {
    WebosServerSubtitleStream open(_Server server, {int Function()? position, List<String>? failures}) {
      final stream = WebosServerSubtitleStream.open(
        startUrl: '${server.origin}$_start?session=s1',
        trackId: 's_1',
        streamId: 1,
        startMs: 0,
        positionMs: position ?? () => 0,
        durationMs: () => 3600000,
        onCues: () {},
        onUnavailable: (reason) => failures?.add(reason),
      );
      addTearDown(stream.dispose);
      return stream;
    }

    test('large scripts are parsed in an isolate, drawings included', () async {
      WebosServerSubtitleStream.inlineParseLimit = 0;
      addTearDown(() => WebosServerSubtitleStream.inlineParseLimit = 24 * 1024);
      final script =
          '[Script Info]\nPlayResX: 1920\nPlayResY: 1080\n[Events]\n'
          'Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text\n'
          r'Dialogue: 0,0:00:01.00,0:00:02.00,Default,,0,0,0,,{\clip(m 0 0 l 9 0 9 9)\p1}m 5 5 l 25 5 25 15 5 15';
      final cues = await WebosServerSubtitleStream.debugParseInIsolate(script);
      final path = cues.single.spans.single.compiledVectorPath!;
      expect((path.width, path.height), (20, 10));
      expect(path.rawPath.getBounds(), const Rect.fromLTRB(5, 5, 25, 15));
      expect(path.normalizedPath.getBounds(), const Rect.fromLTRB(0, 0, 20, 10));
      expect(cues.single.clip!.vectorPath!.rawPath.getBounds(), const Rect.fromLTRB(0, 0, 9, 9));
    });

    test('lines that are already over are parsed after the ones on screen', () => real(() async {
      final server = await serve();
      server.subtitles = (request, from) async {
        request.response.write('$_header${_line(50, 'over')}${_line(55, 'over too')}${_line(60, 'now')}${_line(65, 'next')}');
        await request.response.flush();
        await Completer<void>().future;
      };
      final steps = <List<String>>[];
      late final WebosServerSubtitleStream stream;
      stream = WebosServerSubtitleStream.open(
        startUrl: '${server.origin}$_start?session=s1',
        trackId: 's_1',
        streamId: 1,
        startMs: 60000,
        positionMs: () => 60500,
        durationMs: () => 0,
        onCues: () => steps.add([for (final c in stream.cues) c.text]),
        onUnavailable: (_) {},
      );
      addTearDown(stream.dispose);
      await until(() => steps.length == 2, 'both parts');
      expect(steps, [
        ['now', 'next'],
        ['over', 'over too', 'now', 'next'],
      ]);
    }));

    test('a seek asks again only outside the part already received', () => real(() async {
      final server = await serve();
      server.subtitles = (request, from) async {
        final s = from ~/ 1000;
        request.response.write('$_header${_line(s, 'a$s')}${_line(s + 40, 'b$s')}');
        await request.response.flush();
        await Completer<void>().future;
      };
      final stream = open(server);
      await until(() => stream.cues.length == 2, 'the first cues');
      stream.seek(20000);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(server.subtitleRequests, hasLength(1));
      stream.seek(600000);
      await until(() => stream.cues.length == 2, 'the cues after the seek');
      expect(stream.cues.map((c) => c.startMs), [600000, 640000]);
      expect(server.subtitleRequests, hasLength(2));
    }));

    test('a dropped connection continues without losing or repeating lines', () => real(() async {
      final server = await serve();
      server.subtitles = (request, from) async {
        final first = server.subtitleRequests.length == 1;
        // Closing before the announced length is reached drops the connection.
        if (first) request.response.contentLength = 100000;
        request.response.write(
          first
              ? '$_header${_line(1, 'one')}${_line(30, 'two')}'
              : '$_header${_line(30, 'two')}${_line(50, 'three')}',
        );
        await request.response.flush();
        if (first) {
          await Future<void>.delayed(const Duration(milliseconds: 300));
          return;
        }
        await Completer<void>().future;
      };
      final failures = <String>[];
      final stream = open(server, failures: failures);
      await until(() => stream.cues.length == 3, 'all lines');
      expect(stream.cues.map((c) => c.startMs), [1000, 30000, 50000]);
      expect(failures, isEmpty);
    }));

    test('an early end without new lines is accepted as the end of the subtitles', () => real(() async {
      final server = await serve();
      server.subtitles = (request, _) async => request.response.write('$_header${_line(30, 'last')}');
      final failures = <String>[];
      final stream = open(server, failures: failures);
      await until(() => server.subtitleRequests.length == 2, 'the second request');
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(server.subtitleRequests, hasLength(2));
      expect(stream.cues, hasLength(1));
      expect(failures, isEmpty);
    }));

    test('an answer that is not an ASS script is reported after three attempts', () => real(() async {
      final server = await serve();
      server.subtitles = (request, _) async => request.response.write('<MediaContainer size="0"/>\n');
      final failures = <String>[];
      open(server, failures: failures);
      await until(() => failures.isNotEmpty, 'the report');
      expect(failures, ['not an ASS script']);
      expect(server.subtitleRequests, hasLength(3));
    }));

    test('playback faster than the server sends asks again from the playhead', () => real(() async {
      final server = await serve();
      server.subtitles = (request, from) async {
        request.response.write('$_header${_line(from ~/ 1000 + 1, 'x')}');
        await request.response.flush();
        await Completer<void>().future;
      };
      final stream = open(server);
      await until(() => stream.cues.isNotEmpty, 'the first cue');
      stream.keepUp(40000);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(server.subtitleRequests, hasLength(1));
      stream.keepUp(55000);
      await until(() => server.subtitleRequests.length == 2, 'the second request');
      expect(server.subtitleRequests.last.queryParameters['offset'], '55.000');
    }));
  });
}
