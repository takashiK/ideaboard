import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;

/// OAuth 2.0 public-client settings (authorization code + PKCE).
class OAuthConfig {
  const OAuthConfig({
    required this.authorizeUrl,
    required this.tokenUrl,
    required this.clientId,
    required this.scopes,
    this.clientSecret,
    this.redirectHost = '127.0.0.1',
    this.extraParams = const {},
  });
  final String authorizeUrl;
  final String tokenUrl;
  final String clientId;

  /// Google "desktop app" clients require their (non-confidential) secret.
  final String? clientSecret;
  final List<String> scopes;
  final String redirectHost;
  final Map<String, String> extraParams;
}

class OAuthException implements Exception {
  const OAuthException(this.message, {this.reauthenticate = false});
  final String message;

  /// The stored grant is no longer valid; the user must sign in again.
  final bool reauthenticate;
  @override
  String toString() => message;
}

class OAuthTokens {
  const OAuthTokens({
    required this.accessToken,
    required this.expiresAt,
    this.refreshToken,
  });
  final String accessToken;
  final String? refreshToken;
  final DateTime expiresAt;

  bool get isFresh =>
      DateTime.now().isBefore(expiresAt.subtract(const Duration(minutes: 1)));
}

final _random = Random.secure();

String randomUrlSafe(int bytes) => base64Url
    .encode([for (var i = 0; i < bytes; i++) _random.nextInt(256)])
    .replaceAll('=', '');

/// RFC 7636 S256 code challenge.
String pkceChallenge(String verifier) => base64Url
    .encode(sha256.convert(ascii.encode(verifier)).bytes)
    .replaceAll('=', '');

typedef UrlLauncher = Future<bool> Function(Uri uri);

const _donePage = '''<!doctype html><html lang="ja"><meta charset="utf-8">
<title>IdeaBoard</title><body style="font-family:sans-serif;padding:40px">
<h2>IdeaBoard の接続が完了しました</h2><p>このページを閉じてアプリに戻ってください。</p>
</body></html>''';

/// Runs the authorization-code flow with PKCE. The browser redirects to a
/// temporary loopback HTTP server owned by this process, so the same flow
/// works on Windows and Android without platform-specific redirect handlers.
Future<OAuthTokens> authorizeWithLoopback(
  OAuthConfig config, {
  required UrlLauncher launch,
  http.Client? client,
  Duration timeout = const Duration(minutes: 5),
}) async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  HttpServer? server6;
  try {
    // "localhost" may resolve to ::1 in the browser.
    server6 = await HttpServer.bind(InternetAddress.loopbackIPv6, server.port);
  } on SocketException {
    server6 = null;
  }
  try {
    final redirect = 'http://${config.redirectHost}:${server.port}/';
    final verifier = randomUrlSafe(48);
    final state = randomUrlSafe(16);
    final completer = Completer<Uri>();
    void handle(HttpRequest request) {
      final query = request.uri.queryParameters;
      if (query['state'] != state) {
        request.response
          ..statusCode = HttpStatus.notFound
          ..close();
        return;
      }
      request.response
        ..statusCode = HttpStatus.ok
        ..headers.contentType = ContentType.html
        ..write(_donePage)
        ..close();
      if (!completer.isCompleted) completer.complete(request.uri);
    }

    server.listen(handle);
    server6?.listen(handle);
    final uri = Uri.parse(config.authorizeUrl).replace(
      queryParameters: {
        'client_id': config.clientId,
        'response_type': 'code',
        'redirect_uri': redirect,
        'scope': config.scopes.join(' '),
        'state': state,
        'code_challenge': pkceChallenge(verifier),
        'code_challenge_method': 'S256',
        ...config.extraParams,
      },
    );
    if (!await launch(uri)) {
      throw const OAuthException('ブラウザを開けませんでした。');
    }
    final result = await completer.future.timeout(
      timeout,
      onTimeout: () => throw const OAuthException('サインインがタイムアウトしました。'),
    );
    final error = result.queryParameters['error'];
    if (error != null) {
      throw OAuthException(
        'サインインできませんでした: '
        '${result.queryParameters['error_description'] ?? error}',
      );
    }
    final code = result.queryParameters['code'];
    if (code == null || code.isEmpty) {
      throw const OAuthException('認可コードを受け取れませんでした。');
    }
    return await _tokenRequest(config, {
      'grant_type': 'authorization_code',
      'code': code,
      'redirect_uri': redirect,
      'code_verifier': verifier,
    }, client);
  } finally {
    await server.close(force: true);
    await server6?.close(force: true);
  }
}

Future<OAuthTokens> refreshTokens(
  OAuthConfig config,
  String refreshToken, {
  http.Client? client,
}) => _tokenRequest(
  config,
  {
    'grant_type': 'refresh_token',
    'refresh_token': refreshToken,
    'scope': config.scopes.join(' '),
  },
  client,
  previousRefreshToken: refreshToken,
);

Future<OAuthTokens> _tokenRequest(
  OAuthConfig config,
  Map<String, String> body,
  http.Client? client, {
  String? previousRefreshToken,
}) async {
  final http.Response response;
  final owned = client == null;
  final effective = client ?? http.Client();
  try {
    response = await effective
        .post(
          Uri.parse(config.tokenUrl),
          body: {
            'client_id': config.clientId,
            if (config.clientSecret case final secret? when secret.isNotEmpty)
              'client_secret': secret,
            ...body,
          },
        )
        .timeout(const Duration(seconds: 30));
  } on SocketException catch (error) {
    throw OAuthException('認証サーバーに接続できません: ${error.message}');
  } on TlsException catch (error) {
    throw OAuthException('認証サーバーと安全に接続できません: ${error.message}');
  } on TimeoutException {
    throw const OAuthException('認証サーバーが応答しません。');
  } on http.ClientException catch (error) {
    throw OAuthException('認証サーバーに接続できません: ${error.message}');
  } finally {
    if (owned) effective.close();
  }
  Map<String, dynamic> json;
  try {
    json = jsonDecode(response.body) as Map<String, dynamic>;
  } on FormatException {
    json = const {};
  } on TypeError {
    json = const {};
  }
  final access = json['access_token'];
  if (response.statusCode != 200 || access is! String) {
    final error = json['error'];
    throw OAuthException(
      'トークンを取得できませんでした (${response.statusCode}): '
      '${json['error_description'] ?? error ?? response.reasonPhrase}',
      reauthenticate: error == 'invalid_grant',
    );
  }
  final expires = json['expires_in'];
  final refresh = json['refresh_token'];
  return OAuthTokens(
    accessToken: access,
    refreshToken: refresh is String ? refresh : previousRefreshToken,
    expiresAt: DateTime.now().add(
      Duration(seconds: expires is int ? expires : 3600),
    ),
  );
}
