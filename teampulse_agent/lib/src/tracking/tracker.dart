import 'dart:async';
import 'dart:math';

import '../platform/platform_probe.dart';
import '../queue/telemetry_queue.dart';
import '../util/clock.dart';
import 'app_exclusions.dart';
import 'screenshot_uploader.dart';

/// Device configuration pushed by `/devices/config`.
class TrackerConfig {
  const TrackerConfig({
    this.intervalSeconds = 10,
    this.idleThresholdSeconds = 120,
    this.heartbeatIntervalSeconds = 60,
    this.screenshotsPerHour = 6,
    this.maxBatchItems = 100,
    this.collectMouseCounts = true,
    this.collectKeyboardCounts = true,
    this.excludedIdentifiers = const [],
    this.trackingEnabled = true,
  });

  final int intervalSeconds;
  final int idleThresholdSeconds;
  final int heartbeatIntervalSeconds;
  final int screenshotsPerHour;
  final int maxBatchItems;
  final bool collectMouseCounts;
  final bool collectKeyboardCounts;
  final List<String> excludedIdentifiers;
  final bool trackingEnabled;

  factory TrackerConfig.fromJson(Map<String, dynamic> j) {
    int i(String k, int d) => (j[k] as num?)?.toInt() ?? d;
    final shots = j['screenshots'];
    return TrackerConfig(
      intervalSeconds: i('interval_seconds', 10).clamp(1, 300),
      idleThresholdSeconds: i('idle_threshold_seconds', 120),
      heartbeatIntervalSeconds: i('heartbeat_interval_seconds', 60).clamp(5, 3600),
      screenshotsPerHour:
          (shots is Map ? (shots['per_hour'] as num?)?.toInt() : null) ?? i('per_hour', 6),
      maxBatchItems: i('max_batch_items', 100).clamp(1, 1000),
      collectMouseCounts: j['collect_mouse_counts'] as bool? ?? true,
      collectKeyboardCounts: j['collect_keyboard_counts'] as bool? ?? true,
      excludedIdentifiers: [
        for (final e in (j['excluded_identifiers'] as List? ?? const [])) '$e',
      ],
      trackingEnabled: j['tracking_enabled'] as bool? ?? true,
    );
  }
}

/// Samples activity while the user is clocked in and writes aggregated
/// 60-second windows to the [TelemetryQueue]. It never records content, only
/// counts and the name of the foreground app.
class Tracker {
  Tracker({
    required this.probe,
    required this.queue,
    required this.clock,
    required this.screenshots,
    this.config = const TrackerConfig(),
  });

  final PlatformProbe probe;
  final TelemetryQueue queue;
  final Clock clock;
  final ScreenshotUploader screenshots;
  TrackerConfig config;

  /// Called after every sample so the UI can show "what TeamPulse sees".
  void Function(ActivitySample sample)? onSample;

  static const _windowSeconds = 60;
  final _rng = Random();

  Timer? _timer;
  bool _busy = false;
  bool _onBreak = false;
  String? _sessionUuid;

  /// The task the user says they are working on; attached to activity windows.
  int? taskId;

  DateTime? _windowStart;
  DateTime _nextShot = DateTime.now();
  String? _lastApp;
  int _active = 0, _idle = 0, _input = 0, _away = 0, _break = 0;
  int _clicks = 0, _moves = 0, _keys = 0, _switches = 0;
  final Map<String, int> _appSeconds = {};

  bool get running => _timer != null;

  void start(String sessionUuid, {bool onBreak = false}) {
    stop(flush: false);
    _sessionUuid = sessionUuid;
    _onBreak = onBreak;
    _windowStart = clock.now();
    _scheduleNextShot();
    _timer = Timer.periodic(Duration(seconds: config.intervalSeconds), (_) => _tick());
  }

  void setOnBreak(bool value) => _onBreak = value;

  Future<void> stop({bool flush = true}) async {
    _timer?.cancel();
    _timer = null;
    if (flush) await _flush();
    _reset();
  }

  void _scheduleNextShot() {
    final perHour = config.screenshotsPerHour;
    if (perHour <= 0) {
      _nextShot = DateTime.now().add(const Duration(days: 3650));
      return;
    }
    final base = 3600 / perHour;
    _nextShot = DateTime.now()
        .add(Duration(seconds: (base * (0.5 + _rng.nextDouble())).round()));
  }

  Future<void> _tick() async {
    if (_busy) return;
    _busy = true;
    try {
      final s = await probe.sample();
      onSample?.call(s);
      final secs = config.intervalSeconds;

      if (_onBreak) {
        _break += secs;
      } else if (s.screenLocked) {
        _away += secs;
      } else if (s.idleSeconds >= config.idleThresholdSeconds) {
        _idle += secs;
      } else {
        _active += secs;
        if (s.mouseClicks + s.mouseMoves + s.keystrokes > 0) _input += secs;
        final id = s.activeAppIdentifier ?? s.activeAppName;
        // Excluded apps still count as active time, but their name is never recorded
        // and moving to or from them is not counted as an app switch.
        final excluded = config.excludedIdentifiers.contains(id) ||
            isLocallyExcludedApp(id) ||
            isLocallyExcludedApp(s.activeAppName);
        if (id != null && !excluded) {
          _appSeconds.update(s.activeAppName ?? id, (v) => v + secs, ifAbsent: () => secs);
          if (_lastApp != null && _lastApp != id) _switches++;
          _lastApp = id;
        }
      }
      if (config.collectMouseCounts) {
        _clicks += s.mouseClicks;
        _moves += s.mouseMoves;
      }
      if (config.collectKeyboardCounts) _keys += s.keystrokes;

      final start = _windowStart ?? clock.now();
      if (clock.now().difference(start).inSeconds >= _windowSeconds) await _flush();

      if (!_onBreak &&
          !s.screenLocked &&
          !s.privateWindow &&
          !DateTime.now().isBefore(_nextShot)) {
        _scheduleNextShot();
        try {
          await screenshots.captureNow();
        } catch (_) {
          // A failed capture must never stop tracking.
        }
      }
    } finally {
      _busy = false;
    }
  }

  Future<void> _flush() async {
    final session = _sessionUuid;
    final start = _windowStart;
    final total = _active + _idle + _away + _break;
    if (session == null || start == null || total == 0) {
      _windowStart = clock.now();
      return;
    }
    String? foreground;
    if (_appSeconds.isNotEmpty) {
      foreground = (_appSeconds.entries.toList()..sort((a, b) => b.value.compareTo(a.value))).first.key;
    }
    await queue.enqueue('activity', {
      'session_uuid': session,
      'started_at': start.toIso8601String(),
      'ended_at': clock.now().toIso8601String(),
      'active_seconds': _active,
      'idle_seconds': _idle,
      'input_seconds': _input,
      'away_seconds': _away,
      'break_seconds': _break,
      'unknown_seconds': max(0, total - (_active + _idle + _away + _break)),
      if (config.collectMouseCounts) 'mouse_click_count': _clicks,
      if (config.collectMouseCounts) 'mouse_move_count': _moves,
      if (config.collectKeyboardCounts) 'keyboard_count': _keys,
      'app_switch_count': _switches,
      'foreground_app': foreground,
      if (taskId != null) 'task_id': taskId,
    });
    _reset();
  }

  void _reset() {
    _windowStart = clock.now();
    _active = _idle = _input = _away = _break = 0;
    _clicks = _moves = _keys = _switches = 0;
    _appSeconds.clear();
  }
}
