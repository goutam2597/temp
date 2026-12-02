import 'dart:async';

import 'package:flutter/foundation.dart';

import 'api/api_client.dart';
import 'platform/platform_probe.dart';
import 'queue/telemetry_queue.dart';
import 'storage/credential_store.dart';
import 'tracking/screenshot_uploader.dart';
import 'tracking/tracker.dart';
import 'util/clock.dart';

enum BreakType {
  lunch('Lunch'),
  short('Short break'),
  prayer('Prayer'),
  personal('Personal');

  const BreakType(this.label);
  final String label;

  static BreakType parse(Object? v) =>
      BreakType.values.firstWhere((t) => t.name == v, orElse: () => BreakType.short);
}

class WorkTask {
  const WorkTask({required this.id, required this.title, this.project});

  final int id;
  final String title;
  final String? project;

  static WorkTask? fromJson(Map<String, dynamic> j) {
    final id = (j['id'] as num?)?.toInt();
    final title = (j['title'] ?? j['name'])?.toString();
    if (id == null || title == null) return null;
    final p = j['project'];
    final project = p is Map ? (p['name'] ?? p['title'])?.toString() : (p ?? j['project_name'])?.toString();
    return WorkTask(id: id, title: title, project: project);
  }
}

enum AgentPhase { starting, signedOut, mfaRequired, policyRequired, idle, working, onBreak, startupFailed }

/// Single source of truth for the UI. Owns the API client, the offline queue
/// and the tracker, and moves between [AgentPhase]s.
///
/// NOTE: request/response field names are reconstructed from strings found in
/// the original binary; adjust them if the server disagrees.
class AgentController extends ChangeNotifier {
  AgentController({
    CredentialStore? credentials,
    PlatformProbe? probe,
    TelemetryQueue? queue,
    Clock? clock,
  })  : credentials = credentials ?? CredentialStore(),
        probe = probe ?? PlatformProbe(),
        queue = queue ?? TelemetryQueue(),
        clock = clock ?? Clock() {
    uploader = ScreenshotUploader(probe: this.probe, queue: this.queue)
      ..onCaptured = (apps) {
        lastScreenshotAt = this.clock.now();
        lastScreenshotScreens = apps.length;
        lastScreenshotApps = apps;
        notifyListeners();
      }
      ..onUploadResult = (error) {
        if (error == screenshotUploadError) return;
        screenshotUploadError = error;
        notifyListeners();
      };
    tracker = Tracker(probe: this.probe, queue: this.queue, clock: this.clock, screenshots: uploader)
      ..onSample = (s) {
        lastSample = s;
        notifyListeners();
      };
  }

  final CredentialStore credentials;
  final PlatformProbe probe;
  final TelemetryQueue queue;
  final Clock clock;
  late final ScreenshotUploader uploader;
  late final Tracker tracker;

  ApiClient? _api;
  Timer? _syncTimer;
  bool _syncing = false;

  AgentPhase phase = AgentPhase.starting;
  bool busy = false;
  String? error;
  String? notice;
  String serverUrl = defaultServerUrl;
  String? lastEmail;
  int queueDepth = 0;
  int pendingScreenshots = 0;
  DateTime? sessionStartedAt;
  String? sessionUuid;
  ActivitySample? lastSample;
  String? displayName;
  String? employeeCode;

  /// The user paused tracking without taking a break.
  bool paused = false;

  /// Session actions that could not reach the server; retried in order on the next sync.
  final List<({String session, String action, Json body})> _pendingActions = [];
  bool get hasPendingActions => _pendingActions.isNotEmpty;

  // Breaks and tasks
  BreakType? breakType;
  DateTime? breakStartedAt;
  List<WorkTask> tasks = const [];
  int? currentTaskId;
  WorkTask? get currentTask {
    for (final t in tasks) {
      if (t.id == currentTaskId) return t;
    }
    return null;
  }
  DateTime? lastScreenshotAt;
  int lastScreenshotScreens = 0;

