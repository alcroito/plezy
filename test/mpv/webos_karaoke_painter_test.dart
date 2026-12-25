import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:plezy/mpv/player/platform/webos_subtitle_engine.dart';

const _red = Color(0xFFFF2020);

WebosSubtitleCue _cue(
  int i, {
  WebosAssSpan? span,
  List<WebosAssSpan>? spans,
  WebosAssClip? clip,
  double scaleX = 1,
  double rotationZ = 0,
  double rotationY = 0,
  double shearX = 0,
  bool move = false,
  int startMs = 0,
  int alignment = 5,
}) => WebosSubtitleCue(
  startMs: startMs,
  endMs: startMs + 5000,
  text: 'Kg',
  spans: spans ?? [span ?? _text()],
  isAss: true,
  alignment: alignment,
  posX: 100.0 + (i % 10) * 180,
  posY: 120.0 + (i ~/ 10) * 180,
  moveX1: move ? 100.0 + (i % 10) * 180 : null,
  moveY1: move ? 100 : null,
  moveX2: move ? 160.0 + (i % 10) * 180 : null,
  moveY2: move ? 300 : null,
  clip: clip,
  scaleX: scaleX,
  rotationZ: rotationZ,
  rotationY: rotationY,
  shearX: shearX,
  readOrder: i,
);

WebosAssSpan _text({
  String text = 'Kg',
  List<WebosAssTransform> transforms = const [],
  double blur = 3,
  double shadow = 0,
  Color fill = Colors.white,
}) => WebosAssSpan(
  text: text,
  fontSize: 100,
  blur: blur,
  outlineX: 3,
  outlineY: 3,
  shadowX: shadow,
  shadowY: shadow,
  shadowColor: const Color(0xFF00FF00),
  primaryColor: fill,
  outlineColor: const Color(0xFF2040FF),
  transforms: transforms,
);

WebosAssSpan _drawing({double blur = 0, double scale = 1, List<WebosAssTransform> transforms = const []}) =>
    WebosAssSpan(
      text: 'm 0 0 l 80 0 80 60 0 60',
      drawingScale: 1,
      compiledVectorPath: WebosCompiledVectorPath.compile('m 0 0 l 80 0 80 60 0 60'),
      primaryColor: const Color(0xFFFFFF00),
      outlineColor: _red,
      outlineX: blur > 0 ? 2 : 0,
      blur: blur,
      scaleX: scale,
      scaleY: scale,
      transforms: transforms,
    );

