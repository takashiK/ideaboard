import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:flutter/services.dart';
import 'package:win32/win32.dart'
    show CRYPT_INTEGER_BLOB, CryptProtectData, CryptUnprotectData, LocalFree;

/// Storage for refresh tokens and client secrets.
abstract class SecretStore {
  Future<String?> read(String key);
  Future<void> write(String key, String? value);
}

class MemorySecretStore implements SecretStore {
  final Map<String, String> values = {};
  @override
  Future<String?> read(String key) async => values[key];
  @override
  Future<void> write(String key, String? value) async =>
      value == null ? values.remove(key) : values[key] = value;
}

/// Encrypts data with a key bound to this user/device.
abstract class SecretCipher {
  Future<Uint8List> protect(Uint8List data);
  Future<Uint8List> unprotect(Uint8List data);

  /// DPAPI on Windows, Android Keystore (AES-GCM) on Android.
  static SecretCipher? forPlatform() => Platform.isWindows
      ? const DpapiCipher()
      : Platform.isAndroid
      ? const AndroidKeystoreCipher()
      : null;
}

/// Windows Data Protection API, scoped to the current Windows user.
class DpapiCipher implements SecretCipher {
  const DpapiCipher();
  static const _uiForbidden = 0x1;

  Uint8List _run(Uint8List data, bool encrypt) {
    final input = calloc<CRYPT_INTEGER_BLOB>();
    final output = calloc<CRYPT_INTEGER_BLOB>();
    final bytes = calloc<Uint8>(data.isEmpty ? 1 : data.length);
    try {
      bytes.asTypedList(data.length).setAll(0, data);
      input.ref
        ..cbData = data.length
        ..pbData = bytes;
      final ok = encrypt
          ? CryptProtectData(
              input,
              nullptr,
              nullptr,
              nullptr,
              nullptr,
              _uiForbidden,
              output,
            )
          : CryptUnprotectData(
              input,
              nullptr,
              nullptr,
              nullptr,
              nullptr,
              _uiForbidden,
              output,
            );
      if (ok == 0) {
        throw const FileSystemException('資格情報を暗号化/復号できません。');
      }
      try {
        return Uint8List.fromList(
          output.ref.pbData.asTypedList(output.ref.cbData),
        );
      } finally {
        LocalFree(output.ref.pbData);
      }
    } finally {
      calloc
        ..free(bytes)
        ..free(input)
        ..free(output);
    }
  }

  @override
  Future<Uint8List> protect(Uint8List data) async => _run(data, true);
  @override
  Future<Uint8List> unprotect(Uint8List data) async => _run(data, false);
}

/// AES-GCM with a non-exportable key in the Android Keystore
/// (implemented in MainActivity.kt).
class AndroidKeystoreCipher implements SecretCipher {
  const AndroidKeystoreCipher();
  static const _channel = MethodChannel('ideaboard/secrets');

  Future<Uint8List> _call(String method, Uint8List data) async {
    try {
      final result = await _channel.invokeMethod<Uint8List>(method, {
        'data': data,
      });
      if (result == null) throw const FileSystemException('暗号化に失敗しました。');
      return result;
    } on PlatformException catch (error) {
      throw FileSystemException('資格情報を暗号化/復号できません: ${error.message}');
    }
  }

  @override
  Future<Uint8List> protect(Uint8List data) => _call('protect', data);
  @override
  Future<Uint8List> unprotect(Uint8List data) => _call('unprotect', data);
}

/// A JSON map of secrets in one encrypted file. A file that cannot be
/// decrypted (e.g. restored onto another device) is treated as empty, so the
/// user simply signs in again.
class ProtectedFileSecretStore implements SecretStore {
  ProtectedFileSecretStore(this.file, this.cipher);
  final File file;
  final SecretCipher cipher;
  Map<String, String>? _values;
  Future<void> _writeTail = Future<void>.value();

  Future<Map<String, String>> _load() async {
    if (_values case final values?) return values;
    var values = <String, String>{};
    try {
      final json = jsonDecode(
        utf8.decode(await cipher.unprotect(await file.readAsBytes())),
      );
      if (json is Map) {
        values = {
          for (final MapEntry(:key, :value) in json.entries)
            if (key is String && value is String) key: value,
        };
      }
    } on FileSystemException {
      // Missing or undecryptable: start empty.
    } on FormatException {
      // Corrupted: start empty.
    }
    return _values = values;
  }

  @override
  Future<String?> read(String key) async => (await _load())[key];

  @override
  Future<void> write(String key, String? value) {
    final previous = _writeTail;
    final next = previous.then<void>(
      (_) => _writeValue(key, value),
      onError: (Object _, StackTrace _) => _writeValue(key, value),
    );
    _writeTail = next;
    return next;
  }

  Future<void> _writeValue(String key, String? value) async {
    final values = Map.of(await _load());
    if (value == null) {
      if (values.remove(key) == null) return;
    } else {
      values[key] = value;
    }
    final encrypted = await cipher.protect(
      Uint8List.fromList(utf8.encode(jsonEncode(values))),
    );
    final pending = File('${file.path}.tmp');
    await pending.writeAsBytes(encrypted, flush: true);
    await pending.rename(file.path);
    _values = values;
  }
}
