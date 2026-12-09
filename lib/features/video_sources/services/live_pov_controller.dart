import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

class LivePovController extends ChangeNotifier {
  static const String serverVersion = '5.0.1';
  static const String remoteServerPath = '/data/local/tmp/scrcpy-server.jar';
  static const MethodChannel _videoChannel = MethodChannel('matix_pcob/video');
  bool get _audioEnabled => Platform.isWindows;

  // Unique native session for each LivePovController.
  static int _nextSessionId = 0;
  late final String _sessionId = 'pov_${_nextSessionId++}';
  String get sessionId => _sessionId;

  String? _adbPath;
  String? _serial;
  int? _forwardPort;
  Process? _serverProcess;
  Timer? _metricsTimer;

  bool isStarting = false;
  bool isLive = false;
  bool isConnected = false;
  bool _disposed = false;
  bool _stopping = false;

  int? textureId;
  int videoWidth = 0;
  int videoHeight = 0;
  int framesReceived = 0;
  int framesDecoded = 0;
  int bytesReceived = 0;
  double receivedFps = 0;
  double decodedFps = 0;
  double lastFrameAgeMs = -1;
  String decoderName = 'VideoToolbox';
  String currentStage = 'Not started';
  String? errorMessage;
  bool mapDetectionEnabled = false;
  bool mapOpen = false;

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  Future<void> activateAudio() async {
    await _videoChannel.invokeMethod<void>('setAudioSource', {
      'sessionId': _sessionId,
    });
  }

  Future<void> deactivateAudio() async {
    await _videoChannel.invokeMethod<void>('setAudioSource', {'sessionId': ''});
  }

  Future<void> setMapDetectionEnabled(bool enabled) async {
    mapDetectionEnabled = enabled;
    debugPrint(
      'MATIX MAP: Detection ${enabled ? "ENABLED" : "DISABLED"} for $sessionId',
    );

    if (!enabled) {
      mapOpen = false;
    }

    if (textureId != null) {
      try {
        await _videoChannel.invokeMethod<void>('setMapDetectionEnabled', {
          'sessionId': _sessionId,
          'enabled': enabled,
        });
      } on PlatformException catch (error) {
        debugPrint('MATIX MAP DETECTION ERROR: ${error.message}');
      }
    }

    _notify();
  }

  Future<String> _findAdb() async {
    final isWindows = Platform.isWindows;
    final executable = isWindows ? 'adb.exe' : 'adb';

    final executableDirectory = File(Platform.resolvedExecutable).parent;

    final home =
        Platform.environment['USERPROFILE'] ??
        Platform.environment['HOME'] ??
        '';

    final localAppData = Platform.environment['LOCALAPPDATA'] ?? '';

    final androidSdk =
        Platform.environment['ANDROID_SDK_ROOT'] ??
        Platform.environment['ANDROID_HOME'] ??
        '';

    final candidates = <String>[
      // Explicit Matix ADB path.
      Platform.environment['MATIX_ADB_PATH'] ?? '',

      // Windows Android SDK locations.
      if (isWindows) ...[
        '$localAppData\\Android\\Sdk\\platform-tools\\adb.exe',
        '$home\\AppData\\Local\\Android\\Sdk\\platform-tools\\adb.exe',
        if (androidSdk.isNotEmpty) '$androidSdk\\platform-tools\\adb.exe',
      ],

      // macOS bundled and installed ADB locations.
      if (!isWindows) ...[
        '${executableDirectory.path}/../Resources/tools/adb',
        '/opt/homebrew/bin/adb',
        '/usr/local/bin/adb',
        '$home/Library/Android/sdk/platform-tools/adb',
        if (androidSdk.isNotEmpty) '$androidSdk/platform-tools/adb',
      ],
    ];

    // Search directories available through PATH.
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
      if (candidate.isNotEmpty && await File(candidate).exists()) {
        return candidate;
      }
    }

