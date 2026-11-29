import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;

import 'storage.dart' show maxDocumentBytes;

/// A file in the cloud sync folder. [version] changes whenever the content
/// changes (OneDrive eTag / Google Drive version).
class RemoteFile {
  const RemoteFile({
    required this.id,
    required this.name,
    required this.version,
    this.size,
  });
  final String id;
  final String name;
  final String version;
  final int? size;
}

class CloudException implements Exception {
  const CloudException(this.message, {this.reauthenticate = false});
  final String message;
  final bool reauthenticate;
  @override
  String toString() => message;
}

/// The remote file changed since it was last seen; pull before pushing.
class CloudConflict implements Exception {
  const CloudConflict(this.name);
  final String name;
  @override
  String toString() => '$name はクラウド側で更新されています。';
}

abstract class CloudDrive {
  String get label;
  Future<List<RemoteFile>> list();
  Future<String> download(RemoteFile file);

  /// Creates [name] (failing if it already exists) or, with [existing],
  /// replaces it only if it is still at `existing.version`.
  Future<RemoteFile> upload(
    String name,
    String content, {
    RemoteFile? existing,
  });
}

abstract class AccessTokenSource {
  Future<String> accessToken({bool forceRefresh = false});
}

/// Authorized JSON/HTTP helper with one retry after a 401.
class CloudHttp {
  CloudHttp(this.tokens, {http.Client? client})
    : client = client ?? http.Client();
  final AccessTokenSource tokens;
  final http.Client client;

  Future<http.Response> send(
    String method,
    Uri url, {
    Map<String, String> headers = const {},
    List<int>? body,
    bool authorize = true,
    Duration timeout = const Duration(minutes: 2),
  }) async {
    for (var attempt = 0; ; attempt++) {
      final request = http.Request(method, url)
        ..followRedirects = false
        ..headers.addAll(headers);
      if (authorize) {
        request.headers['Authorization'] =
            'Bearer ${await tokens.accessToken(forceRefresh: attempt > 0)}';
      }
      if (body != null) request.bodyBytes = body;
      final http.Response response;
      try {
        response = await http.Response.fromStream(await client.send(request))
            .timeout(timeout);
      } on SocketException catch (error) {
        throw CloudException('クラウドに接続できません: ${error.message}');
      } on TlsException catch (error) {
        throw CloudException('安全な接続を確立できません: ${error.message}');
      } on TimeoutException {
        throw const CloudException('クラウドが応答しません。');
      } on http.ClientException catch (error) {
        throw CloudException('クラウドに接続できません: ${error.message}');
      }
      if (response.statusCode == 401 && authorize && attempt == 0) continue;
      if (response.statusCode == 401 || response.statusCode == 403) {
        throw CloudException(
          'クラウドへのアクセスが拒否されました (${response.statusCode})。再接続してください。',
          reauthenticate: response.statusCode == 401,
        );
      }
      return response;
    }
  }

  Map<String, dynamic> json(http.Response response, String action) {
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw CloudException(
        '$actionに失敗しました (${response.statusCode}): ${_errorText(response)}',
      );
    }
    try {
      return jsonDecode(utf8.decode(response.bodyBytes))
          as Map<String, dynamic>;
    } on FormatException {
      throw CloudException('$actionの応答を解析できません。');
    } on TypeError {
      throw CloudException('$actionの応答を解析できません。');
    }
  }

  /// Downloads with a size limit; redirects are followed without the bearer
  /// token so it is never sent to a pre-authenticated download host.
  Future<String> text(Uri url, String action) async {
    var response = await send('GET', url);
    for (
      var hops = 0;
      const {301, 302, 303, 307, 308}.contains(response.statusCode) && hops < 5;
      hops++
    ) {
      final location = response.headers['location'];
      if (location == null) break;
      response = await send(
        'GET',
        url.resolve(location),
        authorize: false,
        timeout: const Duration(minutes: 5),
      );
    }
    if (response.statusCode != 200) {
      throw CloudException(
        '$actionに失敗しました (${response.statusCode}): ${_errorText(response)}',
      );
    }
    if (response.bodyBytes.length > maxDocumentBytes) {
      throw CloudException('$actionに失敗しました: ファイルが大きすぎます。');
    }
    try {
      return utf8.decode(response.bodyBytes);
    } on FormatException {
      throw CloudException('$actionに失敗しました: UTF-8ではありません。');
    }
  }

  static String _errorText(http.Response response) {
    try {
      final body = jsonDecode(utf8.decode(response.bodyBytes));
      if (body is Map) {
        final error = body['error'];
        if (error is Map && error['message'] is String) return error['message'];
        if (error is String) return error;
      }
    } on FormatException {
      // Fall through to the status text.
    }
    return response.reasonPhrase ?? '';
  }
}

