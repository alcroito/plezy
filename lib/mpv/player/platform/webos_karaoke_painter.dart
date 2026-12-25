part of 'webos_subtitle_engine.dart';

/// One part of a cue (outline, shadow or fill of one span), drawn once in white and tinted per frame.
class _KaraokeMask {
  _KaraokeMask(this.span, this.kind, this.bounds, this.ratio, this._draw);

  static const shadow = 0;
  static const stroke = 1;
  static const fill = 2;

  final int span;
  final int kind;
  final Rect bounds;
  final double ratio;
  final void Function(Canvas) _draw;
  ui.Image? _image;

  int get bytes => _image == null ? 0 : _image!.width * _image!.height * 4;

  /// Drawn only when first visible; many outlines and shadows never are.
  ui.Image image() {
    final existing = _image;
    if (existing != null) return existing;
    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder)
      ..scale(ratio)
      ..translate(-bounds.left, -bounds.top);
    _draw(canvas);
    final picture = recorder.endRecording();
    final image = picture.toImageSync(
      math.max(1, (bounds.width * ratio).ceil()),
      math.max(1, (bounds.height * ratio).ceil()),
    );
    picture.dispose();
    _KaraokeShapes.totalBytes += image.width * image.height * 4;
    return _image = image;
  }

  void dispose() {
    _KaraokeShapes.totalBytes -= bytes;
    _image?.dispose();
    _image = null;
  }
}

class _KaraokeShape {
  _KaraokeShape(this.size, this.masks);

  final Size size;
  final List<_KaraokeMask> masks;
  int lastUsedMs = 0;
  bool disposed = false;
}

class _KaraokeShapeKey {
  _KaraokeShapeKey(this.parts) : hashCode = Object.hashAll(parts);

  final List<Object?> parts;

  @override
  final int hashCode;

  @override
  bool operator ==(Object other) => other is _KaraokeShapeKey && listEquals(parts, other.parts);
}

/// Shapes shared by all cues; karaoke repeats the same syllables in hundreds of lines.
class _KaraokeShapes {
  static const _maxBytes = 48 << 20;
  static int totalBytes = 0;

  final Map<_KaraokeShapeKey, _KaraokeShape> _shapes = {};
  final Stopwatch _clock = Stopwatch()..start();

  int get length => _shapes.length;

  _KaraokeShape obtain(_KaraokeShapeKey key, _KaraokeShape Function() create) =>
      touch(_shapes.putIfAbsent(key, create));

  _KaraokeShape touch(_KaraokeShape shape) => shape..lastUsedMs = _clock.elapsedMilliseconds;

  /// Shapes used within the last two seconds stay, as they are probably on screen.
  void trim() {
    if (totalBytes <= _maxBytes) return;
    final now = _clock.elapsedMilliseconds;
    final old = _shapes.entries.where((e) => now - e.value.lastUsedMs > 2000).toList()
      ..sort((a, b) => a.value.lastUsedMs.compareTo(b.value.lastUsedMs));
    for (final e in old) {
      if (totalBytes <= _maxBytes) break;
      _drop(e.value);
      _shapes.remove(e.key);
    }
  }

  void _drop(_KaraokeShape shape) {
    shape.disposed = true;
    for (final m in shape.masks) {
      m.dispose();
    }
  }

  void clear() {
    _shapes.values.forEach(_drop);
    _shapes.clear();
  }
}

class _KaraokeEntry {
  _KaraokeEntry(this.cue)
    : drawing = _WebosSubtitleOverlayState._drawingOf(cue),
      supported = _isSupported(cue) {
    animatesShape = cue.spans.any(
      (s) => s.transforms.any(
        (t) =>
            t.fontSize != null ||
            t.letterSpacing != null ||
            t.outlineX != null ||
            t.outlineY != null ||
            t.blur != null ||
            (drawing != null && (t.scaleX != null || t.scaleY != null)),
      ),
    );
    var scale = math.max(cue.scaleX.abs(), cue.scaleY.abs());
    if (cue.hasLargeAnimatedScale) scale = 2.0;
    ratio = drawing == null && scale > 1.25 ? 2.0 : 1.0;
  }

