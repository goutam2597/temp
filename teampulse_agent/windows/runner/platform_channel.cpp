#include "platform_channel.h"

#include <algorithm>
#include <cstdint>
#include <cwctype>
#include <map>
#include <memory>
#include <string>
#include <vector>

#include <windows.h>
#include <objidl.h>
namespace Gdiplus {
using std::max;
using std::min;
}  // namespace Gdiplus
#include <gdiplus.h>
#include <dwmapi.h>
#include <shellapi.h>

#ifndef PW_RENDERFULLCONTENT
#define PW_RENDERFULLCONTENT 0x00000002
#endif

#include <flutter/encodable_value.h>
#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>

#include "resource.h"

namespace {

using flutter::EncodableList;
using flutter::EncodableMap;
using flutter::EncodableValue;

constexpr wchar_t kAgentVersion[] = L"0.1.0+1";
constexpr UINT kTrayMessage = WM_APP + 1;
constexpr UINT kTrayId = 1;
constexpr UINT kMenuOpen = 1;
constexpr UINT kMenuQuit = 2;

std::unique_ptr<flutter::MethodChannel<EncodableValue>> g_channel;
ULONG_PTR g_gdiplus_token = 0;
HWND g_window = nullptr;
UINT g_taskbar_created = 0;

std::string Utf8(const std::wstring& w) {
  if (w.empty()) return {};
  int n = ::WideCharToMultiByte(CP_UTF8, 0, w.data(), (int)w.size(), nullptr, 0,
                                nullptr, nullptr);
  std::string s(n, '\0');
  ::WideCharToMultiByte(CP_UTF8, 0, w.data(), (int)w.size(), s.data(), n,
                        nullptr, nullptr);
  return s;
}

std::wstring ReadRegString(HKEY root, const wchar_t* key, const wchar_t* value) {
  DWORD size = 0;
  if (::RegGetValueW(root, key, value, RRF_RT_REG_SZ | RRF_SUBKEY_WOW6464KEY,
                     nullptr, nullptr, &size) != ERROR_SUCCESS || size == 0) {
    return L"";
  }
  std::wstring out(size / sizeof(wchar_t), L'\0');
  if (::RegGetValueW(root, key, value, RRF_RT_REG_SZ | RRF_SUBKEY_WOW6464KEY,
                     nullptr, out.data(), &size) != ERROR_SUCCESS) {
    return L"";
  }
  while (!out.empty() && out.back() == L'\0') out.pop_back();
  return out;
}

DWORD ReadRegDword(HKEY root, const wchar_t* key, const wchar_t* value,
                   DWORD fallback) {
  DWORD data = 0, size = sizeof(data);
  if (::RegGetValueW(root, key, value, RRF_RT_REG_DWORD, nullptr, &data,
                     &size) != ERROR_SUCCESS) {
    return fallback;
  }
  return data;
}

EncodableValue S(const std::wstring& w) { return EncodableValue(Utf8(w)); }

// ---- device info ----------------------------------------------------------

EncodableMap DeviceInfo() {
  EncodableMap m;
  wchar_t host[MAX_COMPUTERNAME_LENGTH + 1] = {};
  DWORD len = MAX_COMPUTERNAME_LENGTH + 1;
  ::GetComputerNameW(host, &len);

  const wchar_t* cv = L"SOFTWARE\\Microsoft\\Windows NT\\CurrentVersion";
  std::wstring product = ReadRegString(HKEY_LOCAL_MACHINE, cv, L"ProductName");
  std::wstring display = ReadRegString(HKEY_LOCAL_MACHINE, cv, L"DisplayVersion");
  if (display.empty()) display = ReadRegString(HKEY_LOCAL_MACHINE, cv, L"ReleaseId");
  std::wstring build = ReadRegString(HKEY_LOCAL_MACHINE, cv, L"CurrentBuildNumber");
  // ProductName still says Windows 10 on Windows 11; the build number is the tell.
  if (_wtoi(build.c_str()) >= 22000) {
    size_t p = product.find(L"Windows 10");
    if (p != std::wstring::npos) product.replace(p, 10, L"Windows 11");
  }
  std::wstring os = product + (display.empty() ? L"" : L" " + display);

  m[EncodableValue("platform")] = EncodableValue("windows");
  m[EncodableValue("hostname")] = S(host);
  m[EncodableValue("os_version")] = S(os);
  m[EncodableValue("machine_id")] =
      S(ReadRegString(HKEY_LOCAL_MACHINE, L"SOFTWARE\\Microsoft\\Cryptography",
                      L"MachineGuid"));
  m[EncodableValue("agent_version")] = S(kAgentVersion);
  m[EncodableValue("dark_mode")] = EncodableValue(
      ReadRegDword(HKEY_CURRENT_USER,
                   L"Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize",
                   L"AppsUseLightTheme", 1) == 0);
  return m;
}

// ---- activity sample ------------------------------------------------------

std::wstring Lower(std::wstring s) {
  for (auto& c : s) c = (wchar_t)std::towlower(c);
  return s;
}

std::wstring BaseName(const std::wstring& path) {
  size_t p = path.find_last_of(L"\\/");
  return p == std::wstring::npos ? path : path.substr(p + 1);
}

bool LooksPrivate(const std::wstring& title) {
  std::wstring t = Lower(title);
  for (const wchar_t* k : {L"incognito", L"inprivate", L"private browsing",
                           L"tor browser", L"private window"}) {
    if (t.find(k) != std::wstring::npos) return true;
  }
  return false;
}

EncodableMap Sample() {
  EncodableMap m;

  LASTINPUTINFO lii = {sizeof(lii)};
  int idle = 0;
  if (::GetLastInputInfo(&lii)) {
    idle = (int)((::GetTickCount() - lii.dwTime) / 1000);
  }
  m[EncodableValue("idle_seconds")] = EncodableValue(idle);

  std::wstring exe, title;
  HWND fg = ::GetForegroundWindow();
  if (fg) {
    wchar_t buf[512] = {};
    ::GetWindowTextW(fg, buf, 512);
    title = buf;
    DWORD pid = 0;
    ::GetWindowThreadProcessId(fg, &pid);
    if (HANDLE h = ::OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, pid)) {
      wchar_t path[MAX_PATH] = {};
      DWORD n = MAX_PATH;
      if (::QueryFullProcessImageNameW(h, 0, path, &n)) exe = BaseName(path);
      ::CloseHandle(h);
    }
  }

