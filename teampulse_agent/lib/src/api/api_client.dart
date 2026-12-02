import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:http_parser/http_parser.dart' show MediaType;

class ApiException implements Exception {
  ApiException(this.code, this.message, {this.status});

  /// Machine-readable code, e.g. `invalid_credentials`, `mfa_required`,
  /// `device_limit_reached`, `policy_version_outdated`.
  final String code;
  final String message;
  final int? status;

  bool get isAuthError => status == 401 || code == 'invalid_credentials';

  @override
  String toString() => 'ApiException($code, $message)';
}

typedef Json = Map<String, dynamic>;

class ApiClient {
  ApiClient({required String serverUrl, this.token, http.Client? client})
      : baseUrl = _normalize(serverUrl),
        _http = client ?? http.Client();

  final String baseUrl;
  final http.Client _http;
  String? token;

  static String _normalize(String s) {
    var u = s.trim();
    if (!u.startsWith('http://') && !u.startsWith('https://')) u = 'https://$u';
    while (u.endsWith('/')) {
      u = u.substring(0, u.length - 1);
    }
    return u;
  }

  // ---- auth ---------------------------------------------------------------

  Future<Json> login({
    required String email,
    required String password,
    String? mfaCode,
    Json? device,
  }) =>
      _send('POST', '/auth/login', body: {
        'email': email,
        'password': password,
        if (mfaCode != null && mfaCode.isNotEmpty) 'mfa_code': mfaCode,
        if (device != null) 'device': device,
      });

  Future<void> logout() => _send('POST', '/auth/logout');

  // ---- device -------------------------------------------------------------

  Future<Json> registerDevice(Json info) =>
      _send('POST', '/devices/register', body: info);
  Future<Json> deviceConfig() => _send('GET', '/devices/config');
  Future<Json> devicePermissions() => _send('GET', '/devices/permissions');
  Future<Json> heartbeat(Json body) =>
      _send('POST', '/devices/heartbeat', body: body);

  // ---- work sessions ------------------------------------------------------

  Future<Json> startWorkSession(Json body) =>
      _send('POST', '/work-sessions/start', body: body);
  Future<Json> currentWorkSession() => _send('GET', '/work-sessions/current');

  /// Session actions on the live server: POST /work-sessions/{id}/break|pause|resume|stop.
  Future<Json> sessionAction(String sessionUuid, String action, [Json? body]) =>
      _send('POST', '/work-sessions/$sessionUuid/$action', body: body ?? const {});

  // ---- me / tasks ---------------------------------------------------------

  /// `{employee: {full_name, employee_code, ...}, tracking_policy, server_time}`.
  Future<Json> authMe() => _send('GET', '/auth/me');

  /// Paginated on the live server: `{data: [...], links, meta}`.
  Future<List<Json>> tasks() async {
    final res = await _send('GET', '/tasks?per_page=100');
    final list = res['data'] ?? res['tasks'];
    return [
      if (list is List)
        for (final t in list)
          if (t is Map<String, dynamic>) t,
    ];
  }

  // ---- policy -------------------------------------------------------------

  Future<Json> trackingPolicy() => _send('GET', '/tracking-policy');
  Future<Json> acknowledgePolicy(String policyVersionId) => _send(
        'POST',
        '/tracking-policy/acknowledge',
        body: {'policy_version_id': policyVersionId},
      );

  // ---- telemetry ----------------------------------------------------------

  Future<Json> syncBatch({
    required String batchUuid,
    required List<Json> items,
    required int clockSkewSeconds,
  }) =>
      _send('POST', '/sync/batch', body: {
        'batch_uuid': batchUuid,
        'clock_skew_seconds': clockSkewSeconds,
        'items': items,
      });

  // ---- screenshots --------------------------------------------------------

  /// Live flow: initiate -> POST /screenshots/{id}/upload (multipart) -> complete.
  Future<Json> initiateScreenshot(Json body) =>
      _send('POST', '/screenshots/initiate', body: body);

  /// Uploads the JPEG as multipart/form-data. [target] is either an API path
  /// such as `/screenshots/{id}/upload` or a full URL the server handed out.
  /// Our own server gets the bearer token; any other host does not.
  Future<Json> uploadScreenshot(
    String target,
    Uint8List bytes, {
    String method = 'POST',
    String field = 'image',
    Map<String, String> fields = const {},
    Map<String, String> headers = const {},
  }) {
    final uri = target.startsWith('http') ? Uri.parse(target) : Uri.parse('$baseUrl/api/v1$target');
    final ownServer = uri.host == Uri.parse(baseUrl).host;
    final req = http.MultipartRequest(method, uri)
      ..headers.addAll({
        'Accept': 'application/json',
        if (ownServer && token != null) 'Authorization': 'Bearer $token',
        ...headers,
      })
      ..fields.addAll(fields)
      ..files.add(http.MultipartFile.fromBytes(field, bytes,
          filename: 'screenshot.jpg', contentType: MediaType('image', 'jpeg')));
    return _finish(req, timeout: const Duration(seconds: 90), rejectedCode: 'upload_url_rejected');
  }

  Future<Json> completeScreenshot(String id, [Json body = const {}]) =>
      _send('POST', '/screenshots/$id/complete', body: body);

  /// Tells the server a capture or upload failed, so it stops waiting for it.
  Future<Json> failScreenshot(String id, String reason) =>
      _send('POST', '/screenshots/$id/failed', body: {'reason': reason});

  // ---- plumbing -----------------------------------------------------------

  Future<Json> _send(String method, String path, {Json? body}) {
    final req = http.Request(method, Uri.parse('$baseUrl/api/v1$path'));
    req.headers.addAll({
      'Accept': 'application/json',
      'Content-Type': 'application/json',
      if (token != null) 'Authorization': 'Bearer $token',
    });
    if (body != null) req.body = jsonEncode(body);
    return _finish(req);
  }

  Future<Json> _finish(
    http.BaseRequest req, {
    Duration timeout = const Duration(seconds: 30),
    String? rejectedCode,
  }) async {
    http.Response res;
    try {
      final streamed = await _http.send(req).timeout(timeout);
      res = await http.Response.fromStream(streamed);
    } on Exception catch (e) {
      throw ApiException('network_error', e.toString());
    }

    Json data = {};
    if (res.body.isNotEmpty) {
      try {
        final decoded = jsonDecode(res.body);
        if (decoded is Map<String, dynamic>) data = decoded;
      } on FormatException {
        throw ApiException('invalid_response',
            'Unexpected server response (${res.statusCode})', status: res.statusCode);
      }
    }

    if (res.statusCode >= 400) {
      final err = data['error'];
      final code = (err is Map ? err['code'] : (data['code'] ?? err))?.toString() ??
          rejectedCode ??
          'http_${res.statusCode}';
      var message = (err is Map ? err['message'] : data['message'])?.toString() ??
          'Request failed (${res.statusCode})';
      // Laravel validation: {"message": ..., "errors": {"field": ["..."]}}
      final errors = data['errors'] ?? (err is Map ? err['errors'] ?? err['details'] : null);
      if (errors is Map && errors.isNotEmpty) {
        message = '$message — ${errors.entries.map((e) => '${e.key}: ${e.value is List ? (e.value as List).join(' ') : e.value}').join('; ')}';
      }
      throw ApiException(code, message, status: res.statusCode);
    }
    // Servers commonly wrap payloads in {"data": {...}}.
    final inner = data['data'];
    return inner is Map<String, dynamic> ? inner : data;
  }

  void close() => _http.close();
}
