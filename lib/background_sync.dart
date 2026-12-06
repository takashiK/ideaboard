import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/services.dart';

import 'cloud_auth.dart' show UrlLauncher;
import 'cloud_sync.dart';
import 'document.dart';
import 'secret_store.dart';
import 'storage.dart';

/// Builds the cloud controller with the files shared by the app and the
/// Android background worker (same sync state, same encrypted tokens).
CloudController createCloudController(
  DocumentStore store, {
  required List<BoardDocument> Function() documents,
  required AdoptDocument adopt,
  required Future<bool> Function() flushLocal,
  bool Function(String id)? holdAdopt,
  UrlLauncher? launch,
  SecretStore? secrets,
  DriveFactory? driveFactory,
}) {
  return CloudController(
    stateFile: File(
      '${store.directory.parent.path}${Platform.pathSeparator}cloud_sync.json',
    ),
    documents: documents,
    adopt: adopt,
    flushLocal: flushLocal,
    holdAdopt: holdAdopt,
    secrets: secrets ?? secretStoreFor(store),
    launch: launch,
    driveFactory: driveFactory,
  );
}

SecretStore secretStoreFor(DocumentStore store) {
  final cipher = SecretCipher.forPlatform();
  if (cipher == null) return MemorySecretStore();
  return ProtectedFileSecretStore(
    File(
      '${store.directory.parent.path}${Platform.pathSeparator}cloud_secrets.bin',
    ),
    cipher,
  );
}

/// Result reported to the Android worker.
enum BackgroundOutcome { done, retry }

/// Uploads (and pulls) without UI: used by the Android worker when the app
/// process was killed after going to the background, so edits still reach
/// the cloud before the app is opened again.
Future<BackgroundOutcome> runBackgroundSync(
  DocumentStore store, {
  SecretStore? secrets,
  DriveFactory? driveFactory,
}) async {
  var documents = await store.loadAll();
  final queue = DocumentSaveQueue(store);
  BoardDocument adopt(BoardDocument remote) {
    final known = documents
        .where((d) => d.id == remote.id)
        .fold(queue.revisionOf(remote.id), (r, d) => math.max(r, d.revision));
    final stored = BoardDocument(
      id: remote.id,
      name: remote.name,
      pages: remote.pages,
      updatedAt: remote.updatedAt,
      revision: math.max(remote.revision, known + 1),
    );
    queue.enqueue(stored);
    documents = [...documents.where((d) => d.id != stored.id), stored];
    return stored;
  }

  final cloud = createCloudController(
    store,
    documents: () => documents,
    adopt: adopt,
    flushLocal: queue.flush,
    secrets: secrets,
    driveFactory: driveFactory,
  );
  try {
    await cloud.load(autoSync: false);
    if (!cloud.connected) return BackgroundOutcome.done;
    final ok = await cloud.syncNow();
    final saved = await queue.flush();
    // Sign-in problems need the user; retrying in the background is useless.
    return (ok && saved) || cloud.needsReconnect
        ? BackgroundOutcome.done
        : BackgroundOutcome.retry;
  } finally {
    cloud.dispose();
  }
}

/// Bridge to the Android WorkManager job (MainActivity.kt / CloudSyncWorker).
class BackgroundSyncChannel {
  static const channel = MethodChannel('ideaboard/background');

  static bool get supported => Platform.isAndroid;

  /// Queues an upload job that survives the app process being killed. It
  /// waits for a network connection and retries with backoff.
  static Future<void> schedule() async {
    if (!supported) return;
    try {
      await channel.invokeMethod<void>('schedule');
    } on PlatformException {
      // Best effort: the foreground upload is still running.
    } on MissingPluginException {
      // Older native side.
    }
  }

  /// Waits until a background job using a separate engine has stopped, so
  /// the app never edits the same files concurrently with it. Native code
  /// aborts that job as soon as the app engine starts, so this is short; the
  /// timeout only guards against a stuck native side.
  static Future<void> waitIdle({
    Duration timeout = const Duration(seconds: 30),
  }) async {
    if (!supported) return;
    try {
      await channel.invokeMethod<void>('waitIdle').timeout(timeout);
    } on TimeoutException {
      // Proceed: a stuck job must not keep the app from starting.
    } on PlatformException {
      // Ignore.
    } on MissingPluginException {
      // Ignore.
    }
  }

  /// Lets the worker reuse the running app: [run] saves and uploads.
  static void handleRequests(Future<BackgroundOutcome> Function() run) {
    if (!supported) return;
    channel.setMethodCallHandler((call) async {
      if (call.method != 'run') {
        throw MissingPluginException('Unknown method ${call.method}');
      }
      return (await run()).name;
    });
  }

  /// Reports the result of [runBackgroundSync] from the headless engine.
  static Future<void> finished(BackgroundOutcome outcome) =>
      channel.invokeMethod<void>('finished', outcome.name);
}
