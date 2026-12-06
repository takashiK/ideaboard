import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/widgets.dart' show AppLifecycleState;
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:ideaboard/cloud_auth.dart';
import 'package:ideaboard/cloud_drive.dart';
import 'package:ideaboard/cloud_sync.dart';
import 'package:ideaboard/document.dart';
import 'package:ideaboard/secret_store.dart';

class FakeDrive implements CloudDrive {
  final Map<String, RemoteFile> files = {};
  final Map<String, String> contents = {};
  int uploads = 0;
  int downloads = 0;
  int _next = 0;

  /// Runs before the next upload (simulates another device writing first).
  void Function()? beforeUpload;

  @override
  String get label => 'Fake';

  @override
  Future<List<RemoteFile>> list() async => files.values.toList();

  @override
  Future<String> download(RemoteFile file) async {
    downloads++;
    return contents[file.name]!;
  }

  void put(String name, String content) {
    final old = files[name];
    files[name] = RemoteFile(
      id: old?.id ?? 'r${_next++}',
      name: name,
      version: 'v${_next++}',
      size: content.length,
    );
    contents[name] = content;
  }

  @override
  Future<RemoteFile> upload(
    String name,
    String content, {
    RemoteFile? existing,
  }) async {
    final hook = beforeUpload;
    beforeUpload = null;
    hook?.call();
    final current = files[name];
    if (existing == null
        ? current != null
        : current?.version != existing.version) {
      throw CloudConflict(name);
    }
    uploads++;
    put(name, content);
    return files[name]!;
  }
}

class Device {
  Device(CloudDrive drive) {
    sync = CloudSync(
      drive: drive,
      state: state,
      documents: () => documents,
      adopt: (remote) {
        final known = documents
            .where((d) => d.id == remote.id)
            .fold(-1, (r, d) => d.revision > r ? d.revision : r);
        final stored = BoardDocument(
          id: remote.id,
          name: remote.name,
          pages: remote.pages,
          updatedAt: remote.updatedAt,
          revision: remote.revision > known ? remote.revision : known + 1,
        );
        documents = [...documents.where((d) => d.id != remote.id), stored];
        return stored;
      },
      flushLocal: () async => true,
      holdAdopt: (_) => hold,
    );
  }
  final state = SyncState();
  late final CloudSync sync;
  List<BoardDocument> documents = [];
  bool hold = false;

  BoardDocument doc(String id) => documents.singleWhere((d) => d.id == id);
  void edit(String id, String name) => documents = [
    for (final d in documents)
      d.id == id ? d.copyWith(name: name, revision: d.revision + 1) : d,
  ];
}

