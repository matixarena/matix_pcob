
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

class BannerAssetService extends ChangeNotifier {
  BannerAssetService._();

  static final BannerAssetService instance = BannerAssetService._();

  static const String _preferenceKey = 'matix_organiser_banner_path';

  String? _bannerPath;
  bool _loaded = false;

  String? get bannerPath => _bannerPath;

  Future<void> load() async {
    if (_loaded) return;

    final preferences = await SharedPreferences.getInstance();
    final savedPath = preferences.getString(_preferenceKey);

    if (savedPath != null && await File(savedPath).exists()) {
      _bannerPath = savedPath;
    } else {
      _bannerPath = null;
      await preferences.remove(_preferenceKey);
    }

    _loaded = true;
    notifyListeners();
  }

  Future<bool> pickBanner() async {
    await load();

    final result = await FilePicker.platform.pickFiles(
      type: FileType.image,
      allowMultiple: false,
    );

    if (result == null || result.files.isEmpty) return false;

    final selectedPath = result.files.single.path;
    if (selectedPath == null) return false;

    final selectedFile = File(selectedPath);
    if (!await selectedFile.exists()) return false;

    final supportDirectory = await getApplicationSupportDirectory();
    final extensionIndex = selectedPath.lastIndexOf('.');
    final separatorIndex = selectedPath.lastIndexOf(Platform.pathSeparator);

    final extension = extensionIndex > separatorIndex
        ? selectedPath.substring(extensionIndex)
        : '.png';

    final destinationPath =
        '${supportDirectory.path}${Platform.pathSeparator}matix_organiser_banner$extension';

    final copiedFile = await selectedFile.copy(destinationPath);

    if (_bannerPath != null && _bannerPath != copiedFile.path) {
      final previousFile = File(_bannerPath!);
      if (await previousFile.exists()) {
        await previousFile.delete();
      }
    }

    final preferences = await SharedPreferences.getInstance();
    await preferences.setString(_preferenceKey, copiedFile.path);

    _bannerPath = copiedFile.path;
    notifyListeners();
    return true;
  }

  Future<void> removeBanner() async {
    await load();

    if (_bannerPath != null) {
      final file = File(_bannerPath!);
      if (await file.exists()) {
        await file.delete();
      }
    }

    final preferences = await SharedPreferences.getInstance();
    await preferences.remove(_preferenceKey);

    _bannerPath = null;
    notifyListeners();
  }
}
