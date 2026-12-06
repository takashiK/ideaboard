import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/widgets.dart' show AppLifecycleState, ChangeNotifier;
import 'package:http/http.dart' as http;

import 'cloud_auth.dart';
import 'cloud_drive.dart';
import 'document.dart';
import 'secret_store.dart';
import 'storage.dart' show maxDocumentBytes;

export 'secret_store.dart' show SecretStore;

enum CloudProvider {
  oneDrive('OneDrive'),
  googleDrive('Google Drive');

  const CloudProvider(this.label);
  final String label;

  static CloudProvider? parse(Object? name) {
    for (final provider in values) {
      if (provider.name == name) return provider;
    }
    return null;
  }
}

const _defaultClientIds = {
  CloudProvider.oneDrive: String.fromEnvironment(
    'IDEABOARD_ONEDRIVE_CLIENT_ID',
  ),
  CloudProvider.googleDrive: String.fromEnvironment(
    'IDEABOARD_GOOGLE_CLIENT_ID',
  ),
};
const _defaultGoogleSecret = String.fromEnvironment(
  'IDEABOARD_GOOGLE_CLIENT_SECRET',
);

OAuthConfig oauthConfig(
  CloudProvider provider,
  String clientId, {
  String? clientSecret,
}) => switch (provider) {
  CloudProvider.oneDrive => OAuthConfig(
    authorizeUrl:
        'https://login.microsoftonline.com/common/oauth2/v2.0/authorize',
    tokenUrl: 'https://login.microsoftonline.com/common/oauth2/v2.0/token',
    clientId: clientId,
    scopes: const ['Files.ReadWrite.AppFolder', 'offline_access'],
    // Microsoft accepts any port for http://localhost redirect URIs.
    redirectHost: 'localhost',
  ),
  CloudProvider.googleDrive => OAuthConfig(
    authorizeUrl: 'https://accounts.google.com/o/oauth2/v2/auth',
    tokenUrl: 'https://oauth2.googleapis.com/token',
    clientId: clientId,
    clientSecret: clientSecret,
    scopes: const ['https://www.googleapis.com/auth/drive.file'],
    extraParams: const {'access_type': 'offline', 'prompt': 'consent'},
  ),
};

/// What was last synchronized for one board: the remote file and version, and
/// the content hash both sides had at that moment.
class SyncEntry {
  const SyncEntry({
    required this.remoteId,
    required this.version,
    required this.hash,
  });
  final String remoteId;
  final String version;
  final String hash;

  Map<String, dynamic> toJson() => {
    'remoteId': remoteId,
    'version': version,
    'hash': hash,
  };

  static SyncEntry? fromJson(Object? json) {
    if (json is! Map) return null;
    final remoteId = json['remoteId'], version = json['version'];
    final hash = json['hash'];
    if (remoteId is! String || version is! String || hash is! String) {
      return null;
    }
    return SyncEntry(remoteId: remoteId, version: version, hash: hash);
  }
}

/// Persistent, non-secret sync settings (`cloud_sync.json`).
class SyncState {
  CloudProvider? provider;

  /// Provider that [entries] belong to (kept while disconnected).
  CloudProvider? syncedProvider;
  final Map<CloudProvider, String> clientIds = {};
  final Map<String, SyncEntry> entries = {};
  DateTime? lastSync;

  Map<String, dynamic> toJson() => {
    'provider': provider?.name,
    'syncedProvider': syncedProvider?.name,
    'clientIds': {for (final e in clientIds.entries) e.key.name: e.value},
    'lastSync': lastSync?.toUtc().toIso8601String(),
    'entries': {for (final e in entries.entries) e.key: e.value.toJson()},
  };