  static bool _isSupported(WebosSubtitleCue cue) {
    if (!cue.isAss || cue.isPgs || cue.spans.isEmpty || cue.spans.length > 12) return false;
    if (cue.style?.borderStyle == 3 || cue.spans.any((s) => s.borderStyle == 3)) return false;
    final hasMove = cue.moveX1 != null && cue.moveY1 != null && cue.moveX2 != null && cue.moveY2 != null;
    return hasMove || (cue.posX != null && cue.posY != null) || cue.hasVectorDrawing;
  }

  final WebosSubtitleCue cue;
  final WebosAssSpan? drawing;
  final bool supported;
  late final bool animatesShape;
  late final double ratio;
  List<double>? params;
  _KaraokeShape? shape;
  Path? clipPath;
}

/// Draws all karaoke cues of a scene onto one canvas. One widget, fade layer and image per cue took up
/// to 0.8 s per frame on the TV with 300 cues; here a frame only places and tints finished shapes.
class _KaraokeRenderer {
  _KaraokeRenderer(this._overlay);

  final _WebosSubtitleOverlayState _overlay;
  final _KaraokeShapes shapes = _KaraokeShapes();
  final Map<WebosSubtitleCue, _KaraokeEntry> _entries = Map.identity();
  final Paint _paint = Paint()..filterQuality = FilterQuality.low;
  Size _screen = Size.zero;
  int _fontGeneration = 0;
  int worstPaintMs = 0;

  void dispose() {
    _entries.clear();
    shapes.clear();
  }

  void configure(Size screen) {
    final fontGeneration = WebosMkvSubtitleExtractor.fontGeneration.value;
    if (screen == _screen && fontGeneration == _fontGeneration) return;
    _screen = screen;
    _fontGeneration = fontGeneration;
    dispose();
  }

  void retain(List<WebosSubtitleCue> cues) {
    if (_entries.isEmpty) return;
    final keep = Set<WebosSubtitleCue>.identity()..addAll(cues);
    _entries.removeWhere((cue, _) => !keep.contains(cue));
    shapes.trim();
  }

  bool supports(WebosSubtitleCue cue) => _entry(cue).supported;

  _KaraokeEntry _entry(WebosSubtitleCue cue) => _entries[cue] ??= _KaraokeEntry(cue);

  /// Draws shapes of cues that start soon, so that a verse does not have to draw all of them at once.
  void prepare(List<WebosSubtitleCue> cues, int nowMs) {
    if (_screen.isEmpty) return;
    final spent = Stopwatch()..start();
    for (final cue in cues) {
      if (cue.startMs <= nowMs || cue.startMs > nowMs + 2500) continue;
      final entry = _entry(cue);
      if (!entry.supported || (entry.shape != null && !entry.shape!.disposed)) continue;
      for (final mask in _shapeOf(entry, 0).masks) {
        if (_canShow(cue.spans, entry, mask)) mask.image();
      }
      if (spent.elapsedMilliseconds >= 6) return;
    }
  }

  static bool _canShow(List<WebosAssSpan> spans, _KaraokeEntry entry, _KaraokeMask mask) {
    final span = entry.drawing ?? spans[mask.span];
    if (_baseColor(entry, span, mask.kind).a > 0) return true;
    return span.transforms.any((t) => (_pickAlpha(mask.kind)(t) ?? 0) > 0);
  }

  void paint(Canvas canvas, List<WebosSubtitleCue> cues) {
    final spent = Stopwatch()..start();
    for (final cue in cues) {
      _paintCue(canvas, _entry(cue), _overlay._resolveCurrentElapsedMsForCue(cue));
    }
    worstPaintMs = math.max(worstPaintMs, spent.elapsedMilliseconds);
  }

