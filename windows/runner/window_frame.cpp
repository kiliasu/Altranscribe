#include "window_frame.h"

#include <commctrl.h>
#include <dwmapi.h>
#include <flutter/standard_method_codec.h>
#include <shellapi.h>
#include <windowsx.h>

#include <string>

#ifndef DWMWA_USE_IMMERSIVE_DARK_MODE
#define DWMWA_USE_IMMERSIVE_DARK_MODE 20
#endif

namespace {

constexpr UINT_PTR kContentSubclass = 0xA17F;

double ScaleOf(HWND hwnd) { return GetDpiForWindow(hwnd) / 96.0; }

// The height of the resizing border the system would draw at the top.
int FrameHeight(HWND hwnd) {
  const UINT dpi = GetDpiForWindow(hwnd);
  return GetSystemMetricsForDpi(SM_CYFRAME, dpi) +
         GetSystemMetricsForDpi(SM_CXPADDEDBORDER, dpi);
}

bool SystemPrefersDark() {
  DWORD light = 1;
  DWORD size = sizeof(light);
  const LSTATUS result = RegGetValue(
      HKEY_CURRENT_USER,
      L"Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize",
      L"AppsUseLightTheme", RRF_RT_REG_DWORD, nullptr, &light, &size);
  return result == ERROR_SUCCESS && light == 0;
}

// A maximized window over an edge where the taskbar hides itself would keep
// the taskbar from coming back: that edge is left a sliver.
void LeaveRoomForTaskbar(HWND hwnd, RECT& rect) {
  MONITORINFO info{};
  info.cbSize = sizeof(info);
  if (!GetMonitorInfo(MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST),
                      &info)) {
    return;
  }
  APPBARDATA bar{};
  bar.cbSize = sizeof(bar);
  bar.rc = info.rcMonitor;
  for (const UINT edge : {ABE_TOP, ABE_LEFT, ABE_BOTTOM, ABE_RIGHT}) {
    bar.uEdge = edge;
    if (!SHAppBarMessage(ABM_GETAUTOHIDEBAREX, &bar)) continue;
    switch (edge) {
      case ABE_TOP:
        rect.top += 2;
        break;
      case ABE_LEFT:
        rect.left += 2;
        break;
      case ABE_BOTTOM:
        rect.bottom -= 2;
        break;
      default:
        rect.right -= 2;
        break;
    }
  }
}

// Over the strip the Flutter view stands aside, so that the frame answers.
LRESULT CALLBACK ContentProc(HWND hwnd, UINT message, WPARAM wparam,
                             LPARAM lparam, UINT_PTR id, DWORD_PTR data) {
  if (message == WM_NCHITTEST) {
    const auto* frame = reinterpret_cast<const WindowFrame*>(data);
    const POINT screen{GET_X_LPARAM(lparam), GET_Y_LPARAM(lparam)};
    if (frame->HitTest(screen) != HTCLIENT) return HTTRANSPARENT;
  } else if (message == WM_NCDESTROY) {
    RemoveWindowSubclass(hwnd, ContentProc, id);
  }
  return DefSubclassProc(hwnd, message, wparam, lparam);
}

}  // namespace

WindowFrame::WindowFrame(HWND window) : window_(window) {}

void WindowFrame::Start() {
  maximized_ = IsZoomed(window_) != FALSE;
  // The client area now reaches the top edge.
  SetWindowPos(window_, nullptr, 0, 0, 0, 0,
               SWP_FRAMECHANGED | SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER |
                   SWP_NOACTIVATE);
  ApplyDark();
}

WindowFrame::~WindowFrame() {
  if (content_) RemoveWindowSubclass(content_, ContentProc, kContentSubclass);
}

