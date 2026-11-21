import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:matix_pcob/features/assets/screen/assets_screen.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';

import '../../assets/services/media_asset_service.dart';


import '../../video_sources/screens/live_pov_screen.dart';
import '../../devices/screens/device_manager_screen.dart';
import '../../video_sources/services/pov_session_manager.dart';
import '../../video_sources/services/live_pov_controller.dart';
import '../../devices/models/android_device.dart';
import '../../assets/services/banner_asset_service.dart';

const Color backgroundColor = Color(0xFF090D14);
const Color panelColor = Color(0xFF121A25);
const Color cardColor = Color(0xFF172231);
const Color borderColor = Color(0xFF263447);
const Color accentColor = Color(0xFF3987FF);
const Color greenColor = Color(0xFF16C79A);

class MultiviewScreen extends StatefulWidget {
  const MultiviewScreen({super.key});

  @override
  State<MultiviewScreen> createState() => _MultiviewScreenState();
}

class _MultiviewScreenState extends State<MultiviewScreen> {
  int previewSource = 0;
  int programSource = 0;
  String? mapSourceSerial;

  String selectedTransition = 'Cut';
  late final Player _source8Player;
late final VideoController _source8VideoController;

String? _loadedMediaPath;
bool _mediaServiceReady = false;

  @override
void initState() {
  super.initState();

  _source8Player = Player();
  _source8VideoController = VideoController(_source8Player);

  final device = deviceForSource(programSource);

  unawaited(
    PovSessionManager.instance.setProgramAudioFocus(device?.serial),
  );

  unawaited(_loadBannerAsset());
  unawaited(_loadMediaAssets());
}
  Future<void> _loadBannerAsset() async {
    await BannerAssetService.instance.load();
    if (mounted) setState(() {});
  }
  Future<void> _loadMediaAssets() async {
  final service = MediaAssetService.instance;

  await service.load();

  service.addListener(_onMediaAssetsChanged);

  _mediaServiceReady = true;

  await _loadSource8Media();
}

void _onMediaAssetsChanged() {
  if (!mounted) return;

  unawaited(_loadSource8Media());
}

Future<void> _loadSource8Media() async {
  if (!_mediaServiceReady) return;

  final asset = MediaAssetService.instance.selectedAsset;

  if (asset?.path == _loadedMediaPath) {
    return;
  }

  _loadedMediaPath = asset?.path;

  if (asset == null || asset.isImage) {
    await _source8Player.stop();
  } else if (asset.isVideo) {
    await _source8Player.open(
      Media(asset.path),
      play: programSource == 7,
    );
  }

  if (mounted) setState(() {});
}

Future<void> _syncSource8Playback() async {
  final asset = MediaAssetService.instance.selectedAsset;

  if (asset == null || !asset.isVideo) {
    await _source8Player.pause();
    return;
  }

  if (programSource == 7) {
    await _source8Player.play();
  } else {
    await _source8Player.pause();
  }
}
@override
void dispose() {
  MediaAssetService.instance.removeListener(_onMediaAssetsChanged);

  unawaited(_source8Player.dispose());

  super.dispose();
}

  String sourceName(int index) {
  if (index == 7) return 'MEDIA';
  if (index == 8) return 'BGMI MAP';
  return 'POV ${(index + 1).toString().padLeft(2, '0')}';
}

  AndroidDevice? get mapDevice {
    final devices = PovSessionManager.instance.activeDevices.take(8).toList();

    if (devices.isEmpty) return null;

    for (final device in devices) {
      if (device.serial == mapSourceSerial) {
        return device;
      }
    }

    return devices.first;
  }

  AndroidDevice? deviceForSource(int index) {
    if (index == 8) return mapDevice;

    final devices = PovSessionManager.instance.activeDevices;

    if (index < 0 || index >= devices.length || index >= 8) {
      return null;
    }

    return devices[index];
  }

