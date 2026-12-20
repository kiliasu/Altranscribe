import 'dart:math';

/// A cue ID remains stable while the interpreter appends or corrects text.
typedef GeminiCue = ({
  String id,
  int start,
  int end,
  String input,
  String output,
  bool finalized,
  bool confirmed,
  bool review,
});

class _Speech {
  _Speech(this.number, this.start, this.end, this.text);
  final int number, start;
  int end;
  String text;
}

class _Rendering {
  _Rendering(this.observed, this.text);
  // Latest source visible on arrival. An output can also precede its input.
  final int observed;
  String text;
  bool ended = false;
}

/// Gemini sends two independent transcriptions without a shared phrase ID.
/// Keep the source clock and the output stream separate. Only the editable
/// suffix is held here. A committed prefix can no longer absorb new speech.
class GeminiTranscript {
  GeminiTranscript(this.emit);
  final void Function(GeminiCue) emit;

  final _speech = <_Speech>[];
  final _renderings = <_Rendering>[];
  // Reading breaks in the unresolved suffix. Source ranges stay fixed
  // while the output boundary can be revised on the same record IDs.
  final _pages = <(int, int)>[];
  int get _shownSources => _pages.lastOrNull?.$1 ?? 0;
  int get _shownOutputs => _pages.lastOrNull?.$2 ?? 0;
  GeminiCue? _closed;
  int _row = 0, _sequence = 0;
  int _now = 0, _first = -1, _voiceEnd = -1, _resumed = -1, _quiet = 0;
  int _inputAt = -1, _textAt = -1;
  bool _interim = false, _inPause = false, _continuing = false;
  bool _afterBackground = false;

  bool get hasText =>
      _closed != null || _speech.isNotEmpty || _renderings.isNotEmpty;
  bool get _paired => _speech.isNotEmpty && _renderings.isNotEmpty;
  bool get _atClosed =>
      _closed != null && _speech.isEmpty && _renderings.isEmpty && !_interim;
  bool get _settled => _now - _textAt >= 1000;
  bool get _ack => _renderings.lastOrNull?.ended == true;
  bool get confirmed => _atClosed
      ? _closed!.confirmed
      : _paired && !_interim && !needsReview && _ack;
  bool get needsReview => _atClosed ? _closed!.review : _speech.length > 1;
  bool get speechResumed => _resumed >= 0;
  bool get missingText {
    if (_interim || _speech.isEmpty != _renderings.isEmpty) return true;
    if (!_paired) return false;
    if (_renderings.last.observed < _speech.last.number) return true;
    // Also inspect unpunctuated text. The last possible partition must
    // never expose an unanswered source after the socket has been closed.
    final range = _referenceRange();
    return range != null && range.$2 < _speech.length - 1;
  }

  bool get canStartWithOutput =>
      _atClosed ||
      (_paired && !missingText && !needsReview && (_settled || _ack));

  static final _stop = RegExp(r'''[.!?。！？…][\s"'”’」』）)\]]*$''');
  static final _firstStop = RegExp(r'''(?:[!?。！？…]+|\.+(?!\d))["'”’」』）)\]]*''');
  static final _word = RegExp(r'[\p{L}\p{N}]', unicode: true);

  // Literal references such as a flight number or a room code can survive
  // translation. Require the full reference and a unique occurrence among
  // pending sources. Repeated or conflicting references cannot split a cue.
  static final _token = RegExp(r'[A-Za-z0-9]+(?:[-:./][A-Za-z0-9]+)*');
  static final _digit = RegExp('[0-9]');
  static Set<String> _references(String value) => {
    for (final match in _token.allMatches(value))
      if (match[0]!.length >= 2 && _digit.hasMatch(match[0]!))
        match[0]!.toLowerCase(),
  };

  void audio(
    int start,
    int end, {
    required bool audible,
    required int quietMs,
  }) {
    _now = end;
    if (audible) {
      if (_first < 0 || (_speech.isEmpty && _quiet >= 30000)) _first = start;
      if ((_quiet >= 300 || _afterBackground) &&
          _speech.isNotEmpty &&
          _resumed < 0) {
        _resumed = start;
      }
      _afterBackground = false;
      _voiceEnd = end;
    }
    if (_quiet < 300 && quietMs >= 300 && _resumed < 0 && _speech.isNotEmpty) {
      final last = _speech.last;
      last.end = max(last.end, _voiceEnd);
    }
    _quiet = quietMs;
    if (_quiet >= 1000) _closeInPause();
  }

