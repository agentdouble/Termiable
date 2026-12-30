#ifndef TERMIABLE_LINUX_NATIVE_H
#define TERMIABLE_LINUX_NATIVE_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef void (*tl_void_cb)(void *user_data);
typedef int  (*tl_bool_cb)(void *user_data);
typedef void (*tl_int_cb)(void *user_data, int value);
typedef void (*tl_text_cb)(void *user_data, const char *text);
typedef void (*tl_bytes_cb)(void *user_data, const uint8_t *bytes, int length, const char *error);
typedef void (*tl_draw_cb)(void *user_data, void *cr, int width, int height);
typedef void (*tl_resize_cb)(void *user_data, int width, int height);

typedef int  (*tl_key_cb)(void *user_data, uint32_t keyval, uint32_t keycode, uint32_t state, int is_release, const char *utf8);
typedef void (*tl_mouse_btn_cb)(void *user_data, int button, int n_press, double x, double y, uint32_t state, int is_release);
typedef void (*tl_mouse_move_cb)(void *user_data, double x, double y, uint32_t state);
typedef int  (*tl_scroll_cb)(void *user_data, double dx, double dy, uint32_t state);

typedef void (*tl_web_state_cb)(void *user_data, const char *uri, const char *title, int can_back, int can_fwd, int loading);
typedef void *(*tl_web_popup_cb)(void *user_data, const char *uri);
typedef void (*tl_web_dialog_cb)(void *user_data, void *dialog_handle, int dialog_type, const char *message, const char *default_text);
typedef void (*tl_web_nav_blocked_cb)(void *user_data, const char *blocked_origin, const char *blocked_uri);

/* 1. POSIX PTY & Foreground Process Inspection */
int  tl_pty_spawn(const char *executable, const char *const *argv, const char *const *envp,
                  const char *cwd, int cols, int rows, int xpixel, int ypixel,
                  int *out_pid, char *err_buf, int err_cap);
int  tl_pty_read(int master_fd, uint8_t *buf, int cap);
int  tl_pty_write(int master_fd, const uint8_t *buf, int len);
int  tl_pty_resize(int master_fd, int cols, int rows, int xpixel, int ypixel);
void tl_pty_close(int master_fd);
int  tl_pty_wait_nonblock(int pid, int *out_exit_code);
void tl_pty_terminate_tree(int root_pid, int master_fd);
int  tl_pty_foreground_cwd(int master_fd, int root_pid, char *out_buf, int cap);
int  tl_pty_foreground_info(int master_fd, int root_pid, char *json_buf, int cap);

/* 2. GTK4 Core, Main Loop & CSS */
int      tl_gtk_init(void);
void     tl_gtk_main_run(void);
void     tl_gtk_main_quit(void);
void     tl_gtk_dispatch(tl_void_cb cb, void *user_data);
uint32_t tl_gtk_timeout_add(uint32_t interval_ms, tl_bool_cb cb, void *user_data);
void     tl_gtk_source_remove(uint32_t source_id);
void     tl_gtk_apply_css(const char *css_utf8);
void     tl_gtk_set_prefer_dark(int prefer_dark);

/* 3. GTK4 Windows & Widgets */
void *tl_gtk_window_new(const char *title, int width, int height, int min_w, int min_h,
                        tl_bool_cb on_close_req, tl_int_cb on_active_changed, void *user_data);
void *tl_gtk_dialog_new(void *parent_window, const char *title, int width, int height, int modal,
                        tl_bool_cb on_close_req, void *user_data);
void  tl_gtk_window_set_title(void *window, const char *title);
void  tl_gtk_window_set_child(void *window, void *child);
void  tl_gtk_window_present(void *window);
void  tl_gtk_window_close(void *window);
void  tl_gtk_window_destroy(void *window);
int   tl_gtk_window_is_active(void *window);

void *tl_gtk_box_new(int vertical, int spacing);
void  tl_gtk_box_append(void *box, void *child);
void  tl_gtk_box_remove(void *box, void *child);
void  tl_gtk_box_clear(void *box);
void  tl_gtk_widget_retain(void *widget);
void  tl_gtk_widget_release(void *widget);
void  tl_gtk_widget_detach(void *widget);