    // Search using the correct command for each operating system.
    try {
      final lookup = await Process.run(
        isWindows ? 'where.exe' : '/usr/bin/which',
        ['adb'],
      );

      if (lookup.exitCode == 0) {
        final paths = lookup.stdout.toString().trim().split(RegExp(r'\r?\n'));

        for (final path in paths) {
          if (path.isNotEmpty && await File(path).exists()) {
            return path;
          }
        }
      }
    } catch (_) {
      // Continue to the error below.
    }

    throw Exception(
      'ADB executable not found. Check your Android Platform Tools installation.',
    );
  }

  Future<String> _runAdb(List<String> arguments) async {
    final adb = _adbPath;
    if (adb == null) throw Exception('ADB has not been initialized.');

    final result = await Process.run(adb, arguments);
    final output = result.stdout.toString().trim();
    final stderr = result.stderr.toString().trim();

    if (result.exitCode != 0) {
      throw Exception(
        'ADB command failed: ${arguments.join(' ')}\n$output\n$stderr',
      );
    }

    return output;
  }

  Future<File> _extractServerAsset() async {
    final data = await rootBundle.load('assets/bin/scrcpy-server');
    final directory = await Directory.systemTemp.createTemp(
      'matix_pcob_scrcpy_',
    );
    final file = File('${directory.path}/scrcpy-server.jar');

    await file.writeAsBytes(
      data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes),
      flush: true,
    );

    return file;
  }

  Future<void> start(String serial) async {
    if (_disposed) return;

    await stop();

    if (_disposed) return;

    isStarting = true;
    isLive = false;
    isConnected = false;
    errorMessage = null;
    currentStage = 'Preparing direct POV';
    _serial = serial;
    _resetMetrics();
    _notify();

    try {
      currentStage = 'Finding ADB';
      _notify();
      _adbPath = await _findAdb();

      currentStage = 'Checking Android connection';
      _notify();
      final state = await _runAdb(['-s', serial, 'get-state']);

      if (state != 'device') {
        throw Exception('Android device is not authorized or connected.');
      }

      currentStage = 'Preparing scrcpy server';
      _notify();
      final serverFile = await _extractServerAsset();

      try {
        currentStage = 'Installing streaming server';
        _notify();

        await _runAdb([
          '-s',
          serial,
          'push',
          serverFile.path,
          remoteServerPath,
        ]);
      } finally {
        if (await serverFile.parent.exists()) {
          await serverFile.parent.delete(recursive: true);
        }
      }

      if (_disposed) return;

      currentStage = 'Creating ADB video tunnel';
      _notify();

      // Give every POV session its own scrcpy socket.
      final int rawScid = DateTime.now().microsecondsSinceEpoch & 0x7fffffff;

      final String scidHex = (rawScid == 0 ? 1 : rawScid)
          .toRadixString(16)
          .padLeft(8, '0');

      debugPrint('MATIX SCRCPY: Session socket = scrcpy_$scidHex');

      final forwardOutput = await _runAdb([
        '-s',
        serial,
        'forward',
        'tcp:0',
        'localabstract:scrcpy_$scidHex',
      ]);

      final matches = RegExp(r'\d+').allMatches(forwardOutput).toList();

      if (matches.isEmpty) {
        throw Exception('Could not allocate an ADB video port: $forwardOutput');
      }

      _forwardPort = int.parse(matches.last.group(0)!);

      currentStage = 'Starting Android H.264 encoder';
      _notify();

    final List<String> audioArguments = Platform.isWindows
    ? <String>['audio=true', 'audio_codec=raw']
    : <String>[ /* the original macOS audio arguments */ ];

      final process = await Process.start(_adbPath!, <String>[
        '-s',
        serial,
        'shell',
        'CLASSPATH=$remoteServerPath',
        'app_process',
        '/',
        'com.genymobile.scrcpy.Server',
        serverVersion,
        'scid=$scidHex',
        'tunnel_forward=true',
        ...audioArguments,
        'control=false',
        'cleanup=true',
        'raw_stream=false',
        'send_dummy_byte=true',
        'send_device_meta=true',
        'send_stream_meta=true',
        'send_frame_meta=true',
        'video_codec=h264',
        'video_bit_rate=30000000',
        'max_size=3840',
        'max_fps=60',
      ]);
      _serverProcess = process;
      debugPrint('MATIX SCRCPY: Server process started');
      process.stdout
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .listen((line) {
            debugPrint('MATIX SCRCPY: $line');
          });

      process.stderr
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .listen((line) {
            debugPrint('MATIX SCRCPY ERROR: $line');
          });

      unawaited(
        process.exitCode.then((code) {
          if (_disposed || _stopping) return;

          debugPrint('MATIX SCRCPY SERVER EXITED: $code');

          if (!isLive) {
            errorMessage = 'Android video server exited: $code';
            isStarting = false;
            _notify();
          }
        }),
      );

      // Let app_process bind its local abstract socket.
      await Future.delayed(const Duration(milliseconds: 900));

      if (_disposed) return;

      currentStage = 'Connecting native VideoToolbox receiver';
      _notify();

      final id = await _videoChannel.invokeMethod<int>('startStream', {
        'sessionId': _sessionId,
        'host': '127.0.0.1',
        'port': _forwardPort,
        'audio': _audioEnabled,
      });

      if (id == null || id == 0) {
        throw Exception(
          'Native video receiver did not create a Flutter texture.',
        );
      }

      textureId = id;
      if (mapDetectionEnabled) {
        await setMapDetectionEnabled(true);
      }

      isStarting = false;
      currentStage = 'Waiting for first decoded frame';

      _metricsTimer?.cancel();

      _metricsTimer = Timer.periodic(const Duration(milliseconds: 500), (_) {
        unawaited(_refreshMetrics());
      });

      await _refreshMetrics();
      _notify();
    } catch (error, stackTrace) {
      debugPrint('MATIX DIRECT POV ERROR: $error');
      debugPrintStack(stackTrace: stackTrace);

      final message = error.toString();

      await stop();

      errorMessage = message;
      currentStage = 'Connection failed';
      isStarting = false;
      _notify();
    }
  }

  void _resetMetrics() {
    textureId = null;
    videoWidth = 0;
    videoHeight = 0;
    framesReceived = 0;
    framesDecoded = 0;
    bytesReceived = 0;
    receivedFps = 0;
    decodedFps = 0;
    mapOpen = false;
    lastFrameAgeMs = -1;
    decoderName = 'VideoToolbox';
  }

  Future<void> _refreshMetrics() async {
    if (_disposed || textureId == null) return;

    try {
      final metrics = await _videoChannel.invokeMapMethod<String, dynamic>(
        'getMetrics',
        {'sessionId': _sessionId},
      );

      if (metrics == null || _disposed) return;
      debugPrint('MATIX NATIVE METRICS: $metrics');

      isConnected = metrics['connected'] == true;
      mapOpen = metrics['mapOpen'] == true;

      videoWidth = (metrics['width'] as num?)?.toInt() ?? videoWidth;
      videoHeight = (metrics['height'] as num?)?.toInt() ?? videoHeight;

      framesReceived =
          (metrics['framesReceived'] as num?)?.toInt() ?? framesReceived;

      framesDecoded =
          (metrics['framesDecoded'] as num?)?.toInt() ?? framesDecoded;

      bytesReceived =
          (metrics['bytesReceived'] as num?)?.toInt() ?? bytesReceived;

      receivedFps = (metrics['receivedFPS'] as num?)?.toDouble() ?? 0;

      decodedFps = (metrics['decodedFPS'] as num?)?.toDouble() ?? 0;

      lastFrameAgeMs = (metrics['lastFrameAgeMs'] as num?)?.toDouble() ?? -1;

      decoderName = metrics['decoder']?.toString() ?? 'VideoToolbox';

      isLive =
          framesDecoded > 0 && lastFrameAgeMs >= 0 && lastFrameAgeMs < 1500;

      final nativeError = metrics['error']?.toString() ?? '';

      if (nativeError.isNotEmpty && !isConnected && !isLive) {
        errorMessage = nativeError;
        currentStage = 'Video connection error';
      } else if (isLive) {
        errorMessage = null;
        currentStage = 'LIVE - $decoderName';
      } else if (isConnected) {
        currentStage = 'Connected - waiting for decoded frames';
      } else {
        currentStage = 'Connecting to Android video stream';
      }

      _notify();
    } on PlatformException catch (error) {
      errorMessage = error.message ?? error.code;
      _notify();
    } catch (error) {
      debugPrint('MATIX VIDEO METRICS ERROR: $error');
    }
  }

  ui.Size get videoSize {
    if (videoWidth > 0 && videoHeight > 0) {
      return ui.Size(videoWidth.toDouble(), videoHeight.toDouble());
    }

    return const ui.Size(1080, 2400);
  }

  ui.Offset? _mapPreviewPoint(ui.Offset localPosition, ui.Size viewport) {
    final source = videoSize;

    if (viewport.width <= 0 || viewport.height <= 0) return null;

    final scale = math
        .min(viewport.width / source.width, viewport.height / source.height)
        .toDouble();

    final renderedWidth = source.width * scale;
    final renderedHeight = source.height * scale;

    final left = (viewport.width - renderedWidth) / 2;
    final top = (viewport.height - renderedHeight) / 2;

    if (localPosition.dx < left ||
        localPosition.dy < top ||
        localPosition.dx > left + renderedWidth ||
        localPosition.dy > top + renderedHeight) {
      return null;
    }

    return ui.Offset(
      ((localPosition.dx - left) / scale).clamp(0, source.width - 1).toDouble(),
      ((localPosition.dy - top) / scale).clamp(0, source.height - 1).toDouble(),
    );
  }

  Future<void> tapAtPreview(ui.Offset localPosition, ui.Size viewport) async {
    final point = _mapPreviewPoint(localPosition, viewport);

    if (point == null) return;

    await sendTap(point.dx.round(), point.dy.round());
  }

  Future<void> swipeAtPreview(
    ui.Offset from,
    ui.Offset to,
    ui.Size viewport, {
    int durationMs = 250,
  }) async {
    final start = _mapPreviewPoint(from, viewport);
    final end = _mapPreviewPoint(to, viewport);

    if (start == null || end == null) return;

    await sendSwipe(
      start.dx.round(),
      start.dy.round(),
      end.dx.round(),
      end.dy.round(),
      durationMs: durationMs,
    );
  }

  Future<void> sendTap(int x, int y) async {
    final serial = _serial;

    if (serial == null || !isLive) return;

    await _runAdb(['-s', serial, 'shell', 'input', 'tap', '$x', '$y']);
  }

  Future<void> sendSwipe(
    int x1,
    int y1,
    int x2,
    int y2, {
    int durationMs = 250,
  }) async {
    final serial = _serial;

    if (serial == null || !isLive) return;

    await _runAdb([
      '-s',
      serial,
      'shell',
      'input',
      'swipe',
      '$x1',
      '$y1',
      '$x2',
      '$y2',
      '$durationMs',
    ]);
  }

  Future<void> stop() async {
    if (_stopping) return;

    _stopping = true;

    _metricsTimer?.cancel();
    _metricsTimer = null;

    // Stop only this controller's native video session.
    try {
      await _videoChannel.invokeMethod<void>('stopStream', {
        'sessionId': _sessionId,
      });
    } catch (_) {
      // The native stream may not have been created yet.
    }

    textureId = null;

    final process = _serverProcess;
    _serverProcess = null;

    if (process != null) {
      process.kill(ProcessSignal.sigterm);

      try {
        await process.exitCode.timeout(const Duration(seconds: 2));
      } on TimeoutException {
        process.kill(ProcessSignal.sigkill);
      }
    }

    final serial = _serial;
    final port = _forwardPort;

    _forwardPort = null;

    if (serial != null && port != null && _adbPath != null) {
      try {
        await _runAdb(['-s', serial, 'forward', '--remove', 'tcp:$port']);
      } catch (error) {
        debugPrint('MATIX ADB FORWARD CLEANUP ERROR: $error');
      }
    }

    _serial = null;
    isLive = false;
    isConnected = false;
    isStarting = false;
    _stopping = false;
    currentStage = 'Stopped';

    _notify();
  }

  @override
  void dispose() {
    _disposed = true;
    unawaited(stop());
    super.dispose();
  }
}