  // The input desktop cannot be opened while the workstation is locked.
  bool locked = false;
  if (HDESK d = ::OpenInputDesktop(0, FALSE, DESKTOP_SWITCHDESKTOP)) {
    ::CloseDesktop(d);
  } else {
    locked = true;
  }
  if (Lower(exe) == L"lockapp.exe") locked = true;

  // Only the app name is reported, never the window title.
  std::wstring name = exe;
  if (name.size() > 4 && Lower(name.substr(name.size() - 4)) == L".exe") {
    name.resize(name.size() - 4);
  }
  m[EncodableValue("active_app_name")] = S(name);
  m[EncodableValue("active_app_identifier")] = S(Lower(exe));
  m[EncodableValue("screen_locked")] = EncodableValue(locked);
  m[EncodableValue("private_window")] = EncodableValue(LooksPrivate(title));
  // Per-key/click counters would need global input hooks; left at zero.
  m[EncodableValue("mouse_click_count")] = EncodableValue(0);
  m[EncodableValue("mouse_move_count")] = EncodableValue(0);
  m[EncodableValue("keyboard_count")] = EncodableValue(0);
  return m;
}

// ---- screen capture -------------------------------------------------------

bool JpegClsid(CLSID* clsid) {
  UINT num = 0, size = 0;
  Gdiplus::GetImageEncodersSize(&num, &size);
  if (size == 0) return false;
  std::vector<char> buf(size);
  auto* info = reinterpret_cast<Gdiplus::ImageCodecInfo*>(buf.data());
  Gdiplus::GetImageEncoders(num, size, info);
  for (UINT i = 0; i < num; ++i) {
    if (std::wstring(info[i].MimeType) == L"image/jpeg") {
      *clsid = info[i].Clsid;
      return true;
    }
  }
  return false;
}

BOOL CALLBACK CollectMonitor(HMONITOR, HDC, LPRECT rect, LPARAM data) {
  reinterpret_cast<std::vector<RECT>*>(data)->push_back(*rect);
  return TRUE;
}

// Copies a rectangle of the screen as it is shown right now.
HBITMAP CaptureLive(const RECT& r) {
  const int w = r.right - r.left, h = r.bottom - r.top;
  HDC screen = ::GetDC(nullptr);
  HDC mem = ::CreateCompatibleDC(screen);
  HBITMAP bmp = ::CreateCompatibleBitmap(screen, w, h);
  HGDIOBJ old = ::SelectObject(mem, bmp);
  ::BitBlt(mem, 0, 0, w, h, screen, r.left, r.top, SRCCOPY | CAPTUREBLT);
  ::SelectObject(mem, old);
  ::DeleteDC(mem);
  ::ReleaseDC(nullptr, screen);
  return bmp;
}

