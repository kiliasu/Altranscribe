import 'dart:math';

import '../transcription/sentence_boundaries.dart';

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
  _Speech(
    this.number,
    this.start,
    this.end,
    this.text,
    this.afterRest,
    this.first,
  ) : last = first;
  final int first;
  int last;
  final bool afterRest;
  final int number, start;
  int end;
  String text;
  // A late source fragment after a new voice could also start a second
  // unpunctuated utterance. Keep it editable until a boundary is visible.
  bool pendingBoundary = false;
  bool completedAcrossRest = false;
  bool uncertainTiming = false;
}

class _Rendering {
  _Rendering(this.observed, this.text, this.first, {required this.afterVoice})
    : through = observed,
      last = first;
  final int first;
  int last;
  // Latest source visible on arrival. An output can also precede its input.
  final int observed;
  // The suffix of a phrase can also translate intervening input.
  int through;
  String text;
  // Began after an unclaimed onset. Only source progress can account
  // for that onset, never a later output packet or a receipt.
  bool afterVoice;
  bool ended = false, interrupted = false, crossed = false, rested = false;
  bool get review => interrupted || crossed;
  bool get endedPhrase => ended || endsLiveSentence(text);
}

/// Caption timing only. A steady, low band is a candidate room floor only
/// after a contrasting louder run. It never gates uploaded audio, VAD,
/// connection renewal or the wait for an unanswered recording.
class _CaptionFloor {
  double _peak = 0, _level = 0, _floor = 0;
  int _stable = 0, _quiet = 0;
  bool leadingNoise = false;

  // Once calibrated, a peak from the previous speaker must not promote
  // a softer voice to the new floor.
  bool get _canLearn => _floor == 0 || _level <= _floor;

  int measure(int ms, double rms, int quietMs) {
    leadingNoise = false;
    if (quietMs > 0) {
      _stable = _quiet = 0;
      if (quietMs >= 300) _peak = _floor = 0;
      return quietMs;
    }
    _peak = max(_peak, rms);
    if (_stable >= 300 && rms > 4 * _level && _canLearn) {
      leadingNoise = true;
      _floor = _level;
    }
    // Loud sound alone is not a new floor. Ignore short dips in speech.
    if (rms > .015 || rms > _level * 1.5 || rms < _level * .67) {
      _level = rms;
      _stable = 0;
    }
    if (rms <= .015) {
      _stable += ms;
      if (_stable >= 300 && _peak > 4 * _level && _canLearn) {
        _floor = _level;
        _quiet = _stable;
        return _quiet;
      }
    }
    if (_floor > 0 && rms <= _floor * 1.5) {
      _quiet += ms;
      return _quiet;
    }
    _quiet = 0;
    return 0;
  }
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
  int _row = 0, _sequence = 0, _packet = 0;
  int _now = 0, _first = -1, _voiceEnd = -1, _resumed = -1, _quiet = 0;
  int _inputAt = -1, _interimAt = -1, _textAt = -1, _outputAt = -1;
  // A brief utterance may be transcribed only after the next one starts.
  // Keep the intervening acoustic edge until its text catches up.
  ({int end, int start, bool supported})? _nextRest;
  bool _interim = false;
  bool _afterBackground = false;
  // Set when a restart anchor was inferred from packet order alone. A
  // whole turn of lag pairs later rows just as regularly, so emitted rows
  // stay under review until the interpreter has visibly caught up.
  bool _shifted = false, _closedShifted = false;
  final _floor = _CaptionFloor();

  bool get hasText =>
      _closed != null || _speech.isNotEmpty || _renderings.isNotEmpty;
  static final _question = RegExp(r'[?？][\s"”’»」』]*$');

