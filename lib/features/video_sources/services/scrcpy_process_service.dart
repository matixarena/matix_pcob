
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../../devices/models/android_device.dart';

class ScrcpyProcessService {
  final Map<String, Process> _processes = {};
  final Map<String, String> _windowTitles = {};

  Future<String> _findExecutable(
    List<String> candidates,
    String name,
  ) async {
    for (final path in candidates) {
      if (await File(path).exists()) {
        return path;
      }
    }

    throw Exception('$name executable not found.');
  }

  Future<String> start(AndroidDevice device) async {
    final serial = device.serial;

    if (_processes.containsKey(serial)) {
      return _windowTitles[serial]!;
    }

    final scrcpyPath = await _findExecutable(
      [
        '/opt/homebrew/bin/scrcpy',
        '/usr/local/bin/scrcpy',
      ],
      'scrcpy',
    );

    final adbPath = await _findExecutable(
      [
        '/opt/homebrew/bin/adb',
        '/usr/local/bin/adb',
      ],
      'ADB',
    );

    final safeSerial = serial.replaceAll(
      RegExp(r'[^A-Za-z0-9_-]'),
      '_',
    );

    final windowTitle = 'MATIX_POV_$safeSerial';

    final environment =
        Map<String, String>.from(Platform.environment);

    environment['ADB'] = adbPath;
    environment['PATH'] =
        '/opt/homebrew/bin:/usr/local/bin:${environment['PATH'] ?? ''}';

    final process = await Process.start(
      scrcpyPath,
      [
        '--serial=$serial',
        '--window-title=$windowTitle',
        '--window-width=960',
        '--window-height=540',
        '--max-size=1280',
        '--max-fps=30',
        '--video-bit-rate=8M',
      ],
      environment: environment,
    );

    _processes[serial] = process;
    _windowTitles[serial] = windowTitle;

    // Read process output to prevent blocked output pipes.
    process.stdout.transform(utf8.decoder).listen((data) {
      stdout.write(data);
    });

    process.stderr.transform(utf8.decoder).listen((data) {
      stderr.write('[scrcpy $serial] $data');
    });

    process.exitCode.then((_) {
      if (identical(_processes[serial], process)) {
        _processes.remove(serial);
        _windowTitles.remove(serial);
      }
    });

    return windowTitle;
  }

  Future<void> stop(String serial) async {
    final process = _processes.remove(serial);
    _windowTitles.remove(serial);

    if (process == null) return;

    process.kill(ProcessSignal.sigterm);

    try {
      await process.exitCode.timeout(
        const Duration(seconds: 3),
      );
    } on TimeoutException {
      process.kill(ProcessSignal.sigkill);
    }
  }
}
