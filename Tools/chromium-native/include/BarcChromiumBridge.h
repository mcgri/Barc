#ifndef BARC_CHROMIUM_BRIDGE_H_
#define BARC_CHROMIUM_BRIDGE_H_

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#if defined(__GNUC__) || defined(__clang__)
#define BARC_CEF_EXPORT __attribute__((visibility("default")))
#else
#define BARC_CEF_EXPORT
#endif

#define BARC_CEF_BRIDGE_API_VERSION 2u

typedef struct BarcCefInitConfig {
  uint32_t struct_size;
  /// Absolute path to "Chromium Embedded Framework.framework" directory.
  const char* framework_dir_path;
  /// Absolute path to the host ".app" bundle (optional if empty).
  const char* main_bundle_path;
  /// Optional explicit helper executable path. Leave NULL/empty when using
  /// standard macOS Contents/Frameworks/<App> Helper*.app bundles so Chromium
  /// selects the specialized GPU/Renderer/Plugin/Alerts helpers automatically.
  const char* browser_subprocess_path;
  /// Isolated per-process temporary root cache directory (created if missing,
  /// cleaned up on shutdown). Must not point at any user profile directory.
  const char* root_cache_path;
  /// Optional locale (e.g. "en-US").
  const char* locale;
  /// Optional custom User-Agent override (NULL/empty uses Chromium default).
  const char* user_agent;
} BarcCefInitConfig;

typedef struct BarcCefBrowserCallbacks {
  uint32_t struct_size;
  /// Dispatched on main thread when URL, title, loading, or back/forward state changes.
  void (*on_state_change)(void* user_data,
                          const char* url,
                          const char* title,
                          int32_t is_loading,
                          int32_t can_go_back,
                          int32_t can_go_forward);
  /// Dispatched on main thread when main-frame navigation fails (excluding ERR_ABORTED).
  void (*on_load_error)(void* user_data,
                        int32_t error_code,
                        const char* error_text,
                        const char* failed_url);
  /// Dispatched on main thread when CEF has created and attached its native NSView.
  void (*on_created)(void* user_data, void* cef_nsview);
  /// Dispatched on main thread right before the underlying CefBrowser is destroyed.
  void (*on_closed)(void* user_data);
  /// Dispatched on main thread when a link/popup asks to open a URL in a new tab/window.
  void (*on_open_url)(void* user_data, const char* url);
  /// Dispatched on main thread when the page emits a console message.
  void (*on_console_message)(void* user_data, int32_t level, const char* message);
  int32_t (*allow_navigation)(void* user_data, const char* url);
} BarcCefBrowserCallbacks;

BARC_CEF_EXPORT uint32_t barc_cef_api_version(void);

/// Initializes CEF once per process using dynamic framework loading, macOS sandbox
/// enabled, windowed native NSView rendering, and external message pump integrated
/// with NSRunLoop. Returns 1 on success, 0 on failure (writes message to error_buf).
BARC_CEF_EXPORT int32_t barc_cef_initialize(const BarcCefInitConfig* config,
                                            char* error_buf,
                                            size_t error_buf_len);

BARC_CEF_EXPORT int32_t barc_cef_is_initialized(void);
BARC_CEF_EXPORT void barc_cef_do_message_loop_work(void);
BARC_CEF_EXPORT int32_t barc_cef_active_browser_count(void);
BARC_CEF_EXPORT void barc_cef_shutdown(void);

/// Creates a native embedded Chromium browser inside parent_nsview with its own
/// isolated ephemeral (in-memory) CefRequestContext.
BARC_CEF_EXPORT void* barc_cef_browser_create(void* parent_nsview,
                                              double width,
                                              double height,
                                              const char* initial_url,
                                              const BarcCefBrowserCallbacks* callbacks,
                                              void* user_data);

BARC_CEF_EXPORT void barc_cef_browser_navigate(void* handle, const char* url);
BARC_CEF_EXPORT void barc_cef_browser_go_back(void* handle);
BARC_CEF_EXPORT void barc_cef_browser_go_forward(void* handle);
BARC_CEF_EXPORT void barc_cef_browser_reload(void* handle);
BARC_CEF_EXPORT void barc_cef_browser_stop_loading(void* handle);
BARC_CEF_EXPORT void barc_cef_browser_resize(void* handle, double width, double height);
BARC_CEF_EXPORT void barc_cef_browser_set_visible(void* handle, int32_t visible);
BARC_CEF_EXPORT void barc_cef_browser_set_focus(void* handle, int32_t focused);
BARC_CEF_EXPORT void* barc_cef_browser_get_nsview(void* handle);
BARC_CEF_EXPORT void barc_cef_browser_eval_js(void* handle, const char* script);
BARC_CEF_EXPORT void barc_cef_browser_close(void* handle);
BARC_CEF_EXPORT void barc_cef_browser_destroy_handle(void* handle);

#ifdef __cplusplus
}
#endif

#endif  // BARC_CHROMIUM_BRIDGE_H_
