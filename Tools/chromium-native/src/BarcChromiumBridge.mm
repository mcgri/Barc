#import <AppKit/AppKit.h>
#import <Foundation/Foundation.h>
#import <objc/message.h>
#import <objc/runtime.h>

#include <atomic>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <mutex>
#include <set>
#include <string>

#include "BarcChromiumBridge.h"
#include "include/cef_app.h"
#include "include/cef_application_mac.h"
#include "include/cef_browser.h"
#include "include/cef_browser_process_handler.h"
#include "include/cef_client.h"
#include "include/cef_command_line.h"
#include "include/cef_display_handler.h"
#include "include/cef_keyboard_handler.h"
#include "include/cef_life_span_handler.h"
#include "include/cef_load_handler.h"
#include "include/cef_request_context.h"
#include "include/cef_request_context_handler.h"
#include "include/cef_request_handler.h"
#include "include/wrapper/cef_library_loader.h"

namespace {

constexpr int64_t kMaxTimerDelayMs = 33;  // ~30 Hz ceiling when idle-pumping
constexpr int kMinBrowserDimension = 1;

void WriteError(char* buf, size_t len, const std::string& msg) {
  if (!buf || len == 0) {
    return;
  }
  std::snprintf(buf, len, "%s", msg.c_str());
}

// ---------------------------------------------------------------------------
// CefAppProtocol fallback for NSApplication
// ---------------------------------------------------------------------------
// Chromium's MessagePumpNSApplication requires [NSApp conformsToProtocol:@protocol(CrAppProtocol)]
// and calls -isHandlingSendEvent / -setHandlingSendEvent:.
// When Barc uses ChromiumApplication.shared, it already conforms natively.
// This fallback also makes an existing plain NSApplication.shared conform cleanly.

static std::atomic<int> g_fallback_send_event_depth{0};
static IMP g_original_send_event_imp = nullptr;

static BOOL BarcFallbackIsHandlingSendEvent(id self, SEL _cmd) {
  return g_fallback_send_event_depth.load(std::memory_order_acquire) > 0;
}

static void BarcFallbackSetHandlingSendEvent(id self, SEL _cmd, BOOL handling) {
  if (handling) {
    g_fallback_send_event_depth.fetch_add(1, std::memory_order_acq_rel);
  } else {
    int prev = g_fallback_send_event_depth.fetch_sub(1, std::memory_order_acq_rel);
    if (prev <= 0) {
      g_fallback_send_event_depth.store(0, std::memory_order_release);
    }
  }
}

static void BarcFallbackSendEvent(id self, SEL _cmd, NSEvent* event) {
  g_fallback_send_event_depth.fetch_add(1, std::memory_order_acq_rel);
  @try {
    using SendEventFn = void (*)(id, SEL, NSEvent*);
    reinterpret_cast<SendEventFn>(g_original_send_event_imp)(self, _cmd, event);
  } @finally {
    int prev = g_fallback_send_event_depth.fetch_sub(1, std::memory_order_acq_rel);
    if (prev <= 0) {
      g_fallback_send_event_depth.store(0, std::memory_order_release);
    }
  }
}

static void EnsureNSApplicationConformsToCefAppProtocol() {
  NSApplication* app = [NSApplication sharedApplication];
  Class appClass = [app class];

  BOOL hasGetter = [app respondsToSelector:@selector(isHandlingSendEvent)];
  BOOL hasSetter = [app respondsToSelector:@selector(setHandlingSendEvent:)];

  if (!hasGetter) {
    class_addMethod(appClass, @selector(isHandlingSendEvent),
                    reinterpret_cast<IMP>(BarcFallbackIsHandlingSendEvent), "c@:");
  }
  if (!hasSetter) {
    class_addMethod(appClass, @selector(setHandlingSendEvent:),
                    reinterpret_cast<IMP>(BarcFallbackSetHandlingSendEvent), "v@:c");
  }
  if (!hasGetter || !hasSetter) {
    Method sendEventMethod = class_getInstanceMethod(appClass, @selector(sendEvent:));
    if (sendEventMethod && g_original_send_event_imp == nullptr) {
      g_original_send_event_imp = method_setImplementation(
          sendEventMethod, reinterpret_cast<IMP>(BarcFallbackSendEvent));
    }
  }

  if (![app conformsToProtocol:@protocol(CrAppProtocol)]) {
    class_addProtocol(appClass, @protocol(CrAppProtocol));
  }
  if (![app conformsToProtocol:@protocol(CrAppControlProtocol)]) {
    class_addProtocol(appClass, @protocol(CrAppControlProtocol));
  }
  if (![app conformsToProtocol:@protocol(CefAppProtocol)]) {
    class_addProtocol(appClass, @protocol(CefAppProtocol));
  }
}

}  // namespace

// ---------------------------------------------------------------------------
// External Message Pump integrated with NSRunLoopCommonModes
// ---------------------------------------------------------------------------