  /// The app on each monitor in the last screenshot, top monitor first.
  List<String?> lastScreenshotApps = const [];

  /// Why the last screenshot upload failed, or null if uploads are working.
  String? screenshotUploadError;

  /// False after a request failed for lack of a connection; true again on
  /// the next successful round trip.
  bool online = true;
  DateTime? lastSyncedAt;

  // Policy
  Map<String, dynamic>? policy;
  String? get policyVersionId => (policy?['policy_version_id'] ?? policy?['id'])?.toString();
  String get policyText =>
      (policy?['body'] ?? policy?['content'] ?? policy?['text'] ?? '').toString();

  // Credentials held only while an MFA challenge is pending.
  String? _pendingEmail;
  String? _pendingPassword;

  // ---- startup ------------------------------------------------------------

  Future<void> start() async {
    phase = AgentPhase.starting;
    error = null;
    notifyListeners();
    try {
      await queue.open();
      serverUrl = await credentials.serverUrl();
      lastEmail = await credentials.lastEmail();
      final token = await credentials.deviceToken();
      if (token == null) {
        _set(AgentPhase.signedOut);
        return;
      }
      _api = ApiClient(serverUrl: serverUrl, token: token);
      await _afterAuthenticated();
    } on ApiException catch (e) {
      if (e.isAuthError) {
        await _handleAuthError(e);
      } else {
        error = e.message;
        _set(AgentPhase.startupFailed);
      }
    } catch (e) {
      error = '$e';
      _set(AgentPhase.startupFailed);
    }
  }

  Future<void> retryStartup() => start();
  Future<void> retryConnection() => start();

  // ---- sign in / out ------------------------------------------------------