  static SyncState fromJson(Object? json) {
    final state = SyncState();
    if (json is! Map) return state;
    state.provider = CloudProvider.parse(json['provider']);
    state.syncedProvider =
        CloudProvider.parse(json['syncedProvider']) ?? state.provider;
    if (json['clientIds'] case final Map ids) {
      for (final MapEntry(:key, :value) in ids.entries) {
        if (CloudProvider.parse(key) case final provider?
            when value is String) {
          state.clientIds[provider] = value;
        }
      }
    }
    if (json['lastSync'] case final String time) {
      state.lastSync = DateTime.tryParse(time);
    }
    if (json['entries'] case final Map entries) {
      for (final MapEntry(:key, :value) in entries.entries) {
        if (SyncEntry.fromJson(value) case final entry? when key is String) {
          state.entries[key] = entry;
        }
      }
    }
    return state;
  }

  static Future<SyncState> load(File file) async {
    try {
      return fromJson(jsonDecode(await file.readAsString()));
    } on FileSystemException {
      return SyncState();
    } on FormatException {
      return SyncState();
    }
  }

  Future<void> save(File file) async {
    final pending = File('${file.path}.tmp');
    await pending.writeAsString(jsonEncode(toJson()), flush: true);
    await pending.rename(file.path);
  }
}

final _hashes = Expando<String>();

/// Hash of the user-visible content (name and pages). Revision and timestamp
/// differ between devices and must not cause uploads by themselves.
String contentHash(BoardDocument document) => _hashes[document] ??= sha256
    .convert(
      utf8.encode(
        jsonEncode([
          document.name,
          [for (final page in document.pages) page.toJson()],
        ]),
      ),
    )
    .toString();

final _fileName = RegExp(r'^([a-zA-Z0-9_-]{1,100})\.json$');

/// Stores [remote] locally (synchronously replacing the in-memory board) and
/// returns the stored document.
typedef AdoptDocument = BoardDocument Function(BoardDocument remote);

/// Offline-first mirror of local boards to one cloud folder (`<id>.json`).
/// Local files stay authoritative; edits on both sides keep both versions.
class CloudSync {
  CloudSync({
    required this.drive,
    required this.state,
    required this.documents,
    required this.adopt,
    required this.flushLocal,
    this.holdAdopt,
  });
  final CloudDrive drive;
  final SyncState state;
  final List<BoardDocument> Function() documents;
  final AdoptDocument adopt;
  final Future<bool> Function() flushLocal;

  /// True while a board must not be replaced in place (e.g. it is open and
  /// a voice memo is being recorded); the remote version is retried later.
  final bool Function(String id)? holdAdopt;
  final Map<String, String> _rejected = {};

  /// Downloaded copies of boards that were edited on both devices.
  final List<String> conflicts = [];

  Future<void> pull() async {
    final remote = await drive.list();
    final remoteIds = {for (final f in remote) f.id};
    // A file deleted in the cloud is recreated on the next push.
    state.entries.removeWhere((_, e) => !remoteIds.contains(e.remoteId));
    for (final file in remote) {
      final id = _fileName.firstMatch(file.name)?.group(1);
      if (id == null) continue;
      final entry = state.entries[id];
      if (entry != null &&
          entry.remoteId == file.id &&
          entry.version == file.version) {
        continue;
      }
      if (_rejected[file.id] == file.version) continue;
      if ((file.size ?? 0) > maxDocumentBytes) {
        _rejected[file.id] = file.version;
        continue;
      }
      final BoardDocument incoming;
      try {
        incoming = BoardDocument.decode(await drive.download(file));
        if (incoming.id != id) throw const FormatException('ID mismatch');
      } on FormatException {
        _rejected[file.id] = file.version;
        continue;
      }
      final remoteHash = contentHash(incoming);
      // Check and adopt synchronously so no local edit can slip in between.
      final local = documents().where((d) => d.id == id).firstOrNull;
      final localHash = local == null ? null : contentHash(local);
      if (localHash != remoteHash) {
        if (local == null || (entry != null && localHash == entry.hash)) {
          if (local != null && (holdAdopt?.call(id) ?? false)) continue;
          adopt(incoming);
        } else {
          final copy = BoardDocument(
            id: newId(),
            name: '${incoming.name}（別の端末の変更）',
            pages: incoming.pages,
            updatedAt: incoming.updatedAt,
          );
          adopt(copy);
          conflicts.add(copy.name);
          // Remember the remote version so the local board can replace it.
          state.entries[id] = SyncEntry(
            remoteId: file.id,
            version: file.version,
            hash: entry?.hash ?? '',
          );
          continue;
        }
      }
      state.entries[id] = SyncEntry(
        remoteId: file.id,
        version: file.version,
        hash: remoteHash,
      );
    }
  }

