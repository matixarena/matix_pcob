
#ifndef RUNNER_MATIX_VIDEO_PLUGIN_H_
#define RUNNER_MATIX_VIDEO_PLUGIN_H_

#include <flutter/binary_messenger.h>
#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>
#include <flutter/texture_registrar.h>

#include <cstdint>
#include <memory>
#include <mutex>
#include <string>
#include <unordered_map>

class MatixVideoPlugin {
 public:
  static void RegisterWithRegistrar(
      flutter::BinaryMessenger* messenger,
      flutter::TextureRegistrar* texture_registrar);

 private:
  struct StreamSession;

  MatixVideoPlugin(
      flutter::BinaryMessenger* messenger,
      flutter::TextureRegistrar* texture_registrar);

  void HandleMethodCall(
      const flutter::MethodCall<flutter::EncodableValue>& call,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result);

  void StopSession(const std::string& session_id);

  flutter::TextureRegistrar* texture_registrar_;

  std::unique_ptr<
      flutter::MethodChannel<flutter::EncodableValue>> channel_;

  std::mutex sessions_mutex_;

  std::unordered_map<
      std::string,
      std::shared_ptr<StreamSession>> sessions_;
};

#endif