// ---- excluded apps ----------------------------------------------------------
// Windows of excluded apps are removed from screenshots: the monitor is redrawn
// window by window from the bottom of the z-order up, skipping them, so the
// app behind (for example Chrome behind PotPlayer) shows in their place.

using ExeCache = std::map<DWORD, std::wstring>;

const std::wstring& ProcessExe(HWND hwnd, ExeCache* cache) {
  DWORD pid = 0;
  ::GetWindowThreadProcessId(hwnd, &pid);
  auto it = cache->find(pid);
  if (it != cache->end()) return it->second;
  std::wstring exe;
  if (HANDLE h = ::OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, pid)) {
    wchar_t path[MAX_PATH] = {};
    DWORD n = MAX_PATH;
    if (::QueryFullProcessImageNameW(h, 0, path, &n)) exe = Lower(BaseName(path));
    ::CloseHandle(h);
  }
  return (*cache)[pid] = exe;
}

bool IsExcluded(HWND hwnd, const std::vector<std::wstring>& prefixes, ExeCache* cache) {
  if (prefixes.empty()) return false;
  const std::wstring& exe = ProcessExe(hwnd, cache);
  for (const auto& p : prefixes) {
    if (!p.empty() && exe.rfind(p, 0) == 0) return true;
  }
  return false;
}

bool IsCloaked(HWND hwnd) {
  DWORD cloaked = 0;
  return SUCCEEDED(::DwmGetWindowAttribute(hwnd, DWMWA_CLOAKED, &cloaked, sizeof(cloaked))) &&
         cloaked != 0;
}

// The visible frame, without the invisible resize borders GetWindowRect includes.
RECT VisibleBounds(HWND hwnd) {
  RECT r = {};
  if (FAILED(::DwmGetWindowAttribute(hwnd, DWMWA_EXTENDED_FRAME_BOUNDS, &r, sizeof(r)))) {
    ::GetWindowRect(hwnd, &r);
  }
  return r;
}

struct Layer {
  HWND hwnd;
  RECT bounds;  // screen coordinates
  bool excluded;
};

struct EnumState {
  RECT monitor;
  const std::vector<std::wstring>* prefixes;
  ExeCache* cache;
  std::vector<Layer> layers;  // top of the z-order first
};

BOOL CALLBACK CollectWindow(HWND hwnd, LPARAM data) {
  auto* s = reinterpret_cast<EnumState*>(data);
  if (!::IsWindowVisible(hwnd) || ::IsIconic(hwnd) || IsCloaked(hwnd)) return TRUE;
  const LONG ex = ::GetWindowLongW(hwnd, GWL_EXSTYLE);
  // Click-through layered windows are invisible overlays; drawing them would cover the screen.
  if ((ex & WS_EX_LAYERED) && (ex & WS_EX_TRANSPARENT)) return TRUE;
  RECT b = VisibleBounds(hwnd), overlap;
  if (!::IntersectRect(&overlap, &b, &s->monitor)) return TRUE;
  s->layers.push_back({hwnd, b, IsExcluded(hwnd, *s->prefixes, s->cache)});
  return TRUE;
}

// A window that renders through the GPU can come back from PrintWindow all black.
bool LooksBlank(HDC dc, int x, int y, int w, int h) {
  for (int i = 1; i <= 8; ++i) {
    for (int j = 1; j <= 8; ++j) {
      COLORREF c = ::GetPixel(dc, x + w * i / 9, y + h * j / 9);
      if (c != CLR_INVALID && c != RGB(0, 0, 0)) return false;
    }
  }
  return true;
}

// Renders one window on its own (even where other windows cover it) into `comp`.
bool DrawWindow(HDC comp, HDC screen, const RECT& monitor, const Layer& layer) {
  RECT wr;
  if (!::GetWindowRect(layer.hwnd, &wr)) return false;
  const int ww = wr.right - wr.left, wh = wr.bottom - wr.top;
  const int bw = layer.bounds.right - layer.bounds.left;
  const int bh = layer.bounds.bottom - layer.bounds.top;
  if (ww <= 0 || wh <= 0 || bw <= 0 || bh <= 0) return false;

  HDC dc = ::CreateCompatibleDC(screen);
  HBITMAP bmp = ::CreateCompatibleBitmap(screen, ww, wh);
  HGDIOBJ old = ::SelectObject(dc, bmp);
  const int sx = layer.bounds.left - wr.left, sy = layer.bounds.top - wr.top;
  bool ok = ::PrintWindow(layer.hwnd, dc, PW_RENDERFULLCONTENT) && !LooksBlank(dc, sx, sy, bw, bh);
  if (ok) {
    ::BitBlt(comp, layer.bounds.left - monitor.left, layer.bounds.top - monitor.top, bw, bh, dc,
             sx, sy, SRCCOPY);
  }
  ::SelectObject(dc, old);
  ::DeleteObject(bmp);
  ::DeleteDC(dc);
  return ok;
}

