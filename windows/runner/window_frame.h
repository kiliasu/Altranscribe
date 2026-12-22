#ifndef RUNNER_WINDOW_FRAME_H_
#define RUNNER_WINDOW_FRAME_H_

#include <flutter/binary_messenger.h>
#include <flutter/encodable_value.h>
#include <flutter/method_channel.h>
#include <windows.h>

#include <memory>
#include <optional>

// The app draws its own top area. The system caption is dropped while the
// frame keeps its border, shadow, resizing and snapping. The strip at the
// top moves the window, and the three buttons at its right end are the
// system's own as far as Windows knows, so Windows 11 offers its snap
// layouts over the middle one; Flutter draws them from the hover and press
// state sent to it here.
class WindowFrame {
 public:
  // Logical pixels, the same as lib/shared/ui/window_bar.dart.
  static constexpr int kBarHeight = 40;
  static constexpr int kButtonWidth = 46;

  explicit WindowFrame(HWND window);
  ~WindowFrame();

  // Drops the caption; once the window's messages reach HandleMessage.
  void Start();

  // Talks to the Flutter side once the engine is running.
  void Connect(flutter::BinaryMessenger* messenger);

  // Ask the main engine even when a second top-level window exists.
  bool DeferClose();

  // Takes the Flutter view, so that over the strip the frame answers for it.
  void AttachContent(HWND content);

  // The window's messages, before anything else sees them; a value when the
  // frame has handled the message.
  std::optional<LRESULT> HandleMessage(HWND hwnd, UINT message, WPARAM wparam,
                                       LPARAM lparam);

  // What the frame is at a point on the screen: HTCLIENT below the strip.
  LRESULT HitTest(POINT screen) const;

  // The border follows the app's light or dark, or else the system's.
  void ApplyDark();

 private:
  enum class Button { none, minimize, maximize, close };

  static Button ButtonFor(WPARAM hit);
  static const char* NameOf(Button button);
  void SetHover(Button button);
  void SetPressed(Button button);
  void Press(Button button);
  void SendState();

  HWND window_;
  HWND content_ = nullptr;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> channel_;
  Button hover_ = Button::none;
  Button pressed_ = Button::none;
  bool connected_ = false;
  bool close_approved_ = false;
  bool tracking_ = false;
  bool maximized_ = false;
  bool active_ = true;
  // The app's own choice of light or dark; unset, the system's.
  std::optional<bool> dark_;
};

#endif  // RUNNER_WINDOW_FRAME_H_