  // Both transcripts can be deltas in the middle of a word. A phrase
  // that grows on both tracks over interleaved messages has a stronger
  // link than a lone reply arriving after several complete utterances.
  bool _interleaved(_Speech s, _Rendering t) {
    if (t.interrupted ||
        t.observed > s.number ||
        t.through > s.number + 1 ||
        s.first == s.last ||
        t.first == t.last ||
        s.first >= t.last ||
        t.first >= s.last) {
      return false;
    }
    final source = _references(s.text), target = _references(t.text);
    if (t.through > s.number) {
      final next = _speech.elementAtOrNull(s.number + 1 - _speech.first.number);
      if (next == null) return false;
      // Finishing an output just after the next *partial* input is normal.
      // Crossing an entire second utterance is also how joint renderings
      // arrive. Do not give the first source sole ownership on a receipt.
      final following = _renderings.elementAtOrNull(_renderings.indexOf(t) + 1);
      if (following == null || following.observed != next.number) return false;
      if (!_matchingAside(next, following)) {
        if (following.afterVoice || next.last <= t.last) return false;
        // A new rendering arriving after *both* complete inputs can
        // already belong to the third utterance, even without a pause.
        // Require independent progress on the next pair, or a contrasting
        // question and statement on both tracks in addition to the overlap.
        if (following.first >= next.last) {
          final question = _question.hasMatch(s.text);
          if (!endsLiveSentence(next.text) ||
              !endsLiveSentence(following.text) ||
              _question.hasMatch(t.text) != question ||
              _question.hasMatch(next.text) == question ||
              _question.hasMatch(following.text) == question) {
            return false;
          }
        }
      }
      if (_references(next.text).intersection(target).isNotEmpty) return false;
    }
    return target.isEmpty ||
        source.isEmpty ||
        source.intersection(target).isNotEmpty;
  }

  bool get _paired => _speech.isNotEmpty && _renderings.isNotEmpty;
  bool get _atClosed =>
      _closed != null && _speech.isEmpty && _renderings.isEmpty && !_interim;
  bool get _settled => _now - _textAt >= 1000;
  bool get _ack => _renderings.lastOrNull?.ended == true;
  bool get confirmed => _atClosed
      ? _closed!.confirmed
      : _paired && !_interim && !needsReview && _ack;
  bool get needsReview => _atClosed
      ? _closed!.review
      : _speech.length - _shownSources > 1 ||
            _renderings.length - _shownOutputs > 1 ||
            (_pages.isNotEmpty &&
                _speech.length > _shownSources &&
                _renderings.length > _shownOutputs &&
                _mayTrail(_shownSources, _shownOutputs)) ||
            _speech.lastOrNull?.pendingBoundary == true ||
            _speech.lastOrNull?.uncertainTiming == true ||
            _renderings.skip(_shownOutputs).any((r) => r.review) ||
            _asideOnly;
  // The audio track can keep playing well after both texts ended. This
  // says nothing about a provider receipt or a subsequent utterance.
  bool get bilingualBoundary {
    if (_atClosed) {
      final c = _closed!;
      return !c.review &&
          (c.confirmed ||
              (endsLiveSentence(c.input) && endsLiveSentence(c.output)));
    }
    if (_interim || _speech.length != 1 || _renderings.length != 1) {
      return false;
    }
    final s = _speech.single, t = _renderings.single;
    return endsLiveSentence(s.text) &&
        t.endedPhrase &&
        (!t.review || _interleaved(s, t));
  }

  bool get speechResumed => _resumed >= 0;
  bool get missingText {
    if (_interim) return true;
    if (_asideOnly) return false;
    if (_speech.isEmpty != _renderings.isEmpty) return true;
    if (!_paired) return false;
    if (_renderings.last.through < _speech.last.number) return true;
    // Also inspect unpunctuated text. The last possible partition must
    // never expose an unanswered source after the socket has been closed.
    final range = _referenceRange();
    return range != null && range.$2 < _speech.length - 1;
  }

  // Retain a standalone hesitation verbatim. It must be a separate
  // utterance following useful text. Never waive an ordinary missing side.
  static final _aside = RegExp(
    r'^(?:a?h+m+|u+h+|u+m+|嗯+|唔+)[\p{P}\s]*$',
    caseSensitive: false,
    unicode: true,
  );
  static bool _matchingAside(_Speech source, _Rendering target) =>
      _aside.hasMatch(source.text.trim()) &&
      _aside.hasMatch(target.text.trim());

  bool get _asideOnly =>
      _closed != null &&
      _renderings.isEmpty &&
      _speech.length == 1 &&
      _speech.single.afterRest &&
      _aside.hasMatch(_speech.single.text.trim());

  // A whole reply first heard after another acoustic onset might be
  // leading its source. Do not seal that ambiguity on interim ASR or on
  // the next output packet. A later unclaimed sound may be just noise.
  bool get _possibleLead =>
      _paired &&
      _resumed >= 0 &&
      _nextRest == null &&
      _renderings.last.afterVoice &&
      _renderings.last.first > _speech.last.last &&
      _renderings.last.observed == _speech.last.number &&
      !_matchingAside(_speech.last, _renderings.last);

  bool get canStartWithOutput =>
      _atClosed ||
      (_paired &&
          !_possibleLead &&
          !missingText &&
          !needsReview &&
          (_settled ||
              _ack ||
              (_resumed >= 0 && _renderings.last.endedPhrase)));

