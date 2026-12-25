import 'package:flutter_test/flutter_test.dart';
import 'package:plezy/mpv/player/platform/webos_subtitle_engine.dart';

void main() {
  final registry = WebosDirectStreamFallbackRegistry.instance;

  setUp(registry.clearUnseekable);

  void markActive(String key) {
    registry.registerActiveSession(
      ratingKey: key,
      rawMkvUrl: null,
      headers: null,
      buildDirectStreamUrl: (_, _) async => null,
    );
    registry.markActiveSessionUnseekable();
  }

  test('marks the active item unseekable', () {
    markActive('100');
    expect(registry.isKnownUnseekable('100'), isTrue);
    expect(registry.isKnownUnseekable('200'), isFalse);
    expect(registry.unseekableCount, 1);
  });

  test('clearing one item leaves the others marked', () {
    markActive('100');
    markActive('200');
    expect(registry.clearUnseekableItem('100'), isTrue);
    expect(registry.clearUnseekableItem('100'), isFalse);
    expect(registry.isKnownUnseekable('100'), isFalse);
    expect(registry.isKnownUnseekable('200'), isTrue);
  });

  test('clearing lets every marked item try direct play again', () {
    markActive('100');
    markActive('200');
    expect(registry.clearUnseekable(), 2);
    expect(registry.isKnownUnseekable('100'), isFalse);
    expect(registry.isKnownUnseekable('200'), isFalse);
    expect(registry.unseekableCount, 0);
  });
}
