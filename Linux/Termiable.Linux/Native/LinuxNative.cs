using System.Runtime.InteropServices;
using System.Text;

namespace Termiable.Linux.Native;

internal static unsafe class LinuxNative
{
    public const string Lib = "termiable_linux_native";

    static LinuxNative()
    {
        NativeLibrary.SetDllImportResolver(typeof(LinuxNative).Assembly, (name, assembly, searchPath) =>
        {
            if (name == Lib)
            {
                if (Environment.GetEnvironmentVariable("TERMIABLE_LINUX_NATIVE") is { Length: > 0 } envPath &&
                    NativeLibrary.TryLoad(envPath, out var envHandle))
                    return envHandle;
                var local = Path.Combine(AppContext.BaseDirectory, "libtermiable_linux_native.so");
                if (File.Exists(local) && NativeLibrary.TryLoad(local, out var localHandle))
                    return localHandle;
            }
            if (name == "MimpliTerminalNative")
            {
                if (Environment.GetEnvironmentVariable("MIMPLI_TERMINAL_LIBRARY") is { Length: > 0 } termEnv &&
                    NativeLibrary.TryLoad(termEnv, out var termHandle))
                    return termHandle;
                var localTerm = Path.Combine(AppContext.BaseDirectory, "libMimpliTerminalNative.so");
                if (File.Exists(localTerm) && NativeLibrary.TryLoad(localTerm, out var localTermHandle))
                    return localTermHandle;
            }
            return 0;
        });
    }

    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
    public delegate void VoidCb(nint userData);

    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
    public delegate int BoolCb(nint userData);

    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
    public delegate void IntCb(nint userData, int value);

    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
    public delegate void TextCb(nint userData, nint utf8Ptr);

    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
    public delegate void BytesCb(nint userData, byte* bytes, int length, nint errorUtf8Ptr);

    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
    public delegate void DrawCb(nint userData, nint cr, int width, int height);

    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
    public delegate void ResizeCb(nint userData, int width, int height);

    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
    public delegate int KeyCb(nint userData, uint keyval, uint keycode, uint state, int isRelease, nint utf8Ptr);

    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
    public delegate void MouseBtnCb(nint userData, int button, int nPress, double x, double y, uint state, int isRelease);

    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
    public delegate void MouseMoveCb(nint userData, double x, double y, uint state);

    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
    public delegate int ScrollCb(nint userData, double dx, double dy, uint state);

    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
    public delegate void WebStateCb(nint userData, nint uriPtr, nint titlePtr, int canBack, int canFwd, int loading);

    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
    public delegate nint WebPopupCb(nint userData, nint uriPtr);

    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
    public delegate void WebDialogCb(nint userData, nint dialogHandle, int dialogType, nint messagePtr, nint defaultTextPtr);

    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
    public delegate void WebNavBlockedCb(nint userData, nint blockedOriginPtr, nint blockedUriPtr);

    public static string PtrToUtf8(nint ptr) => ptr == 0 ? "" : Marshal.PtrToStringUTF8(ptr) ?? "";

    // 1. POSIX PTY
    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern int tl_pty_spawn(
        [MarshalAs(UnmanagedType.LPUTF8Str)] string executable,
        nint* argv,
        nint* envp,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string? cwd,
        int cols, int rows, int xpixel, int ypixel,
        out int outPid,
        byte* errBuf, int errCap);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern int tl_pty_read(int masterFd, byte* buf, int cap);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern int tl_pty_write(int masterFd, byte* buf, int len);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern int tl_pty_resize(int masterFd, int cols, int rows, int xpixel, int ypixel);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern void tl_pty_close(int masterFd);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern int tl_pty_wait_nonblock(int pid, out int outExitCode);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern void tl_pty_terminate_tree(int rootPid, int masterFd);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern int tl_pty_foreground_cwd(int masterFd, int rootPid, byte* outBuf, int cap);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern int tl_pty_foreground_info(int masterFd, int rootPid, byte* jsonBuf, int cap);

    // 2. GTK4 Core & Main Loop
    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern int tl_gtk_init();

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern void tl_gtk_main_run();

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern void tl_gtk_main_quit();

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern void tl_gtk_dispatch(VoidCb cb, nint userData);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern uint tl_gtk_timeout_add(uint intervalMs, BoolCb cb, nint userData);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern void tl_gtk_source_remove(uint sourceId);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern void tl_gtk_apply_css([MarshalAs(UnmanagedType.LPUTF8Str)] string css);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern void tl_gtk_set_prefer_dark(int preferDark);