  static final _word = RegExp(r'[\p{L}\p{N}]', unicode: true);

  // Literal references such as a flight number or a room code can survive
  // translation. Require the full reference and a unique occurrence among
  // pending sources. Repeated or conflicting references cannot split a cue.
  static final _token = RegExp(r'[A-Za-z0-9]+(?:[-:./][A-Za-z0-9]+)*');
  static final _digit = RegExp('[0-9]');
  static final _name = RegExp(r'^[A-Z][A-Za-z]{2,}$');
  static final _caps = RegExp(r'[A-Z].*[A-Z]');
  static Set<String> _references(String value) {
    final keys = <String>{};
    for (final m in _token.allMatches(value)) {
      final term = m[0]!;
      // Besides codes, proper names can survive in another script. Do not
      // treat ordinary sentence-initial capitalization as a shared key.
      if (term.length >= 2 &&
          (_digit.hasMatch(term) ||
              _caps.hasMatch(term) ||
              (_name.hasMatch(term) &&
                  _word.hasMatch(value.substring(0, m.start))))) {
        keys.add(term.toLowerCase());
      }
    }
    return keys;
  }

  void audio(int start, int end, {required double rms, required int quietMs}) {
    _now = end;
    final rest = _floor.measure(end - start, rms, quietMs);
    if (_floor.leadingNoise && !hasText && !_interim) {
      _first = -1;
    }
    if (rest == 0) {
      if (_quiet >= 300 || _afterBackground) _closeContinuation();
      if (_first < 0 || (_speech.isEmpty && _quiet >= 30000)) {
        _first = start;
        _nextRest = null;
      } else if (_quiet >= 300 || _afterBackground) {
        if (_speech.isNotEmpty && _resumed < 0) {
          _resumed = start;
        } else {
          final onset = _resumed >= 0 ? _resumed : _first;
          // A rendering can still be finishing an earlier utterance when
          // a cough is heard. Only input progress during this sound can
          // reserve it for a late source. Never advance a clock on output.
          _nextRest = (
            end: _voiceEnd,
            start: start,
            supported: _interim && _interimAt >= onset,
          );
        }
      }
      _afterBackground = false;
      _voiceEnd = end;
    }
    if (_quiet < 300 && rest >= 300) {
      // A stable room floor can only be recognized retrospectively.
      if (quietMs == 0) _voiceEnd = min(_voiceEnd, end - rest);
      if (_resumed < 0 && _speech.isNotEmpty) {
        final last = _speech.last;
        last.end = max(last.start, _voiceEnd);
      }
    }
    _quiet = rest;
    if (_quiet >= 1000) _closeInPause();
    // A backlog keeps the interpreter talking. Every rendering committed,
    // no finished source unanswered and an idle output track mean that
    // the next pair starts in step.
    if (_shifted &&
        _renderings.isEmpty &&
        !_speech.any((s) => endsLiveSentence(s.text)) &&
        _now - _outputAt >= 1500) {
      _shifted = false;
    }
  }

  // A whole suffix, including its period, can arrive in one packet. Keep
  // the second onset available to late ASR until another voice or Stop.
  // If no new input claimed it, let the open phrase span both runs.
  void _closeContinuation() {
    final last = _speech.lastOrNull;
    if (last == null || !last.completedAcrossRest) return;
    last.completedAcrossRest = false;
    if (_interim || _resumed < 0 || _nextRest != null) return;
    last.end = max(last.end, _voiceEnd);
    final reply = _renderings.lastOrNull;
    if (reply != null &&
        reply.observed == last.number &&
        reply.first > last.last) {
      reply.afterVoice = false;
    }
    _resumed = -1;
    if (_quiet >= 1000) _closeInPause();
  }

  // A pause on the audio clock and a rest on both text streams mark a
  // possible boundary. They cannot by themselves identify a joint reply.
  void _closeInPause() {
    if (!_paired || missingText || _resumed >= 0) return;
    final target = _renderings.last;
    if (!_ack && !_settled) return;
    target.rested = true;
    if (_speech.length == 1) {
      // The interpreter can finish speaking before ASR sends the last
      // source word. A receipt cannot close an unfinished input sentence.
      if ((endsLiveSentence(_speech.single.text) && target.endedPhrase) ||
          _now - _speech.single.start >= 120000) {
        _commitAll();
      }
      return;
    }
    if (_separateLatest(atRest: true)) _preview();
  }