@interface BarcCefMessagePump : NSObject
- (void)scheduleWorkWithDelayMs:(int64_t)delayMs;
- (void)stop;
@end

@implementation BarcCefMessagePump {
  NSTimer* _timer;
  BOOL _isActive;
  BOOL _isDoingWork;
  BOOL _reentrancyDetected;
  BOOL _stopped;
}

- (instancetype)init {
  self = [super init];
  if (self) {
    _timer = nil;
    _isActive = NO;
    _isDoingWork = NO;
    _reentrancyDetected = NO;
    _stopped = NO;
  }
  return self;
}

- (void)scheduleWorkWithDelayMs:(int64_t)delayMs {
  if (_stopped) {
    return;
  }
  if (![NSThread isMainThread]) {
    dispatch_async(dispatch_get_main_queue(), ^{
      [self scheduleWorkWithDelayMs:delayMs];
    });
    return;
  }
  if (_stopped) {
    return;
  }
  if (delayMs <= 0 && _isDoingWork) {
    _reentrancyDetected = YES;
    return;
  }

  int64_t clamped = delayMs;
  if (clamped < 0) {
    clamped = 0;
  } else if (clamped > kMaxTimerDelayMs) {
    clamped = kMaxTimerDelayMs;
  }

  if (_timer) {
    [_timer invalidate];
    _timer = nil;
  }

  NSTimeInterval interval = static_cast<NSTimeInterval>(clamped) / 1000.0;
  _timer = [NSTimer timerWithTimeInterval:interval
                                   target:self
                                 selector:@selector(onTimerFired:)
                                 userInfo:nil
                                  repeats:NO];
  [[NSRunLoop mainRunLoop] addTimer:_timer forMode:NSRunLoopCommonModes];
}

- (void)onTimerFired:(NSTimer*)timer {
  if (_timer == timer) {
    _timer = nil;
  }
  if (_stopped) {
    return;
  }
  [self doWork];
}

- (void)doWork {
  if (_stopped) {
    return;
  }
  if (_isDoingWork) {
    _reentrancyDetected = YES;
    return;
  }

  _isDoingWork = YES;
  _reentrancyDetected = NO;

  @autoreleasepool {
    CefDoMessageLoopWork();
  }

  _isDoingWork = NO;
  if (_stopped) {
    return;
  }

  if (_reentrancyDetected) {
    _reentrancyDetected = NO;
    [self scheduleWorkWithDelayMs:0];
  } else if (!_timer) {
    // Keep a gentle heartbeat so delayed Chromium UI tasks always drain even
    // across nested Cocoa modal/tracking loops.
    [self scheduleWorkWithDelayMs:kMaxTimerDelayMs];
  }
}

- (void)stop {
  _stopped = YES;
  if (_timer) {
    [_timer invalidate];
    _timer = nil;
  }
}

@end

namespace {

// ---------------------------------------------------------------------------
// Global runtime state
// ---------------------------------------------------------------------------

struct BarcBrowserRecord;

std::mutex g_state_mutex;
bool g_library_loaded = false;
bool g_cef_initialized = false;
std::string g_root_cache_path;
bool g_owns_root_cache_path = false;
BarcCefMessagePump* g_message_pump = nil;
std::set<BarcBrowserRecord*> g_live_records;
std::atomic<int32_t> g_active_browsers{0};

// ---------------------------------------------------------------------------
// Per-tab isolated CefRequestContextHandler
// ---------------------------------------------------------------------------
// Each Chromium tab gets a fresh CefRequestContextSettings (empty cache_path)
// paired with its own CefRequestContextHandler instance so Chromium allocates
// an independent in-memory incognito BrowserContext per tab.

class BarcIsolatedRequestContextHandler final : public CefRequestContextHandler {
 public:
  BarcIsolatedRequestContextHandler() = default;

 private:
  IMPLEMENT_REFCOUNTING(BarcIsolatedRequestContextHandler);
};

// ---------------------------------------------------------------------------
// CefApp / CefBrowserProcessHandler
// ---------------------------------------------------------------------------

class BarcCefApp final : public CefApp, public CefBrowserProcessHandler {
 public:
  BarcCefApp() = default;

  CefRefPtr<CefBrowserProcessHandler> GetBrowserProcessHandler() override {
    return this;
  }

  void OnBeforeCommandLineProcessing(
      const CefString& process_type,
      CefRefPtr<CefCommandLine> command_line) override {
    if (process_type.empty()) {
      // Ephemeral isolated sessions must never touch or prompt macOS Keychain.
      if (!command_line->HasSwitch("use-mock-keychain")) {
        command_line->AppendSwitch("use-mock-keychain");
      }
      if (!command_line->HasSwitch("password-store")) {
        command_line->AppendSwitchWithValue("password-store", "basic");
      }
      if (!command_line->HasSwitch("no-first-run")) {
        command_line->AppendSwitch("no-first-run");
      }
      if (!command_line->HasSwitch("no-default-browser-check")) {
        command_line->AppendSwitch("no-default-browser-check");
      }
    }
  }

