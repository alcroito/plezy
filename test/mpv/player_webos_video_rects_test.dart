import 'dart:ui';

import 'package:flutter_test/flutter_test.dart';
import 'package:plezy/mpv/player/platform/player_webos.dart';

void main() {
  const view = Rect.fromLTWH(0, 0, 2880, 1620);
  const scope = Size(1920, 804);
  const wide = Size(1920, 1080);

  ({Rect? src, Rect dst}) rects(Size video, int fit, double zoom, {bool crop = true}) =>
      PlayerWebos.videoRects(video, view, fit, zoom, cropSource: crop);

  test('16:9 video fills the view in every mode', () {
    for (final fit in [0, 1, 2]) {
      final r = rects(wide, fit, 1.0);
      expect(r.src, isNull);
      expect(r.dst, view);
    }
  });

  test('contain letterboxes a 2.39:1 video', () {
    final r = rects(scope, 0, 1.0);
    expect(r.src, isNull);
    expect(r.dst.width, 2880);
    expect(r.dst.height, closeTo(1206, 1));
    expect(r.dst.center, view.center);
  });

  test('cover crops the sides of a 2.39:1 video', () {
    final r = rects(scope, 1, 1.0);
    expect(r.dst, view);
    expect(r.src!.height, closeTo(804, 0.5));
    expect(r.src!.width, closeTo(804 * 16 / 9, 1));
    expect(r.src!.center.dx, closeTo(960, 0.5));
  });

  test('cover without source crop enlarges the destination', () {
    final r = rects(scope, 1, 1.0, crop: false);
    expect(r.src, isNull);
    expect(r.dst.height, 1620);
    expect(r.dst.width, closeTo(1620 * 1920 / 804, 1));
    expect(r.dst.center.dx, closeTo(1440, 0.001));
    expect(r.dst.center.dy, closeTo(810, 0.001));
  });

  test('stretch fills the view with the whole frame', () {
    final r = rects(scope, 2, 1.0);
    expect(r.src, isNull);
    expect(r.dst, view);
  });

  test('zoom above 1 crops the centre of a 16:9 video', () {
    final r = rects(wide, 0, 2.0);
    expect(r.dst, view);
    expect(r.src, const Rect.fromLTWH(480, 270, 960, 540));
  });

  test('zoom below 1 shrinks the destination', () {
    final r = rects(wide, 0, 0.5);
    expect(r.src, isNull);
    expect(r.dst, const Rect.fromLTWH(720, 405, 1440, 810));
  });

  test('unknown video size keeps the view', () {
    final r = rects(Size.zero, 0, 1.0);
    expect(r.src, isNull);
    expect(r.dst, view);
  });
}
