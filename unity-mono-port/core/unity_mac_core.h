// Shared native core C ABI & helper declarations for libunitymac.dylib.
#ifndef UNITY_MAC_CORE_H
#define UNITY_MAC_CORE_H

#import <AppKit/AppKit.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define UMAC_EXPORT __attribute__((visibility("default")))

// Core lifecycle & Mono icall installation (Application::get_dataPath, 60fps cap, notch canvas, input/display monitors)
UMAC_EXPORT int32_t umac_init(void);

// Deterministic display frame-cap calculator (60Hz native VSync, 120/180/240Hz vSyncCount multiple, non-multiples 60fps)
UMAC_EXPORT void umac_calc_frame_cap(int32_t hz, int32_t limit, int32_t game_vsync, int32_t game_fps,
                                     int32_t *out_vsync, int32_t *out_fps);

// Window visibleFrame clamping & centering
UMAC_EXPORT void umac_clamp_window(int32_t center);

// Trackpad discrete scroll step filter & hotkey helpers
UMAC_EXPORT int32_t umac_is_lang_switch_keycode(uint16_t keycode);
UMAC_EXPORT int32_t umac_filter_trackpad_scroll(double dy, int32_t is_precise, int32_t phase, int32_t momentum_phase,
                                                double timestamp, double *io_accum, double *io_last_ts);
UMAC_EXPORT int32_t umac_has_ime_marked_text(void);
UMAC_EXPORT void umac_set_text_input_focused(int32_t focused);
UMAC_EXPORT int32_t umac_is_text_input_focused(void);
UMAC_EXPORT void umac_set_continuous_scroll_mode(int32_t enabled);
UMAC_EXPORT void umac_queue_text_edit_action(int32_t action);
UMAC_EXPORT int32_t umac_consume_text_edit_action(void);

// Hot save import notification & SIGTERM graceful exit
UMAC_EXPORT void umac_notify_saves_imported(int32_t flags);
UMAC_EXPORT int32_t umac_consume_imported_saves(void);
UMAC_EXPORT int32_t umac_poll_sigterm(void);
UMAC_EXPORT void umac_complete_sigterm_flush(void);

// POSIX atomic save file primitives (tmp -> write -> fsync -> close -> rename)
UMAC_EXPORT int32_t umac_atomic_write_file(const char *path, const uint8_t *data, int32_t len);
UMAC_EXPORT int32_t umac_atomic_rename_file(const char *src_path, const char *dst_path);
UMAC_EXPORT void umac_report_save_write_error(const char *file_name, int32_t err_code);

// Modal panel fullscreen guard & display/interrupt polling
UMAC_EXPORT void umac_prepare_for_modal_panel(void);
UMAC_EXPORT void umac_finish_modal_panel(void);
UMAC_EXPORT int32_t umac_poll_display_change(void);
UMAC_EXPORT void umac_poll_interrupt_state(int32_t *out_wake, int32_t *out_focus_gen, int32_t *out_app_active);

// GDI+ quality parameter parser helper
UMAC_EXPORT int32_t umac_gdiplus_quality_from(const uint8_t *params, int32_t fallback);

// Internal helpers available to optional profile native translation units linked into libunitymac.dylib
NSWindow *umac_game_window(void);
void umac_on_main(void (^block)(void));
BOOL umac_is_batch_mode(void);

#ifdef __cplusplus
}
#endif

#endif // UNITY_MAC_CORE_H