void *tl_gtk_overlay_new(void);
void  tl_gtk_overlay_set_child(void *overlay, void *child);
void  tl_gtk_overlay_add_overlay(void *overlay, void *widget);

void *tl_gtk_paned_new(int vertical);
void  tl_gtk_paned_set_children(void *paned, void *start_child, void *end_child,
                                int resize_start, int shrink_start, int resize_end, int shrink_end);
void  tl_gtk_paned_set_position(void *paned, int position);
int   tl_gtk_paned_get_position(void *paned);
void  tl_gtk_paned_connect_position(void *paned, tl_int_cb on_pos, void *user_data);

void *tl_gtk_scrolled_new(int h_policy, int v_policy);
void  tl_gtk_scrolled_set_child(void *scrolled, void *child);
void  tl_gtk_scrolled_scroll_to_bottom(void *scrolled);
void  tl_gtk_scrolled_sync_vertical(void *scrolled_a, void *scrolled_b);
double tl_gtk_scrolled_get_vvalue(void *scrolled);
void   tl_gtk_scrolled_set_vvalue(void *scrolled, double value);

void *tl_gtk_label_new(const char *text, int selectable, int wrap, float xalign);
void  tl_gtk_label_set_text(void *label, const char *text);
void  tl_gtk_label_set_ellipsize(void *label, int mode);

void *tl_gtk_button_new(const char *label, tl_void_cb on_click, void *user_data);
void  tl_gtk_button_set_label(void *button, const char *label);
void  tl_gtk_button_set_child(void *button, void *child);

void *tl_gtk_check_new(const char *label, int active, tl_int_cb on_toggled, void *user_data);
int   tl_gtk_check_get_active(void *check);
void  tl_gtk_check_set_active(void *check, int active);

void *tl_gtk_entry_new(const char *text, const char *placeholder, tl_text_cb on_changed, tl_void_cb on_activate, void *user_data);
void  tl_gtk_entry_set_text(void *entry, const char *text);
const char *tl_gtk_entry_get_text(void *entry);

void *tl_gtk_dropdown_new(const char *const *items, int count, int selected, tl_int_cb on_changed, void *user_data);
void  tl_gtk_dropdown_set_items(void *dropdown, const char *const *items, int count, int selected);
int   tl_gtk_dropdown_get_selected(void *dropdown);
void  tl_gtk_dropdown_set_selected(void *dropdown, int selected);

void *tl_gtk_textview_new(int monospace, int editable, int wrap, tl_void_cb on_changed, void *user_data);
void  tl_gtk_textview_set_text(void *textview, const char *text);
char *tl_gtk_textview_get_text_alloc(void *textview);
void  tl_gtk_free(void *ptr);
void  tl_gtk_textview_insert_at_cursor(void *textview, const char *text);
int   tl_gtk_textview_get_cursor_offset(void *textview);
void  tl_gtk_textview_set_cursor_offset(void *textview, int char_offset);
void  tl_gtk_textview_apply_spans(void *textview, const int *start_chars, const int *end_chars,
                                  const uint32_t *fg_rgbs, const uint32_t *bg_rgbs,
                                  const uint32_t *style_flags, int count);

void *tl_gtk_picture_new_from_bytes(const uint8_t *bytes, int len, int width, int height);
void  tl_gtk_popover_menu_show(void *anchor_widget, double x, double y,
                               const char *const *labels, const int *enabled, int count,
                               tl_int_cb on_pick, void *user_data);

void  tl_gtk_widget_add_css_class(void *widget, const char *cls);
void  tl_gtk_widget_remove_css_class(void *widget, const char *cls);
void  tl_gtk_widget_set_tooltip(void *widget, const char *text);
void  tl_gtk_widget_set_visible(void *widget, int visible);
void  tl_gtk_widget_set_passive(void *widget, int passive);
void  tl_gtk_widget_set_sensitive(void *widget, int sensitive);
void  tl_gtk_widget_set_size_request(void *widget, int width, int height);
void  tl_gtk_widget_set_expand(void *widget, int hexpand, int vexpand);
void  tl_gtk_widget_set_margins(void *widget, int top, int bottom, int start, int end);
void  tl_gtk_widget_set_align(void *widget, int halign, int valign);
void  tl_gtk_widget_grab_focus(void *widget);
void  tl_gtk_widget_queue_draw(void *widget);
int   tl_gtk_widget_get_width(void *widget);
int   tl_gtk_widget_get_height(void *widget);
int   tl_gtk_widget_snapshot_png(void *widget, uint8_t **out_bytes, int *out_len);