  Future<void> signIn({
    required String server,
    required String email,
    required String password,
    String? mfaCode,
  }) async {
    busy = true;
    error = null;
    notifyListeners();
    try {
      final api = ApiClient(serverUrl: server);
      final info = await probe.deviceInfo();
      final res = await api.login(email: email, password: password, mfaCode: mfaCode, device: info);
      final token = (res['token'] ?? res['access_token'] ?? res['device_token'])?.toString();
      if (token == null) throw ApiException('invalid_response', 'The server did not return a token');
      api.token = token;

      // Register this machine once; the server may hand back a device token.
      if (await credentials.deviceId() == null) {
        final reg = await api.registerDevice(info);
        final deviceToken = reg['device_token']?.toString();
        if (deviceToken != null) api.token = deviceToken;
        final id = (reg['device_id'] ?? reg['id'])?.toString();
        if (id != null) await credentials.saveDeviceId(id);
      }

      _applyEmployee(res['employee']);
      _api = api;
      serverUrl = api.baseUrl;
      lastEmail = email;
      await credentials.saveServerUrl(api.baseUrl);
      await credentials.saveLastEmail(email);
      await credentials.saveDeviceToken(api.token!);
      _pendingEmail = _pendingPassword = null;
      await _afterAuthenticated();
    } on ApiException catch (e) {
      switch (e.code) {
        case 'mfa_required':
          _pendingEmail = email;
          _pendingPassword = password;
          serverUrl = server;
          error = null;
          _set(AgentPhase.mfaRequired);
        case 'mfa_invalid':
          error = 'That code is not valid. Try again.';
        case 'mfa_throttled':
          error = 'Too many attempts. Wait a moment and try again.';
        case 'invalid_credentials':
          error = 'Email or password is incorrect.';
        case 'employee_inactive' || 'account_inactive':
          error = 'This account is inactive. Contact your administrator.';
        case 'device_limit_reached':
          error = 'This account has reached its device limit.';
        default:
          error = e.message;
      }
    } catch (e) {
      error = '$e';
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  Future<void> submitMfa(String code) async {
    final email = _pendingEmail, password = _pendingPassword;
    if (email == null || password == null) return requestAuthentication();
    await signIn(server: serverUrl, email: email, password: password, mfaCode: code);
  }

  void cancelMfa() {
    _pendingEmail = _pendingPassword = null;
    error = null;
    _set(AgentPhase.signedOut);
  }

  void requestAuthentication() {
    error = null;
    _set(AgentPhase.signedOut);
  }

  Future<void> signOut() async {
    await _stopAuthenticated();
    try {
      await _api?.logout();
    } catch (_) {
      // Signing out locally is enough if the server is unreachable.
    }
    await credentials.clearSession();
    _api = null;
    _set(AgentPhase.signedOut);
  }

  Future<void> _handleAuthError(ApiException e) async {
    await _stopAuthenticated();
    await credentials.clearSession();
    _api = null;
    error = 'Your session has expired. Please sign in again.';
    _set(AgentPhase.signedOut);
  }

  // ---- after authentication -----------------------------------------------

  Future<void> _afterAuthenticated() async {
    final api = _api!;
    final cfg = TrackerConfig.fromJson(await api.deviceConfig());
    tracker.config = cfg;
    if (!cfg.trackingEnabled) return _closeBecauseTrackingDisabled();

    await _loadPolicy();
    unawaited(_loadProfile());
    unawaited(refreshTasks());
    _startTimers();
    if (policyVersionId != null && await credentials.acknowledgedPolicy() != policyVersionId) {
      return _set(AgentPhase.policyRequired);
    }
    await _resumeSession();
  }

  Future<void> _loadProfile() async {
    try {
      _applyEmployee((await _api?.authMe())?['employee']);
      notifyListeners();
    } on ApiException {
      // The header falls back to the email address.
    }
  }

  void _applyEmployee(Object? e) {
    if (e is! Map) return;
    displayName = (e['full_name'] ?? e['name'])?.toString() ?? displayName;
    employeeCode = e['employee_code']?.toString() ?? employeeCode;
  }

  Future<void> refreshTasks() async {
    final api = _api;
    if (api == null) return;
    try {
      tasks = [
        for (final j in await api.tasks())
          if (WorkTask.fromJson(j) case final t?) t,
      ];
      notifyListeners();
    } on ApiException {
      // Keep the last list; the picker still works offline.
    }
  }

  Future<void> selectTask(int? taskId) async {
    if (taskId == currentTaskId) return;
    // The task goes out with every activity window (task_id) from now on.
    currentTaskId = taskId;
    tracker.taskId = taskId;
    notifyListeners();
  }

  Future<void> _loadPolicy() async {
    policy = await _api!.trackingPolicy();
  }

  Future<void> acknowledgePolicy() async {
    final id = policyVersionId;
    if (id == null) return;
    busy = true;
    error = null;
    notifyListeners();
    try {
      await _api!.acknowledgePolicy(id);
      await credentials.saveAcknowledgedPolicy(id);
      await _resumeSession();
    } on ApiException catch (e) {
      if (e.code == 'policy_version_outdated') {
        await _loadPolicy();
        error = 'The policy was updated. Please read the new version.';
      } else if (e.isAuthError) {
        await _handleAuthError(e);
      } else {
        error = e.message;
      }
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  Future<void> _resumeSession() async {
    try {
      final s = await _api!.currentWorkSession();
      final uuid = (s['session_uuid'] ?? s['uuid'])?.toString();
      final status = (s['session_status'] ?? s['status'])?.toString();
      if (uuid != null && status != null && status != 'closed' && status != 'clocked_out') {
        paused = s['user_paused'] == true || status == 'paused';
        final onBreak = status == 'on_break' || paused;
        currentTaskId = (s['task_id'] as num?)?.toInt();
        tracker.taskId = currentTaskId;
        if (onBreak && !paused) {
          breakType = BreakType.parse(s['break_type'] ?? s['reason']);
          }
        if (onBreak) breakStartedAt = clock.now();
        _beginTracking(uuid, DateTime.tryParse('${s['session_started_at'] ?? s['started_at']}'),
            onBreak: onBreak);
        return;
      }
    } on ApiException catch (e) {
      if (e.isAuthError) return _handleAuthError(e);
      if (e.status != 404) rethrow;
    }
    _set(AgentPhase.idle);
  }

  void _closeBecauseTrackingDisabled() {
    _stopAuthenticated();
    notice = 'Tracking is disabled for your organization.';
    _set(AgentPhase.idle);
  }

  // ---- clock in / out / break ---------------------------------------------

  Future<void> clockIn() async {
    busy = true;
    error = null;
    notifyListeners();
    try {
      final s = await _api!.startWorkSession({
        'client_started_at': clock.nowIso(),
        'policy_version_id': policyVersionId,
        if (currentTaskId != null) 'task_id': currentTaskId,
      });
      _syncClock(s);
      final uuid = (s['session_uuid'] ?? s['uuid'])?.toString();
      if (uuid == null) throw ApiException('invalid_response', 'The server did not return a session');
      tracker.taskId = currentTaskId;
      _beginTracking(uuid, clock.now());
    } on ApiException catch (e) {
      if (e.code == 'policy_version_outdated') {
        await _loadPolicy();
        error = 'The policy was updated. Please read the new version.';
        _set(AgentPhase.policyRequired);
      } else if (e.isAuthError) {
        await _handleAuthError(e);
      } else {
        error = e.message;
      }
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  void _beginTracking(String uuid, DateTime? startedAt, {bool onBreak = false}) {
    sessionUuid = uuid;
    sessionStartedAt = startedAt ?? clock.now();
    tracker.start(uuid, onBreak: onBreak);
    _set(onBreak ? AgentPhase.onBreak : AgentPhase.working);
  }

  /// Sends a session action now; if the server is unreachable it is kept and
  /// retried, in order, on the next sync. Returns false if it is still pending.
  Future<bool> _sessionAction(String action, [Json body = const {}]) async {
    final session = sessionUuid;
    if (session == null) return true;
    final item = (session: session, action: action, body: {...body, 'at': clock.nowIso()});
    if (_pendingActions.isNotEmpty) {
      _pendingActions.add(item);
      await _flushActions();
      return _pendingActions.isEmpty;
    }
    try {
      _syncClock(await _api!.sessionAction(item.session, item.action, item.body));
      online = true;
      return true;
    } on ApiException catch (e) {
      if (e.isAuthError) {
        await _handleAuthError(e);
        return true;
      }
      if (e.code == 'network_error') {
        online = false;
        _pendingActions.add(item);
        return false;
      }
      error = e.message;
      return true;
    }
  }

  Future<void> _flushActions() async {
    final api = _api;
    while (api != null && _pendingActions.isNotEmpty) {
      final a = _pendingActions.first;
      try {
        await api.sessionAction(a.session, a.action, a.body);
      } on ApiException catch (e) {
        if (e.code == 'network_error') {
          online = false;
          return;
        }
        if (e.isAuthError) return _handleAuthError(e);
        // The server refused it (e.g. the session already ended); drop it.
      }
      _pendingActions.removeAt(0);
    }
  }

  Future<void> startBreak(BreakType type) async {
    error = null;
    breakType = type;
    breakStartedAt = clock.now();
    paused = false;
    tracker.setOnBreak(true);
    _set(AgentPhase.onBreak);
    await _sessionAction('break', {'reason': type.name});
    notifyListeners();
  }

  Future<void> pause() async {
    error = null;
    paused = true;
    breakType = null;
    breakStartedAt = clock.now();
    tracker.setOnBreak(true);
    _set(AgentPhase.onBreak);
    await _sessionAction('pause');
    notifyListeners();
  }

  /// Ends a break or a pause.
  Future<void> endBreak() async {
    error = null;
    breakType = null;
    breakStartedAt = null;
    paused = false;
    tracker.setOnBreak(false);
    _set(AgentPhase.working);
    await _sessionAction('resume');
    notifyListeners();
  }

  Future<void> clockOut() async {
    busy = true;
    error = null;
    notifyListeners();
    await tracker.stop();
    final sent = await _sessionAction('stop');
    sessionUuid = null;
    sessionStartedAt = null;
    breakType = null;
    breakStartedAt = null;
    paused = false;
    await syncNow();
    if (!sent || _pendingActions.isNotEmpty) {
      notice = 'Your last clock-out or break has not reached the server yet. It will be sent when you are back online.';
    }
    busy = false;
    _set(AgentPhase.idle);
  }

  // ---- background sync ----------------------------------------------------

  void _startTimers() {
    _syncTimer?.cancel();
    _syncTimer = Timer.periodic(
      Duration(seconds: tracker.config.heartbeatIntervalSeconds),
      (_) => _heartbeat(),
    );
  }

  Future<void> _stopAuthenticated() async {
    _syncTimer?.cancel();
    _syncTimer = null;
    await tracker.stop();
    sessionUuid = null;
    sessionStartedAt = null;
  }

  Future<void> _heartbeat() async {
    final api = _api;
    if (api == null) return;
    try {
      final res = await api.heartbeat({
        'session_uuid': sessionUuid,
        'queue_depth': await queue.depth(),
        'pending_screenshots': await queue.pendingScreenshotCount(),
        'current_time': clock.nowIso(),
      });
      _syncClock(res);
      online = true;
      if (res['clocked_out'] == true && sessionUuid != null) {
        await tracker.stop();
        sessionUuid = null;
        _set(AgentPhase.idle);
      }
    } on ApiException catch (e) {
      if (e.code == 'network_error') online = false;
      if (e.isAuthError) return _handleAuthError(e);
    }
    await syncNow();
  }

  Future<void> syncNow() async {
    final api = _api;
    if (api == null || _syncing) return;
    _syncing = true;
    try {
      await _flushActions();
      if (_pendingActions.isEmpty && notice != null && notice!.startsWith('Your last clock-out')) {
        notice = null;
      }
      while (true) {
        final batch = await queue.nextBatch(tracker.config.maxBatchItems);
        if (batch == null) break;
        try {
          await api.syncBatch(
            batchUuid: batch.batchUuid,
            items: [for (final i in batch.items) i.toJson()],
            clockSkewSeconds: clock.skewSeconds,
          );
          await queue.handleBatch(batch.batchUuid);
          online = true;
        } on ApiException catch (e) {
          if (e.code == 'network_error') online = false;
          if (e.code == 'invalid_batch') {
            await queue.handleBatch(batch.batchUuid); // poison batch: drop it
          } else {
            await queue.releaseBatch(batch.batchUuid);
            if (e.isAuthError) await _handleAuthError(e);
            break;
          }
        }
      }
      if (_api != null) await uploader.uploadPending(_api!);
      if (online) lastSyncedAt = clock.now();
    } on ApiException catch (e) {
      if (e.code == 'network_error') online = false;
      if (e.isAuthError) await _handleAuthError(e);
    } finally {
      _syncing = false;
      queueDepth = await queue.depth();
      pendingScreenshots = await queue.pendingScreenshotCount();
      notifyListeners();
    }
  }

  void _syncClock(Map<String, dynamic> res) {
    final t = DateTime.tryParse('${res['current_time'] ?? ''}');
    if (t != null) clock.syncWith(t);
  }

  void _set(AgentPhase p) {
    phase = p;
    notifyListeners();
  }

  @override
  void dispose() {
    _syncTimer?.cancel();
    tracker.stop(flush: false);
    queue.close();
    super.dispose();
  }
}