  void _paintCue(Canvas canvas, _KaraokeEntry entry, int elapsedMs) {
    final cue = entry.cue;
    final fade = _WebosSubtitleOverlayState._evalFadeMultiplier(cue, elapsedMs).clamp(0.0, 1.0);
    if (fade <= 0.0) return;
    final shape = _shapeOf(entry, elapsedMs);
    final totalMs = (cue.endMs - cue.startMs).clamp(1, 3600000);

    var began = false;
    for (final mask in shape.masks) {
      final span = entry.drawing ?? cue.spans[mask.span];
      final base = _baseColor(entry, span, mask.kind);
      final color = span.transforms.isEmpty
          ? base
          : _WebosSubtitleOverlayState._evalTransformedColor(
              base,
              span.transforms,
              elapsedMs,
              totalMs,
              _pickRgb(mask.kind),
              _pickAlpha(mask.kind),
            );
      final alpha = color.a * fade;
      if (alpha < 0.002) continue;
      if (!began) {
        began = true;
        canvas.save();
        _place(canvas, entry, shape, elapsedMs, totalMs);
      }
      final image = mask.image();
      _paint.colorFilter = ColorFilter.mode(color.withValues(alpha: alpha), BlendMode.srcIn);
      canvas.drawImageRect(
        image,
        Rect.fromLTWH(0, 0, mask.bounds.width * mask.ratio, mask.bounds.height * mask.ratio),
        mask.bounds,
        _paint,
      );
    }
    if (began) canvas.restore();
  }

  void _place(Canvas canvas, _KaraokeEntry entry, _KaraokeShape shape, int elapsedMs, int totalMs) {
    final cue = entry.cue;
    final clip = cue.clip;
    if (clip?.vectorPath != null) {
      canvas.clipPath(
        entry.clipPath ??= _WebosSubtitleOverlayState._screenVectorClip(
          clip!,
          cue,
          _screen.width,
          _screen.height,
        ).getClip(_screen),
      );
    } else if (clip != null || cue.cueTransforms.any((t) => t.clipRect != null)) {
      final (rect, inverse) = _WebosSubtitleOverlayState._screenRectClip(cue, _screen.width, _screen.height, elapsedMs);
      canvas.clipRect(rect, clipOp: inverse ? ui.ClipOp.difference : ui.ClipOp.intersect);
    }

    var size = shape.size;
    var stretchX = 1.0;
    var stretchY = 1.0;
    final drawing = entry.drawing;
    if (drawing != null && entry.animatesShape) {
      // The shape was drawn at a rounded scale.
      final (x, y) = _drawingScale(entry, drawing, elapsedMs, totalMs);
      final drawn = entry.params!;
      stretchX = x / drawn[0];
      stretchY = y / drawn[1];
      size = Size(size.width * stretchX, size.height * stretchY);
    }

    final position = _WebosSubtitleOverlayState._screenPosition(cue, _screen.width, _screen.height, elapsedMs);
    final anchor = _WebosSubtitleOverlayState._anchorTranslationFor(cue.alignment, isAssPositioned: true);
    canvas.translate(position.dx + anchor.dx * size.width, position.dy + anchor.dy * size.height);

    final matrix = drawing != null
        ? _WebosSubtitleOverlayState._vectorMatrix(cue, drawing.transforms, elapsedMs)
        : _WebosSubtitleOverlayState._cueMatrix(cue, elapsedMs);
    if (matrix != null) {
      final origin = _WebosSubtitleOverlayState._flutterAlignmentFor(cue.alignment).alongSize(size);
      canvas
        ..translate(origin.dx, origin.dy)
        ..transform(matrix.storage)
        ..translate(-origin.dx, -origin.dy);
    }
    if (stretchX != 1.0 || stretchY != 1.0) canvas.scale(stretchX, stretchY);
  }

