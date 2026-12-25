import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:plezy/mpv/player/platform/webos_subtitle_engine.dart';

WebosSubtitleCue _karaoke(int i, {List<WebosAssTransform> transforms = const []}) => WebosSubtitleCue(
  startMs: 0,
  endMs: 5000,
  text: 'K$i',
  spans: [WebosAssSpan(text: 'K$i', blur: 6, outlineX: 4, outlineY: 4, transforms: transforms)],
  isAss: true,
  posX: 40.0 + (i % 10) * 180,
  posY: 80.0 + (i ~/ 10) * 120,
  fadeInMs: 200,
  readOrder: i,
  playResX: 1920,
  playResY: 1080,
);

void main() {
  final cues = ValueNotifier<List<WebosSubtitleCue>>(const []);
  final style = ValueNotifier<WebosSubtitleStyleConfig>(const WebosSubtitleStyleConfig());
  final boundary = GlobalKey();

  Future<void> pump(WidgetTester tester, Widget child) async {
    tester.view.physicalSize = const Size(1920, 1080);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: RepaintBoundary(key: boundary, child: child),
      ),
    );
    await tester.pump(const Duration(milliseconds: 50));
  }

  Future<Uint8List> pixels(WidgetTester tester) async => (await tester.runAsync(() async {
    final image = await (boundary.currentContext!.findRenderObject()! as RenderRepaintBoundary).toImage();
    final data = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
    image.dispose();
    return data!.buffer.asUint8List();
  }))!;

  // These images remain for cues that cannot be drawn together.
  setUp(() {
    WebosSubtitleClock.instance.notifySeek(1000);
    WebosSubtitleOverlay.drawKaraokeTogether = false;
  });
  tearDown(() => WebosSubtitleOverlay.drawKaraokeTogether = true);

  testWidgets('a reused image looks like the direct drawing, glow included', (tester) async {
    Widget block(bool enabled) => Center(
      child: RepaintBoundary(
        child: WebosReusedCueImage(
          enabled: enabled,
          overflow: 60,
          child: CustomPaint(size: const Size(200, 60), painter: _Glow()),
        ),
      ),
    );
    await pump(tester, block(false));
    expect(WebosReusedCueImage.imageCount, 0);
    final direct = await pixels(tester);
    await pump(tester, block(true));
    expect(WebosReusedCueImage.imageCount, 1);
    final reused = await pixels(tester);

    var worst = 0;
    var drawn = 0;
    for (var i = 0; i < direct.length; i++) {
      if (direct[i] != 0) drawn++;
      final d = (direct[i] - reused[i]).abs();
      if (d > worst) worst = d;
    }
    expect(drawn, greaterThan(200 * 60 * 2));
    expect(worst, lessThanOrEqualTo(4));
    await tester.pumpWidget(const SizedBox());
    expect(WebosReusedCueImage.imageCount, 0);
    expect(WebosReusedCueImage.totalBytes, 0);
  });

  testWidgets('only scenes with many cues use images, and release them', (tester) async {
    cues.value = [for (var i = 0; i < 10; i++) _karaoke(i)];
    await pump(tester, WebosSubtitleOverlay(activeCues: cues, styleConfig: style));
    expect(WebosReusedCueImage.imageCount, 0);

    cues.value = [for (var i = 0; i < 60; i++) _karaoke(i)];
    await tester.pump(const Duration(milliseconds: 50));
    await tester.pump(const Duration(milliseconds: 50));
    expect(WebosReusedCueImage.imageCount, 60);
    expect(WebosReusedCueImage.totalBytes, lessThanOrEqualTo(WebosReusedCueImage.maxTotalBytes));

    cues.value = [for (var i = 0; i < 5; i++) _karaoke(i)];
    await tester.pump(const Duration(milliseconds: 50));
    await tester.pump(const Duration(milliseconds: 50));
    expect(WebosReusedCueImage.imageCount, 0);
    expect(WebosReusedCueImage.totalBytes, 0);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('cues that animate blur and colour are redrawn less often than they move', (tester) async {
    const glow = [WebosAssTransform(t1: 0, t2: 5000, blur: 12, outlineRgb: Color(0xFFFF0000))];
    cues.value = [for (var i = 0; i < 60; i++) _karaoke(i, transforms: glow)];
    await pump(tester, WebosSubtitleOverlay(activeCues: cues, styleConfig: style));
    expect(WebosReusedCueImage.imageCount, 60);

    final builds = WebosSubtitleOverlay.debugAnimatedCueBuildCount;
    final drawn = WebosAssTextBlock.debugPictureRecordCount;
    for (var ms = 1010; ms <= 1330; ms += 40) {
      WebosSubtitleClock.instance.notifySeek(ms);
      await tester.pump(const Duration(milliseconds: 40));
    }
    final moved = WebosSubtitleOverlay.debugAnimatedCueBuildCount - builds;
    final redrawn = WebosAssTextBlock.debugPictureRecordCount - drawn;
    expect(moved, greaterThan(60 * 7));
    expect(redrawn, inInclusiveRange(60 * 3, 60 * 5));
    await tester.pumpWidget(const SizedBox());
    expect(WebosReusedCueImage.totalBytes, 0);
  });

  testWidgets('a playing scene with many cues does not redraw at 60 Hz', (tester) async {
    cues.value = [for (var i = 0; i < 60; i++) _karaoke(i)];
    await pump(tester, WebosSubtitleOverlay(activeCues: cues, styleConfig: style));
    WebosSubtitleClock.instance.reportPlayerPosition(1000, isPlaying: true);
    WebosSubtitleClock.instance.reportPlayerPosition(1050, isPlaying: true);
    await tester.pump(const Duration(milliseconds: 50));
    await tester.pump(const Duration(milliseconds: 50));
    expect(WebosSubtitleOverlay.debugTickerActive, isFalse);
    expect(WebosSubtitleOverlay.debugBoundaryTimerActive, isTrue);
    await tester.pumpWidget(const SizedBox());
  });
}

class _Glow extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    canvas.drawRect(
      Offset.zero & size,
      Paint()
        ..color = const Color(0xFFFF00FF)
        ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 12),
    );
    canvas.drawRect((Offset.zero & size).deflate(10), Paint()..color = const Color(0xFFFFFFFF));
  }

  @override
  bool shouldRepaint(_Glow oldDelegate) => false;
}
