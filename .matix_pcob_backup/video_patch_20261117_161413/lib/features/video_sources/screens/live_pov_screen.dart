
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:vlc_player/vlc_player.dart';

import '../../devices/models/android_device.dart';
import '../services/live_pov_controller.dart';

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

  @override
  void initState() {
    super.initState();

    controller = LivePovController();
    controller.start(widget.device.serial);
  }

  @override
  void dispose() {
    controller.dispose();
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
          style: const TextStyle(
            fontSize: 13,
            fontWeight: FontWeight.bold,
          ),
        ),
        actions: [
          IconButton(
            tooltip: 'Restart POV',
            onPressed: () {
              controller.start(widget.device.serial);
            },
            icon: const Icon(Icons.refresh),
          ),
          const SizedBox(width: 10),
        ],
      ),
      body: AnimatedBuilder(
        animation: controller,
        builder: (context, child) {
          final player = controller.player;

          return Column(
            children: [
              Expanded(
                child: Center(
                  child: Container(
                    margin: const EdgeInsets.all(20),
                    constraints: const BoxConstraints(
                      maxWidth: 1200,
                    ),
                    width: double.infinity,
                    decoration: BoxDecoration(
                      color: Colors.black,
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(
                        color: const Color(0xFF263447),
                      ),
                    ),
                    clipBehavior: Clip.antiAlias,
                    child: player != null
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
                                  _swipeStart =
                                      details.localPosition;

                                  _swipeEnd =
                                      details.localPosition;
                                },

                                onPanUpdate: (details) {
                                  _swipeEnd =
                                      details.localPosition;
                                },

                                onPanEnd: (details) {
                                  final start = _swipeStart;
                                  final end = _swipeEnd;

                                  _swipeStart = null;
                                  _swipeEnd = null;

                                  if (start == null || end == null) {
                                    return;
                                  }

                                  controller.swipeAtPreview(
                                    start,
                                    end,
                                    viewport,
                                    durationMs: 250,
                                  );
                                },

                                child: VlcPlayer(
                                  controller: player,
                                  backgroundColor: Colors.black,
                                  fit: VlcVideoFit.contain,
                                ),
                              );
                            },
                          )
                        : _buildStatus(),
                  ),
                ),
              ),

              Container(
                padding: const EdgeInsets.all(16),
                decoration: const BoxDecoration(
                  color: Color(0xFF121A25),
                  border: Border(
                    top: BorderSide(
                      color: Color(0xFF263447),
                    ),
                  ),
                ),
                child: Row(
                  children: [
                    _statusIndicator(
                      controller.isLive,
                      controller.isLive
                          ? 'DIRECT VIDEO LIVE'
                          : 'WAITING FOR VIDEO',
                    ),

                    const SizedBox(width: 20),

                    _statusIndicator(
                      controller.isLive,
                      controller.isLive
                          ? 'PHONE CONTROL READY'
                          : 'PHONE CONTROL OFFLINE',
                    ),

                    const Spacer(),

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
            ],
          );
        },
      ),
    );
  }

  Widget _buildStatus() {
    if (controller.errorMessage != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(
                Icons.error_outline,
                color: Colors.redAccent,
                size: 40,
              ),
              const SizedBox(height: 12),
              const Text(
                'LIVE POV FAILED',
                style: TextStyle(
                  fontWeight: FontWeight.bold,
                  color: Colors.white,
                ),
              ),
              const SizedBox(height: 10),
              Text(
                controller.errorMessage!,
                textAlign: TextAlign.center,
                style: const TextStyle(
                  color: Colors.white60,
                  fontSize: 11,
                ),
              ),
            ],
          ),
        ),
      );
    }

    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const CircularProgressIndicator(),
          const SizedBox(height: 15),
          Text(
            controller.currentStage,
            style: const TextStyle(
              color: Colors.white60,
              fontSize: 12,
            ),
          ),
        ],
      ),
    );
  }

  Widget _statusIndicator(bool active, String label) {
    return Row(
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