HRGN MonitorRegion(const RECT& r, const RECT& monitor) {
  return ::CreateRectRgn(r.left - monitor.left, r.top - monitor.top, r.right - monitor.left,
                         r.bottom - monitor.top);
}

// Redraws the monitor without the excluded windows. `live` is the normal capture.
HBITMAP ComposeWithout(const RECT& monitor, const std::vector<Layer>& layers, HBITMAP live) {
  const int w = monitor.right - monitor.left, h = monitor.bottom - monitor.top;
  HDC screen = ::GetDC(nullptr);
  HDC comp = ::CreateCompatibleDC(screen);
  HBITMAP out = ::CreateCompatibleBitmap(screen, w, h);
  HGDIOBJ old_out = ::SelectObject(comp, out);
  HDC live_dc = ::CreateCompatibleDC(screen);
  HGDIOBJ old_live = ::SelectObject(live_dc, live);

  // Shown only where nothing at all is behind an excluded window.
  RECT all = {0, 0, w, h};
  HBRUSH bg = ::CreateSolidBrush(::GetSysColor(COLOR_DESKTOP));
  ::FillRect(comp, &all, bg);
  ::DeleteObject(bg);

  // Area covered by excluded windows: never copied from the live screen.
  HRGN hidden = ::CreateRectRgn(0, 0, 0, 0);
  for (const Layer& l : layers) {
    if (!l.excluded) continue;
    HRGN r = MonitorRegion(l.bounds, monitor);
    ::CombineRgn(hidden, hidden, r, RGN_OR);
    ::DeleteObject(r);
  }

  for (auto it = layers.rbegin(); it != layers.rend(); ++it) {
    if (it->excluded) continue;
    if (DrawWindow(comp, screen, monitor, *it)) continue;
    // This window would not render on its own: use what is on screen instead,
    // clipped so nothing inside an excluded window's area is ever copied.
    HRGN clip = MonitorRegion(it->bounds, monitor);
    ::CombineRgn(clip, clip, hidden, RGN_DIFF);
    ::SelectClipRgn(comp, clip);
    ::BitBlt(comp, 0, 0, w, h, live_dc, 0, 0, SRCCOPY);
    ::SelectClipRgn(comp, nullptr);
    ::DeleteObject(clip);
  }

  ::DeleteObject(hidden);
  ::SelectObject(live_dc, old_live);
  ::DeleteDC(live_dc);
  ::SelectObject(comp, old_out);
  ::DeleteDC(comp);
  ::ReleaseDC(nullptr, screen);
  return out;
}

bool EncodeJpeg(HBITMAP bmp, ULONG quality, const CLSID& clsid, std::vector<uint8_t>* out) {
  bool ok = false;
  IStream* stream = nullptr;
  if (SUCCEEDED(::CreateStreamOnHGlobal(nullptr, TRUE, &stream))) {
    {
      Gdiplus::Bitmap bitmap(bmp, nullptr);
      Gdiplus::EncoderParameters params;
      params.Count = 1;
      params.Parameter[0].Guid = Gdiplus::EncoderQuality;
      params.Parameter[0].Type = Gdiplus::EncoderParameterValueTypeLong;
      params.Parameter[0].NumberOfValues = 1;
      params.Parameter[0].Value = &quality;
      ok = bitmap.Save(stream, &clsid, &params) == Gdiplus::Ok;
    }
    if (ok) {
      HGLOBAL hg = nullptr;
      if (SUCCEEDED(::GetHGlobalFromStream(stream, &hg))) {
        SIZE_T n = ::GlobalSize(hg);
        if (void* p = ::GlobalLock(hg)) {
          out->assign(static_cast<uint8_t*>(p), static_cast<uint8_t*>(p) + n);
          ::GlobalUnlock(hg);
        } else {
          ok = false;
        }
      }
    }
    stream->Release();
  }
  return ok;
}

// A readable name for an app from its lowercased executable name.
std::wstring FriendlyApp(const std::wstring& exe) {
  static const struct {
    const wchar_t* prefix;
    const wchar_t* name;
  } kKnown[] = {
      {L"potplayer", L"PotPlayer"},   {L"chrome", L"Chrome"},
      {L"msedge", L"Edge"},           {L"firefox", L"Firefox"},
      {L"brave", L"Brave"},           {L"opera", L"Opera"},
      {L"explorer", L"File Explorer"}, {L"code", L"VS Code"},
      {L"teampulse_agent", L"TeamPulse"},
  };
  for (const auto& k : kKnown) {
    if (exe.rfind(k.prefix, 0) == 0) return k.name;
  }
  std::wstring n = exe;
  if (n.size() > 4 && n.compare(n.size() - 4, 4, L".exe") == 0) n.resize(n.size() - 4);
  return n;
}