void WindowFrame::Connect(flutter::BinaryMessenger* messenger) {
  channel_ = std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
      messenger, "altranscribe/window",
      &flutter::StandardMethodCodec::GetInstance());
  channel_->SetMethodCallHandler([this](const auto& call, auto result) {
    const std::string& method = call.method_name();
    if (method == "state") {
      connected_ = true;
      result->Success(flutter::EncodableValue(flutter::EncodableMap{
          {flutter::EncodableValue("maximized"),
           flutter::EncodableValue(maximized_)},
          {flutter::EncodableValue("active"), flutter::EncodableValue(active_)},
      }));
      return;
    }
    if (method == "minimize") {
      Press(Button::minimize);
    } else if (method == "maximize") {
      Press(Button::maximize);
    } else if (method == "close") {
      Press(Button::close);
    } else if (method == "closeApproved") {
      // Leave the channel callback before destroying its messenger.
      close_approved_ = true;
      PostMessage(window_, WM_CLOSE, 0, 0);
    } else if (method == "dark") {
      const auto* value = std::get_if<bool>(call.arguments());
      dark_ = value ? std::optional<bool>(*value) : std::nullopt;
      ApplyDark();
    } else {
      result->NotImplemented();
      return;
    }
    result->Success();
  });
}

bool WindowFrame::DeferClose() {
  if (!connected_ || close_approved_) return false;
  if (IsIconic(window_)) ShowWindow(window_, SW_RESTORE);
  channel_->InvokeMethod("requestClose", nullptr);
  return true;
}

void WindowFrame::AttachContent(HWND content) {
  content_ = content;
  SetWindowSubclass(content_, ContentProc, kContentSubclass,
                    reinterpret_cast<DWORD_PTR>(this));
}

LRESULT WindowFrame::HitTest(POINT screen) const {
  POINT point = screen;
  ScreenToClient(window_, &point);
  RECT client;
  GetClientRect(window_, &client);
  const double scale = ScaleOf(window_);
  const LONG bar = static_cast<LONG>(kBarHeight * scale);
  if (point.y < 0 || point.y >= bar || point.x < 0 || point.x >= client.right) {
    return HTCLIENT;
  }
  const bool maximized = IsZoomed(window_) != FALSE;
  const LONG edge = maximized ? 0 : FrameHeight(window_);
  // The top edge resizes, its corners diagonally, as the system's frame
  // would; below it the buttons, then the strip that moves the window.
  if (point.y < edge) {
    const LONG corner = edge * 2;
    if (point.x < corner) return HTTOPLEFT;
    if (point.x >= client.right - corner) return HTTOPRIGHT;
    return HTTOP;
  }
  const LONG button = static_cast<LONG>(kButtonWidth * scale);
  const LONG fromRight = client.right - 1 - point.x;
  if (fromRight < 3 * button) {
    switch (fromRight / button) {
      case 0:
        return HTCLOSE;
      case 1:
        return HTMAXBUTTON;
      default:
        return HTMINBUTTON;
    }
  }
  return HTCAPTION;
}