int? _int(Object? value) => switch (value) {
  final int v => v,
  final String v => int.tryParse(v),
  _ => null,
};

/// OneDrive app folder (`/Apps/<app name>`) through Microsoft Graph.
class OneDriveDrive implements CloudDrive {
  OneDriveDrive(this.api);
  final CloudHttp api;
  static const _base = 'https://graph.microsoft.com/v1.0/me/drive';
  static const _chunk = 320 * 1024 * 10;

  @override
  String get label => 'OneDrive';

  RemoteFile _file(Map<String, dynamic> item) {
    final id = item['id'], name = item['name'], tag = item['eTag'];
    if (id is! String || name is! String || tag is! String) {
      throw const CloudException('OneDriveの応答が不正です。');
    }
    return RemoteFile(
      id: id,
      name: name,
      version: tag,
      size: _int(item['size']),
    );
  }

  @override
  Future<List<RemoteFile>> list() async {
    final files = <RemoteFile>[];
    Uri? next = Uri.parse(
      '$_base/special/approot/children?\$select=id,name,eTag,size,file&\$top=200',
    );
    while (next != null) {
      final page = api.json(await api.send('GET', next), 'ファイル一覧の取得');
      for (final item in (page['value'] as List?) ?? const []) {
        if (item is Map<String, dynamic> && item['file'] != null) {
          files.add(_file(item));
        }
      }
      final link = page['@odata.nextLink'];
      next = link is String ? Uri.parse(link) : null;
    }
    return files;
  }

  @override
  Future<String> download(RemoteFile file) => api.text(
    Uri.parse('$_base/items/${Uri.encodeComponent(file.id)}/content'),
    '${file.name}のダウンロード',
  );

  @override
  Future<RemoteFile> upload(
    String name,
    String content, {
    RemoteFile? existing,
  }) async {
    final bytes = utf8.encode(content);
    final path = '$_base/special/approot:/${Uri.encodeComponent(name)}:';
    final condition = existing == null
        ? const <String, String>{}
        : {'If-Match': existing.version};
    void checkConflict(http.Response response) {
      if (response.statusCode == 409 || response.statusCode == 412) {
        throw CloudConflict(name);
      }
    }

    if (bytes.length <= 4 * 1024 * 1024) {
      final response = await api.send(
        'PUT',
        Uri.parse(
          existing == null
              ? '$path/content?@microsoft.graph.conflictBehavior=fail'
              : '$path/content',
        ),
        headers: {'Content-Type': 'application/json', ...condition},
        body: bytes,
      );
      checkConflict(response);
      return _file(api.json(response, '$nameのアップロード'));
    }
    final session = await api.send(
      'POST',
      Uri.parse('$path/createUploadSession'),
      headers: {'Content-Type': 'application/json', ...condition},
      body: utf8.encode(
        jsonEncode({
          'item': {
            '@microsoft.graph.conflictBehavior': existing == null
                ? 'fail'
                : 'replace',
          },
        }),
      ),
    );
    checkConflict(session);
    final uploadUrl = api.json(session, '$nameのアップロード')['uploadUrl'];
    if (uploadUrl is! String) {
      throw const CloudException('OneDriveのアップロードを開始できません。');
    }
    for (var start = 0; start < bytes.length; start += _chunk) {
      final end = start + _chunk < bytes.length ? start + _chunk : bytes.length;
      final response = await api.send(
        'PUT',
        Uri.parse(uploadUrl),
        authorize: false,
        headers: {'Content-Range': 'bytes $start-${end - 1}/${bytes.length}'},
        body: bytes.sublist(start, end),
        timeout: const Duration(minutes: 5),
      );
      checkConflict(response);
      if (end == bytes.length) {
        return _file(api.json(response, '$nameのアップロード'));
      }
      if (response.statusCode != 202) {
        api.json(response, '$nameのアップロード');
      }
    }
    throw const CloudException('OneDriveのアップロードが完了しませんでした。');
  }
}

/// `IdeaBoard` folder in Google Drive (drive.file scope: only files this
/// app created are visible, on every device using the same OAuth project).
class GoogleDriveDrive implements CloudDrive {
  GoogleDriveDrive(this.api);
  final CloudHttp api;
  static const _api = 'https://www.googleapis.com/drive/v3/files';
  static const _upload = 'https://www.googleapis.com/upload/drive/v3/files';
  static const _folderMime = 'application/vnd.google-apps.folder';
  static const _fields = 'id,name,version,size';
  String? _folder;

  @override
  String get label => 'Google Drive';

