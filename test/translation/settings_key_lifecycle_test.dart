import 'dart:async';
import 'dart:io';

import 'package:altranscribe/app/l10n/strings.dart';
import 'package:altranscribe/data/services/translation/translation_service.dart';
import 'package:altranscribe/features/settings/translation_settings_dialog.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../support/fakes.dart';
import 'connection_check_test.dart' show checkCompatibleConnection;
import 'online_llm_test.dart' show NamedCredentials;

const _endpoint = 'https://first.example/v1';
final _id = LocalLlmService.compatibleCredentialName(_endpoint);

class _Listing extends FakeTranslator {
  _Listing(this.store);
  final NamedCredentials store;
  final listed = <String?>[];
  Completer<List<String>>? pending;

  @override
  Future<List<String>> models(
    String address, {
    LlmProvider provider = LlmProvider.ollama,
  }) async {
    if (provider == LlmProvider.openAICompatible) {
      listed.add(
        store.values[LocalLlmService.compatibleCredentialName(address)],
      );
    }
    final held = pending;
    pending = null;
    if (held != null) return held.future;
    return ['example-model'];
  }
}

class _DelayedRead extends NamedCredentials {
  final first = Completer<String>();
  @override
  Future<String> readNamed(String name) =>
      name == _id ? first.future : super.readNamed(name);
}

class _DelayedWrite extends NamedCredentials {
  final release = Completer<void>();
  @override
  Future<void> writeNamed(String name, String key) async {
    await release.future;
    await super.writeNamed(name, key);
  }
}

Future<_Listing> _open(WidgetTester tester, NamedCredentials store) async {
  useWindow(tester, const Size(950, 1000));
  final service = _Listing(store);
  final controller =
      testController(
          translator: service,
          recordSummarizer: FakeTranslator(),
          catalog: FakeModelCatalog(),
          credentials: store,
        )
        ..initialized = true
        ..llmProvider = LlmProvider.openAICompatible
        ..translationAddress = _endpoint
        ..translationModel = 'example-model';
  addTearDown(controller.dispose);
  await showTestDialog(
    tester,
    TranslationSettingsDialog(controller: controller, english: true),
  );
  return service;
}

void main() {
  for (final resume in [true, false]) {
    final action = resume ? 'Resuming the app' : 'Switching providers';
    testWidgets('$action never saves a draft key', (tester) async {
      final store = NamedCredentials()..values[_id] = 'saved';
      final service = await _open(tester, store);
      final keyField = find.byKey(Key('api-key-$_id'));
      String? hint() =>
          tester.widget<TextField>(keyField).decoration!.helperText;
      expect(hint(), 'Saved');
      await tester.enterText(keyField, 'draft');
      await tester.pumpAndSettle();
      expect(hint(), 'New key unsaved. Still using the saved key.');
      expect(find.text(strings['llmConnected']![1]), findsNothing);
      if (resume) {
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.inactive,
        );
        await tester.pumpAndSettle();
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
      } else {
        final other = find.byKey(const Key('provider-ollama'));
        await tester.ensureVisible(other);
        await tester.tap(other);
      }
      await tester.pumpAndSettle();
      expect(store.values, {_id: 'saved'});
      if (resume) {
        expect(service.listed, ['saved', 'saved']);
        expect(tester.widget<TextField>(keyField).controller!.text, 'draft');
        expect(hint(), 'New key unsaved. Still using the saved key.');
        expect(find.text(strings['llmConnected']![1]), findsNothing);
        await tester.enterText(keyField, '');
        await tester.pumpAndSettle();
        expect(hint(), 'Saved');
        expect(find.text(strings['llmConnected']![1]), findsOneWidget);
        await tester.enterText(keyField, 'draft');
        await tester.pumpAndSettle();
      }
      await tester.tap(find.text('Cancel').last);
      await tester.pumpAndSettle();
      expect(find.byType(TranslationSettingsDialog), findsNothing);
      expect(store.values, {_id: 'saved'});
    });
  }

  testWidgets('A late resume lookup cannot replace a newer saved-key list', (
    tester,
  ) async {
    final store = _DelayedWrite()..values[_id] = 'saved';
    final service = await _open(tester, store);
    await tester.enterText(find.byKey(Key('api-key-$_id')), 'new');
    final save = find.text('Save key');
    await tester.ensureVisible(save);
    await tester.tap(save);
    await tester.pump();
    final old = service.pending = Completer<List<String>>();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(service.listed, ['saved', 'saved']);
    store.release.complete();
    await tester.pumpAndSettle();
    expect(service.listed, ['saved', 'saved', 'new']);
    old.complete(['stale-model']);
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('llm-model-example-model')), findsOneWidget);
    expect(find.byKey(const Key('llm-model-stale-model')), findsNothing);
  });

  testWidgets('Explicit model listing saves the draft for that address first', (
    tester,
  ) async {
    final store = NamedCredentials()..values[_id] = 'saved';
    final service = await _open(tester, store);
    await tester.enterText(find.byKey(Key('api-key-$_id')), 'updated');
    final load = find.byKey(const Key('llm-load-models'));
    await tester.ensureVisible(load);
    await tester.tap(load);
    await tester.pumpAndSettle();
    expect(service.listed, ['saved', 'updated']);
    expect(store.values, {_id: 'updated'});
    expect(find.text(strings['llmConnected']![1]), findsOneWidget);
    expect(find.text('Saved'), findsOneWidget);
  });

  testWidgets('Check connection and Save still use the current draft', (
    tester,
  ) async {
    final store = NamedCredentials()..values[_id] = 'saved';
    final service = await _open(tester, store);
    final field = find.byKey(Key('api-key-$_id'));
    await tester.enterText(field, 'checked');
    await checkCompatibleConnection(
      tester,
      endpoint: _endpoint,
      key: 'checked',
      model: 'example-model',
    );
    expect(service.prepared, 0);
    expect(service.calls, isEmpty);
    expect(store.values, {_id: 'checked'});
    await tester.enterText(field, 'final');
    await tester.tap(find.text('Save').last);
    await tester.pumpAndSettle();
    expect(find.byType(TranslationSettingsDialog), findsNothing);
    expect(store.values, {_id: 'final'});
  });

  testWidgets('closing during an explicit key save skips the pending check', (
    tester,
  ) async {
    final store = _DelayedWrite()..values[_id] = 'saved';
    final service = await _open(tester, store);
    await tester.enterText(find.byKey(Key('api-key-$_id')), 'checked');
    final check = find.byKey(const Key('llm-check-connection'));
    await tester.ensureVisible(check);
    var opened = false;
    await HttpOverrides.runZoned(
      () async {
        await tester.tap(check);
        await tester.pump();
        await tester.tap(find.text('Cancel').last);
        await tester.pumpAndSettle();
        expect(find.byType(TranslationSettingsDialog), findsNothing);
        store.release.complete();
        await tester.pumpAndSettle();
      },
      createHttpClient: (_) {
        opened = true;
        throw StateError('Unexpected connection after cancellation');
      },
    );
    expect(store.values, {_id: 'checked'});
    expect(service.prepared, 0);
    expect(opened, isFalse);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'A key read that fails late cannot mark a different address as broken',
    (tester) async {
      final store = _DelayedRead();
      await _open(tester, store);
      await tester.enterText(
        find.byKey(const Key('llm-address')),
        'https://second.example/v1',
      );
      await tester.pumpAndSettle();
      store.first.completeError(StateError('unavailable'));
      await tester.pumpAndSettle();
      expect(find.text(strings['cloudKeyReadFailed']![1]), findsNothing);
      expect(store.values, isEmpty);
    },
  );
}