    // 3. Windows & Widgets
    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern nint tl_gtk_window_new([MarshalAs(UnmanagedType.LPUTF8Str)] string title,
        int width, int height, int minW, int minH, BoolCb? onCloseReq, IntCb? onActiveChanged, nint userData);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern nint tl_gtk_dialog_new(nint parentWindow, [MarshalAs(UnmanagedType.LPUTF8Str)] string title,
        int width, int height, int modal, BoolCb? onCloseReq, nint userData);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern void tl_gtk_window_set_title(nint window, [MarshalAs(UnmanagedType.LPUTF8Str)] string title);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern void tl_gtk_window_set_child(nint window, nint child);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern void tl_gtk_window_present(nint window);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern void tl_gtk_window_close(nint window);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern void tl_gtk_window_destroy(nint window);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern int tl_gtk_window_is_active(nint window);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern nint tl_gtk_box_new(int vertical, int spacing);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern void tl_gtk_box_append(nint box, nint child);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern void tl_gtk_box_remove(nint box, nint child);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern void tl_gtk_box_clear(nint box);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern void tl_gtk_widget_retain(nint widget);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern void tl_gtk_widget_release(nint widget);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern void tl_gtk_widget_detach(nint widget);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern nint tl_gtk_overlay_new();

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern void tl_gtk_overlay_set_child(nint overlay, nint child);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern void tl_gtk_overlay_add_overlay(nint overlay, nint widget);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern nint tl_gtk_paned_new(int vertical);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern void tl_gtk_paned_set_children(nint paned, nint startChild, nint endChild,
        int resizeStart, int shrinkStart, int resizeEnd, int shrinkEnd);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern void tl_gtk_paned_set_position(nint paned, int position);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern int tl_gtk_paned_get_position(nint paned);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern void tl_gtk_paned_connect_position(nint paned, IntCb onPos, nint userData);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern nint tl_gtk_scrolled_new(int hPolicy, int vPolicy);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern void tl_gtk_scrolled_set_child(nint scrolled, nint child);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern void tl_gtk_scrolled_scroll_to_bottom(nint scrolled);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern void tl_gtk_scrolled_sync_vertical(nint scrolledA, nint scrolledB);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern double tl_gtk_scrolled_get_vvalue(nint scrolled);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern void tl_gtk_scrolled_set_vvalue(nint scrolled, double value);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern nint tl_gtk_label_new([MarshalAs(UnmanagedType.LPUTF8Str)] string text, int selectable, int wrap, float xalign);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern void tl_gtk_label_set_text(nint label, [MarshalAs(UnmanagedType.LPUTF8Str)] string text);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern void tl_gtk_label_set_ellipsize(nint label, int mode);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern nint tl_gtk_button_new([MarshalAs(UnmanagedType.LPUTF8Str)] string? label, VoidCb? onClick, nint userData);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern void tl_gtk_button_set_label(nint button, [MarshalAs(UnmanagedType.LPUTF8Str)] string label);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern void tl_gtk_button_set_child(nint button, nint child);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern nint tl_gtk_check_new([MarshalAs(UnmanagedType.LPUTF8Str)] string label, int active, IntCb? onToggled, nint userData);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern int tl_gtk_check_get_active(nint check);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern void tl_gtk_check_set_active(nint check, int active);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern nint tl_gtk_entry_new([MarshalAs(UnmanagedType.LPUTF8Str)] string? text,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string? placeholder, TextCb? onChanged, VoidCb? onActivate, nint userData);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern void tl_gtk_entry_set_text(nint entry, [MarshalAs(UnmanagedType.LPUTF8Str)] string text);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern nint tl_gtk_entry_get_text(nint entry);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern nint tl_gtk_dropdown_new(nint* items, int count, int selected, IntCb? onChanged, nint userData);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern void tl_gtk_dropdown_set_items(nint dropdown, nint* items, int count, int selected);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern int tl_gtk_dropdown_get_selected(nint dropdown);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern void tl_gtk_dropdown_set_selected(nint dropdown, int selected);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern nint tl_gtk_textview_new(int monospace, int editable, int wrap, VoidCb? onChanged, nint userData);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern void tl_gtk_textview_set_text(nint textview, [MarshalAs(UnmanagedType.LPUTF8Str)] string text);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern nint tl_gtk_textview_get_text_alloc(nint textview);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern void tl_gtk_free(nint ptr);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern void tl_gtk_textview_insert_at_cursor(nint textview, [MarshalAs(UnmanagedType.LPUTF8Str)] string text);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern int tl_gtk_textview_get_cursor_offset(nint textview);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern void tl_gtk_textview_set_cursor_offset(nint textview, int charOffset);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern void tl_gtk_textview_apply_spans(nint textview, int* startChars, int* endChars,
        uint* fgRgbs, uint* bgRgbs, uint* styleFlags, int count);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern nint tl_gtk_picture_new_from_bytes(byte* bytes, int len, int width, int height);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern void tl_gtk_popover_menu_show(nint anchorWidget, double x, double y,
        nint* labels, int* enabled, int count, IntCb onPick, nint userData);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern void tl_gtk_widget_add_css_class(nint widget, [MarshalAs(UnmanagedType.LPUTF8Str)] string cls);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern void tl_gtk_widget_remove_css_class(nint widget, [MarshalAs(UnmanagedType.LPUTF8Str)] string cls);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern void tl_gtk_widget_set_tooltip(nint widget, [MarshalAs(UnmanagedType.LPUTF8Str)] string? text);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern void tl_gtk_widget_set_visible(nint widget, int visible);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern void tl_gtk_widget_set_passive(nint widget, int passive);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern void tl_gtk_widget_set_sensitive(nint widget, int sensitive);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern void tl_gtk_widget_set_size_request(nint widget, int width, int height);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern void tl_gtk_widget_set_expand(nint widget, int hexpand, int vexpand);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern void tl_gtk_widget_set_margins(nint widget, int top, int bottom, int start, int end);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern void tl_gtk_widget_set_align(nint widget, int halign, int valign);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern void tl_gtk_widget_grab_focus(nint widget);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern void tl_gtk_widget_queue_draw(nint widget);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern int tl_gtk_widget_get_width(nint widget);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern int tl_gtk_widget_get_height(nint widget);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern int tl_gtk_widget_snapshot_png(nint widget, out nint outBytes, out int outLen);

