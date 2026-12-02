import 'package:flutter_secure_storage/flutter_secure_storage.dart';

// The live TeamPulse server. To point a build at the local demo backend instead:
//   flutter run -d windows --dart-define=TEAMPULSE_SERVER=http://localhost:8000
const String defaultServerUrl =
    String.fromEnvironment('TEAMPULSE_SERVER', defaultValue: 'https://teampulse.kreativdev.com');

/// Persists the device token and small bits of state in the OS keychain
/// (DPAPI on Windows).
class CredentialStore {
  CredentialStore([FlutterSecureStorage? storage])
      : _storage = storage ?? const FlutterSecureStorage();

  final FlutterSecureStorage _storage;

  static const _kServer = 'server_url';
  static const _kToken = 'device_token';
  static const _kDeviceId = 'device_id';
  static const _kEmail = 'last_email';
  static const _kPolicy = 'acknowledged_policy_version_id';

  /// Always the server this build was made for. An address saved by an earlier build is discarded.
  Future<String> serverUrl() async {
    final saved = await _storage.read(key: _kServer);
    if (saved != null && saved != defaultServerUrl) {
      await _storage.delete(key: _kServer);
    }
    return defaultServerUrl;
  }
  Future<void> saveServerUrl(String v) => _save(_kServer, v);

  Future<String?> deviceToken() => _storage.read(key: _kToken);
  Future<void> saveDeviceToken(String v) => _save(_kToken, v);

  Future<String?> deviceId() => _storage.read(key: _kDeviceId);
  Future<void> saveDeviceId(String v) => _save(_kDeviceId, v);

  Future<String?> lastEmail() => _storage.read(key: _kEmail);
  Future<void> saveLastEmail(String v) => _save(_kEmail, v);

  Future<String?> acknowledgedPolicy() => _storage.read(key: _kPolicy);
  Future<void> saveAcknowledgedPolicy(String v) => _save(_kPolicy, v);

  /// Forget the session but keep the server address and last email.
  Future<void> clearSession() async {
    await _storage.delete(key: _kToken);
    await _storage.delete(key: _kDeviceId);
    await _storage.delete(key: _kPolicy);
  }

  Future<void> _save(String key, String value) =>
      _storage.write(key: key, value: value);
}