std::optional<LRESULT> WindowFrame::HandleMessage(HWND hwnd, UINT message,
                                                  WPARAM wparam,
                                                  LPARAM lparam) {
  switch (message) {
    case WM_NCCALCSIZE: {
      if (!wparam) break;
      auto* params = reinterpret_cast<NCCALCSIZE_PARAMS*>(lparam);
      const LONG top = params->rgrc[0].top;
      const LRESULT result = DefWindowProc(hwnd, message, wparam, lparam);
      if (result != 0) return result;
      // The sides and the bottom keep the system's frame; the caption goes.
      params->rgrc[0].top = top;
      if (IsZoomed(hwnd)) {
        // Maximized, the frame lies past the screen's edge.
        params->rgrc[0].top += FrameHeight(hwnd);
        LeaveRoomForTaskbar(hwnd, params->rgrc[0]);
      }
      return 0;
    }
    case WM_NCHITTEST: {
      const LRESULT hit = DefWindowProc(hwnd, message, wparam, lparam);
      if (hit != HTCLIENT) return hit;
      return HitTest({GET_X_LPARAM(lparam), GET_Y_LPARAM(lparam)});
    }
    case WM_NCMOUSEMOVE: {
      if (!tracking_) {
        TRACKMOUSEEVENT track{};
        track.cbSize = sizeof(track);
        track.dwFlags = TME_LEAVE | TME_NONCLIENT;
        track.hwndTrack = hwnd;
        tracking_ = TrackMouseEvent(&track) != FALSE;
      }
      const Button button = ButtonFor(wparam);
      SetHover(button);
      // The system would draw its own buttons over ours.
      if (button != Button::none) return 0;
      break;
    }
    case WM_NCMOUSELEAVE:
      tracking_ = false;
      SetHover(Button::none);
      SetPressed(Button::none);
      break;
    case WM_NCLBUTTONDOWN: {
      const Button button = ButtonFor(wparam);
      if (button == Button::none) break;
      SetPressed(button);
      return 0;
    }
    case WM_NCLBUTTONUP: {
      const Button button = ButtonFor(wparam);
      const Button pressed = pressed_;
      SetPressed(Button::none);
      if (button == Button::none) break;
      if (button == pressed) Press(button);
      return 0;
    }
    case WM_NCLBUTTONDBLCLK:
    case WM_NCRBUTTONDOWN:
    case WM_NCRBUTTONUP:
      if (ButtonFor(wparam) != Button::none) return 0;
      break;
    case WM_SIZE:
      if (wparam == SIZE_MAXIMIZED || wparam == SIZE_RESTORED) {
        const bool maximized = wparam == SIZE_MAXIMIZED;
        if (maximized != maximized_) {
          maximized_ = maximized;
          SendState();
        }
      }
      break;
    case WM_ACTIVATE: {
      const bool active = LOWORD(wparam) != WA_INACTIVE;
      if (active != active_) {
        active_ = active;
        SendState();
      }
      break;
    }
  }
  return std::nullopt;
}

WindowFrame::Button WindowFrame::ButtonFor(WPARAM hit) {
  switch (hit) {
    case HTMINBUTTON:
      return Button::minimize;
    case HTMAXBUTTON:
      return Button::maximize;
    case HTCLOSE:
      return Button::close;
    default:
      return Button::none;
  }
}

const char* WindowFrame::NameOf(Button button) {
  switch (button) {
    case Button::minimize:
      return "minimize";
    case Button::maximize:
      return "maximize";
    case Button::close:
      return "close";
    default:
      return "";
  }
}

void WindowFrame::SetHover(Button button) {
  if (button == hover_) return;
  hover_ = button;
  SendState();
}

void WindowFrame::SetPressed(Button button) {
  if (button == pressed_) return;
  pressed_ = button;
  SendState();
}

void WindowFrame::Press(Button button) {
  switch (button) {
    case Button::minimize:
      PostMessage(window_, WM_SYSCOMMAND, SC_MINIMIZE, 0);
      break;
    case Button::maximize:
      PostMessage(window_, WM_SYSCOMMAND,
                  IsZoomed(window_) ? SC_RESTORE : SC_MAXIMIZE, 0);
      break;
    case Button::close:
      PostMessage(window_, WM_SYSCOMMAND, SC_CLOSE, 0);
      break;
    default:
      break;
  }
}

void WindowFrame::SendState() {
  if (!channel_) return;
  channel_->InvokeMethod(
      "state", std::make_unique<flutter::EncodableValue>(flutter::EncodableMap{
                   {flutter::EncodableValue("hover"),
                    flutter::EncodableValue(NameOf(hover_))},
                   {flutter::EncodableValue("pressed"),
                    flutter::EncodableValue(NameOf(pressed_))},
                   {flutter::EncodableValue("maximized"),
                    flutter::EncodableValue(maximized_)},
                   {flutter::EncodableValue("active"),
                    flutter::EncodableValue(active_)},
               }));
}

void WindowFrame::ApplyDark() {
  const BOOL dark = dark_.value_or(SystemPrefersDark()) ? TRUE : FALSE;
  DwmSetWindowAttribute(window_, DWMWA_USE_IMMERSIVE_DARK_MODE, &dark,
                        sizeof(dark));
}
