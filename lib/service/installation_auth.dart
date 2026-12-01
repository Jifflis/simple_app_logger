import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;

import 'api_diagnostics.dart';

enum InstallationAuthState {
  uninitialized,
  authenticating,
  authenticated,
  offline,
  revoked,
}

class InstallationRevokedException implements Exception {
  const InstallationRevokedException();

  @override
  String toString() => 'The logger installation has been revoked.';
}

abstract interface class InstallationTokenStore {
  Future<String?> read(String key);
  Future<void> write(String key, String value);
  Future<void> delete(String key);
}

class SecureInstallationTokenStore implements InstallationTokenStore {
  SecureInstallationTokenStore([FlutterSecureStorage? storage])
    : _storage = storage ?? const FlutterSecureStorage();

  final FlutterSecureStorage _storage;

  @override
  Future<String?> read(String key) => _storage.read(key: key);

  @override
  Future<void> write(String key, String value) =>
      _storage.write(key: key, value: value);

  @override
  Future<void> delete(String key) => _storage.delete(key: key);
}

class InstallationAuthManager {
  InstallationAuthManager({
    required this.apiKey,
    required this.baseUrl,
    required this.installationId,
    required this.platform,
    required this.appVersion,
    required this.useInstallationAuth,
    InstallationTokenStore? tokenStore,
    http.Client? client,
    void Function(String message)? apiLog,
  }) : _storage = tokenStore ?? SecureInstallationTokenStore(),
       _client = client ?? http.Client(),
       _apiLog = apiLog;

  static const _refreshSkew = Duration(minutes: 1);
  static const _requestTimeout = Duration(seconds: 15);
  static const _scopes = <String>[
    'custom_fields:write',
    'devices:write',
    'instances:write',
    'logs:write',
    'push_tokens:write',
  ];

  final String apiKey;
  final String baseUrl;
  final String installationId;
  final String platform;
  final String appVersion;
  final bool useInstallationAuth;
  final InstallationTokenStore _storage;
  final http.Client _client;
  final void Function(String message)? _apiLog;

  String? _token;
  DateTime? _expiresAt;
  Future<void>? _authentication;
  InstallationAuthState state = InstallationAuthState.uninitialized;

  // Changes to the endpoint, project credential, or installation identity
  // select a different destination for both credentials and queued payloads.
  late final String deliveryScope = sha256
      .convert(
        utf8.encode(
          jsonEncode([baseUrl, apiKey, installationId, useInstallationAuth]),
        ),
      )
      .toString();

  String get _storageKey => 'simple_logger_installation_$deliveryScope';

  bool get usesInstallationToken => useInstallationAuth;

  Future<void> initialize() async {
    if (!useInstallationAuth) {
      state = InstallationAuthState.authenticated;
      return;
    }

    _token = null;
    _expiresAt = null;
    try {
      final stored = await _storage.read(_storageKey);
      final record = stored == null ? null : jsonDecode(stored);
      if (record is Map<String, dynamic> &&
          record['app_version'] == appVersion) {
        _token = record['token'] as String?;
        _expiresAt = DateTime.tryParse(
          record['expires_at'] as String? ?? '',
        )?.toUtc();
      }
    } catch (_) {
      // An unavailable or malformed cache can be replaced by registration.
      _token = null;
      _expiresAt = null;
    }
    state = _hasUsableToken
        ? InstallationAuthState.authenticated
        : InstallationAuthState.uninitialized;
  }

  bool get _hasUsableToken {
    final expiresAt = _expiresAt;
    return _token != null &&
        expiresAt != null &&
        expiresAt.isAfter(DateTime.now().toUtc().add(_refreshSkew));
  }

  bool get _hasUnexpiredToken {
    final expiresAt = _expiresAt;
    return _token != null &&
        expiresAt != null &&
        expiresAt.isAfter(DateTime.now().toUtc());
  }

  Future<Map<String, String>> headers() async {
    if (!useInstallationAuth) {
      return _apiKeyHeaders;
    }
    await ensureAuthenticated();
    return {
      'Content-Type': 'application/json',
      'Authorization': 'Installation $_token',
      'X-App-Version': appVersion,
    };
  }

  Map<String, String> get _apiKeyHeaders => {
    'Content-Type': 'application/json',
    'Authorization': 'ApiKey $apiKey',
  };