  // A physical rest can finish a single bilingual passage even without a
  // receipt. Keep an unfinished target editable across the next source.
  void _closeInPause() {
    if (!_paired || missingText || _resumed >= 0) return;
    final ended = _stop.hasMatch(_renderings.last.text);
    if (_speech.length == 1) {
      if (_ack ||
          (_settled &&
              ((_stop.hasMatch(_speech.single.text) && ended) ||
                  _now - _speech.single.start >= 120000))) {
        _commitAll();
      }
      return;
    }
    // Only end a review window at a real rest in both streams. Either
    // output already existed before the overlap, or distinct output
    // turns caught up while the speaker was silent. Keep the group
    // uncertain. An isolated late reply must not shift every later cue.
    if (_renderings.length > 1 && (_ack || (_settled && ended))) {
      final first = _renderings.first;
      final previous = _renderings[_renderings.length - 2];
      if (first.observed == _speech.first.number ||
          (previous.ended && previous.observed == _speech.last.number)) {
        _commitAll();
      }
    }
  }

  // Distinct source utterances have recording-time edges. The 1 s of
  // silence inserted by Pause has zero duration on that clock.
  bool _newSpeech(String input) {
    if (_speech.isEmpty || !_word.hasMatch(input)) return false;
    if (_resumed >= 0) return true;
    return _voiceEnd > _inputAt &&
        (_stop.hasMatch(_speech.last.text) || _settled || _ack);
  }

  void _source(String input) {
    if (_speech.isEmpty || _newSpeech(input)) {
      if (_paired &&
          !missingText &&
          _speech.length == 1 &&
          (_ack ||
              (_stop.hasMatch(_speech.last.text) &&
                  _stop.hasMatch(_renderings.last.text)))) {
        _commitAll();
      } else if (_paired && _renderings.last.observed < _speech.last.number) {
        // No translation has even started for the newer source. The
        // preceding bilingual prefix was already present before it.
        _commitObservedPrefix();
      }
      final start = _resumed >= 0
          ? _resumed
          : _speech.isNotEmpty
          ? _speech.last.end
          : _first >= 0
          ? _first
          : _closed?.end ?? 0;
      _speech.add(_Speech(++_sequence, start, max(start, _voiceEnd), input));
      _resumed = -1;
    } else {
      final last = _speech.last;
      last.text += input;
      if (_word.hasMatch(input)) last.end = max(last.end, _voiceEnd);
    }
    _inputAt = _now;
    _interim = false;
  }

  void _commitObservedPrefix() {
    final count = _speech
        .where((s) => s.number <= _renderings.last.observed)
        .length;
    if (count > 0 && count < _speech.length) {
      _commit(count, _renderings.length);
    }
  }

  // Only use complete output units as potential separators. An output end
  // says nothing about *which* source was translated. A unique shared
  // reference can isolate a later passage without guessing the earlier split.
  (int, int)? _referenceRange() {
    if (_speech.length < 2 || _renderings.isEmpty) return null;
    final keys = _references(_renderings.last.text);
    if (keys.isEmpty) return null;
    final owners = <int>{};
    final bySource = [for (final s in _speech) _references(s.text)];
    for (final key in keys) {
      final matches = [
        for (var i = 0; i < bySource.length; i++)
          if (bySource[i].contains(key)) i,
      ];
      if (matches.length != 1) return null;
      owners.add(matches.single);
    }
    final first = owners.reduce(min), last = owners.reduce(max);
    if (first < _shownSources) return null;
    for (var i = first; i <= last; i++) {
      if (!owners.contains(i) || !keys.containsAll(bySource[i])) return null;
    }
    // An unmarked neighbour may be part of the same translation. Seeing
    // a reference proves inclusion, not exclusion. A distinct reference
    // on the outstanding side is required to infer missing text.
    if (bySource.skip(last + 1).any((keys) => keys.isEmpty)) return null;
    return (first, last);
  }

  void _resolveReferences() {
    final range = _referenceRange();
    if (range == null) return;
    final (first, last) = range;
    if (first > 0) {
      // A new source can split one translated word across packets.
      // A reference in its suffix cannot split that word or a joint reply.
      // Keep the whole passage, leaving a known missing side outstanding.
      final prior = _renderings.length < 2
          ? null
          : _renderings[_renderings.length - 2];
      if (prior == null || (!prior.ended && !_stop.hasMatch(prior.text))) {
        if (last < _speech.length - 1) {
          _commit(last + 1, _renderings.length, review: true);
        }
        return;
      }
      _commit(first, _renderings.length - 1, review: true);
    }
    _commit(
      last - first + 1,
      _renderings.length,
      review: first != last || _renderings.length > 1,
    );
  }

