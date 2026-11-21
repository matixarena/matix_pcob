
import 'package:flutter/services.dart';

class NativeVideoCaptureService {
  static const MethodChannel _channel = MethodChannel(
    'matix_pcob/video_capture',
  );

  Future<int> startCapture(String windowTitle) async {
    final textureId = await _channel.invokeMethod<int>(
      'startCapture',
      {
        'windowTitle': windowTitle,
      },
    );

    if (textureId == null) {
      throw Exception('Failed to create video texture.');
    }

    return textureId;
  }

  Future<void> stopCapture() async {
    await _channel.invokeMethod<void>('stopCapture');
  }
}
