import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:uuid/uuid.dart';

const agentVersion = '0.1.0+1';
const _agentVersion = agentVersion;

class CapturedScreen {
  CapturedScreen({
    required this.bytes,
    required this.width,
    required this.height,
    required this.capturedAt,
    this.app,
  });

  final Uint8List bytes;
  final int width;
  final int height;
  final DateTime capturedAt;

  /// The app shown on this monitor when it was captured, for the transparency panel.
  final String? app;
}

class ActivitySample {
  ActivitySample({
    this.idleSeconds = 0,
    this.activeAppName,
    this.activeAppIdentifier,
    this.screenLocked = false,
    this.mouseClicks = 0,
    this.mouseMoves = 0,
    this.keystrokes = 0,
    this.privateWindow = false,
  });

  final int idleSeconds;
  final String? activeAppName;
  final String? activeAppIdentifier;
  final bool screenLocked;
  final int mouseClicks;
  final int mouseMoves;
  final int keystrokes;
  final bool privateWindow;

  factory ActivitySample.fromMap(Map<dynamic, dynamic> m) => ActivitySample(
        idleSeconds: (m['idle_seconds'] as num?)?.toInt() ?? 0,
        activeAppName: m['active_app_name'] as String?,
        activeAppIdentifier: m['active_app_identifier'] as String?,
        screenLocked: m['screen_locked'] as bool? ?? false,
        mouseClicks: (m['mouse_click_count'] as num?)?.toInt() ?? 0,
        mouseMoves: (m['mouse_move_count'] as num?)?.toInt() ?? 0,
        keystrokes: (m['keyboard_count'] as num?)?.toInt() ?? 0,
        privateWindow: m['private_window'] as bool? ?? false,
      );
}

/// Thin wrapper over the `teampulse/platform` method channel implemented by
/// the Windows runner (see windows/runner/platform_channel.cpp).
class PlatformProbe {
  PlatformProbe([MethodChannel? channel])
      : _channel = channel ?? const MethodChannel('teampulse/platform');

  final MethodChannel _channel;

  /// Native values win; anything the platform layer does not supply (or all
  /// of it, where the channel is not implemented) comes from Dart.
  Future<Map<String, dynamic>> deviceInfo() async {
    Map<String, dynamic> native = const {};
    try {
      native = await _channel.invokeMapMethod<String, dynamic>('deviceInfo') ??
          const {};
    } on MissingPluginException {
      // Not a Windows build; fall back entirely to Dart.
    }
    final info = <String, dynamic>{
      'platform': Platform.operatingSystem,
      'os_version': Platform.operatingSystemVersion,
      'hostname': Platform.localHostname,
      'agent_version': _agentVersion,
      ...native,
    };
    final machineId = info['machine_id']?.toString();
    info['machine_id'] = (machineId == null || machineId.isEmpty)
        ? await _generatedHardwareId()
        : machineId;
    info['hardware_id'] ??= info['machine_id'];
    info['device_name'] ??= info['hostname'];
    info['name'] ??= info['device_name'];
    return info;
  }

  /// A random id persisted in app support storage, stable across launches.
  static Future<String> _generatedHardwareId() async {
    final dir = await getApplicationSupportDirectory();
    final file = File(p.join(dir.path, 'hardware_id'));
    if (await file.exists()) {
      final id = (await file.readAsString()).trim();
      if (id.isNotEmpty) return id;
    }
    final id = const Uuid().v4();
    await file.create(recursive: true);
    await file.writeAsString(id);
    return id;
  }

  Future<ActivitySample> sample() async {
    try {
      final m = await _channel.invokeMapMethod<dynamic, dynamic>('sample');
      return m == null ? ActivitySample() : ActivitySample.fromMap(m);
    } on MissingPluginException {
      return ActivitySample();
    }
  }

  /// `granted`, `denied` or `unsupported`. Windows has no capture permission,
  /// so the native side normally answers `granted`.
  Future<String> screenRecordingStatus() async {
    try {
      return await _channel.invokeMethod<String>('screenRecordingStatus') ??
          'unsupported';
    } on MissingPluginException {
      return 'unsupported';
    }
  }

  Future<void> openScreenRecordingSettings() async {
    try {
      await _channel.invokeMethod<void>('openScreenRecordingSettings');
    } on MissingPluginException {
      // ignore
    }
  }

  /// Tells the user a screenshot was taken (tray balloon / toast).
  Future<void> showCaptureNotice(int screenCount) async {
    try {
      await _channel.invokeMethod<void>('showCaptureNotice', {'screens': screenCount});
    } on MissingPluginException {
      // ignore
    }
  }

  /// Captures every monitor. Windows of apps whose executable name starts with
  /// one of [excludeAppPrefixes] are left out, and whatever is behind them is shown.
  Future<List<CapturedScreen>> captureScreens({
    int quality = 70,
    List<String> excludeAppPrefixes = const [],
  }) async {
    try {
      final list = await _channel.invokeListMethod<Map<dynamic, dynamic>>(
          'captureScreens', {'quality': quality, 'exclude': excludeAppPrefixes});
      return [
        for (final m in list ?? const <Map<dynamic, dynamic>>[])
          CapturedScreen(
            bytes: m['bytes'] as Uint8List,
            width: (m['width'] as num).toInt(),
            height: (m['height'] as num).toInt(),
            capturedAt: DateTime.now().toUtc(),
            app: (m['app'] as String?)?.trim().isEmpty ?? true ? null : (m['app'] as String).trim(),
          ),
      ];
    } on MissingPluginException {
      return const [];
    }
  }
}
