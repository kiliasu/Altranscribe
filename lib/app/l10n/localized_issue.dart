import 'package:altranscribe/data/services/cloud/cloud_provider.dart';

import 'strings.dart';

String localizedIssue(String value, bool english) {
  String t(String key) => strings[key]![english ? 1 : 0];
  final platformCode = RegExp(r'^PlatformException\(([^,]+),')
      .firstMatch(value)
      ?.group(1);
  final key =
      platformCode ??
      value.replaceFirst(RegExp(r'^(FormatException|Bad state):\s*'), '');
  // Older records may have stored the entire response after the status.
  final http = RegExp(r'^(?:llmHttpError: |HttpException: LLM )(\d{3})(?::|$)')
      .firstMatch(key);
  if (http != null) {
    return t('llmHttpError').replaceFirst('{status}', http[1]!);
  }
  // A provider may return a status without a dedicated explanation.
  // Keep specific guidance for authentication, quotas and known failures.
  final cloud = RegExp(r'^cloudHttp(\d{3})$').firstMatch(key);
  if (cloud != null && !strings.containsKey(key)) {
    return t('cloudHttpError').replaceFirst('{status}', cloud[1]!);
  }
  if (key.startsWith('HttpException: LLM:')) return t('llmServiceError');
  // Older records can contain an entire process log or socket exception.
  if (key.startsWith('fileDecodeFailed:')) return t('fileDecodeFailed');
  if (key.startsWith('microphone:') || key.startsWith('system:')) {
    if (key.toLowerCase().contains('0x80070005')) {
      return t('audioPermissionDenied');
    }
    return t(key.startsWith('system:') ? 'systemAudioLost' : 'microphoneLost');
  }
  if (key.startsWith('audio: Audio event buffer overflow')) return t('tooSlow');
  if (RegExp(
        r'^(?:SocketException|HandshakeException|ClientException|TimeoutException|HttpException):',
      ).hasMatch(key) &&
      !key.contains('model startup exceeded')) {
    return t('serviceUnavailable');
  }
  if (key.startsWith('ProcessException:') ||
      key.contains(' is not running.') ||
      key.contains('model startup exceeded')) {
    return t('speechUnavailable');
  }
  // Free and needed gigabytes follow the key.
  final memory = RegExp(r'^transcribeMemory: (\S+) (\S+)$').firstMatch(key);
  if (memory != null) {
    return t('transcribeMemory')
        .replaceFirst('{free}', memory[1]!)
        .replaceFirst('{needed}', memory[2]!);
  }
  // The model follows the key.
  final model = RegExp(r'^cloudModelUnavailable: (\S+)$').firstMatch(key);
  if (model != null) {
    return t('cloudModelUnavailable')
        .replaceFirst('{model}', SpeechProviderInfo.displayName(model[1]!));
  }
  // Needed and total gigabytes follow the key.
  final short = RegExp(r'^gpuMemoryShort: (\S+) (\S+)$').firstMatch(key);
  if (short != null) {
    return t('gpuMemoryShort')
        .replaceFirst('{need}', short[1]!)
        .replaceFirst('{total}', short[2]!);
  }
  return strings.containsKey(key) ? t(key) : value;
}
