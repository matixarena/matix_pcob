
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:vlc_player/vlc_player.dart';

class LivePovController extends ChangeNotifier {
  static const String serverVersion = '5.0.1';
  static const String remoteServerPath =
      '/data/local/tmp/scrcpy-server.jar';

  String? _adbPath;
  String? _serial;

  int? _forwardPort;

  Process? _serverProcess;
  VlcPlayerController? _player;

  bool isStarting = false;
  bool isLive = false;

  bool _disposed = false;
  bool _stopping = false;

  String currentStage = 'Not started';
  String? errorMessage;

  VlcPlayerController? get player => _player;

  void _notify() {
    if (!_disposed) {
      notifyListeners();
    }
  }

  // ------------------------------------------------------------
  // ADB LOCATION
  // ------------------------------------------------------------

  Future<String> _findAdb() async {
    final executableDirectory =
        File(Platform.resolvedExecutable).parent;

    final candidates = <String>[
      '${executableDirectory.path}/../Resources/tools/adb',
      Platform.environment['MATIX_ADB_PATH'] ?? '',
      '/opt/homebrew/bin/adb',
      '/usr/local/bin/adb',
    ];

    for (final path in candidates) {
      if (path.isEmpty) continue;

      if (await File(path).exists()) {
        return path;
      }
    }

    final which = await Process.run(
      '/usr/bin/which',
      ['adb'],
    );

    if (which.exitCode == 0) {
      final path = which.stdout.toString().trim();

      if (path.isNotEmpty && await File(path).exists()) {
        return path;
      }
    }

    throw Exception(
      'ADB executable not found. '
      'Bundle Android platform-tools with Matix PCOB.',
    );
  }

  Future<String> _runAdb(List<String> arguments) async {
    final adb = _adbPath;

    if (adb == null) {
      throw Exception('ADB has not been initialized.');
    }

    final result = await Process.run(adb, arguments);

    final output = result.stdout.toString().trim();
    final stderr = result.stderr.toString().trim();

    if (result.exitCode != 0) {
      throw Exception(
        'ADB command failed:\n'
        '${arguments.join(' ')}\n'
        '$output\n$stderr',
      );
    }

    return output;
  }

  // ------------------------------------------------------------
  // SCRCPY SERVER ASSET
  // ------------------------------------------------------------

  Future<File> _extractServerAsset() async {
    final data = await rootBundle.load(
      'assets/bin/scrcpy-server',
    );

    final temporaryDirectory =
        await Directory.systemTemp.createTemp(
      'matix_pcob_scrcpy_',
    );

    final serverFile = File(
      '${temporaryDirectory.path}/scrcpy-server.jar',
    );

    await serverFile.writeAsBytes(
      data.buffer.asUint8List(
        data.offsetInBytes,
        data.lengthInBytes,
      ),
      flush: true,
    );

    return serverFile;
  }

  // ------------------------------------------------------------
  // START DIRECT DEVICE VIDEO
  // ------------------------------------------------------------

