import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:plezy/mpv/player/platform/webos_subtitle_engine.dart';

void main() {
  final clock = WebosSubtitleClock.instance;

  setUp(clock.debugReset);
  tearDown(clock.debugReset);

  test('a stale pre-seek tick neither moves the clock nor ends the blanking', () {
    clock.reportPlayerPosition(2000, isPlaying: true, rate: 1.0);
    clock.notifySeek(91000, holdBlankUntilTick: true);
    expect(clock.isSeekingBlank, isTrue);

    clock.reportPlayerPosition(2050, isPlaying: true, rate: 1.0);
    expect(clock.isSeekingBlank, isTrue);
    expect(clock.currentPositionMs, 91000);

    clock.reportPlayerPosition(85000, isPlaying: true, rate: 1.0);
    expect(clock.isSeekingBlank, isFalse);
    expect(clock.debugWatchRunning, isTrue);
    expect(clock.currentPositionMs, inInclusiveRange(85000, 86000));
  });

  test('a seek without the hold does not blank', () {
    clock.notifySeek(91000);
    expect(clock.isSeekingBlank, isFalse);
  });

  test('the subtitle delay shifts the position and clamps at zero', () {
    clock.reportPlayerPosition(10000, isPlaying: false, rate: 1.0);
    final baseline = clock.currentPositionMs;
    clock.setSubDelayMs(500);
    expect(clock.currentPositionMs, baseline - 500);
    clock.setSubDelayMs(-250);
    expect(clock.currentPositionMs, baseline + 250);
    clock.setSubDelayMs(60000);
    expect(clock.currentPositionMs, 0);
  });

  test('a compressed text track is reported as unreadable, a compressed PGS track is not', () {
    Uint8List el(List<int> id, List<int> body) => Uint8List.fromList([...id, 0x80 | body.length, ...body]);
    List<int> track(int number, String codec) => el([0xAE], [
      ...el([0xD7], [number]),
      ...el([0x83], [0x11]),
      ...el([0x86], utf8.encode(codec)),
      ...el([0x6D, 0x80], [0x62, 0x40, 0x80]),
    ]);
    final reasons = <String>[];
    final extractor = WebosMkvSubtitleExtractor(
      url: 'http://127.0.0.1:1/compressed.mkv',
      headers: null,
      getCurrentPositionMs: () => 0,
      onCuesUpdated: () {},
      onUnavailable: reasons.add,
    );
    addTearDown(() => extractor.dispose(deferPgsDispose: false));
    extractor.debugParseTracksElement(Uint8List.fromList([...track(3, 'S_HDMV/PGS'), ...track(4, 'S_TEXT/ASS')]));
    extractor.setActiveTrackNumber(3);
    expect(reasons, isEmpty);
    extractor.setActiveTrackNumber(4);
    expect(reasons, ['compressed text track']);
  });

  test('a text block without a duration uses the track DefaultDuration', () {
    Uint8List el(List<int> id, List<int> body) => Uint8List.fromList([...id, 0x80 | body.length, ...body]);

    final extractor = WebosMkvSubtitleExtractor(
      url: 'http://127.0.0.1:1/default-duration.mkv',
      headers: null,
      getCurrentPositionMs: () => 0,
      onCuesUpdated: () {},
    );
    addTearDown(() => extractor.dispose(deferPgsDispose: false));

    extractor.debugParseTracksElement(
      el([0xAE], [
        ...el([0xD7], [3]),
        ...el([0x83], [0x11]),
        ...el([0x86], utf8.encode('S_TEXT/UTF8')),
        ...el([0x23, 0xE3, 0x83], [0x95, 0x02, 0xF9, 0x00]), // 2.5 s in ns
      ]),
    );
    extractor.setActiveTrackNumber(3);
    extractor.debugConsumeBuffer(
      el([0x1F, 0x43, 0xB6, 0x75], [
        ...el([0xE7], [0x03, 0xE8]),
        ...el([0xA3], [0x83, 0x00, 0x00, 0x00, ...utf8.encode('Line One')]),
      ]),
      bufferBaseFileOffset: 0,
    );

    final cue = extractor.cuesByTrackNumber[3]!.single;
    expect(cue.startMs, 1000);
    expect(cue.endMs, 3500);
  });
}