  RemoteFile _file(Map<String, dynamic> item) {
    final id = item['id'], name = item['name'], version = item['version'];
    if (id is! String || name is! String || version == null) {
      throw const CloudException('Google Driveの応答が不正です。');
    }
    return RemoteFile(
      id: id,
      name: name,
      version: '$version',
      size: _int(item['size']),
    );
  }

  Future<String> _folderId() async {
    if (_folder case final id?) return id;
    final found = api.json(
      await api.send(
        'GET',
        Uri.parse(_api).replace(
          queryParameters: {
            'q':
                "mimeType='$_folderMime' and name='IdeaBoard' and "
                "'root' in parents and trashed=false",
            'fields': 'files(id)',
            'orderBy': 'createdTime',
            'spaces': 'drive',
          },
        ),
      ),
      'フォルダの検索',
    );
    final files = (found['files'] as List?) ?? const [];
    if (files.isNotEmpty && files.first is Map && files.first['id'] is String) {
      return _folder = files.first['id'] as String;
    }
    final created = api.json(
      await api.send(
        'POST',
        Uri.parse('$_api?fields=id'),
        headers: {'Content-Type': 'application/json; charset=UTF-8'},
        body: utf8.encode(
          jsonEncode({
            'name': 'IdeaBoard',
            'mimeType': _folderMime,
            'parents': ['root'],
          }),
        ),
      ),
      'フォルダの作成',
    );
    final id = created['id'];
    if (id is! String) throw const CloudException('フォルダを作成できません。');
    return _folder = id;
  }

  @override
  Future<List<RemoteFile>> list() async {
    final folder = await _folderId();
    final files = <RemoteFile>[];
    String? token;
    do {
      final page = api.json(
        await api.send(
          'GET',
          Uri.parse(_api).replace(
            queryParameters: {
              'q':
                  "'$folder' in parents and trashed=false and "
                  "mimeType!='$_folderMime'",
              'fields': 'nextPageToken,files($_fields)',
              'orderBy': 'modifiedTime desc',
              'pageSize': '200',
              'pageToken': ?token,
            },
          ),
        ),
        'ファイル一覧の取得',
      );
      for (final item in (page['files'] as List?) ?? const []) {
        if (item is Map<String, dynamic>) files.add(_file(item));
      }
      final next = page['nextPageToken'];
      token = next is String ? next : null;
    } while (token != null);
    return files;
  }

  @override
  Future<String> download(RemoteFile file) => api.text(
    Uri.parse('$_api/${Uri.encodeComponent(file.id)}?alt=media'),
    '${file.name}のダウンロード',
  );

  @override
  Future<RemoteFile> upload(
    String name,
    String content, {
    RemoteFile? existing,
  }) async {
    final bytes = utf8.encode(content);
    final Uri start;
    final Map<String, Object> metadata;
    if (existing == null) {
      final folder = await _folderId();
      final current = (await list()).where((f) => f.name == name);
      if (current.isNotEmpty) throw CloudConflict(name);
      start = Uri.parse('$_upload?uploadType=resumable&fields=$_fields');
      metadata = {
        'name': name,
        'parents': [folder],
        'mimeType': 'application/json',
      };
    } else {
      // Drive v3 has no If-Match; compare the version right before writing.
      final current = _file(
        api.json(
          await api.send(
            'GET',
            Uri.parse(
              '$_api/${Uri.encodeComponent(existing.id)}?fields=$_fields',
            ),
          ),
          '$nameの確認',
        ),
      );
      if (current.version != existing.version) throw CloudConflict(name);
      start = Uri.parse(
        '$_upload/${Uri.encodeComponent(existing.id)}'
        '?uploadType=resumable&fields=$_fields',
      );
      metadata = {};
    }
    final session = await api.send(
      existing == null ? 'POST' : 'PATCH',
      start,
      headers: {
        'Content-Type': 'application/json; charset=UTF-8',
        'X-Upload-Content-Type': 'application/json',
        'X-Upload-Content-Length': '${bytes.length}',
      },
      body: utf8.encode(jsonEncode(metadata)),
    );
    final location = session.headers['location'];
    if (session.statusCode != 200 || location == null) {
      api.json(session, '$nameのアップロード');
      throw const CloudException('Google Driveのアップロードを開始できません。');
    }
    final response = await api.send(
      'PUT',
      Uri.parse(location),
      headers: {'Content-Type': 'application/json'},
      body: bytes,
      // Below the Android upload job's limit (BackgroundSync.kt), so a slow
      // upload fails in Dart and is retried instead of being cut off.
      timeout: const Duration(minutes: 7),
    );
    return _file(api.json(response, '$nameのアップロード'));
  }
}