  // Never freeze a two-for-two guess: the first rendering may cover
  // both utterances, or it may still be one behind. Page at an observed
  // break, leaving a complete, editable suffix for the next reply.
  void _boundReview() {
    final start = _shownSources, from = _shownOutputs;
    if (_speech.length - start < 4 || _renderings.length - from < 3) return;
    final through = max(_speech[start + 1].number, _renderings[from].observed);
    final end = through - _speech.first.number + 1;
    if (end > _speech.length - 2) return;
    var to = from;
    while (to < _renderings.length && _renderings[to].observed <= through) {
      to++;
    }
    if (to == from || to >= _renderings.length - 1) return;
    emit(
      _cue(
        end,
        to,
        from: start,
        outputFrom: from,
        page: _pages.length,
        finalizing: true,
        review: true,
      ),
    );
    _pages.add((end, to));
  }

  // Project a *reading* boundary backwards when a later reference
  // narrows the possible range, or the output catches up during a
  // pause. Whole output turns can move; no page becomes confirmed.
  void _finishPages(int sources, int outputs) {
    var through = _speech[sources - 1].number;
    final upper = List<int>.filled(outputs, through);
    for (var i = outputs - 1; i >= 0; i--) {
      final unit = _renderings[i];
      if (i < outputs - 1 && (unit.ended || _stop.hasMatch(unit.text))) {
        through--;
      }
      upper[i] = through = min(through, unit.observed);
    }
    var start = 0, from = 0;
    final ends = [
      for (final (end, _) in _pages)
        if (end < sources) end,
      sources,
    ];
    for (var i = 0; i < ends.length; i++) {
      final end = ends[i];
      var to = from + 1;
      final spare = outputs - (ends.length - i - 1);
      while (to < spare && upper[to] <= _speech[end - 1].number) {
        to++;
      }
      _closed = _cue(
        end,
        to,
        from: start,
        outputFrom: from,
        finalizing: true,
        review: true,
      );
      emit(_closed!);
      _row++;
      start = end;
      from = to;
    }
    _pages.clear();
  }

  void _target(String delta) {
    final previous = _renderings.lastOrNull;
    final position = _speech.lastOrNull?.number ?? _sequence + 1;
    final newUnit =
        previous == null ||
        (_word.hasMatch(delta) &&
            (previous.ended ||
                _stop.hasMatch(previous.text) ||
                previous.observed != position));
    if (newUnit) {
      _renderings.add(_Rendering(position, delta));
    } else {
      previous.text += delta;
      previous.ended = false;
    }
  }

