import 'package:altranscribe/app/l10n/strings.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('every text is there in Chinese and English, with the same blanks', () {
    final blank = RegExp(r'\{\w+\}');
    for (final MapEntry(:key, :value) in strings.entries) {
      expect(value, hasLength(2), reason: key);
      expect(
        value.every((text) => text.trim().isNotEmpty),
        isTrue,
        reason: key,
      );
      Set<String> blanks(String text) =>
          blank.allMatches(text).map((match) => match[0]!).toSet();
      expect(blanks(value[0]), blanks(value[1]), reason: key);
    }
  });
}
