// Separate Windows development entry point. The normal app never installs
// this observer. The first matching direct-translation source claims the file.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:altranscribe/data/services/cloud/cloud_live_session.dart';
import 'package:altranscribe/main.dart' as app;
import 'package:flutter/foundation.dart';

void enableGeminiTrace() {
  if (kDebugMode && Platform.isWindows) {
    GeminiTrace.open = _Capture.open;
  }
}

Future<void> main() async {
  enableGeminiTrace();
  await app.main();
}

@pragma('vm:entry-point')
void captionMain() => app.captionMain();

class _Capture implements GeminiTrace {
  _Capture(String path) {
    _done = _write(path);
  }

  static GeminiTrace? open(String source) {
    final env = Platform.environment;
    final path = env['ALTRANSCRIBE_GEMINI_TRACE'];
    if (source != env['ALTRANSCRIBE_GEMINI_TRACE_SOURCE'] ||
        path == null ||
        path.isEmpty) {
      return null;
    }
    GeminiTrace.open = null;
    return _Capture(path);
  }

  final _clock = Stopwatch()..start();
  final _bytes = StreamController<List<int>>();
  late final Future<void> _done;
  bool _failed = false;
  int _sequence = 0, _queued = 0;

  @override
  void receive(int connection, int audioMs, Object payload) {
    if (_failed || _bytes.isClosed) return;
    try {
      final line = jsonEncode({
        'seq': _sequence++,
        'tMs': _clock.elapsedMicroseconds / 1000,
        'connection': connection,
        'audioMs': audioMs,
        if (payload is String)
          'payload': payload
        else
          'payloadBase64': base64Encode(payload as List<int>),
      });
      final buffer = utf8.encode('$line\n');
      _queued += buffer.length;
      if (_queued > 8 * 1024 * 1024) {
        // Disable a stalled diagnostic instead of retaining unbounded audio.
        _disable();
        return;
      }
      _bytes.add(buffer);
    } catch (_) {
      _disable();
    }
  }

  void _disable() {
    if (_failed) return;
    _failed = true;
    if (!_bytes.isClosed) unawaited(_bytes.close());
    debugPrint('Gemini trace unavailable or incomplete.');
  }

  @override
  Future<void> close() {
    if (!_bytes.isClosed) unawaited(_bytes.close());
    return _done.timeout(const Duration(seconds: 2), onTimeout: _disable);
  }

  // Windows PowerShell's FileStream overload sets the private DACL at
  // creation. Never truncate an existing file, follow a junction, accept a
  // network destination or pass the payload to a child process.
  static const _writer = r'''
$ErrorActionPreference = 'Stop'
$p = $env:TRACE_DEST
if ($p -notmatch '^[A-Za-z]:\\[^:]*\\[\w.-]+\.jsonl$') {exit 2}
$p = [IO.Path]::GetFullPath($p)
$drive = [IO.DriveInfo]::new([IO.Path]::GetPathRoot($p))
if ($drive.DriveType -ne 'Fixed' -or $drive.DriveFormat -ne 'NTFS') {exit 2}
$dir = [IO.Directory]::GetParent($p)
while ($dir) {
  if (!$dir.Exists -or ($dir.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
      (Test-Path -LiteralPath ([IO.Path]::Combine($dir.FullName,'.git')))) {exit 2}
  $dir = $dir.Parent
}
$owner = [Security.Principal.WindowsIdentity]::GetCurrent().User
$acl = [Security.AccessControl.FileSecurity]::new()
$acl.SetOwner($owner)
$acl.SetAccessRuleProtection($true,$false)
$acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($owner,'FullControl','Allow'))
$file = [IO.FileStream]::new($p,[IO.FileMode]::CreateNew,[Security.AccessControl.FileSystemRights]::Write,[IO.FileShare]::None,65536,[IO.FileOptions]::SequentialScan,$acl)
$file.Dispose()
''';

  Future<void> _write(String path) async {
    IOSink? sink;
    try {
      final windows = Platform.environment['SystemRoot']!;
      final creation = await Process.run(
        '$windows\\System32\\WindowsPowerShell\\v1.0\\powershell.exe',
        [
          '-NoProfile',
          '-NonInteractive',
          '-WindowStyle',
          'Hidden',
          '-Command',
          _writer,
        ],
        includeParentEnvironment: false,
        environment: {'SystemRoot': windows, 'TRACE_DEST': path},
      ).timeout(const Duration(seconds: 5));
      if (_failed ||
          creation.exitCode != 0 ||
          await FileSystemEntity.type(path, followLinks: false) !=
              FileSystemEntityType.file) {
        _disable();
        return;
      }
      sink = File(path).openWrite(mode: FileMode.writeOnlyAppend);
      unawaited(sink.done.catchError((Object _) => _disable()));
      await sink.addStream(
        _bytes.stream.map((buffer) {
          _queued -= buffer.length;
          return buffer;
        }),
      );
      await sink.flush();
    } catch (_) {
      _disable();
    } finally {
      try {
        await sink?.close();
      } catch (_) {
        _disable();
      }
    }
  }
}
