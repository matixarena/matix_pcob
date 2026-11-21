class AndroidDevice {
  final String serial;
  final String state;
  final String model;
  final String product;
  final String device;

  const AndroidDevice({
    required this.serial,
    required this.state,
    required this.model,
    required this.product,
    required this.device,
  });
bool get isWireless => serial.contains(':');

String get connectionType =>
    isWireless ? 'WIRELESS' : 'USB';
  bool get isConnected => state == 'device';

  bool get isUnauthorized => state == 'unauthorized';

  bool get isOffline => state == 'offline';

  String get displayName {
    if (model.isNotEmpty) return model.replaceAll('_', ' ');
    if (device.isNotEmpty) return device.replaceAll('_', ' ');
    return 'Android Device';
  }
}