  // This is a reading break, not an irrevocable assignment. An apparently
  // joint answer and a whole turn of lag can have the same packet order.
  // Keep the prefix editable until a literal anchor or the end of the call.
  bool _isolated(int i, int j, {bool reading = false}) {
    if (i < 0 || j < 0) return false;
    final source = _speech[i], target = _renderings[j];
    if (i == 0 || j == 0) {
      // Two separately rested phrases can have no punctuation at all.
      return i == 0 &&
          j == 0 &&
          !target.review &&
          target.rested &&
          target.observed == source.number &&
          target.through == source.number;
    }
    final before = _renderings[j - 1];
    if (!reading && _mayTrail(i, j)) return false;
    if (!source.afterRest ||
        target.afterVoice ||
        target.review ||
        target.observed != source.number ||
        target.through != source.number ||
        before.through != source.number - 1) {
      return false;
    }
    // In rapid single-packet exchanges, expose a reversible reading
    // break even without a long rest. Do not certify the assignment.
    if (!before.rested &&
        !(reading &&
            !before.afterVoice &&
            before.last < source.first &&
            before.endedPhrase &&
            target.endedPhrase &&
            endsLiveSentence(_speech[i - 1].text) &&
            endsLiveSentence(source.text))) {
      return false;
    }
    final a = _references(source.text), b = _references(target.text);
    // A translated or transliterated name need not survive verbatim. A
    // conflicting literal in the output, however, can signal a late turn.
    return a.containsAll(b) && a.where(_digit.hasMatch).every(b.contains);
  }

  // One message may finish a sentence and start the next one. A fresh
  // acoustic run can precede the words closing the previous sentence.
  bool _newSpeech(String input, {required bool followedByWords}) {
    if (_speech.isEmpty || !_word.hasMatch(input)) return false;
    if (endsLiveSentence(_speech.last.text)) return true;
    // Generation/turn completion belongs to the output track. In particular
    // the first part of "failed. We plan ..." closes an open source even
    // if the next acoustic run and the prior receipt have already arrived.
    return !followedByWords &&
        !endsLiveSentence(input) &&
        !_interim &&
        _resumed >= 0 &&
        _renderings.lastOrNull?.rested == true;
  }

  Iterable<String> _parts(String? prefix, String delta) sync* {
    final previous = prefix ?? '';
    final text = previous + delta;
    var from = previous.length;
    for (final end in sentenceEnds(text, from: from)) {
      yield text.substring(from, end);
      from = end;
    }
    if (from < text.length) yield text.substring(from);
  }

  void _source(String delta) {
    final parts = _parts(_speech.lastOrNull?.text, delta).toList();
    for (final (i, part) in parts.indexed) {
      _sourcePart(
        part,
        followedByWords: i < parts.length - 1 && _word.hasMatch(parts[i + 1]),
      );
    }
  }

