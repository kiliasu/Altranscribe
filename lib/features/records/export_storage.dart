import 'dart:io';

/// Both export paths reserve a new name before writing and discard only a
/// file they created. A concurrent save must never truncate another file.
Future<void> writeNewExport(
  File target,
  Future<void> Function(File file) write,
) async {
  await target.create(exclusive: true);
  try {
    await write(target);
  } catch (_) {
    await _discard(target);
    rethrow;
  }
}

/// Returns false if the save dialog needs to confirm the destination again.
/// [canReplace] applies only to the exact name returned by the native picker.
Future<bool> writeExportFile(
  File target, {
  required bool canReplace,
  required Future<void> Function(File file) write,
}) async {
  final previous = canReplace ? await target.stat() : null;
  if (previous == null || previous.type != FileSystemEntityType.file) {
    try {
      await writeNewExport(target, write);
      return true;
    } on PathExistsException {
      return false;
    }
  }

  // Keep the original intact until the whole document has been flushed.
  // Staying in the same folder lets us commit with a single rename.
  final staging = await target.parent.createTemp('.altranscribe-');
  final pending = File('${staging.path}${Platform.pathSeparator}export.tmp');
  try {
    await write(pending);
    final current = await target.stat();
    if (current.type != previous.type ||
        current.size != previous.size ||
        current.modified != previous.modified ||
        current.changed != previous.changed) {
      return false;
    }
    await pending.rename(target.path);
    return true;
  } finally {
    await _discard(pending);
    await _discard(staging);
  }
}

Future<void> _discard(FileSystemEntity entity) async {
  try {
    if (await entity.exists()) await entity.delete();
  } on FileSystemException {
    // A cleanup error must not mask the original failure or a successful save.
  }
}