  Future<void> ensureAuthenticated() {
    if (!useInstallationAuth || _hasUsableToken) {
      state = InstallationAuthState.authenticated;
      return Future.value();
    }
    if (state == InstallationAuthState.revoked) {
      return Future.error(const InstallationRevokedException());
    }
    final inProgress = _authentication;
    if (inProgress != null) return inProgress;

    final authentication = _authenticate();
    _authentication = authentication;
    return authentication.whenComplete(() => _authentication = null);
  }

  Future<void> _authenticate() async {
    state = InstallationAuthState.authenticating;
    try {
      if (_hasUnexpiredToken && await _refresh()) return;
      await _register();
    } on InstallationRevokedException {
      state = InstallationAuthState.revoked;
      rethrow;
    } catch (_) {
      state = InstallationAuthState.offline;
      rethrow;
    }
  }

  Future<bool> _refresh() async {
    final url = '$baseUrl/api/installations/refresh';
    final headers = {
      'Content-Type': 'application/json',
      'Authorization': 'Installation $_token',
      'X-App-Version': appVersion,
    };
    try {
      _emitApiLog(formatApiRequest(method: 'POST', url: url, headers: headers));
      final response = await _client
          .post(Uri.parse(url), headers: headers)
          .timeout(_requestTimeout);
      _emitApiLog(
        formatApiResponse(
          method: 'POST',
          url: url,
          statusCode: response.statusCode,
          body: response.body,
        ),
      );
      if (response.statusCode >= 200 && response.statusCode < 300) {
        await _saveTokenResponse(response);
        return true;
      }
      if (response.statusCode == 401) await _clearToken();
      return false;
    } catch (error) {
      _emitApiLog('[API] POST $url -> failed: $error');
      if (_hasUnexpiredToken) {
        state = InstallationAuthState.authenticated;
        return true;
      }
      rethrow;
    }
  }

  Future<void> _register() async {
    final url = '$baseUrl/api/installations/register';
    final payload = {
      'installation_id': installationId,
      'platform': platform,
      'app_version': appVersion,
      'scopes': _scopes,
    };
    _emitApiLog(
      formatApiRequest(
        method: 'POST',
        url: url,
        headers: _apiKeyHeaders,
        payload: payload,
      ),
    );
    late final http.Response response;
    try {
      response = await _client
          .post(
            Uri.parse(url),
            headers: _apiKeyHeaders,
            body: jsonEncode(payload),
          )
          .timeout(_requestTimeout);
      _emitApiLog(
        formatApiResponse(
          method: 'POST',
          url: url,
          statusCode: response.statusCode,
          body: response.body,
        ),
      );
    } catch (error) {
      _emitApiLog('[API] POST $url -> failed: $error');
      rethrow;
    }
    if (response.statusCode == 409) {
      await _clearToken();
      throw const InstallationRevokedException();
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw StateError(
        'Installation registration failed (${response.statusCode}).',
      );
    }
    await _saveTokenResponse(response);
  }

  Future<void> _saveTokenResponse(http.Response response) async {
    final data = jsonDecode(response.body) as Map<String, dynamic>;
    final token = data['installation_token'];
    final expiresIn = data['expires_in'];
    if (token is! String || token.isEmpty || expiresIn is! num) {
      throw const FormatException('Invalid installation token response.');
    }
    _token = token;
    _expiresAt = DateTime.now().toUtc().add(
      Duration(seconds: expiresIn.toInt()),
    );
    try {
      await _storage.write(
        _storageKey,
        jsonEncode({
          'token': token,
          'expires_at': _expiresAt!.toIso8601String(),
          'app_version': appVersion,
        }),
      );
    } catch (_) {
      // The in-memory token remains usable for this process.
    }
    state = InstallationAuthState.authenticated;
  }

  Future<void> recoverFromUnauthorized() async {
    if (!useInstallationAuth) return;
    await _clearToken();
    state = InstallationAuthState.uninitialized;
    await ensureAuthenticated();
  }

  Future<void> _clearToken() async {
    _token = null;
    _expiresAt = null;
    try {
      await _storage.delete(_storageKey);
    } catch (_) {
      // Clearing in-memory state is sufficient to prevent token reuse now.
    }
  }

  void dispose() => _client.close();

  void _emitApiLog(String message) {
    try {
      _apiLog?.call(message);
    } catch (_) {
      // Diagnostics must never affect authentication.
    }
  }
}