// The app whose window is on top of this monitor (the first one, in z-order,
// that covers at least a fifth of it, so a small floating widget is skipped).
std::wstring TopApp(const RECT& monitor, const std::vector<Layer>& layers, ExeCache* cache) {
  const LONGLONG mon = (LONGLONG)(monitor.right - monitor.left) * (monitor.bottom - monitor.top);
  for (const Layer& l : layers) {  // top of the z-order first
    RECT ov;
    if (!::IntersectRect(&ov, &l.bounds, &monitor)) continue;
    const LONGLONG area = (LONGLONG)(ov.right - ov.left) * (ov.bottom - ov.top);
    if (area * 5 < mon) continue;
    return FriendlyApp(ProcessExe(l.hwnd, cache));
  }
  return {};
}

EncodableList CaptureScreens(int quality, const std::vector<std::wstring>& exclude) {
  EncodableList list;
  CLSID jpeg;
  if (!JpegClsid(&jpeg)) return list;

  std::vector<RECT> monitors;
  ::EnumDisplayMonitors(nullptr, nullptr, CollectMonitor,
                        reinterpret_cast<LPARAM>(&monitors));
  ExeCache cache;
  for (const RECT& r : monitors) {
    if (r.right <= r.left || r.bottom <= r.top) continue;
    HBITMAP shot = CaptureLive(r);

    // Windows on this monitor, top first: used to name the app on it and,
    // when some apps are excluded, to redraw the screen without them.
    EnumState state{r, &exclude, &cache, {}};
    ::EnumWindows(CollectWindow, reinterpret_cast<LPARAM>(&state));
    const std::wstring app = TopApp(r, state.layers, &cache);

    const bool any_excluded = std::any_of(state.layers.begin(), state.layers.end(),
                                          [](const Layer& l) { return l.excluded; });
    if (any_excluded) {
      HBITMAP clean = ComposeWithout(r, state.layers, shot);
      ::DeleteObject(shot);
      shot = clean;
    }

    std::vector<uint8_t> bytes;
    const bool ok = EncodeJpeg(shot, (ULONG)std::clamp(quality, 10, 100), jpeg, &bytes);
    ::DeleteObject(shot);
    if (!ok) continue;
    EncodableMap m;
    m[EncodableValue("bytes")] = EncodableValue(std::move(bytes));
    m[EncodableValue("width")] = EncodableValue((int)(r.right - r.left));
    m[EncodableValue("height")] = EncodableValue((int)(r.bottom - r.top));
    m[EncodableValue("app")] = S(app);
    list.push_back(EncodableValue(std::move(m)));
  }
  return list;
}

// ---- tray icon ------------------------------------------------------------

NOTIFYICONDATAW TrayData(HWND hwnd) {
  NOTIFYICONDATAW nid = {};
  nid.cbSize = sizeof(nid);
  nid.hWnd = hwnd;
  nid.uID = kTrayId;
  return nid;
}

void TrayAdd(HWND hwnd) {
  NOTIFYICONDATAW nid = TrayData(hwnd);
  nid.uFlags = NIF_MESSAGE | NIF_ICON | NIF_TIP;
  nid.uCallbackMessage = kTrayMessage;
  nid.hIcon = ::LoadIconW(::GetModuleHandleW(nullptr), MAKEINTRESOURCEW(IDI_APP_ICON));
  wcscpy_s(nid.szTip, L"TeamPulse");
  ::Shell_NotifyIconW(NIM_ADD, &nid);
}

void TrayRemove(HWND hwnd) {
  NOTIFYICONDATAW nid = TrayData(hwnd);
  ::Shell_NotifyIconW(NIM_DELETE, &nid);
}

// ---- capture pill ----------------------------------------------------------
//
// A small, click-through pill in the bottom-right corner of the work area that
// fades in, holds briefly and fades out. It never takes focus, never shows in
// the taskbar and, unlike a tray balloon, leaves nothing in Action Center.

constexpr wchar_t kPillClass[] = L"TeamPulseCapturePill";
constexpr UINT_PTR kPillTimer = 1;
constexpr ULONGLONG kPillFadeIn = 140, kPillHold = 1500, kPillFadeOut = 320;

HWND g_pill = nullptr;
ULONGLONG g_pill_started = 0;

