final _ends = RegExp(
  r'''[。！？!?]+[”’"）)\]」』》】]*|\.+[”’"）)\]」』》】]*(?=\s|$)|\n+''',
);
final _abbreviation = RegExp(
  r'(?:\b(?:Mr|Mrs|Ms|Dr|Prof|Sr|Jr|St|vs|e\.g|i\.e)|\b[A-Z])$',
  caseSensitive: false,
);

/// End offsets of complete sentences, without inventing breaks inside
/// decimals, URLs or abbreviations. A streaming reader can resume scanning
/// at a new delta and still inspect the word immediately before the dot.
Iterable<int> sentenceEnds(String text, {int from = 0}) sync* {
  var start = 0;
  for (final end in _ends.allMatches(text, from)) {
    if (end[0]!.startsWith('.') &&
        end.end < text.length &&
        _abbreviation.hasMatch(text.substring(start, end.start))) {
      continue;
    }
    yield end.end;
    start = end.end;
  }
}

final _terminal = RegExp(r'''[.!?。！？…]["'”’」』）)\]》】]*\s*$''');

/// An abbreviation ending at a packet boundary may still have a suffix.
bool endsLiveSentence(String text) {
  final end = _terminal.firstMatch(text);
  return end != null &&
      (!end[0]!.startsWith('.') ||
          !_abbreviation.hasMatch(text.substring(0, end.start)));
}
