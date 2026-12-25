import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';

import '../../../utils/app_logger.dart';
import 'webos_subtitle_engine.dart';

const _videoStartPath = '/video/:/transcode/universal/start.m3u8';
const _subtitleStartPath = '/subtitles/:/transcode/universal/start';

/// Picks the best level of a Plex HLS master playlist, so LG's player cannot move to a level the
/// server has to encode. Returns [masterUrl] when there is nothing to pick or the request fails.
Future<String> resolveTopHlsLevel(String masterUrl) async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 8);
  try {
    final master = Uri.parse(masterUrl);
    if (!master.path.endsWith(_videoStartPath)) return masterUrl;
    final request = await client.getUrl(master);
    final response = await request.close().timeout(const Duration(seconds: 20));
    if (response.statusCode != 200) return masterUrl;
    final body = await utf8.decodeStream(response).timeout(const Duration(seconds: 5));
    final level = topHlsLevel(body, master);
    if (level == null) return masterUrl;
    appLogger.i('[WebOS-DirectStream] Playing the top level only: ${level.info}');
    return level.uri.toString();
  } catch (e) {
    appLogger.w('[WebOS-DirectStream] Could not read the master playlist: ${e.runtimeType}');
    return masterUrl;
  } finally {
    client.close(force: true);
  }
}

@visibleForTesting
({Uri uri, String info})? topHlsLevel(String playlist, Uri base) {
  // Audio in its own rendition would be lost without the master playlist.
  if (playlist.contains('TYPE=AUDIO')) return null;
  final lines = const LineSplitter().convert(playlist);
  var count = 0;
  var best = -1;
  ({Uri uri, String info})? top;
  for (var i = 0; i + 1 < lines.length; i++) {
    if (!lines[i].startsWith('#EXT-X-STREAM-INF:')) continue;
    final uri = lines[i + 1].trim();
    if (uri.isEmpty || uri.startsWith('#')) continue;
    count++;
    final bandwidth = int.tryParse(RegExp(r'[:,]BANDWIDTH=(\d+)').firstMatch(lines[i])?.group(1) ?? '') ?? 0;
    if (bandwidth <= best) continue;
    best = bandwidth;
    top = (uri: base.resolve(uri), info: lines[i].substring('#EXT-X-STREAM-INF:'.length));
  }
  return count > 1 ? top : null;
}

/// One embedded text subtitle of a running Plex transcode session, sent by the server as an ASS
/// script that grows while it plays. The server reads the file, so only the text reaches the TV.
class WebosServerSubtitleStream {
  WebosServerSubtitleStream._(
    this._base,
    this.trackId,
    this._streamId,
    this._positionMs,
    this._durationMs,
    this._onCues,
    this._onUnavailable,
  );

  /// Codecs a server can send as text.
  static bool supports(String? codec) =>
      const {'ass', 'ssa', 'srt', 'subrip'}.contains(codec?.trim().toLowerCase());

  static bool servesUrl(String? startUrl) => Uri.tryParse(startUrl ?? '')?.path.endsWith(_videoStartPath) ?? false;

  /// [startUrl] is the `start.m3u8` request of the running session.
  static WebosServerSubtitleStream open({
    required String startUrl,
    required String trackId,
    required int streamId,
    required int startMs,
    required int Function() positionMs,
    required int Function() durationMs,
    required void Function() onCues,
    required void Function(String reason) onUnavailable,
  }) => WebosServerSubtitleStream._(
    Uri.parse(startUrl),
    trackId,
    streamId,
    positionMs,
    durationMs,
    onCues,
    onUnavailable,
  ).._restart(startMs);

  @visibleForTesting
  static Duration headerTimeout = const Duration(seconds: 10);
  @visibleForTesting
  static Duration retryDelay = const Duration(seconds: 1);

  static const _keepBehindMs = 120000;
  static const _endToleranceMs = 180000;
  static const _maxFailures = 3;
  // ether starts 10 s early, sends a minute at once and then 1.5x real time.
  static const _leadMs = 10000;
  static const _burstMs = 60000;
  static const _pace = 1.5;

  final Uri _base;
  final String trackId;
  final int _streamId;
  final int Function() _positionMs;
  final int Function() _durationMs;
  final void Function() _onCues;
  final void Function(String reason) _onUnavailable;

  /// Sorted by start time.
  final List<WebosSubtitleCue> cues = [];

  HttpClient? _client;
  Timer? _headerTimer;
  Timer? _flushTimer;
  Timer? _retryTimer;
  final Stopwatch _sinceStart = Stopwatch();
  int _generation = 0;
  int _startMs = 0;
  int _coveredFromMs = 0;
  int _coveredToMs = 0;
  int _failures = 0;
  int _lateFlushes = 0;
  int _readOrder = 0;
  bool _disposed = false;
  bool _complete = false;
  bool _inEvents = false;
  bool _firstFlush = true;
  final StringBuffer _header = StringBuffer();
  final List<({String line, int startMs, int endMs, int readOrder})> _pending = [];
  int? _firstLineMs;
  Future<void>? _parsing;