void PillSetAlpha(HWND hwnd, BYTE alpha) {
  BLENDFUNCTION blend = {AC_SRC_OVER, 0, alpha, AC_SRC_ALPHA};
  ::UpdateLayeredWindow(hwnd, nullptr, nullptr, nullptr, nullptr, nullptr, 0,
                        &blend, ULW_ALPHA);
}

LRESULT CALLBACK PillProc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) {
  switch (msg) {
    case WM_NCHITTEST:
      return HTTRANSPARENT;
    case WM_MOUSEACTIVATE:
      return MA_NOACTIVATE;
    case WM_TIMER: {
      const ULONGLONG t = ::GetTickCount64() - g_pill_started;
      double a;
      if (t < kPillFadeIn) {
        a = (double)t / kPillFadeIn;
      } else if (t < kPillFadeIn + kPillHold) {
        a = 1.0;
      } else if (t < kPillFadeIn + kPillHold + kPillFadeOut) {
        a = 1.0 - (double)(t - kPillFadeIn - kPillHold) / kPillFadeOut;
      } else {
        ::DestroyWindow(hwnd);
        return 0;
      }
      PillSetAlpha(hwnd, (BYTE)(a * 255.0));
      return 0;
    }
    case WM_DESTROY:
      ::KillTimer(hwnd, kPillTimer);
      if (g_pill == hwnd) g_pill = nullptr;
      return 0;
  }
  return ::DefWindowProcW(hwnd, msg, wp, lp);
}

void ShowPill(HWND owner, const std::wstring& text);

void ShowCapturePill(HWND owner, int screens) {
  ShowPill(owner, screens > 1 ? std::wstring(L"Screenshot taken ") + wchar_t(0x00B7) + L" " +
                                    std::to_wstring(screens) + L" screens"
                              : std::wstring(L"Screenshot taken"));
}

void ShowPill(HWND owner, const std::wstring& text) {
  (void)owner;  // Free-standing so it still shows while the main window is hidden.
  static bool registered = false;
  HINSTANCE inst = ::GetModuleHandleW(nullptr);
  if (!registered) {
    WNDCLASSW wc = {};
    wc.lpfnWndProc = PillProc;
    wc.hInstance = inst;
    wc.lpszClassName = kPillClass;
    wc.hCursor = ::LoadCursorW(nullptr, IDC_ARROW);
    registered = ::RegisterClassW(&wc) != 0;
  }
  if (g_pill) ::DestroyWindow(g_pill);

  // Size in physical pixels for the primary monitor's DPI.
  HDC screen = ::GetDC(nullptr);
  const double scale = ::GetDeviceCaps(screen, LOGPIXELSX) / 96.0;
  ::ReleaseDC(nullptr, screen);
  auto px = [scale](double v) { return (int)(v * scale + 0.5); };


  Gdiplus::FontFamily family(L"Segoe UI");
  Gdiplus::Font font(&family, (Gdiplus::REAL)(12.5 * scale), Gdiplus::FontStyleRegular,
                     Gdiplus::UnitPixel);
  Gdiplus::RectF measured;
  {
    Gdiplus::Bitmap probe(1, 1, PixelFormat32bppPARGB);
    Gdiplus::Graphics g(&probe);
    g.SetTextRenderingHint(Gdiplus::TextRenderingHintAntiAliasGridFit);
    g.MeasureString(text.c_str(), -1, &font, Gdiplus::PointF(0, 0), &measured);
  }

  const int h = px(32);
  const int dot = px(8);
  const int padL = px(14), gap = px(9), padR = px(16);
  const int w = padL + dot + gap + (int)measured.Width + padR;

  RECT work;
  ::SystemParametersInfoW(SPI_GETWORKAREA, 0, &work, 0);
  const int x = work.right - w - px(16);
  const int y = work.bottom - h - px(16);

  g_pill = ::CreateWindowExW(
      WS_EX_TOPMOST | WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE | WS_EX_LAYERED | WS_EX_TRANSPARENT,
      kPillClass, L"", WS_POPUP, x, y, w, h, nullptr, nullptr, inst, nullptr);
  if (!g_pill) return;

  // Draw into a premultiplied 32-bit DIB so the rounded edges are antialiased.
  BITMAPINFO bi = {};
  bi.bmiHeader.biSize = sizeof(bi.bmiHeader);
  bi.bmiHeader.biWidth = w;
  bi.bmiHeader.biHeight = -h;
  bi.bmiHeader.biPlanes = 1;
  bi.bmiHeader.biBitCount = 32;
  bi.bmiHeader.biCompression = BI_RGB;
  void* bits = nullptr;
  HDC mem = ::CreateCompatibleDC(nullptr);
  HBITMAP dib = ::CreateDIBSection(mem, &bi, DIB_RGB_COLORS, &bits, nullptr, 0);
  HGDIOBJ old = ::SelectObject(mem, dib);
  {
    Gdiplus::Bitmap canvas(w, h, w * 4, PixelFormat32bppPARGB, static_cast<BYTE*>(bits));
    Gdiplus::Graphics g(&canvas);
    g.SetSmoothingMode(Gdiplus::SmoothingModeAntiAlias);
    g.SetTextRenderingHint(Gdiplus::TextRenderingHintAntiAliasGridFit);
    g.Clear(Gdiplus::Color(0, 0, 0, 0));

    const Gdiplus::REAL r = (Gdiplus::REAL)h;  // full pill radius
    Gdiplus::GraphicsPath path;
    path.AddArc(0.5f, 0.5f, r - 1, r - 1, 90, 180);
    path.AddArc(w - r - 0.5f, 0.5f, r - 1, r - 1, 270, 180);
    path.CloseFigure();
    Gdiplus::SolidBrush fill(Gdiplus::Color(240, 24, 26, 34));
    g.FillPath(&fill, &path);
    Gdiplus::Pen border(Gdiplus::Color(40, 255, 255, 255), 1.0f);
    g.DrawPath(&border, &path);

    Gdiplus::SolidBrush dotBrush(Gdiplus::Color(255, 74, 222, 128));
    g.FillEllipse(&dotBrush, (Gdiplus::REAL)padL, (h - dot) / 2.0f, (Gdiplus::REAL)dot,
                  (Gdiplus::REAL)dot);

    Gdiplus::SolidBrush ink(Gdiplus::Color(235, 255, 255, 255));
    g.DrawString(text.c_str(), -1, &font,
                 Gdiplus::PointF((Gdiplus::REAL)(padL + dot + gap),
                                 (h - measured.Height) / 2.0f),
                 &ink);
  }
  POINT src = {0, 0}, dst = {x, y};
  SIZE size = {w, h};
  BLENDFUNCTION blend = {AC_SRC_OVER, 0, 0, AC_SRC_ALPHA};
  ::UpdateLayeredWindow(g_pill, nullptr, &dst, &size, mem, &src, 0, &blend, ULW_ALPHA);
  ::SelectObject(mem, old);
  ::DeleteObject(dib);
  ::DeleteDC(mem);

  ::ShowWindow(g_pill, SW_SHOWNOACTIVATE);
  g_pill_started = ::GetTickCount64();
  ::SetTimer(g_pill, kPillTimer, 15, nullptr);
}

