
import 'dart:io';

import '../models/android_device.dart';

class AndroidDeviceService {
  String? _adbPath;

  Future<String> _findAdb() async {
    if (_adbPath != null) return _adbPath!;

    final isWindows = Platform.isWindows;
    final home = Platform.environment['HOME'] ??
        Platform.environment['USERPROFILE'] ??
        '';

    final localAppData =
        Platform.environment['LOCALAPPDATA'] ?? '';

    final executable = isWindows ? 'adb.exe' : 'adb';

    final candidates = <String>[
      // Windows Android SDK locations.
      if (isWindows) ...[
        '$localAppData\\Android\\Sdk\\platform-tools\\adb.exe',
        '$home\\AppData\\Local\\Android\\Sdk\\platform-tools\\adb.exe',
        'C:\\Android\\Sdk\\platform-tools\\adb.exe',
      ],

      // macOS ADB locations.
      if (!isWindows) ...[
        '/opt/homebrew/bin/adb',
        '/usr/local/bin/adb',
        '$home/Library/Android/sdk/platform-tools/adb',
        '/opt/local/bin/adb',
      ],
    ];

    // Also check directories available through PATH.
    final path = Platform.environment['PATH'] ?? '';
    final separator = isWindows ? ';' : ':';

    for (final directory in path.split(separator)) {
      if (directory.trim().isNotEmpty) {
        candidates.add(
          '${directory.trim()}${Platform.pathSeparator}$executable',
        );
      }
    }

    for (final candidate in candidates) {
      if (await File(candidate).exists()) {
        _adbPath = candidate;
        return candidate;
      }
    }

    throw Exception(
      'ADB not found. Check your Android Platform Tools installation.',
    );
  }

  Future<List<AndroidDevice>> getDevices() async {
    final adb = await _findAdb();

    final result = await Process.run(
      adb,
      ['devices', '-l'],
    );

    if (result.exitCode != 0) {
      throw Exception(
        'ADB command failed: ${result.stderr}',
      );
    }

    return _parseDevices(result.stdout.toString());
  }

  List<AndroidDevice> _parseDevices(String output) {
    final devices = <AndroidDevice>[];
    final lines = output.split('\n');

    for (final line in lines) {
      final trimmed = line.trim();

      if (trimmed.isEmpty ||
          trimmed.startsWith('List of devices')) {
        continue;
      }

      final parts = trimmed.split(RegExp(r'\s+'));

      if (parts.length < 2) continue;

      final serial = parts[0];
      final state = parts[1];

      final details = <String, String>{};

      for (final part in parts.skip(2)) {
        final separator = part.indexOf(':');

        if (separator <= 0) continue;

        final key = part.substring(0, separator);
        final value = part.substring(separator + 1);

        details[key] = value;
      }

      devices.add(
        AndroidDevice(
          serial: serial,
          state: state,
          model: details['model'] ?? '',
          product: details['product'] ?? '',
          device: details['device'] ?? '',
        ),
      );
    }

    return devices;
  }
}
