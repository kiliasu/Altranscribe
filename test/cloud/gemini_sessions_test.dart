import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:altranscribe/data/services/cloud/cloud_live.dart';
import 'package:altranscribe/data/services/cloud/cloud_provider.dart';
import 'package:flutter_test/flutter_test.dart';

import 'cloud_test.dart' show MemoryCredentials, SocketFixture, send, voice;

typedef Message = Map<String, Object?>;

Message interim(String text) => {
  'serverContent': {
    'interimInputTranscription': {'text': text},
  },
};
Message heard([String? text]) => {
  'serverContent': {
    'inputTranscription': {'languageCode': 'en', 'text': ?text},
  },
};
Message said([String? text]) => {
  'serverContent': {
    'outputTranscription': {'languageCode': 'zh-Hans', 'text': ?text},
  },
};
const complete = {
  'serverContent': {'generationComplete': true},
};
const blank = {'serverContent': <String, Object?>{}};
const activityEnd = {
  'serverContent': <String, Object?>{},
  'voiceActivity': {'type': 'ACTIVITY_END'},
};

/// What Gemini sent to synthetic speech in real sessions, by the seconds of
/// sound it had been given. The tests give it the sound at once.
class Recording {
  Recording(
    this.messages, {
    this.afterStop = const [],
    this.afterEnd = const [],
  });
  final List<(double, Message)> messages;

  /// What it sent to the silence after the stop, and to the end of the
  /// stream, by the seconds since then.
  final List<(double, Message)> afterStop, afterEnd;
  int _next = 0, _bytes = 0;
  int? _stop;
  bool ended = false;

  Iterable<Message> due(double at) sync* {
    while (_next < messages.length && messages[_next].$1 <= at) {
      yield messages[_next++].$2;
    }
  }

  void receive(WebSocket socket, Map<String, dynamic> event) {
    if (event.containsKey('setup')) send(socket, {'setupComplete': {}});
    if (event['realtimeInput']?['audio'] case final audio?) {
      final stopped = _bytes == _stop;
      _bytes += base64Decode(audio['data'] as String).length;
      if (stopped) _answer(socket, afterStop);
    }
    if (event['realtimeInput']?['audioStreamEnd'] == true) {
      ended = true;
      _answer(socket, afterEnd);
    }
  }

  void _answer(WebSocket socket, List<(double, Message)> messages) {
    for (final (wait, message) in messages) {
      Timer(Duration(milliseconds: (wait * 1000).round()), () {
        if (socket.readyState == WebSocket.open) send(socket, message);
      });
    }
  }
}

/// The rows of one session as a transcript keeps them, and all it showed.
class Replay {
  Replay(this.recording, {this.direct = false, this.pace = 1000});
  final Recording recording;
  final bool direct;

  /// How fast the service works through the sound, which it gets at once.
  final double pace;
  late final CloudLive live;
  final rows = <String, CloudLiveText>{};
  final shown = <List<String>>[];
  List<String> get texts => [
    for (final row in rows.values)
      if (row.text.trim().isNotEmpty) row.text.trim(),
  ];

  /// Plays [levels], the loudness of each tenth of a second, up to the stop.
  Future<void> play(List<int> levels) async {
    final fixture = await SocketFixture.start(recording.receive);
    live = CloudLive(
      credentials: MemoryCredentials(),
      provider: SpeechProvider.gemini,
      directTranslation: direct,
      source: 'microphone',
      language: 'auto',
      targetLanguage: direct ? 'zh' : null,
      connect: fixture.connect,
      paceOfService: pace,
      speechDetector: (pcm) async => Float32List(pcm.length ~/ 1024 + 1),
      onText: (row) {
        rows[row.id] = row;
        shown.add(texts);
      },
      onError: fail,
    );
    addTearDown(live.cancel);
    await live.start();
    for (final (i, level) in levels.indexed) {
      live.add(voice(1600, level: level), i * 100, i * 100 + 100);
      for (final message in recording.due((i + 1) / 10)) {
        live.handle(jsonDecode(jsonEncode(message)) as Map<String, dynamic>);
      }
    }
    recording._stop = levels.length * 3200;
  }

  /// How long the stop took.
  Future<Duration> stop() async {
    final clock = Stopwatch()..start();
    await live.finish().timeout(const Duration(seconds: 10));
    return clock.elapsed;
  }
}