void main() {
  test('secrets persist encrypted and unreadable files start empty', () async {
    final dir = await Directory.systemTemp.createTemp('ideaboard_secret');
    addTearDown(() => dir.delete(recursive: true));
    final file = File('${dir.path}/secrets.bin');
    final store = ProtectedFileSecretStore(file, _XorCipher());
    await store.write('token', 'refresh-秘密');
    expect(
      utf8.decode(await file.readAsBytes(), allowMalformed: true),
      isNot(contains('refresh')),
    );
    expect(
      await ProtectedFileSecretStore(file, _XorCipher()).read('token'),
      'refresh-秘密',
    );
    await file.writeAsBytes([1, 2, 3]);
    expect(
      await ProtectedFileSecretStore(file, _XorCipher()).read('token'),
      isNull,
    );
  });

  test('concurrent secret writes preserve keys from both callers', () async {
    final dir = await Directory.systemTemp.createTemp('ideaboard_secret_queue');
    addTearDown(() => dir.delete(recursive: true));
    final file = File('${dir.path}/secrets.bin');
    final store = ProtectedFileSecretStore(file, _SlowCipher());

    await Future.wait([
      store.write('ai.gemini.apiKey', 'gemini-key'),
      store.write('cloud.oneDrive.refreshToken', 'refresh-token'),
    ]);

    final reopened = ProtectedFileSecretStore(file, _SlowCipher());
    expect(await reopened.read('ai.gemini.apiKey'), 'gemini-key');
    expect(await reopened.read('cloud.oneDrive.refreshToken'), 'refresh-token');
  });

  test('DPAPI round-trips on Windows', () async {
    const cipher = DpapiCipher();
    final data = Uint8List.fromList(utf8.encode('token'));
    final protected = await cipher.protect(data);
    expect(protected, isNot(data));
    expect(await cipher.unprotect(protected), data);
  }, skip: !Platform.isWindows);
  test('PKCE S256 matches the RFC 7636 example', () {
    expect(
      pkceChallenge('dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk'),
      'E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM',
    );
  });

  test('loopback sign-in exchanges the code with the PKCE verifier', () async {
    late Map<String, String> tokenRequest;
    final client = MockClient((request) async {
      tokenRequest = request.bodyFields;
      return http.Response(
        jsonEncode({
          'access_token': 'at',
          'refresh_token': 'rt',
          'expires_in': 3600,
        }),
        200,
      );
    });
    late Uri authorize;
    final tokens = await authorizeWithLoopback(
      const OAuthConfig(
        authorizeUrl: 'https://auth.example/authorize',
        tokenUrl: 'https://auth.example/token',
        clientId: 'cid',
        scopes: ['a', 'b'],
      ),
      client: client,
      launch: (uri) async {
        authorize = uri;
        final redirect = Uri.parse(uri.queryParameters['redirect_uri']!);
        final http = HttpClient();
        // A request with a wrong state is ignored.
        final bad = await http.getUrl(
          redirect.replace(queryParameters: {'code': 'x', 'state': 'bad'}),
        );
        expect((await bad.close()).statusCode, 404);
        final good = await http.getUrl(
          redirect.replace(
            queryParameters: {
              'code': 'the-code',
              'state': uri.queryParameters['state']!,
            },
          ),
        );
        expect((await good.close()).statusCode, 200);
        http.close();
        return true;
      },
    );
    expect(tokens.accessToken, 'at');
    expect(tokens.refreshToken, 'rt');
    expect(authorize.queryParameters['code_challenge_method'], 'S256');
    expect(authorize.queryParameters['scope'], 'a b');
    expect(tokenRequest['code'], 'the-code');
    expect(
      pkceChallenge(tokenRequest['code_verifier']!),
      authorize.queryParameters['code_challenge'],
    );
  });

  group('CloudSync', () {
    late FakeDrive drive;
    late Device a, b;
    setUp(() {
      drive = FakeDrive();
      a = Device(drive);
      b = Device(drive);
    });

    test('shares boards between devices without re-uploading', () async {
      final board = BoardDocument.empty(name: 'A');
      a.documents = [board];
      await a.sync.sync();
      expect(drive.uploads, 1);

      await b.sync.sync();
      expect(b.doc(board.id).name, 'A');
      expect(drive.uploads, 1, reason: 'adopted boards are not echoed back');

      await a.sync.sync();
      await b.sync.sync();
      expect(drive.uploads, 1);
      expect(drive.downloads, 1, reason: 'unchanged versions are skipped');
    });

    test('remote edits replace unchanged local boards', () async {
      final board = BoardDocument.empty(name: 'A');
      a.documents = [board];
      await a.sync.sync();
      await b.sync.sync();

      b.edit(board.id, 'B edit');
      await b.sync.sync(pull: false);
      await a.sync.sync();
      expect(a.doc(board.id).name, 'B edit');
      expect(a.documents, hasLength(1));
    });

    test('a held open board is replaced only once released', () async {
      final board = BoardDocument.empty(name: 'A');
      a.documents = [board];
      await a.sync.sync();
      await b.sync.sync();

      b.edit(board.id, 'B edit');
      await b.sync.sync(pull: false);
      a.hold = true;
      await a.sync.pull();
      expect(a.doc(board.id).name, 'A');
      a.hold = false;
      await a.sync.pull();
      expect(a.doc(board.id).name, 'B edit');
    });

    test('edits on both devices keep both versions', () async {
      final board = BoardDocument.empty(name: 'A');
      a.documents = [board];
      await a.sync.sync();
      await b.sync.sync();

      b.edit(board.id, 'from B');
      await b.sync.sync();
      a.edit(board.id, 'from A');
      await a.sync.sync();

      expect(a.doc(board.id).name, 'from A');
      expect(a.sync.conflicts, ['from B（別の端末の変更）']);
      expect(a.documents.map((d) => d.name), contains('from B（別の端末の変更）'));

      await b.sync.sync();
      expect(b.doc(board.id).name, 'from A');
      expect(b.documents, hasLength(2));
      expect(drive.files, hasLength(2));
    });

    test('a write by another device during push is pulled first', () async {
      final board = BoardDocument.empty(name: 'A');
      a.documents = [board];
      await a.sync.sync();
      await b.sync.sync();

      b.edit(board.id, 'B');
      drive.beforeUpload = () => drive.put(
        '${board.id}.json',
        a.doc(board.id).copyWith(name: 'other').encode(),
      );
      await b.sync.sync(pull: false);
      expect(b.documents.map((d) => d.name), contains('other（別の端末の変更）'));
      expect(
        BoardDocument.decode(drive.contents['${board.id}.json']!).name,
        'B',
      );
    });

    test('invalid or mismatched cloud files are ignored', () async {
      drive.put('broken.json', '{');
      drive.put('notes.txt', 'hello');
      final other = BoardDocument.empty(name: 'X');
      drive.put('renamed.json', other.encode());
      await a.sync.sync();
      expect(a.documents, isEmpty);
      final downloads = drive.downloads;
      await a.sync.sync();
      expect(drive.downloads, downloads, reason: 'rejected versions skipped');
    });
  });

  group('OneDriveDrive', () {
    test('lists all pages and maps 412 to a conflict', () async {
      final requests = <http.BaseRequest>[];
      final client = MockClient((request) async {
        requests.add(request);
        if (request.method == 'GET' && !request.url.path.endsWith('/next')) {
          return http.Response(
            jsonEncode({
              'value': [
                {'id': '1', 'name': 'a.json', 'eTag': 'e1', 'file': {}},
                {'id': 'f', 'name': 'folder', 'eTag': 'e', 'folder': {}},
              ],
              '@odata.nextLink': 'https://graph.microsoft.com/next',
            }),
            200,
          );
        }
        if (request.method == 'GET') {
          return http.Response(
            jsonEncode({
              'value': [
                {'id': '2', 'name': 'b.json', 'eTag': 'e2', 'file': {}},
              ],
            }),
            200,
          );
        }
        return http.Response('{}', 412);
      });
      final drive = OneDriveDrive(CloudHttp(_StaticToken(), client: client));
      final files = await drive.list();
      expect(files.map((f) => f.name), ['a.json', 'b.json']);
      expect(requests.first.headers['Authorization'], 'Bearer token');
      await expectLater(
        drive.upload('a.json', '{}', existing: files.first),
        throwsA(isA<CloudConflict>()),
      );
      expect(requests.last.headers['If-Match'], 'e1');
    });

    test('download redirects are followed without the bearer token', () async {
      final requests = <http.BaseRequest>[];
      final client = MockClient((request) async {
        requests.add(request);
        if (request.url.host == 'graph.microsoft.com') {
          return http.Response(
            '',
            302,
            headers: {'location': 'https://files.example/x'},
          );
        }
        return http.Response('content', 200);
      });
      final drive = OneDriveDrive(CloudHttp(_StaticToken(), client: client));
      final text = await drive.download(
        const RemoteFile(id: '1', name: 'a.json', version: 'e'),
      );
      expect(text, 'content');
      expect(requests.last.headers.containsKey('Authorization'), isFalse);
    });
  });

  test('controller uploads edits after a pause and on background', () async {
    final dir = await Directory.systemTemp.createTemp('ideaboard_cloud');
    addTearDown(() => dir.delete(recursive: true));
    final stateFile = File('${dir.path}/cloud_sync.json');
    await (SyncState()..provider = CloudProvider.oneDrive).save(stateFile);
    final drive = FakeDrive();
    var documents = [BoardDocument.empty(name: 'A')];
    final cloud = CloudController(
      stateFile: stateFile,
      documents: () => documents,
      adopt: (d) => d,
      flushLocal: () async => true,
      secrets: MemorySecretStore(),
      driveFactory: (_, _) => drive,
      pushDelay: const Duration(milliseconds: 20),
    );
    addTearDown(cloud.dispose);
    await cloud.load();
    await cloud.syncNow();
    expect(drive.uploads, 1);
    expect(cloud.hasPendingUpload, isFalse);

    documents = [documents.single.copyWith(name: 'B')];
    cloud.markChanged();
    expect(cloud.hasPendingUpload, isTrue);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    await cloud.syncNow(pull: false);
    expect(drive.uploads, 2);
    expect(cloud.hasPendingUpload, isFalse);

    documents = [documents.single.copyWith(name: 'C')];
    cloud
      ..markChanged()
      ..lifecycleChanged(AppLifecycleState.paused);
    await cloud.syncNow(pull: false);
    expect(drive.uploads, 3);
    final saved = SyncState.fromJson(
      jsonDecode(await stateFile.readAsString()),
    );
    expect(
      saved.entries[documents.single.id]?.hash,
      contentHash(documents.single),
    );
  });

  test(
    'unexpected sync errors are reported and do not block later syncs',
    () async {
      final dir = await Directory.systemTemp.createTemp('ideaboard_cloud');
      addTearDown(() => dir.delete(recursive: true));
      final stateFile = File('${dir.path}/cloud_sync.json');
      await (SyncState()..provider = CloudProvider.oneDrive).save(stateFile);
      final drive = _FlakyDrive()..fail = true;
      final board = BoardDocument.empty(name: 'A');
      final cloud = CloudController(
        stateFile: stateFile,
        documents: () => [board],
        adopt: (d) => d,
        flushLocal: () async => true,
        secrets: MemorySecretStore(),
        driveFactory: (_, _) => drive,
      );
      addTearDown(cloud.dispose);
      await cloud.load();
      expect(await cloud.syncNow(), isFalse);
      expect(cloud.lastError, contains('handshake'));
      drive.fail = false;
      expect(await cloud.syncNow(), isTrue);
      expect(drive.uploads, 1);

      await cloud.disconnect();
      final saved = SyncState.fromJson(
        jsonDecode(await stateFile.readAsString()),
      );
      expect(saved.provider, isNull);
      expect(saved.syncedProvider, CloudProvider.oneDrive);
      expect(saved.entries, hasLength(1), reason: 'history kept for reconnect');
    },
  );
}

class _FlakyDrive extends FakeDrive {
  bool fail = false;
  @override
  Future<List<RemoteFile>> list() async {
    if (fail) throw const HandshakeException('handshake');
    return super.list();
  }
}

class _StaticToken implements AccessTokenSource {
  @override
  Future<String> accessToken({bool forceRefresh = false}) async => 'token';
}

class _XorCipher implements SecretCipher {
  Uint8List _xor(Uint8List data) =>
      Uint8List.fromList([for (final b in data) b ^ 0x5a]);
  @override
  Future<Uint8List> protect(Uint8List data) async => _xor(data);
  @override
  Future<Uint8List> unprotect(Uint8List data) async => _xor(data);
}

class _SlowCipher extends _XorCipher {
  @override
  Future<Uint8List> protect(Uint8List data) async {
    await Future<void>.delayed(const Duration(milliseconds: 10));
    return super.protect(data);
  }
}