  LivePovController? controllerForSource(int index) {
    final device = deviceForSource(index);

    if (device == null) return null;

    return PovSessionManager.instance.getSession(device.serial);
  }

  void takeToProgram() {
  setState(() {
    programSource = previewSource;
  });

  final device = programSource == 7
      ? null
      : deviceForSource(programSource);

  unawaited(
    PovSessionManager.instance.setProgramAudioFocus(device?.serial),
  );

  unawaited(_syncSource8Playback());
}

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: backgroundColor,
      body: AnimatedBuilder(
        animation: PovSessionManager.instance,
        builder: (context, child) {
          return SafeArea(
            child: Row(
              children: [
                buildSidebar(),
                Expanded(
                  child: Column(
                    children: [
                      buildTopBar(),
                      Expanded(
                        child: Row(
                          children: [
                            Expanded(child: buildMultiview()),
                            SizedBox(width: 340, child: buildSwitcher()),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          );
        },
      ),
    );
  }

  // LEFT SIDEBAR

  Widget buildSidebar() {
    return Container(
      width: 205,
      decoration: const BoxDecoration(
        color: Color(0xFF0D131D),
        border: Border(right: BorderSide(color: borderColor)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.all(20),
            child: Row(
              children: [
                Container(
                  width: 38,
                  height: 38,
                  decoration: BoxDecoration(
                    color: accentColor,
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: const Icon(Icons.sports_esports, color: Colors.white),
                ),
                const SizedBox(width: 10),
                const Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'MATIX',
                      style: TextStyle(
                        fontSize: 19,
                        fontWeight: FontWeight.w900,
                        letterSpacing: 1.5,
                      ),
                    ),
                    Text(
                      'PCOB CONTROL',
                      style: TextStyle(
                        fontSize: 9,
                        color: Colors.white54,
                        letterSpacing: 1.5,
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
          const Divider(color: borderColor),
          const Padding(
            padding: EdgeInsets.fromLTRB(18, 18, 18, 10),
            child: Text(
              'WORKSPACE',
              style: TextStyle(
                color: Colors.white38,
                fontSize: 10,
                fontWeight: FontWeight.bold,
                letterSpacing: 1.5,
              ),
            ),
          ),
          buildNavigationItem(Icons.dashboard_outlined, 'Dashboard', true),
          buildNavigationItem(
            Icons.devices_outlined,
            'Devices',
            false,
            onTap: () {
              Navigator.push(
                context,
                MaterialPageRoute(builder: (_) => const DeviceManagerScreen()),
              );
            },
          ),
          buildNavigationItem(
            Icons.video_library_outlined,
            'Video Sources',
            false,
          ),
          buildNavigationItem(Icons.tune, 'Production', false),
          buildNavigationItem(
            Icons.image_outlined,
            'Assets',
            false,
            onTap: () async {
              await Navigator.push(
                context,
                MaterialPageRoute(builder: (_) => const AssetsScreen()),
              );
              if (mounted) setState(() {});
            },
          ),
          const Padding(
            padding: EdgeInsets.fromLTRB(18, 24, 18, 10),
            child: Text(
              'SYSTEM',
              style: TextStyle(
                color: Colors.white38,
                fontSize: 10,
                fontWeight: FontWeight.bold,
                letterSpacing: 1.5,
              ),
            ),
          ),
          buildNavigationItem(Icons.settings_outlined, 'Settings', false),
          const Spacer(),
          const Divider(color: borderColor),
          const Padding(
            padding: EdgeInsets.all(18),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'MATIX PCOB',
                  style: TextStyle(
                    color: Colors.white70,
                    fontWeight: FontWeight.bold,
                    fontSize: 11,
                  ),
                ),
                SizedBox(height: 5),
                Text(
                  'Development Build 0.1.0',
                  style: TextStyle(color: Colors.white38, fontSize: 10),
                ),
                SizedBox(height: 4),
                Text(
                  'Phase 1',
                  style: TextStyle(
                    color: accentColor,
                    fontSize: 10,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget buildNavigationItem(
    IconData icon,
    String label,
    bool selected, {
    VoidCallback? onTap,
  }) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(8),
      child: Container(
        margin: const EdgeInsets.symmetric(horizontal: 10, vertical: 3),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
        decoration: BoxDecoration(
          color: selected ? accentColor.withOpacity(0.15) : Colors.transparent,
          borderRadius: BorderRadius.circular(8),
        ),
        child: Row(
          children: [
            Icon(
              icon,
              size: 18,
              color: selected ? accentColor : Colors.white54,
            ),
            const SizedBox(width: 12),
            Text(
              label,
              style: TextStyle(
                color: selected ? Colors.white : Colors.white60,
                fontSize: 12,
                fontWeight: selected ? FontWeight.bold : FontWeight.normal,
              ),
            ),
          ],
        ),
      ),
    );
  }

  // TOP HEADER

  Widget buildTopBar() {
    final devices = PovSessionManager.instance.activeDevices;
    final liveCount = devices.where((device) {
      return PovSessionManager.instance.getSession(device.serial)?.isLive ==
          true;
    }).length;

    return Container(
      height: 65,
      padding: const EdgeInsets.symmetric(horizontal: 22),
      decoration: const BoxDecoration(
        color: panelColor,
        border: Border(bottom: BorderSide(color: borderColor)),
      ),
      child: Row(
        children: [
          const Text(
            'PRODUCTION CONTROL',
            style: TextStyle(
              fontWeight: FontWeight.bold,
              fontSize: 13,
              letterSpacing: 1,
            ),
          ),
          const Spacer(),
          statusPill(Icons.circle, 'LOCAL SESSION', greenColor),
          const SizedBox(width: 10),
          statusPill(
            Icons.videocam,
            '$liveCount/${devices.length} POV LIVE',
            liveCount > 0 ? greenColor : Colors.orange,
          ),
          const SizedBox(width: 10),
          statusPill(
            Icons.cloud_off_outlined,
            'OBS DISCONNECTED',
            Colors.white54,
          ),
        ],
      ),
    );
  }

  Widget statusPill(IconData icon, String label, Color color) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
      decoration: BoxDecoration(
        color: cardColor,
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: borderColor),
      ),
      child: Row(
        children: [
          Icon(icon, size: 11, color: color),
          const SizedBox(width: 7),
          Text(
            label,
            style: const TextStyle(
              color: Colors.white70,
              fontSize: 9,
              fontWeight: FontWeight.bold,
            ),
          ),
        ],
      ),
    );
  }

  // MULTIVIEW AREA

  Widget buildMultiview() {
    return Container(
      padding: const EdgeInsets.all(18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'MULTIVIEW',
                    style: TextStyle(fontSize: 17, fontWeight: FontWeight.bold),
                  ),
                  SizedBox(height: 4),
                  Text(
                    'Monitor and select your video sources',
                    style: TextStyle(color: Colors.white54, fontSize: 11),
                  ),
                ],
              ),
              const Spacer(),
              statusPill(Icons.grid_view, '9 SOURCE SLOTS', accentColor),
            ],
          ),
          const SizedBox(height: 18),
          Expanded(
            child: GridView.builder(
              itemCount: 9,
              gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                crossAxisCount: 3,
                childAspectRatio: 1.55,
                crossAxisSpacing: 12,
                mainAxisSpacing: 12,
              ),
              itemBuilder: (context, index) {
                return buildSourceCard(index);
              },
            ),
          ),
          const SizedBox(height: 10),
          Container(
            height: 36,
            padding: const EdgeInsets.symmetric(horizontal: 12),
            decoration: BoxDecoration(
              color: panelColor,
              borderRadius: BorderRadius.circular(7),
              border: Border.all(color: borderColor),
            ),
            child: const Row(
              children: [
                Icon(Icons.info_outline, size: 14, color: Colors.white54),
                SizedBox(width: 8),
                Text(
                  'Live POV sessions appear here automatically. Select a source to preview.',
                  style: TextStyle(fontSize: 10, color: Colors.white54),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  // INDIVIDUAL SOURCE CARD

  Widget buildSourceCard(int index) {
   if (index == 7) {
  return buildMediaSourceCard();
}

if (index == 8) {
  return buildMapSourceCard();
}

    final bool isPreview = previewSource == index;
    final bool isProgram = programSource == index;

    final device = deviceForSource(index);
    final controller = controllerForSource(index);
    final textureId = controller?.textureId;
    final bool isLive = controller?.isLive == true;

    return InkWell(
      onTap: () {
        setState(() {
          previewSource = index;
        });
      },
      borderRadius: BorderRadius.circular(9),
      child: Container(
        decoration: BoxDecoration(
          color: cardColor,
          borderRadius: BorderRadius.circular(9),
          border: Border.all(
            color: isPreview
                ? accentColor
                : isProgram
                ? greenColor
                : borderColor,
            width: isPreview || isProgram ? 2 : 1,
          ),
        ),
        child: Column(
          children: [
            Expanded(
              child: Stack(
                children: [
                  Positioned.fill(
                    child: Container(
                      color: Colors.black,
                      child: textureId != null
                          ? Center(
                              child: FittedBox(
                                fit: BoxFit.contain,
                                child: SizedBox(
                                  width: controller!.videoSize.width,
                                  height: controller.videoSize.height,
                                  child: Texture(textureId: textureId),
                                ),
                              ),
                            )
                          : Column(
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: [
                                Icon(
                                  device == null
                                      ? Icons.videocam_off_outlined
                                      : Icons.hourglass_top,
                                  color: Colors.white24,
                                  size: 28,
                                ),
                                const SizedBox(height: 8),
                                Text(
                                  device == null ? 'NO SIGNAL' : 'CONNECTING',
                                  style: const TextStyle(
                                    color: Colors.white60,
                                    fontSize: 11,
                                    fontWeight: FontWeight.bold,
                                    letterSpacing: 1,
                                  ),
                                ),
                                const SizedBox(height: 3),
                                Text(
                                  device?.displayName ?? 'Waiting for device',
                                  style: const TextStyle(
                                    color: Colors.white30,
                                    fontSize: 9,
                                  ),
                                ),
                              ],
                            ),
                    ),
                  ),
                  Positioned(
                    top: 9,
                    left: 9,
                    child: sourceTag(
                      device?.displayName ?? sourceName(index),
                      Colors.white70,
                    ),
                  ),
                  Positioned(
                    top: 9,
                    right: 9,
                    child: Row(
                      children: [
                        if (isPreview) sourceTag('PVW', accentColor),
                        if (isPreview && isProgram) const SizedBox(width: 5),
                        if (isProgram) sourceTag('PGM', greenColor),
                      ],
                    ),
                  ),
                ],
              ),
            ),
            Container(
              height: 35,
              padding: const EdgeInsets.symmetric(horizontal: 10),
              decoration: const BoxDecoration(
                color: Color(0xFF131D2A),
                borderRadius: BorderRadius.vertical(bottom: Radius.circular(8)),
              ),
              child: Row(
                children: [
                  const Icon(
                    Icons.phone_android,
                    size: 13,
                    color: Colors.white54,
                  ),
                  const SizedBox(width: 7),
                  Expanded(
                    child: Text(
                      device?.displayName ?? 'SOURCE ${index + 1}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 9,
                        color: Colors.white70,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ),
                  Icon(
                    Icons.circle,
                    size: 7,
                    color: isLive ? greenColor : Colors.orange,
                  ),
                  const SizedBox(width: 5),
                  Text(
                    isLive ? 'LIVE' : 'OFFLINE',
                    style: const TextStyle(fontSize: 8, color: Colors.white54),
                  ),
                  const SizedBox(width: 4),
                  IconButton(
                    tooltip: 'Open full POV',
                    onPressed: device == null
                        ? null
                        : () {
                            Navigator.push(
                              context,
                              MaterialPageRoute(
                                builder: (_) => LivePovScreen(device: device),
                              ),
                            );
                          },
                    icon: const Icon(
                      Icons.fullscreen,
                      color: Colors.white70,
                      size: 17,
                    ),
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints(
                      minWidth: 28,
                      minHeight: 28,
                    ),
                    visualDensity: VisualDensity.compact,
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  // FIXED BGMI MAP CROP

  Widget buildSource8MediaView() {
  final asset = MediaAssetService.instance.selectedAsset;

  if (asset == null) {
    return const Center(
      child: Text(
        'NO MEDIA SELECTED',
        style: TextStyle(
          color: Colors.white54,
          fontSize: 11,
          fontWeight: FontWeight.bold,
        ),
      ),
    );
  }

  if (asset.isImage) {
    return Image.file(
      File(asset.path),
      fit: BoxFit.contain,
      width: double.infinity,
      height: double.infinity,
      errorBuilder: (_, __, ___) => const Center(
        child: Text(
          'IMAGE NOT AVAILABLE',
          style: TextStyle(color: Colors.white54),
        ),
      ),
    );
  }

  if (asset.isVideo) {
    return Video(
      controller: _source8VideoController,
      fit: BoxFit.contain,
      controls: NoVideoControls,
    );
  }

  return const SizedBox.shrink();
}

Widget buildMediaSourceCard() {
  final asset = MediaAssetService.instance.selectedAsset;
  final isPreview = previewSource == 7;
  final isProgram = programSource == 7;

  return InkWell(
    onTap: () {
      setState(() {
        previewSource = 7;
      });
    },
    borderRadius: BorderRadius.circular(9),
    child: Container(
      decoration: BoxDecoration(
        color: cardColor,
        borderRadius: BorderRadius.circular(9),
        border: Border.all(
          color: isPreview
              ? accentColor
              : isProgram
                  ? greenColor
                  : borderColor,
          width: isPreview || isProgram ? 2 : 1,
        ),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        children: [
          Expanded(
            child: Stack(
              fit: StackFit.expand,
              children: [
                Container(
                  color: Colors.black,
                  child: asset == null
                      ? const Center(
                          child: Icon(
                            Icons.perm_media_outlined,
                            color: Colors.white30,
                            size: 35,
                          ),
                        )
                      : asset.isImage
                          ? Image.file(
                              File(asset.path),
                              fit: BoxFit.contain,
                              errorBuilder: (_, __, ___) =>
                                  const Icon(Icons.broken_image),
                            )
                          : const Center(
                              child: Icon(
                                Icons.play_circle_outline,
                                color: Colors.white70,
                                size: 45,
                              ),
                            ),
                ),
                Positioned(
                  top: 9,
                  left: 9,
                  child: sourceTag('SOURCE 8 · MEDIA', accentColor),
                ),
                Positioned(
                  top: 9,
                  right: 9,
                  child: Row(
                    children: [
                      if (isPreview) sourceTag('PVW', accentColor),
                      if (isPreview && isProgram) const SizedBox(width: 5),
                      if (isProgram) sourceTag('PGM', greenColor),
                    ],
                  ),
                ),
              ],
            ),
          ),
          Container(
            height: 35,
            padding: const EdgeInsets.symmetric(horizontal: 10),
            color: const Color(0xFF131D2A),
            child: Row(
              children: [
                const Icon(
                  Icons.perm_media_outlined,
                  size: 13,
                  color: Colors.white54,
                ),
                const SizedBox(width: 7),
                Expanded(
                  child: Text(
                    asset?.name ?? 'NO MEDIA SELECTED',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 9,
                      color: Colors.white70,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ),
                const Text(
                  'READY',
                  style: TextStyle(color: greenColor, fontSize: 8),
                ),
              ],
            ),
          ),
        ],
      ),
    ),
  );
}
Widget buildMapTexture(LivePovController controller) {
  return LayoutBuilder(
    builder: (context, constraints) {
      final source = controller.videoSize;

      if (constraints.maxHeight <= 0 ||
          source.width <= 0 ||
          source.height <= 0) {
        return const SizedBox.shrink();
      }

      const cropLeft = 0.467;
      const cropRight = 0.083;

      final cropWidth = 1.0 - cropLeft - cropRight;

      // Preserve the original video proportions and full vertical height.
      final scale = constraints.maxHeight / source.height;
      final fullWidth = source.width * scale;
      final fullHeight = source.height * scale;
      final visibleWidth = fullWidth * cropWidth;

      return SizedBox(
        width: visibleWidth,
        height: constraints.maxHeight,
        child: ClipRect(
          child: OverflowBox(
            alignment: Alignment.centerLeft,
            minWidth: fullWidth,
            maxWidth: fullWidth,
            minHeight: fullHeight,
            maxHeight: fullHeight,
            child: Transform.translate(
              offset: Offset(-cropLeft * fullWidth, 0),
              child: SizedBox(
                width: fullWidth,
                height: fullHeight,
                child: Texture(textureId: controller.textureId!),
              ),
            ),
          ),
        ),
      );
    },
  );
}

Widget buildMapAndBanner(LivePovController? controller) {
  return AnimatedBuilder(
    animation: BannerAssetService.instance,
    builder: (context, child) {
      final bannerPath = BannerAssetService.instance.bannerPath;
      final hasBanner =
          bannerPath != null && File(bannerPath).existsSync();

      return Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (controller?.textureId != null)
            buildMapTexture(controller!)
          else
            Expanded(
              child: Container(
                color: Colors.black,
                alignment: Alignment.center,
                child: const Text(
                  'NO MAP INPUT',
                  style: TextStyle(
                    color: Colors.white54,
                    fontSize: 10,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ),
            ),
          Expanded(
            child: Container(
              color: Colors.black,
              child: hasBanner
                  ? Image.file(
                      File(bannerPath),
                      fit: BoxFit.cover,
                      width: double.infinity,
                      height: double.infinity,
                      errorBuilder: (_, __, ___) =>
                          const SizedBox.expand(),
                    )
                  : const SizedBox.expand(),
            ),
          ),
        ],
      );
    },
  );
}
  // SOURCE 9 - BGMI MAP

  Widget buildMapSourceCard() {
    final device = mapDevice;
    final controller = controllerForSource(8);

    final isLive = controller?.isLive == true;

    final isPreview = previewSource == 8;
    final isProgram = programSource == 8;

    final devices = PovSessionManager.instance.activeDevices.take(8).toList();

    return InkWell(
      onTap: () {
        setState(() {
          previewSource = 8;
        });
      },
      borderRadius: BorderRadius.circular(9),
      child: Container(
        decoration: BoxDecoration(
          color: cardColor,
          borderRadius: BorderRadius.circular(9),
          border: Border.all(
            color: isPreview
                ? accentColor
                : isProgram
                ? greenColor
                : borderColor,
            width: isPreview || isProgram ? 2 : 1,
          ),
        ),
        child: Column(
          children: [
            Expanded(
              child: Stack(
                children: [
                  Positioned.fill(
                    child: Container(
                      color: Colors.black,
                      child: buildMapAndBanner(controller),
                    ),
                  ),
                  Positioned(
                    top: 9,
                    left: 9,
                    child: sourceTag('MAP', accentColor),
                  ),
                  Positioned(
                    top: 9,
                    right: 9,
                    child: Row(
                      children: [
                        if (isPreview) sourceTag('PVW', accentColor),
                        if (isPreview && isProgram) const SizedBox(width: 5),
                        if (isProgram) sourceTag('PGM', greenColor),
                      ],
                    ),
                  ),
                ],
              ),
            ),
            Container(
              height: 35,
              padding: const EdgeInsets.symmetric(horizontal: 8),
              decoration: const BoxDecoration(
                color: Color(0xFF131D2A),
                borderRadius: BorderRadius.vertical(bottom: Radius.circular(8)),
              ),
              child: Row(
                children: [
                  const Icon(Icons.map, size: 13, color: Colors.white54),
                  const SizedBox(width: 5),
                  const Text(
                    'INPUT',
                    style: TextStyle(
                      fontSize: 8,
                      color: Colors.white54,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                  const SizedBox(width: 5),
                  Expanded(
                    child: DropdownButtonHideUnderline(
                      child: DropdownButton<String>(
                        value: device?.serial,
                        isExpanded: true,
                        isDense: true,
                        hint: const Text(
                          'SELECT POV',
                          style: TextStyle(color: Colors.white54, fontSize: 9),
                        ),
                        dropdownColor: cardColor,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 9,
                        ),
                        items: devices.map((device) {
                          return DropdownMenuItem<String>(
                            value: device.serial,
                            child: Text(
                              device.displayName,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          );
                        }).toList(),
                        onChanged: (value) {
                          if (value == null) return;

                          setState(() {
                            mapSourceSerial = value;
                          });

                          if (programSource == 8) {
                            final selectedDevice = devices.firstWhere(
                              (item) => item.serial == value,
                            );

                            unawaited(
                              PovSessionManager.instance.setProgramAudioFocus(
                                selectedDevice.serial,
                              ),
                            );
                          }
                        },
                      ),
                    ),
                  ),
                  const SizedBox(width: 5),
                  Icon(
                    Icons.circle,
                    size: 7,
                    color: isLive ? greenColor : Colors.orange,
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget sourceTag(String label, Color color) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 4),
      decoration: BoxDecoration(
        color: color,
        borderRadius: BorderRadius.circular(4),
      ),
      child: Text(
        label,
        style: const TextStyle(
          fontSize: 8,
          color: Colors.white,
          fontWeight: FontWeight.bold,
        ),
      ),
    );
  }

  // PREVIEW AND PROGRAM SWITCHER

  Widget buildSwitcher() {
    return Container(
      decoration: const BoxDecoration(
        color: panelColor,
        border: Border(left: BorderSide(color: borderColor)),
      ),
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              'PRODUCTION SWITCHER',
              style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.bold,
                letterSpacing: 1,
              ),
            ),
            const SizedBox(height: 5),
            const Text(
              'Select a source and send it live',
              style: TextStyle(fontSize: 10, color: Colors.white54),
            ),
            const SizedBox(height: 20),
            buildMonitor(
              title: 'PREVIEW',
              sourceIndex: previewSource,
              isProgram: false,
            ),
            const SizedBox(height: 18),
            buildMonitor(
              title: 'PROGRAM',
              sourceIndex: programSource,
              isProgram: true,
            ),
            const SizedBox(height: 20),
            const Divider(color: borderColor),
            const SizedBox(height: 12),
            const Text(
              'TRANSITION',
              style: TextStyle(
                color: Colors.white60,
                fontSize: 10,
                fontWeight: FontWeight.bold,
                letterSpacing: 1,
              ),
            ),
            const SizedBox(height: 8),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 12),
              decoration: BoxDecoration(
                color: cardColor,
                borderRadius: BorderRadius.circular(7),
                border: Border.all(color: borderColor),
              ),
              child: DropdownButtonHideUnderline(
                child: DropdownButton<String>(
                  value: selectedTransition,
                  isExpanded: true,
                  dropdownColor: cardColor,
                  style: const TextStyle(color: Colors.white, fontSize: 12),
                  items: const [
                    DropdownMenuItem(value: 'Cut', child: Text('Cut')),
                    DropdownMenuItem(value: 'Fade', child: Text('Fade')),
                  ],
                  onChanged: (value) {
                    if (value != null) {
                      setState(() {
                        selectedTransition = value;
                      });
                    }
                  },
                ),
              ),
            ),
            const SizedBox(height: 14),
            SizedBox(
              width: double.infinity,
              height: 45,
              child: FilledButton.icon(
                onPressed: takeToProgram,
                icon: const Icon(Icons.arrow_upward, size: 17),
                label: const Text(
                  'TAKE TO PROGRAM',
                  style: TextStyle(fontSize: 11, fontWeight: FontWeight.bold),
                ),
                style: FilledButton.styleFrom(
                  backgroundColor: accentColor,
                  foregroundColor: Colors.white,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(7),
                  ),
                ),
              ),
            ),
            const SizedBox(height: 12),
            const Center(
              child: Text(
                'Select a live source and TAKE to send it to Program',
                style: TextStyle(color: Colors.white38, fontSize: 9),
              ),
            ),
          ],
        ),
      ),
    );
  }

  // MONITOR PANELS

  Widget buildMonitor({
    required String title,
    required int sourceIndex,
    required bool isProgram,
  }) {
    final Color statusColor = isProgram ? greenColor : accentColor;

final device = sourceIndex == 7 ? null : deviceForSource(sourceIndex);
    final controller = controllerForSource(sourceIndex);
    final textureId = controller?.textureId;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Container(
              width: 7,
              height: 7,
              decoration: BoxDecoration(
                color: statusColor,
                shape: BoxShape.circle,
              ),
            ),
            const SizedBox(width: 8),
            Text(
              title,
              style: TextStyle(
                color: statusColor,
                fontWeight: FontWeight.bold,
                fontSize: 11,
                letterSpacing: 1,
              ),
            ),
            const Spacer(),
            Text(
              device?.displayName ?? sourceName(sourceIndex),
              style: const TextStyle(color: Colors.white60, fontSize: 10),
            ),
          ],
        ),
        const SizedBox(height: 9),
        AspectRatio(
          aspectRatio: 16 / 9,
          child: Container(
            decoration: BoxDecoration(
              color: const Color(0xFF070B11),
              borderRadius: BorderRadius.circular(7),
              border: Border.all(color: statusColor, width: 1.5),
            ),
            clipBehavior: Clip.antiAlias,
            child: sourceIndex == 7
    ? buildSource8MediaView()
    : sourceIndex == 8
        ? buildMapAndBanner(controller)
        : textureId != null
                    ? Center(
                        child: FittedBox(
                          fit: BoxFit.contain,
                          child: SizedBox(
                            width: controller!.videoSize.width,
                            height: controller.videoSize.height,
                            child: Texture(textureId: textureId),
                          ),
                        ),
                      )
                    : const Center(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              Icons.monitor_outlined,
                              size: 35,
                              color: Colors.white24,
                            ),
                            SizedBox(height: 8),
                            Text(
                              'NO VIDEO INPUT',
                              style: TextStyle(
                                color: Colors.white60,
                                fontSize: 10,
                                fontWeight: FontWeight.bold,
                                letterSpacing: 1,
                              ),
                            ),
                          ],
                        ),
                      ),
          ),
        ),
        const SizedBox(height: 5),
        Text(
          sourceIndex == 7
    ? 'Full-screen media output'
    : sourceIndex == 8
        ? 'BGMI map and organiser banner'
              : textureId != null
              ? (isProgram
                    ? 'Currently on Program output'
                    : 'Selected source for Preview')
              : 'No active video for this source',
          style: const TextStyle(fontSize: 9, color: Colors.white38),
        ),
      ],
    );
  }
}
