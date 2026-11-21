
import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:matix_pcob/features/assets/services/banner_asset_service.dart';
import '../services/media_asset_service.dart';

const Color _backgroundColor = Color(0xFF090D14);
const Color _panelColor = Color(0xFF121A25);
const Color _cardColor = Color(0xFF172231);
const Color _borderColor = Color(0xFF263447);
const Color _accentColor = Color(0xFF3987FF);

class AssetsScreen extends StatefulWidget {
  const AssetsScreen({super.key});

  @override
  State<AssetsScreen> createState() => _AssetsScreenState();
}

class _AssetsScreenState extends State<AssetsScreen> {
  bool _working = false;

 @override
void initState() {
  super.initState();
  unawaited(MediaAssetService.instance.load());
  unawaited(BannerAssetService.instance.load());
}
Future<void> _uploadBanner() async {
  setState(() => _working = true);

  try {
    final uploaded = await BannerAssetService.instance.pickBanner();

    if (!mounted) return;

    if (uploaded) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Source 9 banner updated successfully.')),
      );
    }
  } catch (error) {
    if (!mounted) return;

    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('Could not update banner: $error')),
    );
  } finally {
    if (mounted) setState(() => _working = false);
  }
}

Future<void> _removeBanner() async {
  await BannerAssetService.instance.removeBanner();

  if (!mounted) return;

  ScaffoldMessenger.of(context).showSnackBar(
    const SnackBar(content: Text('Source 9 banner removed.')),
  );
}
Widget _buildBannerSection() {
  return AnimatedBuilder(
    animation: BannerAssetService.instance,
    builder: (context, child) {
      final bannerPath = BannerAssetService.instance.bannerPath;
      final hasBanner =
          bannerPath != null && File(bannerPath).existsSync();

      return Container(
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          color: _panelColor,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: _borderColor),
        ),
        child: Row(
          children: [
            Container(
              width: 150,
              height: 75,
              color: Colors.black,
              child: hasBanner
                  ? Image.file(
                      File(bannerPath),
                      fit: BoxFit.contain,
                      errorBuilder: (_, __, ___) =>
                          const Icon(Icons.broken_image, color: Colors.white54),
                    )
                  : const Center(
                      child: Text(
                        'NO BANNER',
                        style: TextStyle(color: Colors.white54, fontSize: 10),
                      ),
                    ),
            ),
            const SizedBox(width: 16),
            const Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'SOURCE 9 — BGMI MAP BANNER',
                    style: TextStyle(
                      color: Colors.white,
                      fontSize: 12,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                  SizedBox(height: 6),
                  Text(
                    'Upload or replace the image displayed beside the map.',
                    style: TextStyle(color: Colors.white54, fontSize: 10),
                  ),
                ],
              ),
            ),
            if (hasBanner)
              IconButton(
                tooltip: 'Remove banner',
                onPressed: _working ? null : _removeBanner,
                icon: const Icon(Icons.delete_outline, color: Colors.redAccent),
              ),
            const SizedBox(width: 8),
            FilledButton.icon(
              onPressed: _working ? null : _uploadBanner,
              icon: const Icon(Icons.upload, size: 16),
              label: Text(hasBanner ? 'CHANGE BANNER' : 'UPLOAD BANNER'),
              style: FilledButton.styleFrom(
                backgroundColor: _accentColor,
              ),
            ),
          ],
        ),
      );
    },
  );
}

  Future<void> _uploadAssets() async {
    setState(() => _working = true);

    try {
      final uploaded = await MediaAssetService.instance.pickAssets();

      if (!mounted) return;

      if (uploaded > 0) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('$uploaded asset(s) added successfully.')),
        );
      }
    } catch (error) {
      if (!mounted) return;

      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Could not upload assets: $error')),
      );
    } finally {
      if (mounted) setState(() => _working = false);
    }
  }

  Future<void> _removeAsset(MediaAsset asset) async {
    await MediaAssetService.instance.removeAsset(asset);

    if (!mounted) return;

    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('${asset.name} removed.')),
    );
  }

  Future<void> _selectAsset(MediaAsset asset) async {
    await MediaAssetService.instance.selectAsset(asset);

    if (!mounted) return;

    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('${asset.name} selected for Source 8.')),
    );
  }

  Widget _buildAssetPreview(MediaAsset asset) {
    if (asset.isVideo) {
      return Container(
        color: Colors.black,
        alignment: Alignment.center,
        child: const Icon(
          Icons.play_circle_outline,
          color: Colors.white70,
          size: 48,
        ),
      );
    }

    return Image.file(
      File(asset.path),
      fit: BoxFit.cover,
      errorBuilder: (context, error, stackTrace) {
        return const Center(
          child: Icon(
            Icons.broken_image_outlined,
            color: Colors.white54,
            size: 35,
          ),
        );
      },
    );
  }

  Widget _buildAssetCard(
    MediaAsset asset,
    bool isSelected,
  ) {
    return Container(
      decoration: BoxDecoration(
        color: _panelColor,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(
          color: isSelected ? _accentColor : _borderColor,
          width: isSelected ? 2 : 1,
        ),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: Stack(
              fit: StackFit.expand,
              children: [
                _buildAssetPreview(asset),
                Positioned(
                  top: 8,
                  left: 8,
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 5,
                    ),
                    decoration: BoxDecoration(
                      color: Colors.black87,
                      borderRadius: BorderRadius.circular(5),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          asset.isVideo
                              ? Icons.videocam_outlined
                              : Icons.image_outlined,
                          color: Colors.white,
                          size: 13,
                        ),
                        const SizedBox(width: 5),
                        Text(
                          asset.isVideo ? 'VIDEO' : 'IMAGE',
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 9,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                if (isSelected)
                  Positioned(
                    top: 8,
                    right: 8,
                    child: Container(
                      padding: const EdgeInsets.all(5),
                      decoration: const BoxDecoration(
                        color: _accentColor,
                        shape: BoxShape.circle,
                      ),
                      child: const Icon(
                        Icons.check,
                        color: Colors.white,
                        size: 14,
                      ),
                    ),
                  ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(10, 10, 6, 8),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    asset.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                IconButton(
                  tooltip: 'Remove asset',
                  onPressed: _working ? null : () => _removeAsset(asset),
                  icon: const Icon(
                    Icons.delete_outline,
                    color: Colors.redAccent,
                    size: 18,
                  ),
                  visualDensity: VisualDensity.compact,
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(10, 0, 10, 10),
            child: SizedBox(
              width: double.infinity,
              child: isSelected
                  ? const OutlinedButton(
                      onPressed: null,
                      child: Text(
                        'SELECTED FOR SOURCE 8',
                        style: TextStyle(fontSize: 9),
                      ),
                    )
                  : FilledButton(
                      onPressed:
                          _working ? null : () => _selectAsset(asset),
                      style: FilledButton.styleFrom(
                        backgroundColor: _accentColor,
                        padding: const EdgeInsets.symmetric(vertical: 10),
                      ),
                      child: const Text(
                        'USE IN SOURCE 8',
                        style: TextStyle(
                          fontSize: 9,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                    ),
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: _backgroundColor,
      appBar: AppBar(
        backgroundColor: _panelColor,
        foregroundColor: Colors.white,
        title: const Text(
          'ASSETS',
          style: TextStyle(fontSize: 14, fontWeight: FontWeight.bold),
        ),
      ),
      body: AnimatedBuilder(
        animation: MediaAssetService.instance,
        builder: (context, child) {
          final assets = MediaAssetService.instance.assets;
          final selectedPath =
              MediaAssetService.instance.selectedAssetPath;

          return Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 1100),
              child: Padding(
                padding: const EdgeInsets.all(28),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      'MEDIA LIBRARY',
                      style: TextStyle(
                        color: Colors.white,
                        fontSize: 18,
                        fontWeight: FontWeight.bold,
                        letterSpacing: 1,
                      ),
                    ),
                    const SizedBox(height: 8),
                    const Text(
                      'Upload images and videos for full-screen playback in Source 8.',
                      style: TextStyle(
                        color: Colors.white60,
                        fontSize: 12,
                      ),
                    ),
                    const SizedBox(height: 20),
                    SizedBox(
                      width: double.infinity,
                      child: FilledButton.icon(
                        onPressed: _working ? null : _uploadAssets,
                        icon: _working
                            ? const SizedBox(
                                width: 16,
                                height: 16,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                ),
                              )
                            : const Icon(Icons.upload_file, size: 18),
                        label: Text(
                          _working ? 'ADDING ASSETS...' : 'ADD IMAGES / VIDEOS',
                          style: const TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                        style: FilledButton.styleFrom(
                          backgroundColor: _accentColor,
                          foregroundColor: Colors.white,
                          padding: const EdgeInsets.symmetric(vertical: 16),
                        ),
                      ),
                    ),
                    _buildBannerSection(),

                    const SizedBox(height: 20),
                    Row(
                      children: [
                        const Expanded(
                          child: Text(
                            'UPLOADED ASSETS',
                            style: TextStyle(
                              color: Colors.white,
                              fontSize: 12,
                              fontWeight: FontWeight.bold,
                              letterSpacing: 1,
                            ),
                          ),
                        ),
                        Text(
                          '${assets.length} ASSET(S)',
                          style: const TextStyle(
                            color: Colors.white54,
                            fontSize: 10,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 12),
                    Expanded(
                      child: assets.isEmpty
                          ? Container(
                              width: double.infinity,
                              decoration: BoxDecoration(
                                color: _panelColor,
                                borderRadius: BorderRadius.circular(10),
                                border: Border.all(color: _borderColor),
                              ),
                              child: const Column(
                                mainAxisAlignment: MainAxisAlignment.center,
                                children: [
                                  Icon(
                                    Icons.perm_media_outlined,
                                    color: Colors.white30,
                                    size: 48,
                                  ),
                                  SizedBox(height: 12),
                                  Text(
                                    'NO ASSETS UPLOADED',
                                    style: TextStyle(
                                      color: Colors.white54,
                                      fontSize: 11,
                                      letterSpacing: 1,
                                    ),
                                  ),
                                  SizedBox(height: 6),
                                  Text(
                                    'Add images or videos to use in Source 8.',
                                    style: TextStyle(
                                      color: Colors.white38,
                                      fontSize: 10,
                                    ),
                                  ),
                                ],
                              ),
                            )
                          : GridView.builder(
                              itemCount: assets.length,
                              gridDelegate:
                                  const SliverGridDelegateWithMaxCrossAxisExtent(
                                maxCrossAxisExtent: 260,
                                mainAxisExtent: 235,
                                crossAxisSpacing: 14,
                                mainAxisSpacing: 14,
                              ),
                              itemBuilder: (context, index) {
                                final asset = assets[index];
                                final isSelected =
                                    asset.path == selectedPath;

                                return _buildAssetCard(
                                  asset,
                                  isSelected,
                                );
                              },
                            ),
                    ),
                    const SizedBox(height: 12),
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.all(13),
                      decoration: BoxDecoration(
                        color: _cardColor,
                        borderRadius: BorderRadius.circular(8),
                        border: Border.all(color: _borderColor),
                      ),
                      child: const Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Icon(
                            Icons.info_outline,
                            color: Colors.white54,
                            size: 17,
                          ),
                          SizedBox(width: 10),
                          Expanded(
                            child: Text(
                              'Assets are copied into Matix PCOB storage and remain available after restarting the app. The selected asset will be used as the full-screen Source 8 output.',
                              style: TextStyle(
                                color: Colors.white60,
                                fontSize: 11,
                                height: 1.5,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
          );
        },
      ),
    );
  }
}