  /// Uploads changed boards; returns false if the cloud changed meanwhile.
  Future<bool> push() async {
    if (!await flushLocal()) {
      throw const CloudException('ローカル保存に失敗したため送信できません。');
    }
    var conflict = false;
    for (final document in documents()) {
      final hash = contentHash(document);
      final entry = state.entries[document.id];
      if (entry?.hash == hash) continue;
      try {
        final stored = await drive.upload(
          '${document.id}.json',
          document.encode(),
          existing: entry == null
              ? null
              : RemoteFile(
                  id: entry.remoteId,
                  name: '${document.id}.json',
                  version: entry.version,
                ),
        );
        state.entries[document.id] = SyncEntry(
          remoteId: stored.id,
          version: stored.version,
          hash: hash,
        );
      } on CloudConflict {
        conflict = true;
      }
    }
    return !conflict;
  }

  Future<void> sync({bool pull = true}) async {
    if (pull) await this.pull();
    if (await push()) return;
    await this.pull();
    if (!await push()) {
      throw const CloudException('他の端末と同時に更新されています。しばらくして再試行します。');
    }
  }
}

class _Tokens implements AccessTokenSource {
  _Tokens(this.config, this.secrets, this.key, this.client);
  final OAuthConfig config;
  final SecretStore secrets;
  final String key;
  final http.Client client;
  OAuthTokens? current;

  @override
  Future<String> accessToken({bool forceRefresh = false}) async {
    if (current case final tokens? when !forceRefresh && tokens.isFresh) {
      return tokens.accessToken;
    }
    final refresh = current?.refreshToken ?? await secrets.read(key);
    if (refresh == null) {
      throw const OAuthException('クラウドに再接続してください。', reauthenticate: true);
    }
    final tokens = await refreshTokens(config, refresh, client: client);
    current = tokens;
    if (tokens.refreshToken != refresh) {
      await secrets.write(key, tokens.refreshToken);
    }
    return tokens.accessToken;
  }
}

typedef DriveFactory = CloudDrive Function(
  CloudProvider provider,
  AccessTokenSource tokens,
);

/// App-facing sync controller: owns settings, credentials, scheduling and
/// status. All sync runs are serialized.
class CloudController extends ChangeNotifier {
  CloudController({
    required this.stateFile,
    required this.documents,
    required this.adopt,
    required this.flushLocal,
    required this.secrets,
    this.holdAdopt,
    http.Client? client,
    this.launch,
    this.driveFactory,
    this.pushDelay = const Duration(seconds: 3),
    this.pollInterval = const Duration(minutes: 2),
    this.retryDelay = const Duration(seconds: 30),
  }) : client = client ?? http.Client();

  final File stateFile;
  final List<BoardDocument> Function() documents;
  final AdoptDocument adopt;
  final Future<bool> Function() flushLocal;
  final SecretStore secrets;
  final bool Function(String id)? holdAdopt;
  final http.Client client;
  final UrlLauncher? launch;
  final DriveFactory? driveFactory;
  final Duration pushDelay;
  final Duration pollInterval;
  final Duration retryDelay;

  SyncState _state = SyncState();
  _Tokens? _tokens;
  CloudSync? _engine;
  Future<bool>? _running;
  Future<bool>? _queued;
  bool _queuedPull = false;
  bool _pulled = false;
  bool _disposed = false;
  int _changes = 0;
  int _uploadedChanges = 0;
  DateTime? _lastPull;
  Timer? _pushTimer;
  Timer? _pollTimer;

