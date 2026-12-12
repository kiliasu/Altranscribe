import 'dart:io';

import 'package:altranscribe/data/services/remote/remote_protocol.dart';
import 'package:altranscribe/data/services/remote/shared_host.dart';
import 'package:altranscribe/data/services/transcription/whisper_service.dart';
import 'package:altranscribe/data/services/translation/translation_service.dart';
import 'package:altranscribe/features/remote/remote_dialogs.dart';
import 'package:altranscribe/features/transcription/realtime_controller.dart';
import 'package:altranscribe/shared/ui/controls.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../cloud/cloud_test.dart' show MemoryCredentials;
import '../support/fakes.dart';

class _Host extends SharedHost {
  _Host({this.running = false})
    : super(
        engine: FakeEngine()..failure = 'speechStart',
        translator: FakeTranslator(),
      ) {
    address = 'http://127.0.0.1:8178';
    info = {'model': 'Whisper', 'name': 'Study PC'};
  }

  @override
  final bool running;
  @override
  Future<List<(String, InternetAddress)>> availableAddresses() async => [
    ('Test', InternetAddress.loopbackIPv4),
  ];
}

class _Controller extends RealtimeController {
  _Controller(SharedHost host)
    : super(
        audio: FakeAudio(),
        engine: FakeEngine(),
        store: MemoryStore(),
        translator: FakeTranslator(),
        catalog: FakeModelCatalog(),
        credentials: MemoryCredentials(),
        sharedHost: host,
      );

  final pairs = <(String, String, String)>[];
  final tokens = <String>[];

  @override
  Future<void> pairWithHost(
    String address,
    String code, {
    String name = '',
  }) async {
    pairs.add((address, code, name));
  }

  @override
  Future<void> connectRemote(
    String address,
    String token,
    String name, {
    String hostId = '',
  }) async {
    tokens.add(token);
  }
}

void main() {
  const compatible = LlmProvider.openAICompatible;
  const online = 'https://example.invalid/v1';
  const local = 'http://127.0.0.1:8080/api/v1';

  test(
    'only local text services reach preparation, speech alone still starts',
    () async {
      for (final (provider, address, share, allowed) in [
        (compatible, online, true, false),
        (compatible, 'http://192.168.1.20:8080/v1', true, false),
        (compatible, 'http://localhost:8080/v1?x=1', true, false),
        (LlmProvider.openAI, local, true, false),
        (compatible, local, true, true),
        (compatible, 'http://[::1]:8080/v1', true, true),
        (LlmProvider.ollama, 'http://localhost:11434', true, true),
        (compatible, online, false, true),
      ]) {
        // Stop a permitted start at the speech engine, before binding a socket.
        final engine = FakeEngine()..failure = 'speechStart';
        final translator = FakeTranslator();
        final host = SharedHost(engine: engine, translator: translator);
        addTearDown(host.dispose);
        await expectLater(
          host.start(
            bindAddress: InternetAddress.loopbackIPv4,
            port: 0,
            name: 'Test',
            executable: 'test.exe',
            model: 'ggml-test.bin',
            compute: ComputeMode.cpu,
            directory: Directory('unused-test-data'),
            shareTranslation: share,
            llmProvider: provider,
            llmAddress: address,
            llmModel: 'test-model',
          ),
          throwsA(
            allowed
                ? isA<StateError>().having(
                    (e) => e.message,
                    'message',
                    'speechStart',
                  )
                : isA<FormatException>().having(
                    (e) => e.message,
                    'message',
                    'remoteLocalOnly',
                  ),
          ),
          reason: (provider, address, share).toString(),
        );
        expect(translator.prepared, allowed && share ? 1 : 0);
        expect(engine.starts, allowed ? 1 : 0);
        expect(host.running, isFalse);
        expect(host.busy, isFalse);
      }
    },
  );

  testWidgets(
    'sharing disables online compatible text and keeps local text selectable',
    (tester) async {
      useWindow(tester, const Size(1200, 1000));
      for (final (address, turnOff) in [
        (online, false),
        (local, false),
        (local, true),
      ]) {
        final host = _Host();
        final live = _Controller(host)
          ..llmProvider = compatible
          ..translationModel = 'test-model'
          ..translationAddress = address;
        addTearDown(live.dispose);
        await showTestDialog(
          tester,
          SharedHostDialog(controller: live, english: true),
        );
        final row = tester.widget<AltSwitchRow>(
          find.byKey(const Key('share-translation')),
        );
        expect(row.on, address == local);
        expect(row.onChanged != null, address == local);
        if (address == online) {
          expect(row.value, contains('Only the local Whisper'));
        }
        if (turnOff) {
          await tester.tap(find.byKey(const Key('share-translation')));
          await tester.pumpAndSettle();
        }
        await tester.tap(find.byKey(const Key('start-sharing')));
        await tester.pumpAndSettle();
        // The fake speech engine stops before a socket is opened.
        expect((host.engine as FakeEngine).starts, 1);
        expect(
          (host.translator as FakeTranslator).prepared,
          address == local && !turnOff ? 1 : 0,
        );
        await tester.pumpWidget(const SizedBox());
      }
    },
  );

  testWidgets(
    'manual pairing accepts the exact displayed code and preserves invite and token input',
    (tester) async {
      useWindow(tester, const Size(1200, 1000));
      final host = _Host(running: true);
      final live = _Controller(host);
      addTearDown(live.dispose);
      await host.devices.load();
      await showTestDialog(
        tester,
        SharedHostDialog(controller: live, english: true),
      );
      final shown = tester
          .widget<SelectableText>(find.byKey(const Key('pairing-code')))
          .data!;
      final raw = host.devices.pairingCode!;
      await tester.pumpWidget(const SizedBox());

      Future<void> submit(String input, {String? invite}) async {
        await showTestDialog(
          tester,
          RemoteConnectionDialog(
            controller: live,
            english: true,
            initialAddress: invite ?? host.address,
          ),
        );
        await tester.enterText(find.byKey(const Key('remote-token')), input);
        await tester.tap(find.byKey(const Key('connect-remote')));
        await tester.pumpAndSettle();
        expect(find.byType(RemoteConnectionDialog), findsNothing);
      }

      await submit(shown);
      await submit(' 001 234 ');
      await submit('090\u202f012');
      await submit('000007');
      const token = 'test-only-legacy-token-with-32-characters';
      await submit(token);
      final invite = PairingInvite(
        address: host.address,
        code: '000042',
        name: 'Study PC',
      );
      await submit('', invite: invite.toUri().toString());
      expect(live.pairs, [
        (host.address, raw, ''),
        (host.address, '001234', ''),
        (host.address, '090012', ''),
        (host.address, '000007', ''),
        (host.address, '000042', 'Study PC'),
      ]);
      expect(live.tokens, [token]);
    },
  );
}