  /// Larger scripts are parsed in another isolate; karaoke otherwise blocks the app for up to 0.8 s.
  @visibleForTesting
  static int inlineParseLimit = 24 * 1024;
  static const _maxParseLength = 400 * 1024;

  @visibleForTesting
  static Uri requestUri(Uri start, int streamId, int fromMs) => start.replace(
    path: start.path.replaceFirst(_videoStartPath, _subtitleStartPath),
    queryParameters: {
      ...start.queryParameters,
      'subtitles': 'auto',
      'subtitleStreamID': '$streamId',
      'format': 'ass',
      'offset': (fromMs / 1000).toStringAsFixed(3),
    },
  );

  void seek(int targetMs) {
    if (_disposed || (targetMs >= _coveredFromMs && (_complete || targetMs <= _coveredToMs))) return;
    _failures = 0;
    _restart(targetMs);
  }

  /// Asks again from [nowMs] when fast playback overtakes the server's pace.
  void keepUp(int nowMs) {
    if (_disposed || _complete || !_inEvents) return;
    final sentToMs = _startMs - _leadMs + _burstMs + _sinceStart.elapsedMilliseconds * _pace;
    if (nowMs + 2000 > sentToMs) _restart(nowMs, keepCues: true);
  }

  void dispose() {
    _disposed = true;
    _stop();
    cues.clear();
  }

  void _stop() {
    _generation++;
    _headerTimer?.cancel();
    _flushTimer?.cancel();
    _flushTimer = null;
    _retryTimer?.cancel();
    _client?.close(force: true);
    _client = null;
    _pending.clear();
    _parsing = null;
  }

  void _restart(int fromMs, {bool keepCues = false}) {
    _stop();
    if (!keepCues) {
      cues.clear();
      _coveredFromMs = math.max(0, fromMs - _leadMs);
      _coveredToMs = fromMs;
    }
    _startMs = fromMs;
    _header.clear();
    _inEvents = false;
    _complete = false;
    _firstFlush = true;
    _firstLineMs = null;
    _lateFlushes = 0;
    _sinceStart
      ..reset()
      ..start();
    unawaited(_run(fromMs, _generation));
  }

  Future<void> _run(int fromMs, int gen) async {
    final client = _client = HttpClient()..connectionTimeout = const Duration(seconds: 8);
    final coveredBefore = _coveredToMs;
    String? error;
    _headerTimer = Timer(headerTimeout, () {
      if (gen == _generation) _fail('no answer within ${headerTimeout.inSeconds}s', fromMs);
    });
    try {
      final request = await client.getUrl(requestUri(_base, _streamId, fromMs));
      final response = await request.close();
      if (gen != _generation) return;
      if (response.statusCode != 200) {
        error = 'HTTP ${response.statusCode}';
      } else {
        final lines = response.transform(const Utf8Decoder(allowMalformed: true)).transform(const LineSplitter());
        await for (final line in lines) {
          if (gen != _generation) return;
          if (_inEvents) {
            if (line.startsWith('Dialogue:')) {
              final (startMs, endMs) = lineTimes(line);
              _firstLineMs ??= startMs;
              _pending.add((line: line, startMs: startMs, endMs: endMs, readOrder: _readOrder++));
              // Parsing includes the header, so lines are collected first.
              _flushTimer ??= Timer(const Duration(milliseconds: 150), () => _flush(gen));
            } else if (line.startsWith('Format:')) {
              _header.writeln(line);
            }
            continue;
          }
          _header.writeln(line);
          if (line.trim().toLowerCase() == '[events]') {
            _inEvents = true;
            _headerTimer?.cancel();
            appLogger.i(
              '[WebOS-Sub] Server sends $trackId from ${fromMs}ms, answered in ${_sinceStart.elapsedMilliseconds}ms',
            );
          }
        }
        if (!_inEvents) error = 'not an ASS script';
      }
    } catch (e) {
      error = '${e.runtimeType}';
    }
    if (gen != _generation) return;
    while (gen == _generation && (_pending.isNotEmpty || _parsing != null)) {
      await _flush(gen);
    }
    if (gen != _generation) return;
    if (error == null) {
      // A long stretch without dialogue looks like an early end, so ask once more before believing it.
      final nearEnd = _durationMs() > 0 && _coveredToMs >= _durationMs() - _endToleranceMs;
      if (nearEnd || (_failures > 0 && _coveredToMs <= coveredBefore)) {
        _complete = true;
        return;
      }
      error = 'ended early';
    }
    _fail(error, fromMs);
  }

  Future<void> _flush(int gen) {
    _flushTimer?.cancel();
    _flushTimer = null;
    if (gen != _generation) return Future.value();
    final running = _parsing;
    if (running != null) return running;
    late final Future<void> parsing;
    parsing = _parsePending(gen).whenComplete(() {
      if (gen == _generation) _parsing = null;
    });
    return _parsing = parsing;
  }

  static final _lineTimesRe = RegExp(r'^[^,]*,\s*(\d+):(\d+):(\d+)[.:](\d+)\s*,\s*(\d+):(\d+):(\d+)[.:](\d+)');

