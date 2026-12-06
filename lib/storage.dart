import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

import 'document.dart';

/// Shared size limit for JSON import and export so every export can be re-imported.
const int maxDocumentBytes = 256 * 1024 * 1024;

class DocumentStore {
  DocumentStore(this.directory);
  final Directory directory;

  static Future<DocumentStore> open() async {
    final root = await getApplicationSupportDirectory();
    final directory = Directory('${root.path}${Platform.pathSeparator}boards');
    await directory.create(recursive: true);
    return DocumentStore(directory);
  }

  File _file(String id, [String suffix = '.json']) {
    if (!RegExp(r'^[a-zA-Z0-9_-]{1,100}$').hasMatch(id)) {
      throw const FormatException('Unsafe document ID');
    }
    return File('${directory.path}${Platform.pathSeparator}$id$suffix');
  }

  /// Files that could not be decoded during the last [loadAll]. They are moved
  /// to the `quarantine` folder so one broken file never blocks other boards.
  final List<String> quarantined = [];

  Future<List<BoardDocument>> loadAll() async {
    final documents = <String, BoardDocument>{};
    quarantined.clear();
    // Backups recover an interrupted replacement.
    final files = await directory
        .list()
        .where(
          (f) =>
              f is File &&
              (f.path.endsWith('.json') || f.path.endsWith('.bak')),
        )
        .toList();
    files.sort((a, b) => a.path.compareTo(b.path));
    for (final entity in files) {
      final file = File(entity.path);
      final BoardDocument document;
      try {
        // utf8.decode throws FormatException (readAsString would wrap it).
        document = BoardDocument.decode(utf8.decode(await file.readAsBytes()));
      } on FormatException {
        await _quarantine(file);
        continue;
      }
      final existing = documents[document.id];
      if (existing == null ||
          document.revision > existing.revision ||
          (document.revision == existing.revision &&
              document.updatedAt.isAfter(existing.updatedAt))) {
        documents[document.id] = document;
      }
    }
    return documents.values.toList()
      ..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
  }

  Future<void> _quarantine(File file) async {
    final name = file.uri.pathSegments.last;
    quarantined.add(name);
    final folder = Directory(
      '${directory.path}${Platform.pathSeparator}quarantine',
    );
    await folder.create(recursive: true);
    final stamp = DateTime.now().millisecondsSinceEpoch;
    // Never delete user data; keep the broken file for manual recovery.
    await file.rename('${folder.path}${Platform.pathSeparator}$stamp-$name');
  }

  Future<void> save(BoardDocument document) async {
    final target = _file(document.id);
    final pending = _file(document.id, '.tmp');
    final backup = _file(document.id, '.bak');
    await pending.writeAsString(document.encode(), encoding: utf8, flush: true);
    if (await target.exists()) {
      if (await backup.exists()) await backup.delete();
      await target.rename(backup.path);
    }
    await pending.rename(target.path);
    if (await backup.exists()) await backup.delete();
  }

  /// Removes board [id] from the board list. The files are moved to the
  /// `trash` folder rather than erased so a mistaken deletion can be
  /// recovered by hand.
  Future<void> delete(String id) async {
    final folder = Directory('${directory.path}${Platform.pathSeparator}trash');
    final stamp = DateTime.now().millisecondsSinceEpoch;
    for (final suffix in const ['.json', '.bak']) {
      final file = _file(id, suffix);
      if (!await file.exists()) continue;
      await folder.create(recursive: true);
      await file.rename(
        '${folder.path}${Platform.pathSeparator}$stamp-$id$suffix',
      );
    }
    final pending = _file(id, '.tmp');
    if (await pending.exists()) await pending.delete();
  }
}

class DocumentSaveQueue {
  DocumentSaveQueue(this.store, {this.onStatus, this.onError});
  final DocumentStore store;
  final void Function()? onStatus;
  final void Function(FileSystemException)? onError;
  final Map<String, BoardDocument> _pending = {};
  final Map<String, int> _savedRevisions = {};
  Future<bool>? _active;
  FileSystemException? lastError;
  bool get hasPending => _pending.isNotEmpty;
  bool get isSaving => _active != null;

  /// Newest revision queued or saved in this session, or -1.
  int revisionOf(String id) =>
      _pending[id]?.revision ?? _savedRevisions[id] ?? -1;

  void enqueue(BoardDocument document) {
    final newest =
        _pending[document.id]?.revision ?? _savedRevisions[document.id] ?? -1;
    if (document.revision < newest) {
      throw StateError('Cannot save a stale revision');
    }
    _pending[document.id] = document;
    onStatus?.call();
  }

  /// Forgets unsaved changes of a board that is being deleted. Call after
  /// [flush] completes so no write of it is in flight.
  void discard(String id) {
    _pending.remove(id);
    _savedRevisions.remove(id);
    onStatus?.call();
  }

  Future<bool> flush() {
    return _active ??= _drain().whenComplete(() {
      _active = null;
      onStatus?.call();
    });
  }

  Future<bool> _drain() async {
    // Keep the latest snapshot pending until it is durably saved. A failed
    // older write can never restore itself over a more recent queued edit.
    while (_pending.isNotEmpty) {
      final snapshot = _pending.values.first;
      try {
        await store.save(snapshot);
      } on FileSystemException catch (error) {
        lastError = error;
        onError?.call(error);
        return false;
      }
      _savedRevisions[snapshot.id] = snapshot.revision;
      if (identical(_pending[snapshot.id], snapshot)) {
        _pending.remove(snapshot.id);
      }
      lastError = null;
      onStatus?.call();
    }
    return true;
  }
}