  static Color _baseColor(_KaraokeEntry entry, WebosAssSpan span, int kind) {
    final style = entry.cue.style;
    return switch (kind) {
      _KaraokeMask.fill => span.primaryColor ?? style?.primaryColor ?? Colors.white,
      _KaraokeMask.stroke => span.outlineColor ?? style?.outlineColor ?? Colors.black,
      _ =>
        span.shadowColor ??
            style?.shadowColor ??
            (entry.drawing != null ? Colors.transparent : const Color(0xAA000000)),
    };
  }

  static Color? Function(WebosAssTransform) _pickRgb(int kind) => switch (kind) {
    _KaraokeMask.fill => _fillRgb,
    _KaraokeMask.stroke => _strokeRgb,
    _ => _shadowRgb,
  };
  static int? Function(WebosAssTransform) _pickAlpha(int kind) => switch (kind) {
    _KaraokeMask.fill => _fillAlpha,
    _KaraokeMask.stroke => _strokeAlpha,
    _ => _shadowAlpha,
  };
  static Color? _fillRgb(WebosAssTransform t) => t.primaryRgb;
  static Color? _strokeRgb(WebosAssTransform t) => t.outlineRgb;
  static Color? _shadowRgb(WebosAssTransform t) => t.shadowRgb;
  static int? _fillAlpha(WebosAssTransform t) => t.alpha1;
  static int? _strokeAlpha(WebosAssTransform t) => t.alpha3;
  static int? _shadowAlpha(WebosAssTransform t) => t.alpha4;

  static (double, double) _drawingScale(_KaraokeEntry entry, WebosAssSpan drawing, int elapsedMs, int totalMs) {
    double at(double base, double? Function(WebosAssTransform) pick) => math.max(
      0.001,
      _WebosSubtitleOverlayState._evalTransformedDouble(base, drawing.transforms, elapsedMs, totalMs, pick),
    );
    return (
      at(drawing.scaleX ?? entry.cue.scaleX, (t) => t.scaleX),
      at(drawing.scaleY ?? entry.cue.scaleY, (t) => t.scaleY),
    );
  }

  /// Animated sizes are rounded, so an effect needs a few shapes instead of a new one per frame.
  static double _round(double value, double step) => (value / step).round() * step;

  List<double> _shapeParams(_KaraokeEntry entry, int elapsedMs) {
    final cue = entry.cue;
    final totalMs = (cue.endMs - cue.startMs).clamp(1, 3600000);
    final style = cue.style;
    final drawing = entry.drawing;
    final params = <double>[];
    if (drawing != null) {
      final (x, y) = _drawingScale(entry, drawing, elapsedMs, totalMs);
      final animated = entry.animatesShape;
      params
        ..add(animated ? math.max(0.125, _round(x, 0.125)) : x)
        ..add(animated ? math.max(0.125, _round(y, 0.125)) : y);
    }
    for (final span in drawing != null ? [drawing] : cue.spans) {
      double at(double base, double step, double? Function(WebosAssTransform) pick) {
        if (!span.transforms.any((t) => pick(t) != null)) return base;
        return _round(
          _WebosSubtitleOverlayState._evalTransformedDouble(base, span.transforms, elapsedMs, totalMs, pick),
          step,
        );
      }

      final outline = drawing != null ? 0.0 : 2.0;
      params
        ..add(at(span.fontSize ?? style?.fontSize ?? 48.0, 2.0, (t) => t.fontSize))
        ..add(at(span.spacing ?? style?.spacing ?? 0.0, 0.5, (t) => t.letterSpacing))
        ..add(at(span.outlineX ?? style?.outline ?? outline, 0.5, (t) => t.outlineX))
        ..add(at(span.outlineY ?? style?.outline ?? outline, 0.5, (t) => t.outlineY))
        ..add(at(span.blur ?? 0.0, 1.0, (t) => t.blur));
    }
    return params;
  }

  _KaraokeShape _shapeOf(_KaraokeEntry entry, int elapsedMs) {
    final current = entry.shape;
    if (current != null && !current.disposed) {
      if (!entry.animatesShape) return shapes.touch(current);
      final params = _shapeParams(entry, elapsedMs);
      if (listEquals(params, entry.params)) return shapes.touch(current);
      entry.params = params;
    } else {
      entry.params = _shapeParams(entry, elapsedMs);
    }
    final drawing = entry.drawing;
    return entry.shape = drawing != null ? _drawingShape(entry, drawing) : _textShape(entry);
  }