  CloudProvider? get provider => _state.provider;
  bool get connected => _state.provider != null;
  bool get busy => _running != null;
  DateTime? get lastSync => _state.lastSync;
  String? lastError;
  bool needsReconnect = false;
  bool get hasPendingUpload => connected && _changes != _uploadedChanges;

  /// Names of boards copied because they were edited on two devices.
  final List<String> conflicts = [];

  String clientId(CloudProvider provider) =>
      _state.clientIds[provider] ?? _defaultClientIds[provider]!;
  Future<String> googleSecret() async =>
      await secrets.read(_secretKey) ?? _defaultGoogleSecret;

  static const _secretKey = 'cloud.googleDrive.clientSecret';
  static String _refreshKey(CloudProvider p) => 'cloud.${p.name}.refreshToken';

  /// Restores the saved connection. With [autoSync] it also starts polling
  /// and an initial sync (the app); the background worker drives it itself.
  Future<void> load({bool autoSync = true}) async {
    _state = await SyncState.load(stateFile);
    await _activate();
    _notify();
    if (connected && autoSync) {
      _startPolling();
      unawaited(syncNow());
    }
  }

  Future<void> _activate() async {
    final provider = _state.provider;
    if (provider == null) {
      _tokens = null;
      _engine = null;
      return;
    }
    final tokens = _Tokens(
      oauthConfig(
        provider,
        clientId(provider),
        clientSecret: await googleSecret(),
      ),
      secrets,
      _refreshKey(provider),
      client,
    );
    _tokens = tokens;
    _engine = CloudSync(
      drive: (driveFactory ?? _defaultDrive)(provider, tokens),
      state: _state,
      documents: documents,
      adopt: adopt,
      flushLocal: flushLocal,
      holdAdopt: holdAdopt,
    );
  }

  CloudDrive _defaultDrive(CloudProvider provider, AccessTokenSource tokens) {
    final api = CloudHttp(tokens, client: client);
    return switch (provider) {
      CloudProvider.oneDrive => OneDriveDrive(api),
      CloudProvider.googleDrive => GoogleDriveDrive(api),
    };
  }

  /// Signs in through the browser and starts syncing to [provider].
  Future<void> connect(
    CloudProvider provider, {
    required String clientId,
    String? clientSecret,
  }) async {
    final launch = this.launch;
    if (launch == null) throw const OAuthException('ブラウザを開けません。');
    clientId = clientId.trim();
    if (clientId.isEmpty) throw const OAuthException('クライアントIDを入力してください。');
    await _idle();
    final secret = clientSecret?.trim();
    final tokens = await authorizeWithLoopback(
      oauthConfig(provider, clientId, clientSecret: secret),
      launch: launch,
      client: client,
    );
    if (tokens.refreshToken == null) {
      throw const OAuthException('リフレッシュトークンを取得できませんでした。');
    }
    await secrets.write(_refreshKey(provider), tokens.refreshToken);
    if (provider == CloudProvider.googleDrive) {
      await secrets.write(
        _secretKey,
        secret == null || secret.isEmpty ? null : secret,
      );
    }
    // Keep the sync history when reconnecting to the same provider: without
    // it, boards edited elsewhere meanwhile would look like conflicts and the
    // stale local copy would win. History of another provider is useless.
    if (_state.syncedProvider != provider) {
      _state
        ..entries.clear()
        ..lastSync = null;
    }
    _state
      ..provider = provider
      ..syncedProvider = provider;
    _state.clientIds[provider] = clientId;
    await _state.save(stateFile);
    await _activate();
    _tokens!.current = tokens;
    _pulled = false;
    lastError = null;
    needsReconnect = false;
    conflicts.clear();
    _changes++;
    _startPolling();
    _notify();
    await syncNow();
  }

  Future<void> disconnect() async {
    await _idle();
    if (_state.provider case final provider?) {
      await secrets.write(_refreshKey(provider), null);
    }
    _state.provider = null;
    await _state.save(stateFile);
    await _activate();
    _pushTimer?.cancel();
    _pollTimer?.cancel();
    lastError = null;
    needsReconnect = false;
    _notify();
  }

