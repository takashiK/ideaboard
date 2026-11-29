import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:ideaboard/background_sync.dart';
import 'package:ideaboard/cloud_drive.dart';
import 'package:ideaboard/cloud_sync.dart';
import 'package:ideaboard/document.dart';
import 'package:ideaboard/secret_store.dart';
import 'package:ideaboard/storage.dart';

import 'cloud_sync_test.dart' show FakeDrive;

void main() {
  late Directory root;
  late DocumentStore store;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('ideaboard_bg');
    final boards = Directory('${root.path}/boards')..createSync();
    store = DocumentStore(boards);
  });
  tearDown(() => root.delete(recursive: true));

  Future<void> connect() => (SyncState()..provider = CloudProvider.oneDrive)
      .save(File('${root.path}/cloud_sync.json'));

  test('uploads boards saved before the app process was killed', () async {
    await connect();
    final local = BoardDocument.empty(name: 'Local');
    await store.save(local);
    final drive = FakeDrive();
    final remote = BoardDocument.empty(name: 'Remote');
    drive.put('${remote.id}.json', remote.encode());

    final outcome = await runBackgroundSync(
      store,
      secrets: MemorySecretStore(),
      driveFactory: (_, _) => drive,
    );

    expect(outcome, BackgroundOutcome.done);
    expect(drive.files.keys, contains('${local.id}.json'));
    // Boards from the other device are stored locally as well.
    final saved = await store.loadAll();
    expect(saved.map((d) => d.name), containsAll(['Local', 'Remote']));
    final state = SyncState.fromJson(
      jsonDecode(File('${root.path}/cloud_sync.json').readAsStringSync()),
    );
    expect(state.entries[local.id]?.hash, contentHash(local));
  });

  test('asks the job to retry while offline and does nothing when signed '
      'out', () async {
    await store.save(BoardDocument.empty(name: 'A'));
    final drive = _OfflineDrive();
    expect(
      await runBackgroundSync(
        store,
        secrets: MemorySecretStore(),
        driveFactory: (_, _) => drive,
      ),
      BackgroundOutcome.done,
      reason: 'not connected',
    );

    await connect();
    expect(
      await runBackgroundSync(
        store,
        secrets: MemorySecretStore(),
        driveFactory: (_, _) => drive,
      ),
      BackgroundOutcome.retry,
    );
    expect(drive.uploads, 0);
  });
}

class _OfflineDrive extends FakeDrive {
  @override
  Future<List<RemoteFile>> list() async =>
      throw const SocketException('offline');
}
