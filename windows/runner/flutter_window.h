#ifndef RUNNER_FLUTTER_WINDOW_H_
#define RUNNER_FLUTTER_WINDOW_H_

#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>

#include <memory>

#include "win32_window.h"
#include "audio_capture.h"
#include "caption_window.h"
#include "window_frame.h"

// The main window: hosts the Flutter view, the audio bridge and the caption window.
class FlutterWindow : public Win32Window {
 public:
  // Creates a new FlutterWindow hosting a Flutter view running |project|.
  explicit FlutterWindow(const flutter::DartProject& project);
  virtual ~FlutterWindow();

 protected:
  // Win32Window:
  bool OnCreate() override;
  void OnDestroy() override;
  LRESULT MessageHandler(HWND window, UINT const message, WPARAM const wparam,
                         LPARAM const lparam) noexcept override;

 private:
  // The project to run.
  flutter::DartProject project_;

  // Puts the window where it was when it was last closed, and keeps
  // that place with the app's data.
  void RestorePlacement();
  void SavePlacement();

  // The Flutter instance hosted by this window.
  std::unique_ptr<flutter::FlutterViewController> flutter_controller_;
  std::unique_ptr<AudioCapture> audio_capture_;
  std::unique_ptr<CaptionWindow::Channel> caption_channel_;
  std::unique_ptr<CaptionWindow> caption_window_;
  std::unique_ptr<WindowFrame> frame_;
};

#endif  // RUNNER_FLUTTER_WINDOW_H_