/* 4. Custom DrawingArea, Cairo & Pango */
void *tl_gtk_canvas_new(tl_draw_cb on_draw, tl_resize_cb on_resize, void *user_data);
void  tl_cairo_fill_rect(void *cr, double x, double y, double w, double h, uint32_t rgb, double alpha);
void  tl_cairo_rounded_rect(void *cr, double x, double y, double w, double h, double radius,
                            uint32_t fill_rgb, double fill_alpha, uint32_t stroke_rgb, double stroke_alpha, double line_w);
void  tl_cairo_line(void *cr, double x1, double y1, double x2, double y2, uint32_t rgb, double alpha, double width);
void  tl_cairo_arc_ring(void *cr, double cx, double cy, double radius, double thickness,
                        double start_angle, double end_angle, uint32_t rgb, double alpha);
void  tl_cairo_wavy_underline(void *cr, double x, double y, double w, uint32_t rgb, double alpha);
void  tl_pango_measure_cell(const char *font_family, double font_size_pt, double *out_w, double *out_h);
void  tl_pango_draw_text(void *cr, const char *font_family, double font_size_pt,
                         double x, double y, const char *utf8, uint32_t rgb, double alpha, int bold, int italic);

/* 5. Input Controllers & Clipboard */
void  tl_gtk_attach_terminal_input(void *widget, tl_key_cb on_key, tl_text_cb on_im_commit,
                                   tl_mouse_btn_cb on_mouse_btn, tl_mouse_move_cb on_mouse_move,
                                   tl_scroll_cb on_scroll, tl_int_cb on_focus, void *user_data);
void  tl_gtk_attach_window_keys(void *window, tl_key_cb on_key, void *user_data);
void  tl_gtk_attach_mouse(void *widget, tl_mouse_btn_cb on_btn, tl_mouse_move_cb on_move,
                          tl_int_cb on_hover, void *user_data);

void  tl_gtk_clipboard_set_text(const char *text);
void  tl_gtk_clipboard_read_text(tl_text_cb cb, void *user_data);
void  tl_gtk_clipboard_read_image_png(tl_bytes_cb cb, void *user_data);

/* 6. WebKitGTK 6.0 Embedded Browser */
void *tl_web_session_create(const char *data_dir, const char *cache_dir, const char *cookie_db_path, const char *downloads_dir);
void *tl_web_view_create(void *network_session, void *related_webview,
                         tl_web_state_cb on_state, tl_web_popup_cb on_popup,
                         tl_void_cb on_close, tl_web_dialog_cb on_dialog,
                         tl_web_nav_blocked_cb on_nav_blocked, void *user_data);
void  tl_web_load_uri(void *webview, const char *uri);
void  tl_web_go_back(void *webview);
void  tl_web_go_forward(void *webview);
void  tl_web_reload(void *webview);
void  tl_web_stop(void *webview);
void  tl_web_set_locked_origin(void *webview, const char *allowed_origin);
void  tl_web_add_user_script(void *webview, const char *script, const char *world_name);
void  tl_web_eval_js(void *webview, const char *script, const char *world_name, tl_bytes_cb cb, void *user_data);
void  tl_web_call_async_js(void *webview, const char *body, const char *world_name, tl_bytes_cb cb, void *user_data);
void  tl_web_dialog_respond(void *dialog_handle, int accept, const char *prompt_text);
void  tl_web_screenshot_png(void *webview, tl_bytes_cb cb, void *user_data);
void  tl_web_cookies_export_json(void *network_session, tl_bytes_cb cb, void *user_data);
void  tl_web_cookies_import_json(void *network_session, const char *json_array, tl_void_cb on_done, void *user_data);

#ifdef __cplusplus
}
#endif

#endif
