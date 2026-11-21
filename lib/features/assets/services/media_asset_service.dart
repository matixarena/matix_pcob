
import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

class MediaAsset {
  final String path;
  final String name;
  final String type;

  const MediaAsset({
    required this.path,
    required this.name,
    required this.type,
  });

  bool get isVideo => type == 'video';
  bool get isImage => type == 'image';

  Map<String, dynamic> toJson() {
    return {
      'path': path,
      'name': name,
      'type': type,
    };
  }

  factory MediaAsset.fromJson(Map<String, dynamic> json) {
    return MediaAsset(
      path: json['path'] as String,
      name: json['name'] as String,
      type: json['type'] as String,
    );
  }
}

class MediaAssetService extends ChangeNotifier {
  MediaAssetService._();

  static final MediaAssetService instance = MediaAssetService._();

  static const String _assetsPreferenceKey = 'matix_media_assets';
  static const String _selectedPreferenceKey = 'matix_source8_selected_asset';

  final List<MediaAsset> _assets = [];

  String? _selectedAssetPath;
  bool _loaded = false;

  List<MediaAsset> get assets => List.unmodifiable(_assets);

  String? get selectedAssetPath => _selectedAssetPath;

  MediaAsset? get selectedAsset {
    for (final asset in _assets) {
      if (asset.path == _selectedAssetPath) {
        return asset;
      }
    }
    return null;
  }

  Future<void> load() async {
    if (_loaded) return;

    final preferences = await SharedPreferences.getInstance();

    final savedAssets = preferences.getString(_assetsPreferenceKey);
    final savedSelectedPath = preferences.getString(_selectedPreferenceKey);

    _assets.clear();

    if (savedAssets != null) {
      final decoded = jsonDecode(savedAssets) as List<dynamic>;

      for (final item in decoded) {
        final asset = MediaAsset.fromJson(
          Map<String, dynamic>.from(item as Map),
        );

        if (await File(asset.path).exists()) {
          _assets.add(asset);
        }
      }
    }

    if (savedSelectedPath != null &&
        _assets.any((asset) => asset.path == savedSelectedPath)) {
      _selectedAssetPath = savedSelectedPath;
    } else {
      _selectedAssetPath = null;
      await preferences.remove(_selectedPreferenceKey);
    }

    _loaded = true;

    await _saveAssets();
    notifyListeners();
  }

  Future<int> pickAssets() async {
    await load();

    final result = await FilePicker.platform.pickFiles(
      type: FileType.custom,
      allowedExtensions: [
        'png', 'jpg', 'jpeg', 'webp', 'gif',
        'mp4', 'mov', 'm4v', 'mkv', 'webm',
      ],
      allowMultiple: true,
    );

    if (result == null || result.files.isEmpty) return 0;

    final supportDirectory = await getApplicationSupportDirectory();

    final assetDirectory = Directory(
      '${supportDirectory.path}${Platform.pathSeparator}matix_pcob_assets',
    );

    if (!await assetDirectory.exists()) {
      await assetDirectory.create(recursive: true);
    }

    int addedCount = 0;

    for (final pickedFile in result.files) {
      final selectedPath = pickedFile.path;
      if (selectedPath == null) continue;

      final selectedFile = File(selectedPath);
      if (!await selectedFile.exists()) continue;

      final extensionIndex = selectedPath.lastIndexOf('.');
      final separatorIndex = selectedPath.lastIndexOf(Platform.pathSeparator);

      final extension = extensionIndex > separatorIndex
          ? selectedPath.substring(extensionIndex).toLowerCase()
          : '';

      final videoExtensions = [
        '.mp4', '.mov', '.m4v', '.mkv', '.webm',
      ];

      final type = videoExtensions.contains(extension) ? 'video' : 'image';

      final destinationPath =
          '${assetDirectory.path}${Platform.pathSeparator}'
          'media_asset_${DateTime.now().microsecondsSinceEpoch}'
          '$extension';

      final copiedFile = await selectedFile.copy(destinationPath);

      _assets.add(
        MediaAsset(
          path: copiedFile.path,
          name: pickedFile.name,
          type: type,
        ),
      );

      addedCount++;
    }

    await _saveAssets();
    notifyListeners();

    return addedCount;
  }

  Future<void> selectAsset(MediaAsset asset) async {
    await load();

    if (!_assets.any((item) => item.path == asset.path)) return;

    final preferences = await SharedPreferences.getInstance();

    _selectedAssetPath = asset.path;

    await preferences.setString(_selectedPreferenceKey, asset.path);

    notifyListeners();
  }

  Future<void> removeAsset(MediaAsset asset) async {
    await load();

    final file = File(asset.path);
    if (await file.exists()) await file.delete();

    _assets.removeWhere((item) => item.path == asset.path);

    if (_selectedAssetPath == asset.path) {
      _selectedAssetPath = null;

      final preferences = await SharedPreferences.getInstance();
      await preferences.remove(_selectedPreferenceKey);
    }

    await _saveAssets();
    notifyListeners();
  }

  Future<void> _saveAssets() async {
    final preferences = await SharedPreferences.getInstance();

    final encoded = jsonEncode(
      _assets.map((asset) => asset.toJson()).toList(),
    );

    await preferences.setString(_assetsPreferenceKey, encoded);
  }
}

