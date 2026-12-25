import 'package:altranscribe/data/models/transcript_record.dart';

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:altranscribe/data/services/audio/speech_detector.dart';
import 'package:altranscribe/data/services/cloud/cloud_live.dart';
import 'package:altranscribe/data/services/cloud/cloud_live_session.dart';
import 'package:altranscribe/data/services/cloud/cloud_provider.dart';
import 'package:altranscribe/features/transcription/realtime_controller.dart';
import 'package:flutter_test/flutter_test.dart';

import 'cloud_test.dart' show MemoryCredentials, SocketFixture, send, voice;
import '../support/fakes.dart';

Future<void> until(
  bool Function() condition, {
  Duration within = const Duration(seconds: 3),
}) async {
  final deadline = DateTime.now().add(within);
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) fail('Timed out waiting for fixture');
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

CloudLiveSession session(
  SocketFixture fixture, {
  void Function(CloudLiveText)? onText,
  void Function(String)? onError,
  void Function()? onRenewed,
  void Function(int)? onGap,
  CloudSocketConnector? connect,
  SpeechDetector? detector,
  Duration renewAfter = const Duration(minutes: 9),
  Duration renewBy = const Duration(minutes: 9, seconds: 30),
  Duration restAfter = const Duration(seconds: 90),
  Duration drainTimeout = const Duration(seconds: 1),
  bool direct = false,
}) {
  final live = CloudLiveSession(
    credentials: MemoryCredentials(),
    provider: SpeechProvider.gemini,
    directTranslation: direct,
    source: 'system',
    language: 'auto',
    targetLanguage: direct ? 'zh' : null,
    onText: onText ?? (_) {},
    onError: onError ?? (_) {},
    onRenewed: onRenewed,
    onGap: (start, end, {required unsent}) => onGap?.call(end),
    connect: connect ?? fixture.connect,
    speechDetector: detector,
    renewAfter: renewAfter,
    renewBy: renewBy,
    restAfter: restAfter,
    drainTimeout: drainTimeout,
  );
  addTearDown(live.cancel);
  return live;
}

void finalText(WebSocket socket, String text) => send(socket, {
  'serverContent': {
    'inputTranscription': {'text': text},
    'generationComplete': true,
  },
});