  void _sourcePart(String input, {required bool followedByWords}) {
    if (_speech.isEmpty ||
        _newSpeech(input, followedByWords: followedByWords)) {
      final separated = _resumed >= 0 || (_speech.isEmpty && _closed != null);
      if (_speech.lastOrNull?.pendingBoundary == true) {
        // The first words after the rest finished the prior input. If
        // another rest intervened, keep the disputed span together.
        final gap = _nextRest;
        if (gap == null) {
          _speech.last.pendingBoundary = false;
        } else {
          _speech.last.end = max(_speech.last.end, gap.end);
          _resumed = gap.start;
          _nextRest = null;
        }
      }
      final lead = _possibleLead;
      if (lead) {
        // A split answer and a second, leading translation might arrive
        // in the same packet. Keep both tracks editable; a lone answer
        // still leaves the next source outstanding.
        _renderings.last.crossed = true;
        if (_renderings.length > 1) _renderings.last.through = _sequence + 1;
      }
      if (_asideOnly && separated) {
        _commit(1, 0, review: true);
      } else if (_paired && !missingText) {
        final last = _renderings.last;
        final single = _speech.length == 1 && _renderings.length == 1;
        if (single &&
            !lead &&
            endsLiveSentence(_speech.last.text) &&
            last.endedPhrase) {
          _commitAll();
        } else if (separated &&
            last.rested &&
            _aside.hasMatch(input.trim()) &&
            _isolated(_speech.length - 1, _renderings.length - 1)) {
          _commitAll();
        }
      } else if (_paired &&
          _renderings.last.through < _speech.last.number &&
          _renderings.last.endedPhrase) {
        _commitObservedPrefix();
      }
      var start = _resumed >= 0
          ? _resumed
          : _speech.isNotEmpty
          ? _speech.last.end
          : _first >= 0
          ? _first
          : _closed?.end ?? 0;
      final gap = _nextRest;
      // Discard an unclaimed acoustic edge, not text. A click or cough
      // can otherwise permanently shift the source clock. Retain a
      // separately heard hesitation or two sentences delivered together.
      var spansRest = false;
      if (gap != null &&
          gap.end > start &&
          !gap.supported &&
          !followedByWords &&
          !_aside.hasMatch(input.trim())) {
        // A complete, one-packet sentence during a pulse following a
        // sustained run could equally be late ASR. Cover both intervals
        // once; don't assign the pulse to every subsequent sentence.
        spansRest =
            !_interim &&
            endsLiveSentence(input) &&
            gap.end - start > _now - gap.end;
        if (!spansRest) start = gap.start;
      }
      final ahead = !spansRest && gap != null && gap.end > start;
      final end = ahead ? gap.end : max(start, _voiceEnd);
      _speech.add(
        _Speech(++_sequence, start, end, input, separated, _packet)
          ..uncertainTiming = spansRest,
      );
      _resumed = ahead ? gap.start : -1;
      _nextRest = null;
    } else {
      final last = _speech.last;
      if (_resumed >= 0 &&
          !followedByWords &&
          _word.hasMatch(input) &&
          _renderings.lastOrNull?.endedPhrase == true &&
          _renderings.last.through == last.number) {
        if (!last.pendingBoundary &&
            _latinEnd.hasMatch(last.text) &&
            _latinStart.hasMatch(input)) {
          last.text += ' ';
        }
        last.pendingBoundary = true;
      }
      last.text += input;
      if (_word.hasMatch(input)) {
        // A second run inside an open sentence belongs to this source
        // when its words continue and neither track had closed it. Keep
        // the onset for a late word followed by the next sentence.
        if (!followedByWords &&
            !last.pendingBoundary &&
            _resumed >= 0 &&
            _nextRest == null) {
          if (endsLiveSentence(last.text)) {
            last.completedAcrossRest = true;
          } else {
            _resumed = -1;
          }
        }
        last.last = _packet;
        if (_resumed < 0) last.end = max(last.end, _voiceEnd);
      }
    }
    _inputAt = _now;
    _interim = false;
  }

  void _commitObservedPrefix({bool finishing = false}) {
    final count = _speech
        .where((s) => s.number <= _renderings.last.through)
        .length;
    // An ambiguous prefix can still contain an outstanding translation.
    // Never close it just because the next source appeared.
    if (count > 0 &&
        count < _speech.length &&
        (finishing ||
            count == 1 &&
                _renderings.length == 1 &&
                !(_renderings.single.afterVoice &&
                    _renderings.single.crossed))) {
      _commit(
        count,
        _renderings.length,
        review: !endsLiveSentence(_speech[count - 1].text),
      );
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
    // A surviving name proves inclusion, not exclusion. A neighbour
    // may have been transliterated in the same rendering. Only a distinct
    // literal code on the outstanding side can establish that boundary.
    if (bySource.skip(last + 1).any((keys) => !keys.any(_digit.hasMatch))) {
      return null;
    }
    return (first, last);
  }

  void _resolveReferences({bool finishing = false}) {
    if (_renderings.length <= _shownOutputs) return;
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
      if (prior == null || (!prior.ended && !endsLiveSentence(prior.text))) {
        if (last < _speech.length - 1) {
          _commit(last + 1, _renderings.length, review: true);
        }
        return;
      }
      _commit(first, _renderings.length - 1, review: true);
    }
    // A flight number identifies its source, not the end of ASR.
    if (!finishing &&
        last - first == _speech.length - 1 &&
        !endsLiveSentence(_speech.last.text)) {
      return;
    }
    _commit(
      last - first + 1,
      _renderings.length,
      review: first != last || _renderings.length > 1,
    );
  }

  // Independent, complete phrases that *began* on successive inputs
  // can be displayed in separate rows even when their suffixes cross.
  // Keep these reading breaks editable until another anchor or Stop.
  bool _overlapBreak(int i, int j) {
    if (i + 1 >= _speech.length || j + 1 >= _renderings.length) return false;
    final s = _speech[i], t = _renderings[j];
    final next = _renderings[j + 1];
    return t.observed == s.number &&
        t.endedPhrase &&
        endsLiveSentence(s.text) &&
        next.observed == s.number + 1 &&
        next.endedPhrase &&
        !next.afterVoice &&
        ((t.through == s.number + 1 && t.last >= _speech[i + 1].last) ||
            (t.crossed && t.afterVoice && next.interrupted)) &&
        !_references(t.text).any(_references(_speech[i + 1].text).contains);
  }