void main() {
  final cues = ValueNotifier<List<WebosSubtitleCue>>(const []);
  final style = ValueNotifier<WebosSubtitleStyleConfig>(const WebosSubtitleStyleConfig());
  final boundary = GlobalKey();

  Future<void> pump(WidgetTester tester) async {
    tester.view.physicalSize = const Size(1920, 1080);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: RepaintBoundary(
          key: boundary,
          child: ColoredBox(
            color: Colors.black,
            child: WebosSubtitleOverlay(activeCues: cues, styleConfig: style),
          ),
        ),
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

  setUp(() => WebosSubtitleClock.instance.notifySeek(1000));
  tearDown(() => WebosSubtitleOverlay.drawKaraokeTogether = true);

  const done = WebosAssTransform(t1: 0, t2: 500, primaryRgb: _red, outlineRgb: Color(0xFFFFFFFF), alpha3: 128);
  final star = WebosCompiledVectorPath.compile('m 40 60 l 160 60 100 200')!;
  final kinds = <String, WebosSubtitleCue Function(int)>{
    'colours': (i) => _cue(i, span: _text(transforms: const [done])),
    'shadow': (i) => _cue(i, span: _text(shadow: 6, blur: 0)),
    'several spans': (i) => _cue(i, spans: [_text(text: 'K'), _text(text: 'g', fill: _red, blur: 1)]),
    'scale': (i) => _cue(i, scaleX: 0.7, alignment: 2),
    'rotation': (i) => _cue(i, rotationZ: 30, rotationY: 40, alignment: 7),
    'shear': (i) => _cue(i, shearX: 0.4),
    'move': (i) => _cue(i, move: true),
    'box clip': (i) => _cue(i, clip: const WebosAssClip(inverse: false, rect: Rect.fromLTRB(0, 90, 1920, 130))),
    'inverse box clip': (i) => _cue(i, clip: const WebosAssClip(inverse: true, rect: Rect.fromLTRB(0, 90, 1920, 130))),
    'shape clip': (i) => _cue(i, clip: WebosAssClip(inverse: false, vectorPath: star)),
    'inverse shape clip': (i) => _cue(i, clip: WebosAssClip(inverse: true, vectorPath: star)),
    'drawing': (i) => _cue(i, span: _drawing(), rotationZ: 20),
    'blurred drawing': (i) => _cue(i, span: _drawing(blur: 4)),
    'scaled drawing': (i) => _cue(
      i,
      span: _drawing(blur: 3, scale: 0.4, transforms: const [WebosAssTransform(t1: 0, t2: 500, scaleX: 1.3, scaleY: 1.1)]),
    ),
    'animated outline': (i) => _cue(
      i,
      span: _text(transforms: const [WebosAssTransform(t1: 0, t2: 500, outlineX: 6, outlineY: 6, blur: 5)]),
    ),
  };

  for (final MapEntry(key: name, value: make) in kinds.entries) {
    testWidgets('drawn together looks like drawn alone: $name', (tester) async {
      cues.value = [for (var i = 0; i < 45; i++) make(i)];
      WebosSubtitleOverlay.drawKaraokeTogether = false;
      await pump(tester);
      final alone = await pixels(tester);
      await tester.pumpWidget(const SizedBox());
      WebosSubtitleOverlay.drawKaraokeTogether = true;
      await pump(tester);
      final together = await pixels(tester);

      var lit = 0;
      var total = 0;
      var visible = 0;
      for (var p = 0; p < alone.length; p += 4) {
        final sum = alone[p] + alone[p + 1] + alone[p + 2];
        if (sum > 30) lit++;
        var d = 0;
        for (var c = 0; c < 3; c++) {
          d = math.max(d, (alone[p + c] - together[p + c]).abs());
        }
        if (sum > 30 || d > 10) total += d;
        if (d > 90) visible++;
      }
      expect(lit, greaterThan(5000));
      printOnFailure('average ${total / lit}, clearly different ${visible / lit}');
      expect(total / lit, lessThan(12));
      expect(visible / lit, lessThan(0.02));
      await tester.pumpWidget(const SizedBox());
    });
  }

  testWidgets('cues with the same text share shapes and only move or change colour', (tester) async {
    cues.value = [
      for (var i = 0; i < 100; i++)
        _cue(i, span: _text(transforms: const [WebosAssTransform(t1: 0, t2: 5000, primaryRgb: _red, alpha1: 0)])),
    ];
    final before = WebosAssTextBlock.debugPictureRecordCount;
    await pump(tester);
    final first = await pixels(tester);
    final shapes = WebosAssTextBlock.debugPictureRecordCount - before;
    expect(shapes, inInclusiveRange(1, 3));
    for (var ms = 1040; ms <= 3000; ms += 40) {
      WebosSubtitleClock.instance.notifySeek(ms);
      await tester.pump(const Duration(milliseconds: 40));
    }
    expect(WebosAssTextBlock.debugPictureRecordCount - before, shapes);
    expect(await pixels(tester), isNot(first));
    await tester.pumpWidget(const SizedBox());
  });

  test('the size factor comes from the Windows metrics, else from hhea', () {
    Uint8List font({required bool withOs2}) {
      final data = ByteData(300)..setUint16(4, withOs2 ? 3 : 2);
      void table(int i, int tag, int offset) => data
        ..setUint32(12 + i * 16, tag)
        ..setUint32(12 + i * 16 + 8, offset);
      table(0, 0x68656164, 100);
      table(1, 0x68686561, 160);
      if (withOs2) table(2, 0x4F532F32, 200);
      data
        ..setUint16(118, 1000)
        ..setInt16(164, 900)
        ..setInt16(166, -350)
        ..setUint16(274, 1200)
        ..setUint16(276, 400);
      return data.buffer.asUint8List();
    }

    expect(WebosMkvSubtitleExtractor.readFontMetrics(font(withOs2: true)), (em: 0.625, baseline: 0.75));
    expect(WebosMkvSubtitleExtractor.readFontMetrics(font(withOs2: false)), (em: 0.8, baseline: 0.72));
    expect(WebosMkvSubtitleExtractor.readFontMetrics(Uint8List(5)), isNull);
  });

  testWidgets('a font from the video uses its own size and a line as high as the ASS size', (tester) async {
    WebosMkvSubtitleExtractor.debugSetFontMetrics('Embedded', (em: 0.625, baseline: 0.75));
    addTearDown(() => WebosMkvSubtitleExtractor.debugSetFontMetrics('Embedded', null));
    cues.value = [
      _cue(0, span: const WebosAssSpan(text: 'a', fontSize: 100, fontName: 'Embedded')),
      _cue(1, span: const WebosAssSpan(text: 'b', fontSize: 100, fontName: 'Other')),
    ];
    await pump(tester);
    final blocks = tester.widgetList<WebosAssTextBlock>(find.byType(WebosAssTextBlock)).toList();
    expect([for (final b in blocks) b.spans.single.fontSize], [62.5, 80.0]);
    expect([for (final b in blocks) b.spans.single.fontWeight], [FontWeight.w400, FontWeight.w600]);
    expect(tester.getSize(find.byType(WebosAssTextBlock).first).height, closeTo(100, 1));
    await tester.pumpWidget(const SizedBox());
  });

  test('end times match a search through all cues', () {
    final random = math.Random(7);
    final all = [
      for (var i = 0; i < 400; i++)
        () {
          final start = random.nextInt(3000);
          return WebosSubtitleCue(
            startMs: start,
            endMs: start + random.nextInt(400),
            text: '',
            layer: random.nextInt(2),
            alignment: 5 + random.nextInt(2),
          );
        }(),
    ];
    expect(computeWebosEffectiveEndMs(all), [
      for (final c in all)
        all
                .where(
                  (n) =>
                      n.layer == c.layer &&
                      n.alignment == c.alignment &&
                      n.startMs > c.startMs &&
                      n.startMs >= c.endMs - 12 &&
                      n.startMs <= c.endMs + 18,
                )
                .map((n) => n.startMs)
                .fold<int?>(null, (a, b) => a == null || b < a ? b : a) ??
            c.endMs,
    ]);
  });
}