/// Speech from 0.6 s to [until], in a room that is quiet otherwise, up to
/// [stop]; [thump] is something knocking for a moment.
List<int> sound({required int until, required int stop, int? thump}) => [
  for (var i = 0; i < stop; i++)
    i >= 6 && i < until
        ? 2000
        : i == thump
        ? 1000
        : 26,
];

void main() {
  test('a stop after one sentence and a knock is quick and no error', () async {
    // The service hears the knock as sound only: its interim text repeats the
    // end of the sentence and no final text ever comes.
    final session = Replay(
      Recording(
        [
          (1.06, interim('Good')),
          (1.57, interim('Good morning.')),
          (1.78, interim('Good morning,')),
          (2.26, interim('Good morning, everyone.')),
          (2.76, heard('Good morning, everyone.')),
          (2.76, complete),
          (2.76, activityEnd),
          (3.09, interim(' everyone.')),
          (3.26, interim(' everyone.')),
        ],
        afterEnd: [(.01, interim(' everyone.')), (.10, activityEnd)],
      ),
    );
    await session.play(sound(until: 21, stop: 34, thump: 31));
    expect(await session.stop(), lessThan(const Duration(seconds: 3)));
    expect(session.recording.ended, isTrue);
    expect(session.texts, ['Good morning, everyone.']);
    expect(session.rows.values.first.finalized, isTrue);
    expect(session.shown.map((rows) => rows.length).toSet(), {1});
    expect(session.live.hasUnansweredAudio, isFalse);
  });

  test('words that never get their final text are kept at the stop', () async {
    // One sentence, then a cough that is heard as a word. It has no final
    // text: the service only says that the sound is over.
    const heardAs = 'Hm';
    Replay replay({
      bool overBefore = false,
      List<(double, Message)> afterEnd = const [],
    }) => Replay(
      Recording([
        (1.57, interim('Good morning,')),
        (2.76, heard('Good morning, everyone.')),
        (2.76, complete),
        (2.76, activityEnd),
        (3.26, interim(' everyone. $heardAs')),
        if (overBefore) (3.80, activityEnd),
      ], afterEnd: afterEnd),
    );
    final over = replay(afterEnd: [(.10, activityEnd)]);
    final overBefore = replay(overBefore: true);
    // Final texts that are only slow: after the end of the sound, and over a
    // network on which nothing came for a while.
    final late = replay(
      afterEnd: [
        (.10, activityEnd),
        (2.60, heard('Hm, yes.')),
        (2.60, complete),
      ],
    );
    final slow = replay(
      afterEnd: [(4.50, heard('Hm, yes.')), (4.50, complete)],
    );
    final silent = replay();
    final sessions = [over, overBefore, late, slow, silent];
    for (final session in sessions) {
      await session.play(sound(until: 21, stop: 40, thump: 31));
      expect(session.texts.last, heardAs);
    }
    final took = await Future.wait(sessions.map((session) => session.stop()));
    for (final (i, (least, most)) in [
      (3.0, 4.0),
      (3.0, 4.0),
      (2.5, 3.5),
      (4.4, 5.4),
      (4.4, 7.0),
    ].indexed) {
      expect(
        took[i].inMilliseconds / 1000,
        inInclusiveRange(least, most),
        reason: '$i',
      );
      expect(sessions[i].texts, [
        'Good morning, everyone.',
        i == 2 || i == 3 ? 'Hm, yes.' : heardAs,
      ]);
      expect(sessions[i].rows.values.every((row) => row.finalized), isTrue);
      expect(sessions[i].live.hasUnansweredAudio, isFalse);
    }
  });

  test('a new sentence does not begin with the end of the one before', () {
    final rows = <String, String>{};
    final live = CloudLive(
      credentials: MemoryCredentials(),
      provider: SpeechProvider.gemini,
      directTranslation: false,
      source: 'microphone',
      language: 'auto',
      targetLanguage: null,
      onText: (row) => rows[row.id] = row.text,
      onError: fail,
    );
    addTearDown(live.cancel);
    String? shown(Message message) {
      live.handle(jsonDecode(jsonEncode(message)) as Map<String, dynamic>);
      return rows.values.lastOrNull?.trim();
    }

    // As the service sent them, one sentence after the other.
    expect(shown(interim('今天我们讲一讲水。')), '今天我们讲一讲水。');
    shown(heard('今天我们讲一讲水。'));
    shown(complete);
    for (final (text, fresh) in [
      ('一讲水。', ''),
      (' 一讲水,', ''),
      ('一讲水雨水', '雨水'),
      ('一讲水。雨水落在', '雨水落在'),
      ('一讲水, 雨水落在山上。', '雨水落在山上。'),
    ]) {
      expect(shown(interim(text)), fresh);
    }
    expect(shown(heard('雨水落在山上。')), '雨水落在山上。');
    shown(complete);
    expect(shown(heard('Some of it goes under the ground.')), isNotEmpty);
    shown(complete);
    for (final (text, fresh) in [
      (' under the ground.', ''),
      (' under the ground. People', 'People'),
      (' under the ground. People use it to', 'People use it to'),
    ]) {
      expect(shown(interim(text)), fresh);
    }
    shown(heard('People use it to grow food.'));
    shown(complete);
    expect(shown(interim(' food. Do you have')), 'Do you have');
    shown(heard('Thank you very much.'));
    shown(complete);
    // What is really said again is there again, with its final text.
    expect(shown(interim('Thank you very much.')), '');
    expect(shown(heard('Thank you very much.')), 'Thank you very much.');
    expect(
      rows.values.where((text) => text == 'Thank you very much.'),
      hasLength(2),
    );
    // Whole words count, and one character can agree by chance.
    expect(CloudLive.withoutRepeat('Into the river.', 'Rain'), 'Rain');
    expect(CloudLive.withoutRepeat('然后流进河里。', '里面有鱼'), '里面有鱼');
    expect(CloudLive.withoutRepeat('', 'Good'), 'Good');
  });

  test('a translation is done once both tracks report nothing more', () async {
    // The words still come in after the stop.
    final two = Replay(
      direct: true,
      Recording(
        [
          (1.24, heard('The')),
          (1.45, said('这次')),
          (2.48, heard(' meeting starts at')),
          (2.89, said('会议')),
          (3.24, heard(' 9:00.')),
          (3.64, said('9点开始。')),
          (4.24, heard(' Please bring your')),
        ],
        afterStop: [
          (.10, said('请带')),
          (.62, heard(' laptop.')),
          (.84, said('上您的笔记本')),
          (1.00, heard()),
          (1.34, said('电脑。')),
          (1.39, heard()),
          (1.80, said()),
          // The recording ends here. It reports on like this.
          (1.78, heard()),
          (2.20, said()),
        ],
      ),
    );
    // The whole translation came after the stop.
    final late = Replay(
      direct: true,
      Recording(
        [
          (1.31, heard('Could you')),
          (1.44, said()),
          (2.25, heard(' send me the report')),
          (2.39, said()),
        ],
        afterStop: [
          (.45, heard(' before Friday?')),
          (.79, heard()),
          (.92, said('金曜日までに')),
          (1.17, said('レポートを送って')),
          (1.19, heard()),
          (1.57, heard()),
          (1.71, said('いただけますか?')),
          (1.88, said()),
        ],
      ),
    );
    // The connection stood still for a while, right after the stop. What it
    // held up then says nothing yet about the last words, however late it is.
    final stalled = Replay(
      direct: true,
      Recording(
        [
          (1.87, heard('你')),
          (1.87, said()),
          (2.91, heard('好，今天')),
          (3.44, said('Hello,')),
          (3.78, heard('我們來討論')),
          (4.30, said(" today we're going")),
          (4.36, heard('一下項目的')),
          (4.61, said(' to discuss')),
        ],
        afterStop: [
          (2.46, heard('進度。')),
          (2.56, heard()),
          (2.98, said(" the project's")),
          (2.98, said(' progress.')),
          (3.00, heard()),
          (3.34, heard()),
          (3.35, said()),
        ],
      ),
    );
    final held = Replay(
      direct: true,
      Recording(
        [(1.31, heard('Good')), (1.44, said('早'))],
        afterStop: [
          (1.70, heard()),
          (1.70, said()),
          (1.95, heard(' morning.')),
          (2.10, said('安。')),
          (2.20, heard()),
          (2.30, said()),
          (2.50, heard()),
          (2.60, said()),
        ],
      ),
    );
    await two.play(sound(until: 45, stop: 46));
    await late.play(sound(until: 27, stop: 28));
    await stalled.play(sound(until: 44, stop: 57));
    await held.play(sound(until: 20, stop: 21));
    final sessions = [two, late, stalled, held];
    final took = await Future.wait(sessions.map((session) => session.stop()));
    for (final (i, last) in [2.2, 1.88, 3.35, 2.6].indexed) {
      expect(took[i].inMilliseconds / 1000, closeTo(last, .45));
      final session = sessions[i];
      expect(session.recording.ended, isFalse);
      expect(session.live.hasUnansweredAudio, isFalse);
      expect(session.rows.values.every((row) => row.finalized), isTrue);
    }
    expect(two.texts, [
      'The meeting starts at 9:00.',
      'Please bring your laptop.',
    ]);
    expect(two.rows.values.map((row) => row.translation), [
      '这次会议9点开始。',
      '请带上您的笔记本电脑。',
    ]);
    expect(late.rows.values.single.translation, '金曜日までにレポートを送っていただけますか?');
    expect(stalled.rows.values.single.text, '你好，今天我們來討論一下項目的進度。');
    expect(
      stalled.rows.values.single.translation,
      "Hello, today we're going to discuss the project's progress.",
    );
    expect(held.rows.values.single.text, 'Good morning.');
    expect(held.rows.values.single.translation, '早安。');
  });

  test(
    'what an outage kept is all translated before the stop is over',
    () async {
      // It came to the service at once, which reports on the pause in it long
      // before the last sentence.
      final kept = Replay(
        direct: true,
        pace: 4,
        Recording(
          const [],
          afterStop: [
            (.94, heard('Today we will talk')),
            (1.19, said('今天我们')),
            (1.36, heard(' about water.')),
            (1.73, said('要谈谈水。')),
            (1.80, heard()),
            (2.02, heard()),
            (2.40, said()),
            (2.44, heard(' Rain falls on the')),
            (2.75, said('雨落在')),
            (2.82, heard(' hills.')),
            (3.19, said('山上。')),
            for (var i = 0; i < 8; i++) ...[
              (3.23 + i * .37, heard()),
              (3.44 + i * .37, said()),
            ],
          ],
        ),
      );
      // A long pause in it, and then the last sentence.
      final paused = Replay(
        direct: true,
        pace: 2,
        Recording(
          const [],
          afterStop: [
            (.94, heard('Welcome back.')),
            (1.19, said('欢迎回来。')),
            for (var i = 0; i < 11; i++) ...[
              (1.36 + i * .37, heard()),
              (1.57 + i * .37, said()),
            ],
            (5.50, heard(' See you tomorrow.')),
            (5.80, said('明天见。')),
            for (var i = 0; i < 12; i++) ...[
              (5.87 + i * .37, heard()),
              (6.08 + i * .37, said()),
            ],
          ],
        ),
      );
      // The translation of the last sentence starts late.
      final late = Replay(
        direct: true,
        Recording(
          [
            (1.31, heard('Good')),
            (1.44, said('早')),
            (1.80, heard(' morning.')),
            (2.00, said('安。')),
          ],
          afterStop: [
            (.30, heard(' Welcome back.')),
            (.50, said()),
            (.70, heard()),
            (1.05, heard()),
            (1.45, heard()),
            (1.50, said()),
            (1.80, heard()),
            (1.85, said()),
            (2.20, said('欢迎回来。')),
            (2.55, heard()),
            (2.60, said()),
            (2.95, said()),
          ],
        ),
      );
      await kept.play(sound(until: 78, stop: 80));
      await late.play(sound(until: 38, stop: 39));
      await paused.play(sound(until: 118, stop: 120));
      await Future.wait([kept.stop(), paused.stop(), late.stop()]);
      expect(
        kept.texts.join(' '),
        'Today we will talk about water. Rain falls on the hills.',
      );
      expect(
        kept.rows.values.map((row) => row.translation).join(),
        '今天我们要谈谈水。雨落在山上。',
      );
      expect(paused.texts.join(' '), 'Welcome back. See you tomorrow.');
      expect(
        paused.rows.values.map((row) => row.translation).join(),
        '欢迎回来。明天见。',
      );
      expect(late.texts.join(' '), 'Good morning. Welcome back.');
      expect(late.rows.values.map((row) => row.translation).join(), '早安。欢迎回来。');
    },
  );

  test('noise alone does not hold up the stop of a translation', () async {
    // Its reports have no language and are blank.
    final noise = Replay(
      direct: true,
      Recording(
        [
          for (final at in [1.58, 2.40, 3.42]) (at, blank),
        ],
        afterStop: [
          for (final at in [.35, .70, 1.05, 1.40, 1.75, 2.10]) (at, blank),
        ],
      ),
    );
    await noise.play(List.filled(35, 300));
    expect(await noise.stop(), lessThan(const Duration(seconds: 3)));
    expect(noise.recording.ended, isFalse);
    expect(noise.live.hasUnansweredAudio, isFalse);
    expect(noise.rows, isEmpty);
  });
}