void TrayBalloon(HWND hwnd, int screens) {
  ShowCapturePill(hwnd, screens);

  // Keep the last capture time on the tray tooltip instead of a balloon.
  SYSTEMTIME st;
  ::GetLocalTime(&st);
  wchar_t tip[64];
  swprintf_s(tip, L"TeamPulse - last screenshot %02d:%02d", st.wHour, st.wMinute);
  NOTIFYICONDATAW nid = TrayData(hwnd);
  nid.uFlags = NIF_TIP;
  wcscpy_s(nid.szTip, tip);
  ::Shell_NotifyIconW(NIM_MODIFY, &nid);
}

// Hides the window (which also removes it from the taskbar). The first time in
// each run, a pill says where the agent went, since Windows 11 tucks new tray
// icons into the hidden-icons flyout.
void HideToTray(HWND hwnd) {
  static bool told = false;
  ::ShowWindow(hwnd, SW_HIDE);
  if (!told) {
    told = true;
    ShowPill(hwnd, L"TeamPulse is still running in the system tray");
  }
}

void ShowMainWindow(HWND hwnd) {
  ::ShowWindow(hwnd, SW_SHOW);
  ::ShowWindow(hwnd, SW_RESTORE);
  ::SetForegroundWindow(hwnd);
}

void ShowTrayMenu(HWND hwnd) {
  HMENU menu = ::CreatePopupMenu();
  ::AppendMenuW(menu, MF_STRING, kMenuOpen, L"Open TeamPulse");
  ::AppendMenuW(menu, MF_STRING, kMenuQuit, L"Quit TeamPulse");
  POINT pt;
  ::GetCursorPos(&pt);
  ::SetForegroundWindow(hwnd);
  UINT cmd = ::TrackPopupMenu(menu, TPM_RETURNCMD | TPM_RIGHTBUTTON, pt.x, pt.y,
                              0, hwnd, nullptr);
  ::PostMessageW(hwnd, WM_NULL, 0, 0);
  ::DestroyMenu(menu);
  if (cmd == kMenuOpen) {
    ShowMainWindow(hwnd);
  } else if (cmd == kMenuQuit) {
    TrayRemove(hwnd);
    ::DestroyWindow(hwnd);
  }
}

