
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';

import '../../devices/models/android_device.dart';
import 'live_pov_controller.dart';

class PovSessionManager extends ChangeNotifier {
  PovSessionManager._();

  static final PovSessionManager instance = PovSessionManager._();

  final Map<String, LivePovController> _sessions = {};
  final Map<String, AndroidDevice> _devices = {};
  String? _deviceManagerAudioSerial;
String? _programAudioSerial;

  bool _notificationScheduled = false;

  List<String> get activeSerials => _sessions.keys.toList();

  List<AndroidDevice> get activeDevices => _devices.values.toList();
  Future<void> setDeviceManagerAudioFocus(String? serial) async {
  _deviceManagerAudioSerial = serial;
  await _applyAudioFocus();
}

Future<void> setProgramAudioFocus(String? serial) async {
  _programAudioSerial = serial;
  await _applyAudioFocus();
}

Future<void> clearDeviceManagerAudioFocus() async {
  _deviceManagerAudioSerial = null;
  await _applyAudioFocus();
}

Future<void> _applyAudioFocus() async {
  final serial = _deviceManagerAudioSerial ?? _programAudioSerial;

  if (serial == null) {
    for (final controller in _sessions.values) {
      await controller.deactivateAudio();
    }
    return;
  }

  final controller = _sessions[serial];

  if (controller == null) {
    for (final item in _sessions.values) {
      await item.deactivateAudio();
    }
    return;
  }

  await controller.activateAudio();
}

  LivePovController? getSession(String serial) {
    return _sessions[serial];
  }

  void _notifyListenersAfterBuild() {
    if (_notificationScheduled) return;

    _notificationScheduled = true;

    SchedulerBinding.instance.addPostFrameCallback((_) {
      _notificationScheduled = false;
      notifyListeners();
    });
  }

  LivePovController getOrCreateSession(AndroidDevice device) {
  final serial = device.serial;

  _devices[serial] = device;

  final existingController = _sessions[serial];

  if (existingController != null) {
    if (!existingController.isLive &&
        !existingController.isStarting &&
        existingController.currentStage != 'Stopped') {
      // Keep an existing session. Do not restart its encoder.
    } else if (!existingController.isLive &&
        !existingController.isStarting &&
        existingController.currentStage == 'Stopped') {
      unawaited(existingController.start(serial));
    }

    return existingController;
  }

  final controller = LivePovController();

  _sessions[serial] = controller;

  controller.addListener(_onSessionChanged);

  unawaited(controller.start(serial));

  return controller;
}

  void _onSessionChanged() {
    _notifyListenersAfterBuild();
  }

  Future<void> stopSession(String serial) async {
    final controller = _sessions.remove(serial);
    _devices.remove(serial);

    if (controller == null) return;

    controller.removeListener(_onSessionChanged);

    notifyListeners();

    controller.dispose();
  }

  Future<void> stopAllSessions() async {
    final controllers = _sessions.values.toList();

    _sessions.clear();
    _devices.clear();

    for (final controller in controllers) {
      controller.removeListener(_onSessionChanged);
    }

    notifyListeners();

    for (final controller in controllers) {
      controller.dispose();
    }
  }

  @override
  void dispose() {
    for (final controller in _sessions.values) {
      controller.removeListener(_onSessionChanged);
      controller.dispose();
    }

    _sessions.clear();
    _devices.clear();

    super.dispose();
  }
}