  /// The cue with [params] fixed, everything opaque white and no animation.
  WebosSubtitleCue _plainCue(_KaraokeEntry entry) {
    final cue = entry.cue;
    final params = entry.params!;
    final drawing = entry.drawing;
    var i = drawing != null ? 2 : 0;
    final spans = <WebosAssSpan>[];
    for (final s in drawing != null ? [drawing] : cue.spans) {
      spans.add(
        WebosAssSpan(
          text: s.text,
          fontName: s.fontName,
          fontSize: params[i],
          spacing: params[i + 1],
          outlineX: params[i + 2],
          outlineY: params[i + 3],
          blur: params[i + 4],
          primaryColor: Colors.white,
          outlineColor: Colors.white,
          shadowColor: Colors.white,
          shadowX: s.shadowX,
          shadowY: s.shadowY,
          scaleX: drawing != null ? params[0] : null,
          scaleY: drawing != null ? params[1] : null,
          bold: s.bold,
          italic: s.italic,
          underline: s.underline,
          strikeOut: s.strikeOut,
          drawingScale: s.drawingScale,
          compiledVectorPath: s.compiledVectorPath,
        ),
      );
      i += 5;
    }
    return WebosSubtitleCue(
      startMs: cue.startMs,
      endMs: cue.endMs,
      text: cue.text,
      spans: spans,
      isAss: true,
      style: cue.style,
      alignment: cue.alignment,
      posX: cue.posX,
      posY: cue.posY,
      moveX1: cue.moveX1,
      playResX: cue.playResX,
      playResY: cue.playResY,
    );
  }

  // Blurred shapes lose nothing visible at half size.
  static double _ratioFor(Rect bounds, double sigma, double ratio) {
    final wanted = sigma >= 2.0 ? ratio * 0.5 : ratio;
    return math.min(wanted, math.sqrt(4e6 / math.max(1.0, bounds.width * bounds.height)));
  }

  _KaraokeShape _textShape(_KaraokeEntry entry) {
    final block =
        _overlay._buildCueTextStack(
              _plainCue(entry),
              _overlay.widget.styleConfig.value,
              _screen.width,
              _screen.height,
              0,
            )
            as WebosAssTextBlock;
    final spans = block.spans;
    final key = _KaraokeShapeKey([
      ...spans,
      block.textAlign,
      block.strutStyle,
      block.baseline,
      block.maxAnisoExtraX,
      block.maxAnisoExtraY,
      entry.ratio,
    ]);
    return shapes.obtain(key, () {
      _RenderAssTextBlock only(int span, int kind) => _RenderAssTextBlock(
        spans: [
          for (final (i, s) in spans.indexed)
            s._tinted(
              fill: i == span && kind == _KaraokeMask.fill,
              stroke: i == span && kind == _KaraokeMask.stroke,
              shadow: i == span && kind == _KaraokeMask.shadow,
            ),
        ],
        textAlign: block.textAlign,
        textDirection: block.textDirection,
        strutStyle: block.strutStyle,
        baseline: block.baseline,
        hasAnyStroke: kind == _KaraokeMask.stroke,
        maxAnisoExtraX: block.maxAnisoExtraX,
        maxAnisoExtraY: block.maxAnisoExtraY,
        anisoBaseStrokeWidth: block.anisoBaseStrokeWidth,
        maxStrokeWidth: block.maxStrokeWidth,
        useCollapsedAnisoBlur: block.useCollapsedAnisoBlur,
        collapsedBlurSigma: block.collapsedBlurSigma,
        collapsedOutlineAlpha: 255,
      )..layout(const BoxConstraints());

      final measured = only(0, _KaraokeMask.fill);
      final size = measured.size;
      measured.dispose();

      _KaraokeMask mask(int span, int kind) {
        final s = spans[span];
        // Decorative fonts draw beyond their line box.
        var pad = s.fontSize * 0.5 + 2.0;
        var sigma = 0.0;
        if (kind == _KaraokeMask.stroke) {
          sigma = s.blurSigma;
          pad += s.strokeWidth + math.max(block.maxAnisoExtraX, block.maxAnisoExtraY) + sigma * 3.0;
        } else if (kind == _KaraokeMask.shadow) {
          sigma = Shadow.convertRadiusToSigma(s.shadowBlurRadius);
          pad += s.shadowOffset!.distance + sigma * 3.0;
        }
        final bounds = (Offset.zero & size).inflate(pad.ceilToDouble());
        return _KaraokeMask(span, kind, bounds, _ratioFor(bounds, sigma, entry.ratio), (canvas) {
          final render = only(span, kind);
          canvas.drawPicture(render._ensurePicture());
          render.dispose();
        });
      }

      return _KaraokeShape(size, [
        for (final (i, s) in spans.indexed)
          if (s.strokeWidth > 0.1) mask(i, _KaraokeMask.stroke),
        for (final (i, s) in spans.indexed) ...[
          if (s.shadowOffset != null) mask(i, _KaraokeMask.shadow),
          mask(i, _KaraokeMask.fill),
        ],
      ]);
    });
  }