  void accept({
    required String? input,
    required String? output,
    required bool interim,
    required bool receipt,
    required bool continuation,
  }) {
    final hasInput = input?.trim().isNotEmpty == true;
    final hasOutput = output?.trim().isNotEmpty == true;
    if (!hasInput &&
        !hasOutput &&
        !interim &&
        !receipt &&
        input == null &&
        output == null) {
      return;
    }

    // Only an already bilingual cue and no new source can admit a late
    // suffix. A response after fresh speech may instead precede its source.
    if (!hasInput &&
        !interim &&
        ((_atClosed && continuation) ||
            (_closed != null &&
                _renderings.isEmpty &&
                !hasOutput &&
                receipt))) {
      final c = _closed!;
      _closed = (
        id: c.id,
        start: c.start,
        end: c.end,
        input: c.input,
        output: c.output + (output ?? ''),
        finalized: true,
        confirmed: !c.review && (receipt || (!hasOutput && c.confirmed)),
        review: c.review,
      );
      if (hasOutput) _first = -1;
      if (_closed != c) emit(_closed!);
      return;
    }

    // A provisional input can precede both the output and the final
    // source text. Seal the earlier pair before establishing that debt.
    if (!hasInput &&
        (interim || (hasOutput && !continuation)) &&
        canStartWithOutput &&
        _paired &&
        (_resumed >= 0 || (_ack && _voiceEnd > _inputAt))) {
      _commitAll();
    }
    if (hasInput) {
      _continuing =
          _inPause &&
          _newSpeech(input!) &&
          hasOutput &&
          !_firstStop.hasMatch(output!);
      _inPause = false;
      _source(input!);
    } else if (interim) {
      _interim = true;
    } else if (input != null && _speech.isNotEmpty) {
      _speech.last.text += input;
    }

    if (continuation && hasOutput && _resumed >= 0) {
      _resumed = -1;
      _afterBackground = true;
    }
    var fragment = output;
    if (_continuing &&
        _speech.length == 2 &&
        _renderings.length == 1 &&
        fragment != null) {
      // The same output was already streaming in the pause and crossed
      // the new input in one packet. Do not give its suffix to that input.
      final end = _firstStop.firstMatch(fragment)?.end;
      _renderings.single.text += fragment.substring(0, end);
      fragment = end == null ? null : fragment.substring(end);
      if (end != null) {
        _continuing = false;
        _renderings.single.ended = receipt && fragment!.trim().isEmpty;
        _commit(1, 1);
      }
    }
    if (fragment != null && fragment.trim().isNotEmpty) {
      _inPause =
          !hasInput &&
          (_quiet >= 1000 || continuation) &&
          _paired &&
          !_ack &&
          !_stop.hasMatch(_renderings.last.text);
      _target(fragment);
    } else if (fragment != null && _renderings.isNotEmpty) {
      _renderings.last.text += fragment;
    }
    if (hasInput || hasOutput || interim) _textAt = _now;
    if (_renderings.isNotEmpty && receipt) {
      _renderings.last.ended = true;
      // Do not consume the next output as a suffix of a generation
      // that explicitly ended, even without a punctuation delta.
      _inPause = _continuing = false;
      _commitObservedPrefix();
    }
    if (_renderings.isNotEmpty &&
        (_ack || _stop.hasMatch(_renderings.last.text))) {
      _resolveReferences();
    }
    _boundReview();
    if (_quiet >= 1000) _closeInPause();
    if (_speech.isNotEmpty || _renderings.isNotEmpty) _preview();
  }

  // A packet boundary can occur inside a word. Preserve the service's
  // spacing unless the preceding output actually ended.
  String _outputText(int from, int count) {
    final text = StringBuffer();
    for (var i = from; i < count; i++) {
      if (i > from) {
        final before = _renderings[i - 1];
        if ((before.ended || _stop.hasMatch(before.text)) &&
            !before.text.endsWith(' ') &&
            !_renderings[i].text.startsWith(' ')) {
          text.write(' ');
        }
      }
      text.write(_renderings[i].text);
    }
    return text.toString().trim();
  }

  // A preview and the first partition replacing it always use the same
  // ID. The record store can safely persist either version mid-capture.
  GeminiCue _cue(
    int sources,
    int outputs, {
    required bool finalizing,
    required bool review,
    int from = 0,
    int outputFrom = 0,
    int page = 0,
  }) {
    final row = _row + page;
    final start = sources == 0 ? max(0, _first) : _speech[from].start;
    final end = sources == 0 ? _now : _speech[sources - 1].end;
    return (
      id: row == 0 ? 'stream' : 'stream:$row',
      start: start,
      end: max(start, end),
      input: _speech
          .getRange(from, sources)
          .map((s) => s.text.trim())
          .join(' '),
      output: _outputText(outputFrom, outputs),
      finalized: finalizing,
      confirmed:
          finalizing &&
          !review &&
          outputs > 0 &&
          _renderings[outputs - 1].ended,
      review: review,
    );
  }

  void _preview() => emit(
    _cue(
      _speech.length,
      _renderings.length,
      finalizing: false,
      from: _shownSources,
      outputFrom: _shownOutputs,
      page: _pages.length,
      review: needsReview,
    ),
  );

  void _commit(int sources, int outputs, {bool review = false}) {
    if (_pages.isNotEmpty) {
      _finishPages(sources, outputs);
    } else {
      _closed = _cue(
        sources,
        outputs,
        finalizing: true,
        review: review || sources > 1,
      );
      emit(_closed!);
      _row++;
    }
    _speech.removeRange(0, sources);
    _renderings.removeRange(0, outputs);
    if (_speech.isEmpty) {
      _first = _resumed;
      _resumed = -1;
      _inPause = _continuing = false;
    }
  }

  void _commitAll() => _commit(_speech.length, _renderings.length);

  void finish() {
    _resolveReferences();
    if (_paired && !_continuing) _commitObservedPrefix();
    if (_paired && !_interim) {
      _commitAll();
    } else if (_speech.isNotEmpty || _renderings.isNotEmpty) {
      _preview();
    }
  }
}