void main() {
  test(
    'replacement quota rejection keeps the old tail and does not retry',
    () async {
      final errors = <String>[];
      final texts = <CloudLiveText>[];
      var setups = 0;
      final fixture = await SocketFixture.start((socket, event) {
        if (event.containsKey('setup')) {
          if (++setups == 1) {
            send(socket, {'setupComplete': {}});
          } else {
            send(socket, {
              'error': {'code': 429, 'message': 'dummy-test-key'},
            });
          }
        }
        if (event['realtimeInput']?['audioStreamEnd'] == true) {
          finalText(socket, 'saved');
        }
      });
      final live = session(fixture, onText: texts.add, onError: errors.add);
      await live.start();
      live.add(voice(1600), 0, 100);
      send(fixture.sockets.first, {
        'goAway': {'timeLeft': '60s'},
      });
      await until(() => errors.isNotEmpty);
      await expectLater(live.finish(), throwsStateError);
      expect(errors, ['cloudHttp429']);
      expect(texts.single.text, 'saved');
      expect(setups, 2);
    },
  );

  test('preconnect keeps sending old audio, switches at quiet, and drains distinct IDs', () async {
    final received = <WebSocket, List<int>>{};
    final texts = <String, CloudLiveText>{};
    final errors = <String>[];
    var renewals = 0;
    WebSocket? candidate;
    final fixture = await SocketFixture.start((socket, event) {
      if (event.containsKey('setup')) {
        received[socket] = [];
        if (received.length == 1) {
          send(socket, {'setupComplete': {}});
        } else {
          candidate = socket;
        }
      }
      final audio = event['realtimeInput']?['audio'];
      if (audio != null) {
        received[socket]!.addAll(base64Decode(audio['data'] as String));
      }
      if (event['realtimeInput']?['audioStreamEnd'] == true) {
        finalText(socket, 'part-${received.keys.toList().indexOf(socket)}');
      }
    });
    final live = session(
      fixture,
      onText: (text) => texts[text.id] = text,
      onError: errors.add,
      onRenewed: () => renewals++,
      renewAfter: const Duration(milliseconds: 100),
      renewBy: const Duration(seconds: 2),
    );
    await live.start();
    final first = voice(1600), second = voice(3200), quiet = Uint8List(32000);
    live.add(first, 500, 600);
    await until(() => candidate != null);
    live.add(second, 600, 800);
    await until(
      () => received.values.first.length == first.length + second.length,
    );
    expect(renewals, 0);
    send(candidate!, {'setupComplete': {}});
    live.add(quiet, 800, 1800);
    await until(() => renewals == 1);
    live.add(first, 1800, 1900);
    await live.finish();
    expect(errors, isEmpty);
    expect(received.values.first, [...first, ...second, ...quiet]);
    expect(received.values.last, first);
    expect(texts.length, 2);
    expect(texts.values.map((e) => e.text), ['part-0', 'part-1']);
    expect(texts.values.every((e) => e.finalized), isTrue);
    expect(texts.values.first.startMs, 500);
    expect(texts.values.first.endMs, 1800);
    expect(texts.values.last.startMs, 1800);
    expect(texts.values.last.endMs, 1900);
  });

  test(
    'continuous speech switches by deadline without waiting for silence',
    () async {
      var renewals = 0;
      final fixture = await SocketFixture.start((socket, event) {
        if (event.containsKey('setup')) send(socket, {'setupComplete': {}});
        if (event['realtimeInput']?['audioStreamEnd'] == true) {
          finalText(socket, 'final');
        }
      });
      final live = session(
        fixture,
        renewAfter: const Duration(milliseconds: 500),
        renewBy: const Duration(milliseconds: 700),
        onRenewed: () => renewals++,
      );
      await live.start();
      live.add(voice(1600), 0, 100);
      await until(() => renewals == 1);
      expect(fixture.sockets.length, 2);
      live.add(voice(1600), 100, 200);
      await live.finish();
    },
  );

  test('idle or paused capture renews repeatedly on connection age', () async {
    var renewals = 0;
    final fixture = await SocketFixture.start((socket, event) {
      if (event.containsKey('setup')) send(socket, {'setupComplete': {}});
    });
    final live = session(
      fixture,
      renewAfter: const Duration(milliseconds: 100),
      renewBy: const Duration(seconds: 1),
      onRenewed: () => renewals++,
    );
    await live.start();
    await until(() => renewals == 2);
    await live.finish();
    expect(fixture.sockets.length, 3);
  });

  for (final discard in [false, true]) {
    test(
      '${discard ? 'discard' : 'stop'} during pending replacement closes late socket without restarting',
      () async {
        final lateSocket = Completer<WebSocket>();
        var connections = 0;
        var renewals = 0;
        final errors = <String>[];
        final fixture = await SocketFixture.start((socket, event) {
          if (event.containsKey('setup')) send(socket, {'setupComplete': {}});
          if (event['realtimeInput']?['audioStreamEnd'] == true) {
            finalText(socket, 'saved');
          }
        });
        final live = session(
          fixture,
          onError: errors.add,
          onRenewed: () => renewals++,
          connect: (uri, headers) {
            connections++;
            return connections == 1
                ? fixture.connect(uri, headers)
                : lateSocket.future;
          },
        );
        await live.start();
        live.add(voice(1600), 0, 100);
        send(fixture.sockets.first, {
          'goAway': {'timeLeft': '60s'},
        });
        await until(() => connections == 2);
        if (discard) {
          live.cancel();
        } else {
          await live.finish();
        }
        final socket = await fixture.connect(Uri(), {});
        lateSocket.complete(socket);
        await until(() => socket.readyState == WebSocket.closed);
        expect(renewals, 0);
        expect(errors, isEmpty);
      },
    );
  }

  test(
    'a failed preconnect leaves speech on the old socket until its deadline',
    () async {
      final texts = <CloudLiveText>[];
      var attempts = 0;
      final sent = <int>[];
      final fixture = await SocketFixture.start((socket, event) {
        if (event.containsKey('setup')) send(socket, {'setupComplete': {}});
        if (event['realtimeInput']?['audio'] case final audio?) {
          sent.add(base64Decode(audio['data'] as String).first);
        }
        if (event['realtimeInput']?['audioStreamEnd'] == true) {
          finalText(socket, 'tail ${sent.length}');
        }
      });
      final live = session(
        fixture,
        onText: texts.add,
        onError: fail,
        connect: (uri, headers) async {
          if (++attempts == 2) throw const SocketException('offline');
          return fixture.connect(uri, headers);
        },
        renewAfter: const Duration(milliseconds: 100),
        renewBy: const Duration(milliseconds: 350),
      );
      await live.start();
      live.add(voice(1600, level: 1025), 0, 100);
      await until(() => attempts == 2);
      live.add(voice(1600, level: 1026), 100, 200);
      await until(() => texts.isNotEmpty);
      live.add(voice(1600, level: 1027), 200, 300);
      await live.finish();
      expect(sent, [1, 2, 3]);
      expect(texts.map((e) => e.text), ['tail 2', 'tail 3']);
      expect(attempts, 3);
    },
  );

  test(
    'a retiring tail without its final text is kept as it was shown',
    () async {
      final errors = <String>[];
      final texts = <CloudLiveText>[];
      var renewals = 0;
      final fixture = await SocketFixture.start((socket, event) {
        if (event.containsKey('setup')) send(socket, {'setupComplete': {}});
        if (event['realtimeInput']?['audio'] != null) {
          send(socket, {
            'serverContent': {
              'interimInputTranscription': {'text': 'partial tail'},
            },
          });
        }
      });
      final live = session(
        fixture,
        onText: texts.add,
        onError: errors.add,
        onRenewed: () => renewals++,
        drainTimeout: const Duration(milliseconds: 100),
      );
      await live.start();
      live.add(voice(1600), 0, 100);
      await until(() => texts.isNotEmpty);
      send(fixture.sockets.first, {
        'goAway': {'timeLeft': '60s'},
      });
      await until(() => renewals == 1);
      await live.finish();
      expect(errors, isEmpty);
      expect(texts.map((text) => (text.text, text.finalized)), [
        ('partial tail', false),
        ('partial tail', true),
      ]);
    },
  );

  test('an imminent expiry hands off before accepting more speech', () async {
    final received = <WebSocket>[];
    final fixture = await SocketFixture.start((socket, event) {
      if (event.containsKey('setup')) send(socket, {'setupComplete': {}});
      if (event['realtimeInput']?['audio'] != null) received.add(socket);
      if (event['realtimeInput']?['audioStreamEnd'] == true) {
        finalText(socket, 'saved');
      }
    });
    final live = session(fixture, onError: fail);
    await live.start();
    send(fixture.sockets.first, {
      'goAway': {'timeLeft': '0.5s'},
    });
    await until(() => fixture.sockets.first.readyState == WebSocket.closed);
    live.add(voice(1600), 500, 600);
    await live.finish();
    expect(fixture.sockets.length, 2);
    expect(received.single, fixture.sockets.last);
  });

  test(
    'ASR stop drains the paused backlog once the new connection opens',
    () async {
      var attempts = 0;
      final received = <WebSocket, int>{};
      final texts = <String, CloudLiveText>{};
      final errors = <String>[];
      var renewals = 0;
      final fixture = await SocketFixture.start((socket, event) {
        if (event.containsKey('setup')) {
          received[socket] = 0;
          // The second connection takes a moment to open.
          Timer(
            Duration(milliseconds: received.length == 1 ? 0 : 150),
            () => send(socket, {'setupComplete': {}}),
          );
        }
        if (event['realtimeInput']?['audio'] case final audio?) {
          received[socket] =
              received[socket]! + base64Decode(audio['data'] as String).length;
        }
        if (event['realtimeInput']?['audioStreamEnd'] == true) {
          final part = 'part-${received.keys.toList().indexOf(socket)}';
          send(socket, {
            'serverContent': {
              'inputTranscription': {'text': part},

              'generationComplete': true,
            },
          });
        }
      });
      final live = session(
        fixture,
        restAfter: const Duration(milliseconds: 200),
        drainTimeout: const Duration(seconds: 5),
        connect: (uri, headers) async {
          if (++attempts == 2) throw const SocketException('waking');
          return fixture.connect(uri, headers);
        },
        onText: (text) => texts[text.id] = text,
        onError: errors.add,
        onRenewed: () => renewals++,
      );
      await live.start();
      live.add(voice(1600), 0, 100);
      // Nothing is sent while paused: the first connection closes itself.
      await until(
        () => fixture.sockets.first.readyState == WebSocket.closed,
        within: const Duration(seconds: 6),
      );
      expect(texts.values.single.text, 'part-0');
      expect(texts.values.single.finalized, isTrue);
      expect(fixture.sockets.length, 1);

      // Frames that arrive while the next one opens are all sent to it.
      live.add(voice(1600), 5000, 5100);
      live.add(voice(1600), 5100, 5200);
      await until(() => received.length == 2 && received.values.last > 0);
      await live.finish();
      expect(errors, isEmpty);
      expect(renewals, 0);
      expect(fixture.sockets.length, 2);
      expect(texts.values.map((text) => text.text), ['part-0', 'part-1']);
      expect(texts.values.last.startMs, 5000);
      expect(texts.values.last.endMs, 5200);
      expect(received.values.last, 6400);
    },
  );

  test('noise before a pause is no text that went missing', () async {
    final texts = <CloudLiveText>[];
    final answered = <WebSocket>{};
    final fixture = await SocketFixture.start((socket, event) {
      if (event.containsKey('setup')) send(socket, {'setupComplete': {}});
      // Each connection answers its first words. Noise gets no answer.
      if (event['realtimeInput']?['audio'] != null && answered.add(socket)) {
        finalText(socket, 'part-${answered.length}');
      }
    });
    final live = session(
      fixture,
      restAfter: const Duration(milliseconds: 100),
      detector: (_) async => Float32List(32),
      onText: texts.add,
      onError: fail,
    );
    await live.start();
    live.add(voice(1600), 0, 100);
    await until(() => texts.isNotEmpty);
    live.add(voice(16000, level: 200), 100, 1100);
    live.pause(1100);
    await until(() => fixture.sockets.single.readyState == WebSocket.closed);
    live.add(voice(1600), 90000, 90100);
    await until(() => texts.length == 2);
    await live.finish();
    expect(texts.map((text) => text.text), ['part-1', 'part-2']);
    expect(live.hasUnansweredAudio, isFalse);
  });

  test('Gemini keeps bilingual text across a noisy pause and an unanswered reconnect', () async {
    final rows = <String, CloudLiveText>{};
    final connections = <WebSocket>[];
    final fixture = await SocketFixture.start((socket, event) {
      if (event.containsKey('setup')) {
        connections.add(socket);
        send(socket, {'setupComplete': {}});
      }
      if (connections.indexOf(socket) == 1 &&
          event['realtimeInput']?['audioStreamEnd'] == true) {
        send(socket, {
          'serverContent': {
            'inputTranscription': {
              'text': 'The train arrives at East Station.',
            },
            'outputTranscription': {'text': '列车到达东站'},
            'generationComplete': true,
          },
        });
        unawaited(socket.close(WebSocketStatus.normalClosure));
      }
    });
    final live = session(
      fixture,
      direct: true,
      detector: (_) async => Float32List(32)..fillRange(0, 32, .99),
      restAfter: const Duration(milliseconds: 100),
      drainTimeout: const Duration(milliseconds: 500),
      onText: (row) => rows[row.id] = row,
      onError: fail,
    );
    await live.start();
    live.add(Uint8List(3200), 0, 100);
    live.add(voice(12800), 100, 900);
    live.pause(900);
    await Future<void>.delayed(const Duration(milliseconds: 250));
    live.add(voice(16000), 900, 1900);
    live.pause(1900);
    await Future<void>.delayed(const Duration(milliseconds: 250));
    live.add(voice(6400), 1900, 2300);
    await live.finish();
    expect(connections, hasLength(3));
    expect(live.hasUnansweredAudio, isTrue);
    final row = rows.values.single;
    expect(
      (row.startMs, row.endMs, row.text, row.translation),
      (900, 1900, 'The train arrives at East Station.', '列车到达东站'),
    );
    expect(row.finalized && row.serverConfirmed, isTrue);
  });

  test('a connection that cannot open again reports why', () async {
    final errors = <String>[];
    var setups = 0;
    final fixture = await SocketFixture.start((socket, event) {
      if (event.containsKey('setup')) {
        send(
          socket,
          ++setups == 1
              ? {'setupComplete': {}}
              : {
                  'error': {'code': 429, 'message': 'dummy-test-key'},
                },
        );
      }
      if (event['realtimeInput']?['audioStreamEnd'] == true) {
        finalText(socket, 'saved');
      }
    });
    final live = session(
      fixture,
      restAfter: const Duration(milliseconds: 100),
      onError: errors.add,
    );
    await live.start();
    live.add(voice(1600), 0, 100);
    await until(() => fixture.sockets.first.readyState == WebSocket.closed);
    live.add(voice(1600), 9000, 9100);
    await until(() => errors.isNotEmpty);
    expect(errors, ['cloudHttp429']);
    await expectLater(live.finish(), throwsStateError);
  });

  for (final providerFirst in [false, true]) {
    test(
      'a pause preserves an unanswered Gemini row across reconnect (provider closes first=$providerFirst)',
      () async {
        final rows = <String, CloudLiveText>{};
        final errors = <String>[];
        WebSocket? first;
        var resumed = false;
        final fixture = await SocketFixture.start((socket, event) {
          if (event.containsKey('setup')) {
            first ??= socket;
            send(socket, {'setupComplete': {}});
          }
          if (socket != first && event['realtimeInput']?['audio'] != null) {
            resumed = true;
          }
          if (event['realtimeInput']?['audioStreamEnd'] == true) {
            send(socket, {
              'serverContent': {'generationComplete': true},
            });
          }
        });
        final live = session(
          fixture,
          direct: true,
          restAfter: Duration(milliseconds: providerFirst ? 1500 : 200),
          drainTimeout: const Duration(milliseconds: 350),
          onText: (row) => rows[row.id] = row,
          onError: errors.add,
        );
        await live.start();
        live.add(voice(16000), 0, 1000);
        finalText(first!, 'Before the pause.');
        await until(() => rows.isNotEmpty);
        // The old connection ends either during the app's rest or when
        // the server closes it early for inactivity. It owes a translation.
        if (providerFirst) {
          await Future<void>.delayed(const Duration(milliseconds: 1200));
          await first!.close(1008, 'Session closed due to client inactivity.');
          await Future<void>.delayed(const Duration(milliseconds: 100));
        } else {
          await until(
            () => first!.readyState == WebSocket.closed,
            within: const Duration(seconds: 7),
          );
        }
        expect(errors, isEmpty);
        live.add(voice(16000), 90000, 91000);
        await until(() => resumed);
        send(fixture.sockets.last, {
          'serverContent': {
            'inputTranscription': {'text': 'After the pause.'},
            'outputTranscription': {'text': '暂停后。'},
          },
        });
        await until(() => rows.length == 2);
        expect(errors, isEmpty);
        await expectLater(
          live.finish(),
          throwsA(
            isA<StateError>().having(
              (error) => error.message,
              'message',
              'cloudIncomplete',
            ),
          ),
        );
        expect(rows.values.first.text, 'Before the pause.');
        expect(rows.values.first.finalized, isFalse);
        expect(rows.values.last.translation, '暂停后。');
        expect(rows.values.last.finalized, isTrue);
      },
    );
  }

  test('a paused connection the provider closes first is no failure', () async {
    final texts = <String, CloudLiveText>{};
    final errors = <String>[];
    final sockets = <WebSocket>[];
    final fixture = await SocketFixture.start((socket, event) {
      if (event.containsKey('setup')) {
        sockets.add(socket);
        send(socket, {'setupComplete': {}});
      }
      final part = 'part-${sockets.indexOf(socket)}';
      if (event['realtimeInput']?['audio'] != null &&
          !texts.values.any((text) => text.text == part)) {
        send(socket, {
          'serverContent': {
            'inputTranscription': {'text': part},
            'outputTranscription': {'text': '译文 $part'},
          },
        });
      }
      if (event['realtimeInput']?['audioStreamEnd'] == true) {
        send(socket, {
          'serverContent': {'generationComplete': true},
        });
      }
    });
    final live = session(
      fixture,
      direct: true,
      // Ended here after 1.5 s without audio; the provider is quicker.
      restAfter: const Duration(milliseconds: 1500),
      drainTimeout: const Duration(seconds: 5),
      onText: (text) => texts[text.id] = text,
      onError: errors.add,
    );
    await live.start();
    live.add(voice(1600), 0, 100);
    await until(() => texts.isNotEmpty);
    await Future<void>.delayed(const Duration(milliseconds: 1200));
    await fixture.sockets.first.close(
      1008,
      'Session closed due to client inactivity.',
    );
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(errors, isEmpty);
    // What it had heard ends there, as received.
    final first = texts.values.single;
    expect(first.text, 'part-0');
    expect(first.translation, '译文 part-0');
    expect(first.finalized, isTrue);

    live.add(voice(1600), 9000, 9100);
    await until(() => texts.length == 2);
    await live.finish();
    expect(errors, isEmpty);
    expect(fixture.sockets.length, 2);
    expect(texts.values.map((text) => text.text), ['part-0', 'part-1']);
    expect(texts.values.map((text) => text.translation), [
      '译文 part-0',
      '译文 part-1',
    ]);
    expect(texts.values.every((text) => text.finalized), isTrue);
    expect(texts.values.last.serverConfirmed, isTrue);
  });

  test(
    'words shown before a pause are kept when the provider closes',
    () async {
      final texts = <CloudLiveText>[], errors = <String>[];
      final fixture = await SocketFixture.start((socket, event) {
        if (event.containsKey('setup')) send(socket, {'setupComplete': {}});
        if (event['realtimeInput']?['audio'] != null) {
          send(socket, {
            'serverContent': {
              'interimInputTranscription': {'text': 'Hm'},
            },
          });
        }
      });
      final live = session(
        fixture,
        // Ended here after 1.5 s without audio; the provider is quicker.
        restAfter: const Duration(milliseconds: 1500),
        drainTimeout: const Duration(seconds: 5),
        onText: texts.add,
        onError: errors.add,
      );
      await live.start();
      live.add(voice(1600), 0, 100);
      await until(() => texts.isNotEmpty);
      await Future<void>.delayed(const Duration(milliseconds: 1200));
      await fixture.sockets.first.close(
        1008,
        'Session closed due to client inactivity.',
      );
      await until(() => texts.length == 2);
      await live.finish();
      expect(errors, isEmpty);
      expect(texts.map((text) => (text.text, text.finalized)), [
        ('Hm', false),
        ('Hm', true),
      ]);
    },
  );

  test('1011 recovers in place, forwarding only unsent frames once', () async {
    final texts = <CloudLiveText>[], gaps = <int>[], received = <int>[];
    final fixture = await SocketFixture.start((socket, event) {
      if (event.containsKey('setup')) send(socket, {'setupComplete': {}});
      if (event['realtimeInput']?['audio'] case final audio?) {
        final id = base64Decode(audio['data'] as String).first;
        received.add(id);
        if (id == 1 || id == 3) finalText(socket, 'part $id');
      }
    });
    var attempts = 0;
    final live = session(
      fixture,
      onGap: gaps.add,
      onText: texts.add,
      onError: fail,
      connect: (uri, headers) async {
        if (++attempts == 2) throw const SocketException('offline');
        return fixture.connect(uri, headers);
      },
    );
    await live.start();
    live.add(voice(1600, level: 1025), 0, 100);
    await until(() => texts.isNotEmpty);
    await fixture.sockets.first.close(1011, 'Internal error');
    await until(() => gaps.isNotEmpty);
    live.pause(100);
    expect(attempts, 1, reason: 'do not reconnect just to send silence');
    live.add(voice(1600, level: 1026), 500, 600);
    live.add(voice(1600, level: 1027), 600, 700);
    await until(() => texts.length == 2);
    await live.finish();
    expect(gaps, [100]);
    expect(received, [1, 2, 3]);
    expect(texts.map((e) => (e.text, e.startMs, e.endMs)), [
      ('part 1', 0, 100),
      ('part 3', 500, 700),
    ]);
  });

  test('a disconnected interpreter cannot buffer unbounded audio', () async {
    final errors = <String>[], gaps = <int>[];
    final fixture = await SocketFixture.start((socket, event) {
      if (event.containsKey('setup')) send(socket, {'setupComplete': {}});
    });
    final live = session(
      fixture,
      direct: true,
      onError: errors.add,
      onGap: gaps.add,
    );
    await live.start();
    live.add(voice(1600), 0, 100);
    await fixture.sockets.first.close(1011, 'Internal error');
    await until(() => gaps.isNotEmpty);
    live.add(Uint8List(32 * 31000), 100, 31100);
    expect(gaps, [100, 1100]); // Oldest second discarded, 30 s remain.
    await live.finish();
    expect(errors, isEmpty);
    expect(gaps, [100, 1100, 31100]); // Stop never waits to upload the rest.
    expect(fixture.sockets.length, 1);
  });

  test('each Gemini model renews ahead of its own session limit', () {
    CloudLiveSession live(String? model, {required bool direct}) =>
        CloudLiveSession(
          credentials: MemoryCredentials(),
          provider: SpeechProvider.gemini,
          model: model,
          directTranslation: direct,
          source: 'system',
          language: 'auto',
          targetLanguage: direct ? 'zh' : null,
          onText: (_) {},
          onError: (_) {},
        );
    // 60 minutes for Gemini 4 Live Translate, 10 for the others.
    expect(live(null, direct: true).renewAfter, const Duration(minutes: 58));
    for (final (model, direct) in [
      (null, false),
      ('gemini-3.5-live-translate-preview', true),
    ]) {
      final session = live(model, direct: direct);
      expect(session.renewAfter, const Duration(minutes: 9));
      expect(session.renewBy, const Duration(minutes: 9, seconds: 30));
    }
  });

  test('a translated session keeps each text once across a renewal', () async {
    final heard = <WebSocket, int>{};
    // Silence the retiring connection is given once it has been replaced.
    var draining = false;
    final fixture = await SocketFixture.start((socket, event) {
      if (event.containsKey('setup')) {
        heard[socket] = 0;
        send(socket, {'setupComplete': {}});
      }
      final audio = event['realtimeInput']?['audio'];
      if (audio != null &&
          heard.keys.first == socket &&
          heard.length == 2 &&
          base64Decode(audio['data'] as String).every((byte) => byte == 0)) {
        draining = true;
      }
      final part = 'part-${heard.keys.toList().indexOf(socket)}';
      if (audio != null &&
          base64Decode(audio['data'] as String).any((byte) => byte != 0) &&
          heard[socket]! == 0) {
        heard[socket] = heard[socket]! + 1;
        send(socket, {
          'serverContent': {
            'inputTranscription': {'text': 'Hello $part.'},
            'outputTranscription': {'text': '你好 $part。'},
          },
        });
      }
      if (event['realtimeInput']?['audioStreamEnd'] == true) {
        send(socket, {
          'serverContent': {'generationComplete': true},
        });
      }
    });
    final audio = FakeAudio();
    final store = MemoryStore();
    final controller = RealtimeController(
      audio: audio,
      engine: FakeEngine(),
      store: store,
      catalog: FakeModelCatalog(),
      translator: FakeTranslator(),
      credentials: MemoryCredentials(),
      cloudSocketConnector: fixture.connect,
    );
    addTearDown(controller.dispose);
    await controller.initialize();
    controller
      ..speechProvider = SpeechProvider.gemini
      ..cloudDirectTranslation = true
      ..generateSummary = false;
    await controller.start(
      microphone: true,
      system: false,
      language: 'en',
      targetLanguage: 'zh',
    );
    expect(controller.record!.speechModel, 'gemini-4-live-translate');
    void frame(int start) => audio.events.add({
      'type': 'frame',
      'source': 'microphone',
      'pcm': voice(1600),
      'startMs': start,
      'endMs': start + 100,
    });
    frame(1000);
    await until(() => controller.record!.lines.isNotEmpty);
    // Duplicate expiry notices must not create a third connection.
    for (var i = 0; i < 2; i++) {
      send(fixture.sockets.first, {
        'goAway': {'timeLeft': '50.500s'},
      });
    }
    await until(() => fixture.sockets.length == 2);
    await until(() => draining);
    frame(2000);
    await until(
      () => controller.record!.lines.length == 2,
      within: const Duration(seconds: 8),
    );
    await controller.stop();
    expect(controller.error, isNull);
    expect(fixture.sockets, hasLength(2));
    final saved = TranscriptRecord.fromJson(
      store.values[controller.record!.id]!,
    );
    expect(saved.lines.map((line) => line.text), [
      'Hello part-0.',
      'Hello part-1.',
    ]);
    expect(saved.lines.map((line) => line.translation), [
      '你好 part-0。',
      '你好 part-1。',
    ]);
    expect(saved.lines.map((line) => line.startMs), [1000, 2000]);
    expect(
      saved.lines.every((line) => line.transcriptionStatus == 'done'),
      isTrue,
    );
  }, timeout: const Timeout(Duration(seconds: 40)));

  test('controller keeps two sources, timestamps and renewed text in the same saved record', () async {
    final received = <WebSocket, bool>{};
    final fixture = await SocketFixture.start((socket, event) {
      if (event.containsKey('setup')) {
        received[socket] = false;
        send(socket, {'setupComplete': {}});
      }
      if (event['realtimeInput']?['audio'] != null) received[socket] = true;
      if (event['realtimeInput']?['audioStreamEnd'] == true &&
          received[socket]!) {
        finalText(socket, 'part-${received.keys.toList().indexOf(socket)}');
      }
    });
    final audio = FakeAudio();
    final store = MemoryStore();
    final controller = RealtimeController(
      audio: audio,
      engine: FakeEngine(),
      store: store,
      catalog: FakeModelCatalog(),
      translator: FakeTranslator(),
      credentials: MemoryCredentials(),
      cloudSocketConnector: fixture.connect,
    );
    addTearDown(controller.dispose);
    await controller.initialize();
    controller.speechProvider = SpeechProvider.gemini;
    controller.cloudDirectTranslation = false;
    controller.generateSummary = false;
    await controller.start(microphone: true, system: true, language: 'en');
    final id = controller.record!.id;
    void frames(int start) {
      for (final source in ['microphone', 'system']) {
        audio.events.add({
          'type': 'frame',
          'source': source,
          'pcm': voice(1600),
          'startMs': start,
          'endMs': start + 100,
        });
      }
    }

    frames(1000);
    await until(() => received.values.every((e) => e));
    for (final socket in fixture.sockets.toList()) {
      send(socket, {
        'goAway': {'timeLeft': '60s'},
      });
    }
    await until(() => controller.record!.lines.length == 2);
    expect(controller.phase, SessionPhase.listening);
    frames(2000);
    await until(() => received.length == 4 && received.values.every((e) => e));
    await controller.stop();
    expect(controller.error, isNull);
    final saved = TranscriptRecord.fromJson(store.values[id]!);
    expect(saved.id, id);
    expect(saved.lines.length, 4);
    expect(saved.lines.map((e) => e.text).toSet().length, 4);
    expect(saved.lines.map((e) => e.source).toSet(), {'microphone', 'system'});
    expect(saved.lines.map((e) => e.startMs), [1000, 1000, 2000, 2000]);
    expect(saved.lines.every((e) => e.transcriptionStatus == 'done'), isTrue);
    expect(saved.dateTimeLabel, isNotEmpty);
  });
}