  // Never freeze a two-for-two guess: the first rendering may cover
  // both utterances, or it may still be one behind. Page at an observed
  // break, leaving a complete, editable suffix for the next reply.
  void _boundReview() {
    final start = _shownSources, from = _shownOutputs;
    if (_overlapBreak(start, from)) {
      _page(start + 1, from + 1);
      return;
    }
    if (_separateLatest(atRest: false)) return;
    if (_speech.length - start < 4 || _renderings.length - from < 3) return;
    final through = max(_speech[start + 1].number, _renderings[from].observed);
    final end = through - _speech.first.number + 1;
    if (end > _speech.length - 2) return;
    var to = from;
    while (to < _renderings.length && _renderings[to].observed <= through) {
      to++;
    }
    if (to == from || to >= _renderings.length - 1) return;
    _page(end, to);
  }

  // During speech both renderings need an end of their own. A settled
  // pause or the end of the recording also admits unpunctuated phrases.
  bool _separateLatest({required bool atRest}) {
    final i = _speech.length - 1, j = _renderings.length - 1;
    if (i <= _shownSources ||
        j <= _shownOutputs ||
        !_isolated(i, j, reading: true) ||
        (i > j && _mayTrail(i, j))) {
      return false;
    }
    if (!atRest &&
        (!_renderings[j - 1].endedPhrase || !_renderings[j].endedPhrase)) {
      return false;
    }
    _page(i, j);
    return true;
  }

  void _page(int end, int to) {
    final start = _shownSources, from = _shownOutputs;
    if (end <= start || to <= from) return;
    final isolated =
        end == start + 1 && to == from + 1 && _isolated(start, from);
    _publish(
      _cue(
        end,
        to,
        from: start,
        outputFrom: from,
        page: _pages.length,
        finalizing: true,
        provisional: true,
        review: !isolated,
      ),
    );
    _pages.add((end, to));
  }

  // Project a *reading* boundary backwards when a later reference
  // narrows the possible range, or the output catches up during a
  // pause. A reassigned rendering stays marked for review.
  void _finishPages(int sources, int outputs) {
    var through = _speech[sources - 1].number;
    final upper = List<int>.filled(outputs, through);
    for (var i = outputs - 1; i >= 0; i--) {
      final unit = _renderings[i];
      if (i < outputs - 1 && (unit.ended || endsLiveSentence(unit.text))) {
        through--;
      }
      upper[i] = through = min(through, unit.through);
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
      final isolated =
          end == start + 1 && to == from + 1 && _isolated(start, from);
      _closed = _cue(
        end,
        to,
        from: start,
        outputFrom: from,
        finalizing: true,
        review: !isolated,
        provisional: isolated && !_renderings[from].rested,
      );
      _closedShifted = _shifted;
      _publish(_closed!);
      _row++;
      start = end;
      from = to;
    }
    _pages.clear();
  }

  // If several complete inputs go by without a single output boundary,
  // retain a reading break between packets. Neither side of this break
  // is evidence of a translation match. Don't cut a Latin word or detach
  // a final fragment that may close the preceding sentence.
  static final _latinEnd = RegExp(r'[a-zA-Z0-9]$');
  static final _latinStart = RegExp(r'^[a-zA-Z0-9]');
  bool _wrap(_Rendering previous, int position, String part) =>
      previous.crossed &&
      !previous.endedPhrase &&
      !previous.rested &&
      previous.observed < previous.through &&
      previous.through < position &&
      !endsLiveSentence(part) &&
      _word.hasMatch(part) &&
      !(_latinEnd.hasMatch(previous.text) && _latinStart.hasMatch(part));

  // An output phrase can straddle any number of *input* packets. Split it
  // at its own lexical or protocol boundary. The next source cannot turn
  // the second half of a word into a new translation.
  void _target(String delta) {
    for (final part in _parts(_renderings.lastOrNull?.text, delta)) {
      final previous = _renderings.lastOrNull;
      final position = _speech.lastOrNull?.number ?? _sequence + 1;
      final wrap = previous != null && _wrap(previous, position, part);
      if (wrap) {
        _page(previous.through - _speech.first.number + 1, _renderings.length);
      }
      if (previous == null ||
          wrap ||
          (_word.hasMatch(part) &&
              (previous.endedPhrase ||
                  (previous.rested && previous.through < position)))) {
        _renderings.add(
          _Rendering(
            position,
            part,
            _packet,
            afterVoice: _resumed >= 0 || _speech.isEmpty,
          )..crossed = wrap,
        );
      } else {
        if (!previous.ended &&
            _word.hasMatch(part) &&
            (_resumed >= 0 || previous.observed != position)) {
          previous.crossed = true;
        }
        if (_word.hasMatch(part)) {
          previous.through = position;
          previous.last = _packet;
        }
        previous.text += part;
        previous.rested = false;
      }
    }
  }