    // 4. Cairo & Pango
    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern nint tl_gtk_canvas_new(DrawCb onDraw, ResizeCb? onResize, nint userData);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern void tl_cairo_fill_rect(nint cr, double x, double y, double w, double h, uint rgb, double alpha);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern void tl_cairo_rounded_rect(nint cr, double x, double y, double w, double h, double radius,
        uint fillRgb, double fillAlpha, uint strokeRgb, double strokeAlpha, double lineW);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern void tl_cairo_line(nint cr, double x1, double y1, double x2, double y2, uint rgb, double alpha, double width);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern void tl_cairo_arc_ring(nint cr, double cx, double cy, double radius, double thickness,
        double startAngle, double endAngle, uint rgb, double alpha);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern void tl_cairo_wavy_underline(nint cr, double x, double y, double w, uint rgb, double alpha);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern void tl_pango_measure_cell([MarshalAs(UnmanagedType.LPUTF8Str)] string fontFamily,
        double fontSizePt, out double outW, out double outH);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern void tl_pango_draw_text(nint cr, [MarshalAs(UnmanagedType.LPUTF8Str)] string fontFamily,
        double fontSizePt, double x, double y, [MarshalAs(UnmanagedType.LPUTF8Str)] string utf8,
        uint rgb, double alpha, int bold, int italic);

    // 5. Input & Clipboard
    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern void tl_gtk_attach_terminal_input(nint widget, KeyCb onKey, TextCb onImCommit,
        MouseBtnCb onMouseBtn, MouseMoveCb onMouseMove, ScrollCb onScroll, IntCb onFocus, nint userData);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern void tl_gtk_attach_window_keys(nint window, KeyCb onKey, nint userData);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern void tl_gtk_attach_mouse(nint widget, MouseBtnCb? onBtn, MouseMoveCb? onMove, IntCb? onHover, nint userData);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern void tl_gtk_clipboard_set_text([MarshalAs(UnmanagedType.LPUTF8Str)] string text);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern void tl_gtk_clipboard_read_text(TextCb cb, nint userData);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern void tl_gtk_clipboard_read_image_png(BytesCb cb, nint userData);

    // 6. WebKitGTK 6.0
    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern nint tl_web_session_create(
        [MarshalAs(UnmanagedType.LPUTF8Str)] string dataDir,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string cacheDir,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string cookieDbPath,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string downloadsDir);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern nint tl_web_view_create(
        nint networkSession, nint relatedWebview,
        WebStateCb onState, WebPopupCb onPopup, VoidCb onClose,
        WebDialogCb onDialog, WebNavBlockedCb onNavBlocked, nint userData);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern void tl_web_load_uri(nint webview, [MarshalAs(UnmanagedType.LPUTF8Str)] string uri);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern void tl_web_go_back(nint webview);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern void tl_web_go_forward(nint webview);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern void tl_web_reload(nint webview);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern void tl_web_stop(nint webview);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern void tl_web_set_locked_origin(nint webview, [MarshalAs(UnmanagedType.LPUTF8Str)] string? allowedOrigin);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern void tl_web_add_user_script(nint webview,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string script,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string? worldName);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern void tl_web_eval_js(nint webview,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string script,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string? worldName,
        BytesCb cb, nint userData);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern void tl_web_call_async_js(nint webview,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string body,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string? worldName,
        BytesCb cb, nint userData);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern void tl_web_dialog_respond(nint dialogHandle, int accept, [MarshalAs(UnmanagedType.LPUTF8Str)] string? promptText);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern void tl_web_screenshot_png(nint webview, BytesCb cb, nint userData);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern void tl_web_cookies_export_json(nint networkSession, BytesCb cb, nint userData);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    public static extern void tl_web_cookies_import_json(nint networkSession,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string recordsTsv, VoidCb onDone, nint userData);
}