  void OnScheduleMessagePumpWork(int64_t delay_ms) override {
    BarcCefMessagePump* pump = g_message_pump;
    if (pump) {
      [pump scheduleWorkWithDelayMs:delay_ms];
    }
  }

 private:
  IMPLEMENT_REFCOUNTING(BarcCefApp);
};

CefRefPtr<BarcCefApp> g_cef_app;

// ---------------------------------------------------------------------------
// Per-tab CefClient and browser handle
// ---------------------------------------------------------------------------

class BarcBrowserClient;

struct BarcBrowserRecord {
  CefRefPtr<BarcBrowserClient> client;
  CefRefPtr<CefBrowser> browser;
  NSView* __weak parent_view = nil;
  NSView* __weak cef_view = nil;

  BarcCefBrowserCallbacks callbacks{};
  void* user_data = nullptr;
  bool callbacks_detached = false;
  bool closing = false;
  bool closed = false;
  bool visible = true;
  bool has_pending_url = false;
  std::string pending_url;
  double desired_width = 800.0;
  double desired_height = 600.0;

  std::string current_url;
  std::string current_title;
  bool is_loading = false;
  bool can_go_back = false;
  bool can_go_forward = false;

  void NotifyStateChange() {
    if (callbacks_detached || !callbacks.on_state_change) {
      return;
    }
    const char* url_c = current_url.empty() ? nullptr : current_url.c_str();
    const char* title_c = current_title.empty() ? nullptr : current_title.c_str();
    callbacks.on_state_change(user_data,
                              url_c,
                              title_c,
                              is_loading ? 1 : 0,
                              can_go_back ? 1 : 0,
                              can_go_forward ? 1 : 0);
  }
};

class BarcBrowserClient final : public CefClient,
                                public CefLifeSpanHandler,
                                public CefLoadHandler,
                                public CefDisplayHandler,
                                public CefRequestHandler,
                                public CefKeyboardHandler {
 public:
  explicit BarcBrowserClient(BarcBrowserRecord* record) : record_(record) {}

  void DetachRecord() { record_ = nullptr; }

  CefRefPtr<CefLifeSpanHandler> GetLifeSpanHandler() override { return this; }
  CefRefPtr<CefLoadHandler> GetLoadHandler() override { return this; }
  CefRefPtr<CefDisplayHandler> GetDisplayHandler() override { return this; }
  CefRefPtr<CefRequestHandler> GetRequestHandler() override { return this; }
  CefRefPtr<CefKeyboardHandler> GetKeyboardHandler() override { return this; }

  // -- CefLifeSpanHandler --

  void OnAfterCreated(CefRefPtr<CefBrowser> browser) override {
    g_active_browsers.fetch_add(1, std::memory_order_acq_rel);
    if (!record_) {
      browser->GetHost()->CloseBrowser(true);
      return;
    }

    record_->browser = browser;
    NSView* cefView = CAST_CEF_WINDOW_HANDLE_TO_NSVIEW(browser->GetHost()->GetWindowHandle());
    record_->cef_view = cefView;

    if (cefView) {
      cefView.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
      NSView* parent = record_->parent_view;
      if (parent) {
        NSRect bounds = parent.bounds;
        if (bounds.size.width > 0 && bounds.size.height > 0) {
          cefView.frame = bounds;
        } else {
          cefView.frame = NSMakeRect(0, 0,
                                     std::max<double>(record_->desired_width, kMinBrowserDimension),
                                     std::max<double>(record_->desired_height, kMinBrowserDimension));
        }
      }
      cefView.hidden = !record_->visible;
    }

    if (!record_->visible) {
      browser->GetHost()->WasHidden(true);
    }

    if (record_->closing) {
      browser->GetHost()->CloseBrowser(true);
      return;
    }

    if (record_->has_pending_url && !record_->pending_url.empty()) {
      std::string urlToLoad = record_->pending_url;
      record_->has_pending_url = false;
      record_->pending_url.clear();
      if (auto frame = browser->GetMainFrame()) {
        frame->LoadURL(urlToLoad);
      }
    }

    if (!record_->callbacks_detached && record_->callbacks.on_created) {
      record_->callbacks.on_created(record_->user_data, (__bridge void*)cefView);
    }
  }

  bool OnBeforePopup(CefRefPtr<CefBrowser> browser,
                     CefRefPtr<CefFrame> frame,
                     int popup_id,
                     const CefString& target_url,
                     const CefString& target_frame_name,
                     WindowOpenDisposition target_disposition,
                     bool user_gesture,
                     const CefPopupFeatures& popupFeatures,
                     CefWindowInfo& windowInfo,
                     CefRefPtr<CefClient>& client,
                     CefBrowserSettings& settings,
                     CefRefPtr<CefDictionaryValue>& extra_info,
                     bool* no_javascript_access) override {
    // Never let an unmanaged native CEF window escape Barc's tab model.
    // Dispatch asynchronously on the next main-queue turn so Chromium finishes
    // cancelling the popup cleanly before the opener navigates.
    std::string url = target_url.ToString();
    if (!url.empty()) {
      CefRefPtr<BarcBrowserClient> selfRef(this);
      CefRefPtr<CefBrowser> browserRef(browser);
      dispatch_async(dispatch_get_main_queue(), ^{
        if (selfRef->record_ && !selfRef->record_->closing &&
            !selfRef->record_->callbacks_detached &&
            selfRef->record_->callbacks.on_open_url) {
          selfRef->record_->callbacks.on_open_url(selfRef->record_->user_data, url.c_str());
        } else if (browserRef && browserRef->IsValid()) {
          if (auto mainFrame = browserRef->GetMainFrame()) {
            mainFrame->LoadURL(url);
          }
        }
      });
    }
    return true;  // Cancel standalone popup creation.
  }

  bool DoClose(CefRefPtr<CefBrowser> browser) override {
    // CRITICAL on macOS Alloy windowed mode:
    // Returning false from DoClose causes CEF to send performClose: to Barc's
    // shared NSWindow (closing the entire browser window for a single tab).
    // Instead, clear firstResponder if it belongs to this tab, detach CEF's
    // child NSView inside an @autoreleasepool so CefBrowserHostView deallocates
    // immediately (which invokes WindowDestroyed -> OnBeforeClose), and return
    // true so Barc's host NSWindow remains untouched.
    @autoreleasepool {
      NSView* cefView = CAST_CEF_WINDOW_HANDLE_TO_NSVIEW(browser->GetHost()->GetWindowHandle());
      if (cefView) {
        NSWindow* hostWin = cefView.window;
        if (hostWin) {
          NSResponder* fr = hostWin.firstResponder;
          if ([fr isKindOfClass:[NSView class]] &&
              [(NSView*)fr isDescendantOf:cefView]) {
            [hostWin makeFirstResponder:nil];
          }
        }
        [cefView removeFromSuperview];
      }
    }
    if (record_) {
      record_->cef_view = nil;
    }
    return true;
  }

  void OnBeforeClose(CefRefPtr<CefBrowser> browser) override {
    int32_t remaining = g_active_browsers.fetch_sub(1, std::memory_order_acq_rel) - 1;
    if (remaining < 0) {
      g_active_browsers.store(0, std::memory_order_release);
    }

    if (record_) {
      record_->browser = nullptr;
      record_->cef_view = nil;
      record_->closed = true;
      if (!record_->callbacks_detached && record_->callbacks.on_closed) {
        record_->callbacks.on_closed(record_->user_data);
      }
    }
  }

  // -- CefLoadHandler --

  void OnLoadingStateChange(CefRefPtr<CefBrowser> browser,
                            bool isLoading,
                            bool canGoBack,
                            bool canGoForward) override {
    if (!record_ || record_->closing) {
      return;
    }
    record_->is_loading = isLoading;
    record_->can_go_back = canGoBack;
    record_->can_go_forward = canGoForward;
    if (auto frame = browser->GetMainFrame()) {
      std::string url = frame->GetURL().ToString();
      if (!url.empty()) {
        record_->current_url = url;
      }
    }
    record_->NotifyStateChange();
  }

  void OnLoadError(CefRefPtr<CefBrowser> browser,
                   CefRefPtr<CefFrame> frame,
                   ErrorCode errorCode,
                   const CefString& errorText,
                   const CefString& failedUrl) override {
    if (!record_ || record_->closing || !frame || !frame->IsMain()) {
      return;
    }
    if (errorCode == ERR_ABORTED) {
      return;
    }
    if (!record_->callbacks_detached && record_->callbacks.on_load_error) {
      std::string errText = errorText.ToString();
      std::string urlStr = failedUrl.ToString();
      record_->callbacks.on_load_error(record_->user_data,
                                       static_cast<int32_t>(errorCode),
                                       errText.c_str(),
                                       urlStr.c_str());
    }
  }

  // -- CefDisplayHandler --

  void OnAddressChange(CefRefPtr<CefBrowser> browser,
                       CefRefPtr<CefFrame> frame,
                       const CefString& url) override {
    if (!record_ || record_->closing || !frame || !frame->IsMain()) {
      return;
    }
    record_->current_url = url.ToString();
    record_->NotifyStateChange();
  }

  void OnTitleChange(CefRefPtr<CefBrowser> browser, const CefString& title) override {
    if (!record_ || record_->closing) {
      return;
    }
    record_->current_title = title.ToString();
    record_->NotifyStateChange();
  }

  bool OnConsoleMessage(CefRefPtr<CefBrowser> browser,
                        cef_log_severity_t level,
                        const CefString& message,
                        const CefString& source,
                        int line) override {
    if (record_ && !record_->callbacks_detached && record_->callbacks.on_console_message) {
      std::string msg = message.ToString();
      record_->callbacks.on_console_message(record_->user_data,
                                            static_cast<int32_t>(level),
                                            msg.c_str());
    }
    return false;
  }

  // -- CefRequestHandler --

  bool OnBeforeBrowse(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame,
                      CefRefPtr<CefRequest> request, bool user_gesture,
                      bool is_redirect) override {
    if (!frame->IsMain()) return false;
    if (!record_ || record_->closing || record_->callbacks_detached ||
        !record_->callbacks.allow_navigation) return true;
    return !record_->callbacks.allow_navigation(record_->user_data,
                                                request->GetURL().ToString().c_str());
  }

  bool OnOpenURLFromTab(CefRefPtr<CefBrowser> browser,
                        CefRefPtr<CefFrame> frame,
                        const CefString& target_url,
                        WindowOpenDisposition target_disposition,
                        bool user_gesture) override {
    if (target_disposition == CEF_WOD_CURRENT_TAB) {
      return false;
    }
    std::string url = target_url.ToString();
    if (!url.empty()) {
      CefRefPtr<BarcBrowserClient> selfRef(this);
      CefRefPtr<CefBrowser> browserRef(browser);
      dispatch_async(dispatch_get_main_queue(), ^{
        if (selfRef->record_ && !selfRef->record_->closing &&
            !selfRef->record_->callbacks_detached &&
            selfRef->record_->callbacks.on_open_url) {
          selfRef->record_->callbacks.on_open_url(selfRef->record_->user_data, url.c_str());
        } else if (browserRef && browserRef->IsValid()) {
          if (auto mainFrame = browserRef->GetMainFrame()) {
            mainFrame->LoadURL(url);
          }
        }
      });
      return true;
    }
    return false;
  }

  // -- CefKeyboardHandler --

  bool OnKeyEvent(CefRefPtr<CefBrowser> browser,
                  const CefKeyEvent& event,
                  CefEventHandle os_event) override {
    if (event.type != KEYEVENT_RAWKEYDOWN) {
      return false;
    }
    const bool isCommandOnly =
        (event.modifiers & EVENTFLAG_COMMAND_DOWN) != 0 &&
        (event.modifiers & EVENTFLAG_CONTROL_DOWN) == 0 &&
        (event.modifiers & EVENTFLAG_ALT_DOWN) == 0;
    if (!isCommandOnly) {
      return false;
    }

    // Let Barc's main menu handle application/Edit shortcuts first.
    NSEvent* nsEvent = CAST_CEF_EVENT_HANDLE_TO_NSEVENT(os_event);
    if (nsEvent && [NSApp mainMenu] && [[NSApp mainMenu] performKeyEquivalent:nsEvent]) {
      return true;
    }

    // Fallback for standard edit shortcuts when hosted without an Edit menu.
    if (auto frame = browser->GetFocusedFrame()) {
      const bool hasShift = (event.modifiers & EVENTFLAG_SHIFT_DOWN) != 0;
      switch (event.windows_key_code) {
        case 'C':
          if (!hasShift) { frame->Copy(); return true; }
          break;
        case 'V':
          if (!hasShift) { frame->Paste(); return true; }
          break;
        case 'X':
          if (!hasShift) { frame->Cut(); return true; }
          break;
        case 'A':
          if (!hasShift) { frame->SelectAll(); return true; }
          break;
        case 'Z':
          if (hasShift) { frame->Redo(); } else { frame->Undo(); }
          return true;
        default:
          break;
      }
    }
    return false;
  }

 private:
  BarcBrowserRecord* record_;
  IMPLEMENT_REFCOUNTING(BarcBrowserClient);
};

}  // namespace