  Future<void> _idle() async {
    _pushTimer?.cancel();
    while (_running != null || _queued != null) {
      await (_queued ?? _running);
    }
  }

  /// Records a local edit; it is uploaded shortly after editing pauses.
  void markChanged() {
    if (!connected) return;
    _changes++;
    _schedulePush(pushDelay);
    _notify();
  }

  void lifecycleChanged(AppLifecycleState state) {
    if (!connected) return;
    if (state == AppLifecycleState.resumed) {
      _startPolling();
      final last = _lastPull;
      if (last == null ||
          DateTime.now().difference(last) > const Duration(seconds: 30)) {
        unawaited(syncNow());
      }
    } else {
      // Going to the background, locking or sleeping: upload right away.
      _pollTimer?.cancel();
      _pushTimer?.cancel();
      unawaited(syncNow(pull: false));
    }
  }

  void _startPolling() {
    _pollTimer?.cancel();
    _pollTimer = Timer.periodic(pollInterval, (_) => unawaited(syncNow()));
  }

  /// Runs a sync after any running one; concurrent requests are merged.
  Future<bool> syncNow({bool pull = true}) {
    if (!connected || _disposed) return Future.value(true);
    if (_running == null) return _start(pull);
    _queuedPull |= pull;
    return _queued ??= _running!
        .then((_) => null, onError: (Object _) => null)
        .then((_) {
          _queued = null;
          final queuedPull = _queuedPull;
          _queuedPull = false;
          return syncNow(pull: queuedPull);
        });
  }

  Future<bool> _start(bool pull) {
    late final Future<bool> run;
    run = _syncOnce(pull).whenComplete(() {
      if (identical(_running, run)) _running = null;
      _notify();
    });
    _running = run;
    _notify();
    return run;
  }

  Future<bool> _syncOnce(bool pull) async {
    final engine = _engine;
    if (engine == null) return true;
    _pushTimer?.cancel();
    final changes = _changes;
    try {
      // Never upload before seeing the cloud once, so another device's newer
      // copy is detected instead of overwritten.
      final shouldPull = pull || !_pulled;
      await engine.sync(pull: shouldPull);
      if (shouldPull) {
        _pulled = true;
        _lastPull = DateTime.now();
      }
      _uploadedChanges = changes;
      _state.lastSync = DateTime.now();
      lastError = null;
      needsReconnect = false;
      if (_changes != changes) _schedulePush(pushDelay);
      return true;
    } on CloudException catch (error) {
      lastError = error.message;
      needsReconnect = error.reauthenticate;
    } on OAuthException catch (error) {
      lastError = error.message;
      needsReconnect = error.reauthenticate;
    } on FileSystemException catch (error) {
      lastError = 'ローカルファイルにアクセスできません: ${error.message}';
    } on FormatException catch (error) {
      lastError = 'クラウドの応答が不正です: ${error.message}';
    } catch (error) {
      // TLS failures, unexpected responses etc. must never escape: callers
      // (window close, timers) rely on this future completing normally.
      lastError = '同期に失敗しました: $error';
    } finally {
      conflicts.addAll(engine.conflicts);
      engine.conflicts.clear();
      try {
        await _state.save(stateFile);
      } on FileSystemException catch (error) {
        lastError ??= '同期状態を保存できません: ${error.message}';
      }
    }
    if (!needsReconnect && hasPendingUpload) _schedulePush(retryDelay);
    return false;
  }

  void _schedulePush(Duration delay) {
    _pushTimer?.cancel();
    if (_disposed) return;
    _pushTimer = Timer(delay, () => unawaited(syncNow(pull: false)));
  }

  /// Returns and clears the names of conflict copies created so far.
  List<String> takeConflicts() {
    final names = List<String>.of(conflicts);
    conflicts.clear();
    return names;
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _pushTimer?.cancel();
    _pollTimer?.cancel();
    super.dispose();
  }
}
