import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:altranscribe/data/repositories/record_store.dart';
import 'package:altranscribe/data/services/audio/audio_service.dart';
import 'package:altranscribe/data/services/cloud/credential_store.dart';
import 'package:altranscribe/data/services/models/model_catalog.dart';
import 'package:altranscribe/data/services/transcription/whisper_service.dart';
import 'package:altranscribe/data/services/translation/translation_service.dart';
import 'package:altranscribe/features/transcription/realtime_controller.dart';

import 'fakes.dart';

/// Gives the test's window [size] in logical pixels until the test ends.
void useWindow(WidgetTester tester, Size size) {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

/// A controller over fakes, with the parts a test looks at given in their
/// place. Everything else is the controller's own default.
RealtimeController testController({
  AudioService? audio,
  SpeechEngine? engine,
  RecordStore? store,
  TranslationService? translator,
  TranslationService? recordSummarizer,
  ModelCatalog? catalog,
  CredentialStore? credentials,
}) => RealtimeController(
  audio: audio ?? FakeAudio(),
  engine: engine ?? FakeEngine(),
  store: store ?? MemoryStore(),
  translator: translator ?? FakeTranslator(),
  recordSummarizer: recordSummarizer,
  catalog: catalog,
  credentials: credentials,
);

/// A page whose only button opens [dialog], opened once.
Future<void> showTestDialog(WidgetTester tester, Widget dialog) async {
  await tester.pumpWidget(
    MaterialApp(
      home: Builder(
        builder: (context) => TextButton(
          onPressed: () =>
              showDialog<void>(context: context, builder: (_) => dialog),
          child: const Text('Open'),
        ),
      ),
    ),
  );
  await tester.tap(find.text('Open'));
  await tester.pumpAndSettle();
}