int IntArg(const EncodableValue* args, const char* key, int fallback) {
  if (!args) return fallback;
  if (const auto* map = std::get_if<EncodableMap>(args)) {
    auto it = map->find(EncodableValue(key));
    if (it != map->end()) {
      if (const auto* i = std::get_if<int32_t>(&it->second)) return *i;
      if (const auto* l = std::get_if<int64_t>(&it->second)) return (int)*l;
    }
  }
  return fallback;
}

std::wstring Wide(const std::string& s) {
  if (s.empty()) return {};
  int n = ::MultiByteToWideChar(CP_UTF8, 0, s.data(), (int)s.size(), nullptr, 0);
  std::wstring w(n, L'\0');
  ::MultiByteToWideChar(CP_UTF8, 0, s.data(), (int)s.size(), w.data(), n);
  return w;
}

// Lowercased strings from a list argument, e.g. the excluded app prefixes.
std::vector<std::wstring> StringListArg(const EncodableValue* args, const char* key) {
  std::vector<std::wstring> out;
  const auto* map = args ? std::get_if<EncodableMap>(args) : nullptr;
  if (!map) return out;
  auto it = map->find(EncodableValue(key));
  if (it == map->end()) return out;
  if (const auto* list = std::get_if<EncodableList>(&it->second)) {
    for (const auto& v : *list) {
      if (const auto* s = std::get_if<std::string>(&v)) out.push_back(Lower(Wide(*s)));
    }
  }
  return out;
}

}  // namespace

void RegisterPlatformChannel(flutter::BinaryMessenger* messenger, HWND window) {
  g_window = window;
  if (!g_gdiplus_token) {
    Gdiplus::GdiplusStartupInput input;
    Gdiplus::GdiplusStartup(&g_gdiplus_token, &input, nullptr);
  }
  g_taskbar_created = ::RegisterWindowMessageW(L"TaskbarCreated");
  TrayAdd(window);

  g_channel = std::make_unique<flutter::MethodChannel<EncodableValue>>(
      messenger, "teampulse/platform", &flutter::StandardMethodCodec::GetInstance());
  g_channel->SetMethodCallHandler(
      [](const flutter::MethodCall<EncodableValue>& call,
         std::unique_ptr<flutter::MethodResult<EncodableValue>> result) {
        const std::string& name = call.method_name();
        if (name == "deviceInfo") {
          result->Success(EncodableValue(DeviceInfo()));
        } else if (name == "sample") {
          result->Success(EncodableValue(Sample()));
        } else if (name == "captureScreens") {
          result->Success(EncodableValue(
              CaptureScreens(IntArg(call.arguments(), "quality", 70),
                             StringListArg(call.arguments(), "exclude"))));
        } else if (name == "screenRecordingStatus") {
          // Windows has no screen-capture permission prompt.
          result->Success(EncodableValue("granted"));
        } else if (name == "openScreenRecordingSettings") {
          result->Success();
        } else if (name == "showCaptureNotice") {
          TrayBalloon(g_window, IntArg(call.arguments(), "screens", 1));
          result->Success();
        } else {
          result->NotImplemented();
        }
      });
}

bool HandlePlatformMessage(HWND hwnd, UINT message, WPARAM wparam,
                           LPARAM lparam, LRESULT* out) {
  if (g_taskbar_created != 0 && message == g_taskbar_created) {
    TrayAdd(hwnd);  // Explorer restarted.
    return false;
  }
  switch (message) {
    case WM_CLOSE:
      // Closing the window keeps the agent running in the tray.
      HideToTray(hwnd);
      *out = 0;
      return true;
    case WM_SYSCOMMAND:
      // Minimizing goes to the tray too, so the agent never sits on the taskbar.
      if ((wparam & 0xFFF0) == SC_MINIMIZE) {
        HideToTray(hwnd);
        *out = 0;
        return true;
      }
      return false;
    case kTrayMessage:
      if (LOWORD(lparam) == WM_LBUTTONUP || LOWORD(lparam) == WM_LBUTTONDBLCLK) {
        ShowMainWindow(hwnd);
      } else if (LOWORD(lparam) == WM_RBUTTONUP || LOWORD(lparam) == WM_CONTEXTMENU) {
        ShowTrayMenu(hwnd);
      }
      *out = 0;
      return true;
    case WM_DESTROY:
      TrayRemove(hwnd);
      return false;
  }
  return false;
}