  /// Start and end of a `Dialogue:` line; an unreadable one counts as needed at any time.
  @visibleForTesting
  static (int, int) lineTimes(String line) {
    final m = _lineTimesRe.firstMatch(line);
    if (m == null) return (0, 1 << 40);
    int at(int g) =>
        ((int.parse(m[g]!) * 60 + int.parse(m[g + 1]!)) * 60 + int.parse(m[g + 2]!)) * 1000 +
        int.parse(m[g + 3]!.padRight(3, '0').substring(0, 3));
    return (at(1), at(5));
  }

  Future<void> _parsePending(int gen) async {
    while (gen == _generation && _pending.isNotEmpty) {
      // The server starts 10 s early. Lines that are already over wait, so the picture's come first.
      final nowMs = _positionMs();
      final needed = _pending.indexWhere((l) => l.endMs > nowMs);
      final from = math.max(0, needed);
      // Enough is ready, so the rest leaves the TV's two cores to playback and drawing.
      final ahead = needed < 0 || _pending[from].startMs > nowMs + 10000;
      var count = 0;
      var length = 0;
      final limit = ahead ? _maxParseLength ~/ 4 : _maxParseLength;
      while (from + count < _pending.length &&
          (count == 0 ||
              (length < limit && _pending[from + count].readOrder == _pending[from].readOrder + count))) {
        length += _pending[from + count++].line.length;
      }
      final lines = _pending.sublist(from, from + count);
      _pending.removeRange(from, from + count);
      final script = '$_header${lines.map((l) => l.line).join('\n')}';
      final readOrder = lines.first.readOrder;
      final parsing = Stopwatch()..start();
      final added = length <= inlineParseLimit ? _parse(script, readOrder) : await _parseInIsolate(script, readOrder);
      if (gen != _generation) return;
      if (parsing.elapsedMilliseconds >= 50 && !ahead) {
        appLogger.i(
          '[WebOS-Sub] Parsed $count server lines (${length ~/ 1024} kB) in ${parsing.elapsedMilliseconds}ms, '
          '${added.firstOrNull?.startMs}-${added.lastOrNull?.startMs}ms, playback at ${_positionMs()}ms',
        );
      }
      _add(added, checkLate: needed >= 0);
      if (ahead && gen == _generation && length > inlineParseLimit) {
        await Future<void>.delayed(parsing.elapsed);
      }
    }
  }

  static List<WebosSubtitleCue> _parse(String script, int readOrder) =>
      WebosSubtitleParser.parseAss(script, firstReadOrder: readOrder).cues;

  // Static, so the closure does not capture the stream with its sockets and timers.
  static Future<List<WebosSubtitleCue>> _parseInIsolate(String script, int readOrder) =>
      Isolate.run(() => _parse(script, readOrder));

  @visibleForTesting
  static Future<List<WebosSubtitleCue>> debugParseInIsolate(String script) => _parseInIsolate(script, 0);

  void _add(List<WebosSubtitleCue> added, {bool checkLate = true}) {
    if (added.isEmpty) return;
    if (_firstFlush) {
      _firstFlush = false;
      final fromMs = math.min(_firstLineMs ?? added.first.startMs, added.first.startMs);
      cues.removeWhere((c) => c.startMs >= fromMs);
      appLogger.i(
        '[WebOS-Sub] First ${added.length} server cues after ${_sinceStart.elapsedMilliseconds}ms, '
        '${added.first.startMs}-${added.last.startMs}ms',
      );
    }
    final inOrder = cues.isEmpty || added.first.startMs >= cues.last.startMs;
    cues.addAll(added);
    if (!inOrder) cues.sort((a, b) => a.startMs.compareTo(b.startMs));
    if (cues.last.startMs > _coveredToMs) {
      _coveredToMs = cues.last.startMs;
      _failures = 0;
    }
    final nowMs = _positionMs();
    final late = checkLate && _sinceStart.elapsed > const Duration(seconds: 15) && added.last.startMs < nowMs - 2000;
    _lateFlushes = late ? _lateFlushes + 1 : 0;
    if (_lateFlushes >= 3) {
      _stop();
      _onUnavailable('cannot keep up with playback');
      return;
    }
    final cutoff = nowMs - _keepBehindMs;
    if (cutoff > _coveredFromMs) {
      cues.removeWhere((c) => c.endMs < cutoff);
      _coveredFromMs = cutoff;
    }
    _onCues();
  }

  void _fail(String reason, int fromMs) {
    if (_disposed) return;
    _stop();
    _inEvents = false;
    if (++_failures >= _maxFailures) {
      _onUnavailable(reason);
      return;
    }
    appLogger.w('[WebOS-Sub] Server subtitles for $trackId: $reason (attempt $_failures)');
    final keep = cues.isNotEmpty;
    _retryTimer = Timer(retryDelay * _failures, () {
      _restart(math.max(_positionMs(), keep ? _coveredToMs : fromMs), keepCues: keep);
    });
  }
}