  // When the first output began a whole utterance late, regular delivery
  // can interleave perfectly with the *wrong* source. Pauses, receipts
  // and subsequent progress at that offset do not resolve the backlog.
  // This is a veto, not an acceptance rule: each caller still needs an
  // independent source and rendering boundary.
  static final _clause = RegExp(r'[,;，；]\s*(?=\p{L})', unicode: true);
  bool _mayTrail(int i, int j) {
    if (_matchingAside(_speech[i], _renderings[j])) return false;
    final s = _speech.first, t = _renderings.first;
    if (t.observed <= s.number) {
      // An early rendering could have switched two adjacent short
      // utterances. Keep that transition together before a fresh start.
      return t.afterVoice && t.first > s.last && (j < 2 || i > j);
    }
    // Two sentences from one late answer do not cancel a one-turn
    // backlog, even if the two streams now have the same count.
    if (_renderings[1].observed <= t.observed) return true;
    // An independently rested, compound answer may have already covered
    // both inputs. Require a preserved code in its first clause before
    // allowing an independently isolated later pair to resume. Leave the
    // compound answer itself under review.
    if (t.rested &&
        !t.review &&
        t.observed == s.number + 1 &&
        t.first > _speech[1].last &&
        !_clause.hasMatch(s.text)) {
      final clauses = t.text.split(_clause);
      final codes = _references(s.text).where(_digit.hasMatch).toSet();
      if (clauses.length > 1 &&
          codes.isNotEmpty &&
          _references(clauses.first).containsAll(codes) &&
          !_references(_speech[1].text).any(codes.contains)) {
        return false;
      }
    }
    return true;
  }

  // If both tracks have independently restarted and advance together,
  // quarantine just the ambiguous prefix. A page is a reversible reading
  // break; it must not block recovery for the remainder of the session.
  bool _restartTogether() {
    // Continuous speech may already have started *another* phrase before
    // this rendering ends. Also inspect the preceding completed boundary.
    for (final offset in [1, 2]) {
      final i = _speech.length - offset, j = _renderings.length - offset;
      if (i < 1 || j < 1 || i < _shownSources || j < _shownOutputs) continue;
      if ((i == _shownSources) != (j == _shownOutputs)) continue;
      final source = _speech[i], target = _renderings[j];
      final prior = _renderings[j - 1];
      if (_mayTrail(i, j) ||
          !prior.endedPhrase ||
          !endsLiveSentence(_speech[i - 1].text) ||
          prior.last >= source.first ||
          prior.through >= source.number ||
          target.observed != source.number ||
          target.afterVoice ||
          !endsLiveSentence(source.text) ||
          !target.endedPhrase ||
          !_interleaved(source, target)) {
        continue;
      }
      _shifted = true;
      _commit(i, j, review: true);
      return true;
    }
    return false;
  }

  void _resolveOverlap() {
    while (_speech.length > 1 && _renderings.length > 1) {
      if (_pages.isNotEmpty) {
        if (_restartTogether()) continue;
        break;
      }
      final s = _speech.first, t = _renderings.first;
      if (!t.endedPhrase) break;
      final following = _renderings[1];
      if (endsLiveSentence(s.text) &&
          _interleaved(s, t) &&
          following.observed <= s.number + 1) {
        _commit(1, 1);
        continue;
      }
      if (_restartTogether()) continue;
      // _boundReview can expose editable reading breaks for a larger
      // suffix without freezing the first two rows on arrival.
      break;
    }
  }