  Future<void> start(String serial) async {
    if (_disposed) return;

    await stop();

    isStarting = true;
    isLive = false;
    errorMessage = null;

    currentStage = 'Initializing direct connection';
    _serial = serial;

    _notify();

    try {
      // 1. Find ADB.
      currentStage = 'Finding ADB';
      _notify();

      _adbPath = await _findAdb();

      // 2. Validate the device.
      currentStage = 'Checking Android connection';
      _notify();

      final state = await _runAdb([
        '-s',
        serial,
        'get-state',
      ]);

      if (state != 'device') {
        throw Exception(
          'Android device is not authorized or connected.',
        );
      }

      // 3. Extract the bundled scrcpy server.
      currentStage = 'Preparing scrcpy server';
      _notify();

      final serverFile = await _extractServerAsset();

      try {
        // 4. Automatically push the server to Android.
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
        await serverFile.parent.delete(
          recursive: true,
        );
      }

      // 5. Create a host-side ADB forward.
      currentStage = 'Creating video tunnel';
      _notify();

      final forwardOutput = await _runAdb([
        '-s',
        serial,
        'forward',
        'tcp:0',
        'localabstract:scrcpy',
      ]);

      final matches = RegExp(r'\d+')
          .allMatches(forwardOutput)
          .toList();

      if (matches.isEmpty) {
        throw Exception(
          'Could not allocate an ADB video port: '
          '$forwardOutput',
        );
      }

      _forwardPort = int.parse(
        matches.last.group(0)!,
      );

      // 6. Start the Android-side scrcpy server.
      currentStage = 'Starting Android video encoder';
      _notify();

      final process = await Process.start(
        _adbPath!,
        [
          '-s',
          serial,
          'shell',

          'CLASSPATH=$remoteServerPath',
          'app_process',
          '/',
          'com.genymobile.scrcpy.Server',
          serverVersion,

          'tunnel_forward=true',
          'audio=false',
          'control=false',
          'cleanup=true',
          'raw_stream=true',

          'video_codec=h264',
          'video_bit_rate=8000000',
          'max_size=1920',
          'max_fps=60',
        ],
      );

      _serverProcess = process;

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

          debugPrint(
            'MATIX SCRCPY SERVER EXITED: $code',
          );

          if (!isLive) {
            errorMessage =
                'Android streaming server exited: $code';

            isStarting = false;
            _notify();
          }
        }),
      );

      // Allow the Android server to initialize its socket.
      await Future.delayed(
        const Duration(milliseconds: 600),
      );

      // 7. Create native VLC playback.
      currentStage = 'Connecting direct H.264 video';
      _notify();

      final player = VlcPlayerController(
        mediaSource: VlcMediaSource(
          uri: Uri.parse(
            'tcp://127.0.0.1:$_forwardPort',
          ),
          mediaOptions: const [
            ':demux=h264',
            ':network-caching=0',
            ':live-caching=0',
          ],
        ),
        autoPlay: true,
        options: const [
          '--no-video-title-show',
        ],
      );

      _player = player;

      player.addListener(_onPlayerChanged);

      isStarting = false;
      currentStage = 'Waiting for video frames';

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

  // ------------------------------------------------------------
  // PLAYER STATUS
  // ------------------------------------------------------------

  void _onPlayerChanged() {
    if (_disposed) return;

    final currentPlayer = _player;

    if (currentPlayer == null) return;

    final value = currentPlayer.value;

    isLive = value.isPlaying || value.isReady;

    if (value.hasError) {
      errorMessage = value.errorDescription;
      currentStage = 'Video decoder error';
    } else if (isLive) {
      errorMessage = null;
      currentStage = 'Direct video live';
    }

    if (isLive) {
      isStarting = false;
    }

    _notify();
  }

  // ------------------------------------------------------------
  // MAP PREVIEW COORDINATES TO PHONE COORDINATES
  // ------------------------------------------------------------

  Future<ui.Size?> _getVideoSize() async {
    final player = _player;

    if (player == null) return null;

    try {
      final info = await player.getMediaInfo();

      for (final track in info.videoTracks) {
        final width = track.width;
        final height = track.height;

        if (width != null && height != null && width > 0 && height > 0) {
          return ui.Size(
            width.toDouble(),
            height.toDouble(),
          );
        }
      }
    } catch (error) {
      debugPrint(
        'MATIX VIDEO DIMENSION ERROR: $error',
      );
    }

    return null;
  }

  Future<ui.Offset?> _mapPreviewPoint(
    ui.Offset localPosition,
    ui.Size viewport,
  ) async {
    final videoSize = await _getVideoSize();

    if (videoSize == null ||
        viewport.width <= 0 ||
        viewport.height <= 0) {
      return null;
    }

    // Match BoxFit.contain.
    final scale = math.min(
      viewport.width / videoSize.width,
      viewport.height / videoSize.height,
    );

    final renderedWidth = videoSize.width * scale;
    final renderedHeight = videoSize.height * scale;

    final left = (viewport.width - renderedWidth) / 2;
    final top = (viewport.height - renderedHeight) / 2;

    if (localPosition.dx < left ||
        localPosition.dy < top ||
        localPosition.dx > left + renderedWidth ||
        localPosition.dy > top + renderedHeight) {
      return null;
    }

    final x = (localPosition.dx - left) / scale;
    final y = (localPosition.dy - top) / scale;

    return ui.Offset(
      x.clamp(0, videoSize.width - 1).toDouble(),
      y.clamp(0, videoSize.height - 1).toDouble(),
    );
  }

  // ------------------------------------------------------------
  // PHONE TOUCH CONTROL
  // ------------------------------------------------------------

  Future<void> tapAtPreview(
    ui.Offset localPosition,
    ui.Size viewport,
  ) async {
    final point = await _mapPreviewPoint(
      localPosition,
      viewport,
    );

    if (point == null) return;

    await sendTap(
      point.dx.round(),
      point.dy.round(),
    );
  }

  Future<void> swipeAtPreview(
    ui.Offset from,
    ui.Offset to,
    ui.Size viewport, {
    int durationMs = 250,
  }) async {
    final start = await _mapPreviewPoint(
      from,
      viewport,
    );

    final end = await _mapPreviewPoint(
      to,
      viewport,
    );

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

    await _runAdb([
      '-s',
      serial,
      'shell',
      'input',
      'tap',
      '$x',
      '$y',
    ]);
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

  // ------------------------------------------------------------
  // STOP
  // ------------------------------------------------------------

  Future<void> stop() async {
    if (_stopping) return;

    _stopping = true;

    final oldPlayer = _player;
    _player = null;

    if (oldPlayer != null) {
      oldPlayer.removeListener(_onPlayerChanged);

      try {
        await oldPlayer.stop();
      } catch (_) {
        // Player may not have attached yet.
      }

      oldPlayer.dispose();
    }

    final serial = _serial;
    final port = _forwardPort;

    _forwardPort = null;

    if (serial != null && port != null && _adbPath != null) {
      try {
        await _runAdb([
          '-s',
          serial,
          'forward',
          '--remove',
          'tcp:$port',
        ]);
      } catch (error) {
        debugPrint(
          'MATIX FORWARD CLEANUP ERROR: $error',
        );
      }
    }

    final process = _serverProcess;
    _serverProcess = null;

    if (process != null) {
      process.kill(ProcessSignal.sigterm);
    }

    _serial = null;

    isLive = false;
    isStarting = false;

    currentStage = 'Stopped';

    _stopping = false;

    _notify();
  }

  @override
  void dispose() {
    _disposed = true;

    unawaited(stop());

    super.dispose();
  }
}