// ---------------------------------------------------------------------------
// Exported C ABI
// ---------------------------------------------------------------------------

extern "C" {

BARC_CEF_EXPORT uint32_t barc_cef_api_version(void) {
  return BARC_CEF_BRIDGE_API_VERSION;
}

BARC_CEF_EXPORT int32_t barc_cef_initialize(const BarcCefInitConfig* config,
                                            char* error_buf,
                                            size_t error_buf_len) {
  if (!config || config->struct_size < sizeof(BarcCefInitConfig)) {
    WriteError(error_buf, error_buf_len, "Invalid BarcCefInitConfig struct size.");
    return 0;
  }

  std::lock_guard<std::mutex> lock(g_state_mutex);
  if (g_cef_initialized) {
    return 1;
  }

  if (!config->framework_dir_path || config->framework_dir_path[0] == '\0') {
    WriteError(error_buf, error_buf_len, "framework_dir_path is required.");
    return 0;
  }

  std::string frameworkDir(config->framework_dir_path);
  std::string frameworkBinary = frameworkDir + "/Chromium Embedded Framework";

  if (!g_library_loaded) {
    if (!cef_load_library(frameworkBinary.c_str())) {
      WriteError(error_buf, error_buf_len,
                 "cef_load_library failed for: " + frameworkBinary);
      return 0;
    }
    g_library_loaded = true;
  }

  EnsureNSApplicationConformsToCefAppProtocol();

  // Prepare an isolated ephemeral per-process root_cache_path so CEF never
  // touches ~/Library/Application Support/CEF or any personal profile, and
  // never collides on Chromium's process singleton lock.
  std::string rootCache;
  bool ownsCache = false;
  if (config->root_cache_path && config->root_cache_path[0] != '\0') {
    rootCache = config->root_cache_path;
  } else {
    NSString* tempDir = NSTemporaryDirectory();
    NSString* unique = [NSString stringWithFormat:@"Barc-CEF-%d-%@",
                                                  getpid(),
                                                  [[NSUUID UUID] UUIDString]];
    NSString* fullPath = [tempDir stringByAppendingPathComponent:unique];
    NSError* dirErr = nil;
    [[NSFileManager defaultManager]
              createDirectoryAtPath:fullPath
        withIntermediateDirectories:YES
                         attributes:@{NSFilePosixPermissions : @(0700)}
                              error:&dirErr];
    if (dirErr) {
      WriteError(error_buf, error_buf_len,
                 std::string("Failed to create ephemeral root cache dir: ") +
                     [[dirErr localizedDescription] UTF8String]);
      return 0;
    }
    rootCache = [fullPath fileSystemRepresentation];
    ownsCache = true;
  }

  CefSettings settings;
  settings.no_sandbox = 0;  // Sandbox MUST remain enabled.
  settings.windowless_rendering_enabled = 0;  // Native NSView rendering only.
  settings.external_message_pump = 1;
  settings.multi_threaded_message_loop = 0;
  settings.persist_session_cookies = 0;
  settings.disable_signal_handlers = 1;
  settings.log_severity = LOGSEVERITY_WARNING;

  CefString(&settings.framework_dir_path) = frameworkDir;
  CefString(&settings.root_cache_path) = rootCache;
  // Leave settings.cache_path empty so even global context is in-memory/incognito.
  if (config->main_bundle_path && config->main_bundle_path[0] != '\0') {
    CefString(&settings.main_bundle_path) = config->main_bundle_path;
  }
  if (config->browser_subprocess_path && config->browser_subprocess_path[0] != '\0') {
    CefString(&settings.browser_subprocess_path) = config->browser_subprocess_path;
  }
  if (config->locale && config->locale[0] != '\0') {
    CefString(&settings.locale) = config->locale;
  }
  if (config->user_agent && config->user_agent[0] != '\0') {
    CefString(&settings.user_agent) = config->user_agent;
  }

  // Write CEF debug log inside our isolated ephemeral directory rather than ~/Library/Logs.
  std::string logFile = rootCache + "/cef-debug.log";
  CefString(&settings.log_file) = logFile;

  g_message_pump = [[BarcCefMessagePump alloc] init];
  g_cef_app = new BarcCefApp();

  // Pass minimal argv to CefInitialize so Barc's own CLI flags never confuse Chromium.
  const char* procPath = [[[[NSProcessInfo processInfo] arguments] firstObject] fileSystemRepresentation];
  char* fakeArgv[2] = { const_cast<char*>(procPath ? procPath : "Barc"), nullptr };
  CefMainArgs main_args(1, fakeArgv);

  if (!CefInitialize(main_args, settings, g_cef_app.get(), nullptr)) {
    int exitCode = CefGetExitCode();
    [g_message_pump stop];
    g_message_pump = nil;
    g_cef_app = nullptr;
    if (ownsCache) {
      [[NSFileManager defaultManager]
          removeItemAtPath:[NSString stringWithUTF8String:rootCache.c_str()]
                     error:nil];
    }
    WriteError(error_buf, error_buf_len,
               "CefInitialize failed (exit code " + std::to_string(exitCode) + ").");
    return 0;
  }

  g_root_cache_path = rootCache;
  g_owns_root_cache_path = ownsCache;
  g_cef_initialized = true;
  [g_message_pump scheduleWorkWithDelayMs:0];
  return 1;
}

BARC_CEF_EXPORT int32_t barc_cef_is_initialized(void) {
  std::lock_guard<std::mutex> lock(g_state_mutex);
  return g_cef_initialized ? 1 : 0;
}

BARC_CEF_EXPORT void barc_cef_do_message_loop_work(void) {
  if (!barc_cef_is_initialized()) {
    return;
  }
  @autoreleasepool {
    CefDoMessageLoopWork();
  }
}

BARC_CEF_EXPORT int32_t barc_cef_active_browser_count(void) {
  return g_active_browsers.load(std::memory_order_acquire);
}

BARC_CEF_EXPORT void barc_cef_shutdown(void) {
  std::set<BarcBrowserRecord*> recordsToClose;
  {
    std::lock_guard<std::mutex> lock(g_state_mutex);
    if (!g_cef_initialized) {
      return;
    }
    recordsToClose = g_live_records;
  }

  for (BarcBrowserRecord* record : recordsToClose) {
    barc_cef_browser_close(record);
  }

  // Pump CEF until all browsers fire OnBeforeClose (bounded wait).
  NSDate* deadline = [NSDate dateWithTimeIntervalSinceNow:2.5];
  while (g_active_browsers.load(std::memory_order_acquire) > 0 &&
         [deadline timeIntervalSinceNow] > 0) {
    @autoreleasepool {
      CefDoMessageLoopWork();
      [[NSRunLoop mainRunLoop]
             runMode:NSDefaultRunLoopMode
          beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
    }
  }

  if (g_message_pump) {
    [g_message_pump stop];
    g_message_pump = nil;
  }

  // Final pump pass before CefShutdown.
  for (int i = 0; i < 4; ++i) {
    @autoreleasepool {
      CefDoMessageLoopWork();
    }
  }

  CefShutdown();

  std::string cacheToRemove;
  bool shouldRemoveCache = false;
  {
    std::lock_guard<std::mutex> lock(g_state_mutex);
    for (BarcBrowserRecord* record : g_live_records) {
      if (record->client) {
        record->client->DetachRecord();
        record->client = nullptr;
      }
      record->browser = nullptr;
    }
    g_live_records.clear();
    g_cef_app = nullptr;
    g_cef_initialized = false;
    cacheToRemove = g_root_cache_path;
    shouldRemoveCache = g_owns_root_cache_path;
    g_root_cache_path.clear();
    g_owns_root_cache_path = false;
    if (g_library_loaded) {
      cef_unload_library();
      g_library_loaded = false;
    }
  }

  if (shouldRemoveCache && !cacheToRemove.empty()) {
    [[NSFileManager defaultManager]
        removeItemAtPath:[NSString stringWithUTF8String:cacheToRemove.c_str()]
                   error:nil];
  }
}

BARC_CEF_EXPORT void* barc_cef_browser_create(void* parent_nsview,
                                              double width,
                                              double height,
                                              const char* initial_url,
                                              const BarcCefBrowserCallbacks* callbacks,
                                              void* user_data) {
  if (!barc_cef_is_initialized() || !parent_nsview) {
    return nullptr;
  }

  NSView* parentView = (__bridge NSView*)parent_nsview;
  int w = std::max(kMinBrowserDimension, static_cast<int>(std::lround(width)));
  int h = std::max(kMinBrowserDimension, static_cast<int>(std::lround(height)));

  auto* record = new BarcBrowserRecord();
  record->parent_view = parentView;
  record->desired_width = w;
  record->desired_height = h;
  record->user_data = user_data;
  if (callbacks && callbacks->struct_size >= sizeof(BarcCefBrowserCallbacks)) {
    record->callbacks = *callbacks;
  }
  record->client = new BarcBrowserClient(record);

  {
    std::lock_guard<std::mutex> lock(g_state_mutex);
    g_live_records.insert(record);
  }

  // Create a dedicated isolated ephemeral (in-memory) CefRequestContext per tab.
  CefRequestContextSettings rcSettings;
  rcSettings.persist_session_cookies = 0;
  // Empty rcSettings.cache_path => in-memory incognito context isolated to this tab.
  CefRefPtr<CefRequestContext> requestContext =
      CefRequestContext::CreateContext(rcSettings, new BarcIsolatedRequestContextHandler());

  CefWindowInfo windowInfo;
  windowInfo.SetAsChild(CAST_NSVIEW_TO_CEF_WINDOW_HANDLE(parentView), CefRect(0, 0, w, h));
  windowInfo.runtime_style = CEF_RUNTIME_STYLE_ALLOY;
  windowInfo.windowless_rendering_enabled = 0;

  CefBrowserSettings browserSettings;
  browserSettings.background_color = CefColorSetARGB(0xFF, 0xFF, 0xFF, 0xFF);

  std::string urlStr = (initial_url && initial_url[0] != '\0') ? initial_url : "about:blank";
  record->current_url = urlStr;

  bool created = CefBrowserHost::CreateBrowser(
      windowInfo,
      record->client,
      urlStr,
      browserSettings,
      nullptr,
      requestContext);

  if (!created) {
    {
      std::lock_guard<std::mutex> lock(g_state_mutex);
      g_live_records.erase(record);
    }
    record->client->DetachRecord();
    record->client = nullptr;
    delete record;
    return nullptr;
  }

  if (g_message_pump) {
    [g_message_pump scheduleWorkWithDelayMs:0];
  }

  return record;
}

BARC_CEF_EXPORT void barc_cef_browser_navigate(void* handle, const char* url) {
  if (!handle || !url || url[0] == '\0') {
    return;
  }
  auto* record = static_cast<BarcBrowserRecord*>(handle);
  if (record->closing) {
    return;
  }
  if (record->browser) {
    if (auto frame = record->browser->GetMainFrame()) {
      frame->LoadURL(url);
    }
  } else {
    record->pending_url = url;
    record->has_pending_url = true;
  }
}

BARC_CEF_EXPORT void barc_cef_browser_go_back(void* handle) {
  if (!handle) return;
  auto* record = static_cast<BarcBrowserRecord*>(handle);
  if (!record->closing && record->browser && record->browser->CanGoBack()) {
    record->browser->GoBack();
  }
}

BARC_CEF_EXPORT void barc_cef_browser_go_forward(void* handle) {
  if (!handle) return;
  auto* record = static_cast<BarcBrowserRecord*>(handle);
  if (!record->closing && record->browser && record->browser->CanGoForward()) {
    record->browser->GoForward();
  }
}

BARC_CEF_EXPORT void barc_cef_browser_reload(void* handle) {
  if (!handle) return;
  auto* record = static_cast<BarcBrowserRecord*>(handle);
  if (!record->closing && record->browser) {
    record->browser->Reload();
  }
}

BARC_CEF_EXPORT void barc_cef_browser_stop_loading(void* handle) {
  if (!handle) return;
  auto* record = static_cast<BarcBrowserRecord*>(handle);
  if (!record->closing && record->browser) {
    record->browser->StopLoad();
  }
}

BARC_CEF_EXPORT void barc_cef_browser_resize(void* handle, double width, double height) {
  if (!handle) return;
  auto* record = static_cast<BarcBrowserRecord*>(handle);
  if (record->closing) return;
  double w = std::max<double>(kMinBrowserDimension, width);
  double h = std::max<double>(kMinBrowserDimension, height);
  record->desired_width = w;
  record->desired_height = h;
  NSView* cefView = record->cef_view;
  if (cefView) {
    cefView.frame = NSMakeRect(0, 0, w, h);
  }
  if (record->browser) {
    record->browser->GetHost()->NotifyMoveOrResizeStarted();
  }
}

BARC_CEF_EXPORT void barc_cef_browser_set_visible(void* handle, int32_t visible) {
  if (!handle) return;
  auto* record = static_cast<BarcBrowserRecord*>(handle);
  if (record->closing) return;
  bool vis = visible != 0;
  record->visible = vis;
  NSView* cefView = record->cef_view;
  if (cefView) {
    cefView.hidden = !vis;
  }
  if (record->browser) {
    record->browser->GetHost()->WasHidden(!vis);
  }
}

BARC_CEF_EXPORT void barc_cef_browser_set_focus(void* handle, int32_t focused) {
  if (!handle) return;
  auto* record = static_cast<BarcBrowserRecord*>(handle);
  if (record->closing) return;
  bool foc = focused != 0;
  NSView* cefView = record->cef_view;
  if (foc && cefView && cefView.window) {
    [cefView.window makeFirstResponder:cefView];
  }
  if (record->browser) {
    record->browser->GetHost()->SetFocus(foc);
  }
}

BARC_CEF_EXPORT void* barc_cef_browser_get_nsview(void* handle) {
  if (!handle) return nullptr;
  auto* record = static_cast<BarcBrowserRecord*>(handle);
  if (record->closing) return nullptr;
  return (__bridge void*)record->cef_view;
}

BARC_CEF_EXPORT void barc_cef_browser_eval_js(void* handle, const char* script) {
  if (!handle || !script || script[0] == '\0') return;
  auto* record = static_cast<BarcBrowserRecord*>(handle);
  if (!record->closing && record->browser) {
    if (auto frame = record->browser->GetMainFrame()) {
      frame->ExecuteJavaScript(script, frame->GetURL(), 0);
    }
  }
}

BARC_CEF_EXPORT void barc_cef_browser_close(void* handle) {
  if (!handle) return;
  auto* record = static_cast<BarcBrowserRecord*>(handle);
  record->callbacks_detached = true;
  record->callbacks = {};
  record->user_data = nullptr;
  if (record->closing) {
    return;
  }
  record->closing = true;
  @autoreleasepool {
    if (record->browser) {
      record->browser->GetHost()->CloseBrowser(true);
      if (g_message_pump) {
        [g_message_pump scheduleWorkWithDelayMs:0];
      }
    }
  }
}

BARC_CEF_EXPORT void barc_cef_browser_destroy_handle(void* handle) {
  if (!handle) return;
  auto* record = static_cast<BarcBrowserRecord*>(handle);
  barc_cef_browser_close(record);
  {
    std::lock_guard<std::mutex> lock(g_state_mutex);
    g_live_records.erase(record);
  }
  if (record->client) {
    record->client->DetachRecord();
    record->client = nullptr;
  }
  record->browser = nullptr;
  delete record;
}

}  // extern "C"