  void accept({
    required String? input,
    required String? output,
    required bool interim,
    required bool receipt,
    required bool continuation,
    bool interrupted = false,
  }) {
    final hasInput = input?.trim().isNotEmpty == true;
    final hasOutput = output?.trim().isNotEmpty == true;
    if (!hasInput &&
        !hasOutput &&
        !interim &&
        !receipt &&
        !interrupted &&
        input == null &&
        output == null) {
      return;
    }

    if (hasInput || hasOutput) _packet++;
    // Only an already bilingual cue and no new source can admit a late
    // suffix. A response after fresh speech may instead precede its source.
    if (!hasInput &&
        !interim &&
        ((_atClosed && continuation) ||
            (_closed != null &&
                _renderings.isEmpty &&
                !hasOutput &&
                (receipt || interrupted)))) {
      final c = _closed!;
      _closed = (
        id: c.id,
        start: c.start,
        end: c.end,
        input: c.input,
        output: c.output + (output ?? ''),
        finalized: true,
        confirmed:
            !c.review &&
            !interrupted &&
            (receipt || (!hasOutput && c.confirmed)),
        review: c.review || interrupted,
      );
      if (hasOutput) _first = -1;
      if (_closed != c) _publish(_closed!, shifted: _closedShifted);
      return;
    }

    // A provisional input can precede both the output and the final
    // source text. Seal the earlier pair before establishing that debt.
    if (!hasInput &&
        (interim ||
            (hasOutput &&
                !continuation &&
                (_ack ||
                    (_paired && endsLiveSentence(_renderings.last.text))))) &&
        canStartWithOutput &&
        _paired &&
        endsLiveSentence(_speech.last.text) &&
        (_resumed >= 0 || (_ack && _voiceEnd > _inputAt))) {
      _commitAll();
    }
    if (hasInput) {
      _source(input!);
    } else if (interim) {
      _interim = true;
      _interimAt = _now;
    } else if (input != null && _speech.isNotEmpty) {
      _speech.last.text += input;
    }

    if (continuation && hasOutput && _resumed >= 0) {
      _resumed = -1;
      _nextRest = null;
      _afterBackground = true;
    }
    if (hasOutput) {
      _target(output!);
    } else if (output != null && _renderings.isNotEmpty) {
      _renderings.last.text += output;
    }
    if (hasInput || hasOutput || interim) _textAt = _now;
    if (hasOutput) _outputAt = _now;
    if (_renderings.isNotEmpty && (receipt || interrupted)) {
      _renderings.last.interrupted |= interrupted;
      _renderings.last.ended = true;
    }
    _resolveOverlap();
    if ((hasOutput || receipt || interrupted) &&
        _renderings.isNotEmpty &&
        (_ack || endsLiveSentence(_renderings.last.text))) {
      _commitObservedPrefix();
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
        if ((before.ended || endsLiveSentence(before.text)) &&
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
    bool provisional = false,
    int from = 0,
    int outputFrom = 0,
    int page = 0,
  }) {
    // A later voice onset alone cannot invalidate two phrases that
    // independently advanced together.
    if (!(sources == from + 1 &&
        outputs == outputFrom + 1 &&
        _interleaved(_speech[from], _renderings[outputFrom]))) {
      review |= _renderings.getRange(outputFrom, outputs).any((r) => r.review);
    }
    review |= _speech
        .getRange(from, sources)
        .any((s) => s.pendingBoundary || s.uncertainTiming);
    // A split answer and two translations (one leading its source)
    // can have exactly the same packet boundaries.
    review |= outputs - outputFrom > 1;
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
          !provisional &&
          outputs > 0 &&
          _renderings[outputs - 1].ended,
      review: review,
    );
  }

  void _preview() => _publish(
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
      _closedShifted = _shifted;
      _publish(_closed!);
      _row++;
    }
    _speech.removeRange(0, sources);
    _renderings.removeRange(0, outputs);
    if (_speech.isEmpty) {
      _first = _resumed;
      _resumed = -1;
    }
  }

  // Only the reported status changes. Pairing and drain decisions still
  // use the cue as built.
  void _publish(GeminiCue c, {bool? shifted}) {
    if (!(shifted ?? _shifted) || c.review) return emit(c);
    emit((
      id: c.id,
      start: c.start,
      end: c.end,
      input: c.input,
      output: c.output,
      finalized: c.finalized,
      confirmed: false,
      review: true,
    ));
  }

  void _commitAll() => _commit(_speech.length, _renderings.length);

  void finish() {
    _closeContinuation();
    if (_speech.lastOrNull?.pendingBoundary == true) {
      _speech.last.end = max(_speech.last.end, _voiceEnd);
    }
    _resolveReferences(finishing: true);
    if (_paired) _commitObservedPrefix(finishing: true);
    if (_asideOnly && !_interim) _commit(1, 0, review: true);
    if (_paired && !_interim) {
      _separateLatest(atRest: true);
      _commitAll();
    } else if (_speech.isNotEmpty || _renderings.isNotEmpty) {
      _preview();
    }
  }
}
