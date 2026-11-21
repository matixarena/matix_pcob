
import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import '../../devices/models/android_device.dart';
import '../services/live_pov_controller.dart';
import '../services/pov_session_manager.dart';

class LivePovScreen extends StatefulWidget {
  final AndroidDevice device;

  const LivePovScreen({
    super.key,
    required this.device,
  });

  @override
  State<LivePovScreen> createState() => _LivePovScreenState();
}

class _LivePovScreenState extends State<LivePovScreen> {
  late final LivePovController controller;
  ui.Offset? _swipeStart;
  ui.Offset? _swipeEnd;
  void _handleControllerChanged() {
  if (controller.textureId != null) {
    unawaited(
      PovSessionManager.instance.setDeviceManagerAudioFocus(
        widget.device.serial,
      ),
    );
  }
}

  @override
void initState() {
  super.initState();

  controller = PovSessionManager.instance.getOrCreateSession(widget.device);

  controller.addListener(_handleControllerChanged);

  unawaited(
    PovSessionManager.instance.setDeviceManagerAudioFocus(
      widget.device.serial,
    ),
  );
}

  @override
void dispose() {
  controller.removeListener(_handleControllerChanged);

  unawaited(
    PovSessionManager.instance.clearDeviceManagerAudioFocus(),
  );

  super.dispose();
}

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: const Color(0xFF090D14),
      appBar: AppBar(
        backgroundColor: const Color(0xFF121A25),
        title: Text(
          'LIVE POV - ${widget.device.displayName}',
          style: const TextStyle(fontSize: 13, fontWeight: FontWeight.bold),
        ),
        actions: [
          IconButton(
            tooltip: 'Restart POV',
            onPressed: () => controller.start(widget.device.serial),
            icon: const Icon(Icons.refresh),
          ),
          const SizedBox(width: 10),
        ],
      ),
      body: AnimatedBuilder(
        animation: controller,
        builder: (context, child) {
          final textureId = controller.textureId;
          final sourceSize = controller.videoSize;

          return Column(
            children: [
              Expanded(
                child: Center(
                  child: Container(
                    margin: const EdgeInsets.all(20),
                    constraints: const BoxConstraints(maxWidth: 1200),
                    width: double.infinity,
                    decoration: BoxDecoration(
                      color: Colors.black,
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(
                        color: const Color(0xFF263447),
                      ),
                    ),
                    clipBehavior: Clip.antiAlias,
                    child: textureId != null
                        ? LayoutBuilder(
                            builder: (context, constraints) {
                              final viewport = constraints.biggest;

                              return GestureDetector(
                                behavior: HitTestBehavior.opaque,
                                onTapUp: (details) {
                                  controller.tapAtPreview(
                                    details.localPosition,
                                    viewport,
                                  );
                                },
                                onPanStart: (details) {
                                  _swipeStart = details.localPosition;
                                  _swipeEnd = details.localPosition;
                                },
                                onPanUpdate: (details) {
                                  _swipeEnd = details.localPosition;
                                },
                                onPanEnd: (details) {
                                  final start = _swipeStart;
                                  final end = _swipeEnd;

                                  _swipeStart = null;
                                  _swipeEnd = null;

                                  if (start == null || end == null) return;

                                  controller.swipeAtPreview(
                                    start,
                                    end,
                                    viewport,
                                    durationMs: 250,
                                  );
                                },
                                child: Center(
                                  child: FittedBox(
                                    fit: BoxFit.contain,
                                    child: SizedBox(
                                      width: sourceSize.width,
                                      height: sourceSize.height,
                                      child: Texture(
                                        textureId: textureId,
                                      ),
                                    ),
                                  ),
                                ),
                              );
                            },
                          )
                        : _buildStatus(),
                  ),
                ),
              ),
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 13,
                ),
                decoration: const BoxDecoration(
                  color: Color(0xFF121A25),
                  border: Border(
                    top: BorderSide(color: Color(0xFF263447)),
                  ),
                ),
                child: Row(
                  children: [
                    _statusIndicator(
                      controller.isLive,
                      controller.isLive
                          ? 'VIDEO LIVE'
                          : 'WAITING FOR VIDEO',
                    ),
                    const SizedBox(width: 18),
                    _statusIndicator(
                      controller.isLive,
                      controller.isLive
                          ? 'PHONE CONTROL READY'
                          : 'PHONE CONTROL WAITING',
                    ),
                    const Spacer(),
                    Text(
                      '${controller.decodedFps.toStringAsFixed(0)} FPS  •  '
                      '${controller.videoWidth > 0 ? '${controller.videoWidth}×${controller.videoHeight}' : 'Detecting resolution'}  •  '
                      '${controller.decoderName}',
                      style: const TextStyle(
                        color: Colors.white60,
                        fontSize: 10,
                      ),
                    ),
                    const SizedBox(width: 14),
                    Text(
                      widget.device.connectionType,
                      style: const TextStyle(
                        color: Colors.white54,
                        fontSize: 10,
                      ),
                    ),
                  ],
                ),
              ),
              if (controller.errorMessage != null)
                Container(
                  width: double.infinity,
                  color: const Color(0xFF321C24),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 8,
                  ),
                  child: Text(
                    controller.errorMessage!,
                    style: const TextStyle(
                      color: Colors.white70,
                      fontSize: 11,
                    ),
                  ),
                ),
              if (textureId != null)
                Container(
                  width: double.infinity,
                  color: const Color(0xFF0D141E),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 6,
                  ),
                  child: Text(
                    'RX ${controller.receivedFps.toStringAsFixed(1)} fps  •  '
                    'DECODE ${controller.decodedFps.toStringAsFixed(1)} fps  •  '
                    'FRAMES ${controller.framesReceived}/${controller.framesDecoded}  •  '
                    'RX ${(controller.bytesReceived / (1024 * 1024)).toStringAsFixed(1)} MB  •  '
                    'FRAME AGE ${controller.lastFrameAgeMs < 0 ? '—' : '${controller.lastFrameAgeMs.toStringAsFixed(0)} ms'}',
                    style: const TextStyle(
                      color: Colors.white38,
                      fontSize: 9,
                    ),
                  ),
                ),
            ],
          );
        },
      ),
    );
  }

  Widget _buildStatus() {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (controller.errorMessage == null)
              const CircularProgressIndicator()
            else
              const Icon(
                Icons.error_outline,
                color: Colors.redAccent,
                size: 40,
              ),
            const SizedBox(height: 15),
            Text(
              controller.errorMessage == null
                  ? controller.currentStage
                  : 'LIVE POV FAILED',
              textAlign: TextAlign.center,
              style: const TextStyle(
                color: Colors.white70,
                fontSize: 12,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _statusIndicator(bool active, String label) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(
          Icons.circle,
          size: 9,
          color: active
              ? const Color(0xFF16C79A)
              : Colors.orangeAccent,
        ),
        const SizedBox(width: 7),
        Text(
          label,
          style: const TextStyle(
            fontSize: 9,
            color: Colors.white70,
            fontWeight: FontWeight.bold,
          ),
        ),
      ],
    );
  }
}
