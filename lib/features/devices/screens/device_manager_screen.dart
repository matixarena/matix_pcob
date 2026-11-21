import 'package:flutter/material.dart';
import '../../video_sources/screens/live_pov_screen.dart';
import '../models/android_device.dart';
import '../services/android_device_service.dart';

class DeviceManagerScreen extends StatefulWidget {
  const DeviceManagerScreen({super.key});

  @override
  State<DeviceManagerScreen> createState() => _DeviceManagerScreenState();
}

class _DeviceManagerScreenState extends State<DeviceManagerScreen> {
  final AndroidDeviceService _service = AndroidDeviceService();

  List<AndroidDevice> devices = [];

  bool isLoading = false;
  String? errorMessage;

  @override
  void initState() {
    super.initState();
    refreshDevices();
  }

  Future<void> refreshDevices() async {
    setState(() {
      isLoading = true;
      errorMessage = null;
    });

    try {
      final result = await _service.getDevices();

      if (!mounted) return;

      setState(() {
        devices = result;
        isLoading = false;
      });
    } catch (error) {
      if (!mounted) return;

      setState(() {
        errorMessage = error.toString();
        isLoading = false;
      });
    }
  }

  Color getStatusColor(AndroidDevice device) {
    if (device.isConnected) return Colors.greenAccent;
    if (device.isUnauthorized) return Colors.orangeAccent;
    if (device.isOffline) return Colors.redAccent;
    return Colors.white54;
  }

  String getStatusText(AndroidDevice device) {
    if (device.isConnected) return 'CONNECTED';
    if (device.isUnauthorized) return 'UNAUTHORIZED';
    if (device.isOffline) return 'OFFLINE';
    return device.state.toUpperCase();
  }

  @override
  Widget build(BuildContext context) {
    final connectedCount = devices.where((device) => device.isConnected).length;

    return Scaffold(
      backgroundColor: const Color(0xFF090D14),
      appBar: AppBar(
        backgroundColor: const Color(0xFF121A25),
        title: const Text(
          'ANDROID DEVICE MANAGER',
          style: TextStyle(
            fontSize: 14,
            fontWeight: FontWeight.bold,
            letterSpacing: 1,
          ),
        ),
      ),
      body: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'Connected Devices',
                        style: TextStyle(
                          fontSize: 23,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                      SizedBox(height: 6),
                      Text(
                        'Detect and manage Android devices through ADB',
                        style: TextStyle(color: Colors.white54, fontSize: 12),
                      ),
                    ],
                  ),
                ),
                FilledButton.icon(
                  onPressed: isLoading ? null : refreshDevices,
                  icon: const Icon(Icons.refresh, size: 17),
                  label: const Text('REFRESH'),
                ),
              ],
            ),

            const SizedBox(height: 24),

            Row(
              children: [
                _summaryCard(
                  'TOTAL DEVICES',
                  '${devices.length}',
                  Icons.devices,
                ),
                const SizedBox(width: 12),
                _summaryCard(
                  'CONNECTED',
                  '$connectedCount',
                  Icons.check_circle_outline,
                ),
              ],
            ),

            const SizedBox(height: 24),

            if (isLoading)
              const Center(child: CircularProgressIndicator())
            else if (errorMessage != null)
              _errorPanel()
            else if (devices.isEmpty)
              _emptyPanel()
            else
              Expanded(
                child: ListView.builder(
                  itemCount: devices.length,
                  itemBuilder: (context, index) {
                    return _deviceCard(devices[index]);
                  },
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _summaryCard(String title, String value, IconData icon) {
    return Expanded(
      child: Container(
        padding: const EdgeInsets.all(18),
        decoration: BoxDecoration(
          color: const Color(0xFF121A25),
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: const Color(0xFF263447)),
        ),
        child: Row(
          children: [
            Icon(icon, color: const Color(0xFF3987FF)),
            const SizedBox(width: 12),
            Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  value,
                  style: const TextStyle(
                    fontSize: 22,
                    fontWeight: FontWeight.bold,
                  ),
                ),
                Text(
                  title,
                  style: const TextStyle(color: Colors.white54, fontSize: 9),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _deviceCard(AndroidDevice device) {
    final statusColor = getStatusColor(device);

    return Container(
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        color: const Color(0xFF121A25),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: const Color(0xFF263447)),
      ),
      child: Row(
        children: [
          Container(
            width: 48,
            height: 48,
            decoration: BoxDecoration(
              color: const Color(0xFF3987FF).withOpacity(0.12),
              borderRadius: BorderRadius.circular(9),
            ),
            child: const Icon(
              Icons.phone_android,
              color: Color(0xFF3987FF),
              size: 25,
            ),
          ),

          const SizedBox(width: 16),

          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  device.displayName,
                  style: const TextStyle(
                    fontWeight: FontWeight.bold,
                    fontSize: 14,
                  ),
                ),
                const SizedBox(height: 5),
                Text(
                  'Serial: ${device.serial}',
                  style: const TextStyle(color: Colors.white54, fontSize: 10),
                ),
                Text(
                  'Connection: ${device.connectionType}',
                  style: const TextStyle(color: Colors.white54, fontSize: 10),
                ),
                const SizedBox(width: 8),

if (device.isConnected)
  IconButton(
    tooltip: 'Open Live POV',
    onPressed: () {
      Navigator.of(context).push(
        MaterialPageRoute(
          builder: (_) => LivePovScreen(
            device: device,
          ),
        ),
      );
    },
    icon: const Icon(
      Icons.play_circle_outline,
      color: Color(0xFF3987FF),
    ),
  ),
                Text(
                  'Product: ${device.product.isEmpty ? "Unknown" : device.product}',
                  style: const TextStyle(color: Colors.white38, fontSize: 10),
                ),
              ],
            ),
          ),

          Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
            decoration: BoxDecoration(
              color: statusColor.withOpacity(0.12),
              borderRadius: BorderRadius.circular(5),
            ),
            child: Text(
              getStatusText(device),
              style: TextStyle(
                color: statusColor,
                fontSize: 9,
                fontWeight: FontWeight.bold,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _emptyPanel() {
    return Expanded(
      child: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.phone_android, size: 55, color: Colors.white24),
            const SizedBox(height: 15),
            const Text(
              'NO ANDROID DEVICES FOUND',
              style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13),
            ),
            const SizedBox(height: 8),
            const Text(
              'Connect a phone using a USB data cable and enable USB debugging.',
              textAlign: TextAlign.center,
              style: TextStyle(color: Colors.white54, fontSize: 11),
            ),
            const SizedBox(height: 18),
            OutlinedButton.icon(
              onPressed: refreshDevices,
              icon: const Icon(Icons.refresh),
              label: const Text('SCAN AGAIN'),
            ),
          ],
        ),
      ),
    );
  }

  Widget _errorPanel() {
    return Expanded(
      child: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.error_outline, color: Colors.redAccent, size: 40),
            const SizedBox(height: 12),
            const Text(
              'DEVICE SCAN FAILED',
              style: TextStyle(fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 8),
            Text(
              errorMessage ?? 'Unknown error',
              textAlign: TextAlign.center,
              style: const TextStyle(color: Colors.white54, fontSize: 11),
            ),
            const SizedBox(height: 15),
            OutlinedButton(
              onPressed: refreshDevices,
              child: const Text('TRY AGAIN'),
            ),
          ],
        ),
      ),
    );
  }
}