  _KaraokeShape _drawingShape(_KaraokeEntry entry, WebosAssSpan drawing) {
    final plain = _plainCue(entry);
    final style = entry.cue.style;
    final key = _KaraokeShapeKey([
      drawing.text,
      drawing.compiledVectorPath!.width,
      drawing.compiledVectorPath!.height,
      drawing.drawingScale,
      entry.cue.playResX,
      entry.cue.playResY,
      drawing.shadowX ?? style?.shadow,
      drawing.shadowY ?? style?.shadow,
      ...entry.params!,
    ]);
    return shapes.obtain(key, () {
      final widget =
          _overlay._buildVectorDrawingWidget(plain, plain.spans.single, _screen.width, _screen.height, 0)!
              as CustomPaint;
      final all = widget.painter! as _AssVectorDrawingPainter;
      _KaraokeMask mask(int kind) {
        final pad =
            2.0 +
            all.strokeWidth +
            all.blurSigma * 3.0 +
            (kind == _KaraokeMask.shadow ? all.shadowOffset.distance : 0.0);
        final bounds = (Offset.zero & widget.size).inflate(pad.ceilToDouble());
        final sharp = kind == _KaraokeMask.fill && all.strokeWidth > 0.05;
        Color only(int k) => k == kind ? Colors.white : Colors.transparent;
        return _KaraokeMask(0, kind, bounds, _ratioFor(bounds, sharp ? 0.0 : all.blurSigma, 1.0), (canvas) {
          _AssVectorDrawingPainter(
            path: all.path,
            fillColor: only(_KaraokeMask.fill),
            outlineColor: only(_KaraokeMask.stroke),
            shadowColor: only(_KaraokeMask.shadow),
            strokeWidth: all.strokeWidth,
            blurSigma: all.blurSigma,
            shadowOffset: all.shadowOffset,
          ).paint(canvas, widget.size);
        });
      }

      return _KaraokeShape(widget.size, [
        if (all.shadowOffset != Offset.zero) mask(_KaraokeMask.shadow),
        if (all.strokeWidth > 0) mask(_KaraokeMask.stroke),
        mask(_KaraokeMask.fill),
      ]);
    });
  }
}

class _KaraokePainter extends CustomPainter {
  _KaraokePainter(this.renderer, this.cues, {required super.repaint});

  final _KaraokeRenderer renderer;
  final List<WebosSubtitleCue> cues;

  @override
  void paint(Canvas canvas, Size size) => renderer.paint(canvas, cues);

  @override
  bool shouldRepaint(_KaraokePainter oldDelegate) => true;
}
