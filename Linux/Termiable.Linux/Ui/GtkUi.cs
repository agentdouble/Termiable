using System.Collections.Concurrent;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;
using Termiable.Core.Identity;
using Termiable.Linux.Native;

namespace Termiable.Linux.Ui;

public readonly record struct GtkTextStyleSpan(
    int StartUtf16,
    int EndUtf16,
    uint? ForegroundRgb = null,
    uint? BackgroundRgb = null,
    bool Bold = false,
    bool Italic = false,
    bool Strikethrough = false,
    bool Underline = false);

/// <summary>
/// High-level managed GTK4 UI toolkit &amp; Mistral Architectural CSS styling layer.
/// Retains callback delegates safely so GC never collects active native GTK handlers.
/// </summary>
internal static unsafe class GtkUi
{
    public const uint StyleHasFg = 1u;
    public const uint StyleHasBg = 2u;
    public const uint StyleBold = 4u;
    public const uint StyleItalic = 8u;
    public const uint StyleStrike = 16u;
    public const uint StyleUnderline = 32u;

    private static readonly ConcurrentQueue<Action> MainQueue = new();
    private static readonly LinuxNative.VoidCb PumpDelegate = _ => PumpQueue();
    private static readonly List<Delegate> PinnedDelegates = [];
    private static readonly Lock PinLock = new();

    private static long nextTicketId;
    private static readonly ConcurrentDictionary<nint, TaskCompletionSource<string>> ClipTextWaiters = new();
    private static readonly ConcurrentDictionary<nint, TaskCompletionSource<byte[]?>> ClipImageWaiters = new();
    private static readonly LinuxNative.TextCb SharedClipTextCb;
    private static readonly LinuxNative.BytesCb SharedClipImageCb;

    static GtkUi()
    {
        Pin(PumpDelegate);
        SharedClipTextCb = Pin<LinuxNative.TextCb>((ticket, ptr) =>
        {
            if (ClipTextWaiters.TryRemove(ticket, out var tcs))
                tcs.TrySetResult(LinuxNative.PtrToUtf8(ptr));
        });
        SharedClipImageCb = Pin<LinuxNative.BytesCb>((ticket, bytes, len, errPtr) =>
        {
            if (!ClipImageWaiters.TryRemove(ticket, out var tcs))
                return;
            if (errPtr != 0 || bytes == null || len <= 0)
                tcs.TrySetResult(null);
            else
                tcs.TrySetResult(new ReadOnlySpan<byte>(bytes, len).ToArray());
        });
    }

    public static T Pin<T>(T callback) where T : Delegate
    {
        lock (PinLock)
            PinnedDelegates.Add(callback);
        return callback;
    }

    public static void Dispatch(Action action)
    {
        MainQueue.Enqueue(action);
        LinuxNative.tl_gtk_dispatch(PumpDelegate, 0);
    }

    public static Task<T> InvokeAsync<T>(Func<T> func)
    {
        var tcs = new TaskCompletionSource<T>(TaskCreationOptions.RunContinuationsAsynchronously);
        Dispatch(() =>
        {
            try { tcs.TrySetResult(func()); }
            catch (Exception ex) { tcs.TrySetException(ex); }
        });
        return tcs.Task;
    }

    public static Task InvokeAsync(Action action)
    {
        var tcs = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        Dispatch(() =>
        {
            try { action(); tcs.TrySetResult(); }
            catch (Exception ex) { tcs.TrySetException(ex); }
        });
        return tcs.Task;
    }

    private static void PumpQueue()
    {
        while (MainQueue.TryDequeue(out var action))
        {
            try { action(); }
            catch (Exception ex) { Console.Error.WriteLine("[Termiable GTK] " + ex); }
        }
    }

    public static uint StartTimer(uint intervalMs, Func<bool> tick)
    {
        var cb = Pin<LinuxNative.BoolCb>(_ =>
        {
            try { return tick() ? 1 : 0; }
            catch { return 0; }
        });
        return LinuxNative.tl_gtk_timeout_add(intervalMs, cb, 0);
    }

    public static void StopTimer(ref uint timerId)
    {
        if (timerId != 0)
        {
            LinuxNative.tl_gtk_source_remove(timerId);
            timerId = 0;
        }
    }

    public static Task<string> ReadClipboardTextAsync()
    {
        var id = (nint)Interlocked.Increment(ref nextTicketId);
        var tcs = new TaskCompletionSource<string>(TaskCreationOptions.RunContinuationsAsynchronously);
        ClipTextWaiters[id] = tcs;
        LinuxNative.tl_gtk_clipboard_read_text(SharedClipTextCb, id);
        return tcs.Task;
    }

    public static Task<byte[]?> ReadClipboardPngAsync()
    {
        var id = (nint)Interlocked.Increment(ref nextTicketId);
        var tcs = new TaskCompletionSource<byte[]?>(TaskCreationOptions.RunContinuationsAsynchronously);
        ClipImageWaiters[id] = tcs;
        LinuxNative.tl_gtk_clipboard_read_image_png(SharedClipImageCb, id);
        return tcs.Task;
    }

    public static void ApplyMistralTheme(ThemePalette p)
    {
        LinuxNative.tl_gtk_set_prefer_dark(p.IsNight ? 1 : 0);
        var bgSidebar = WorkspaceTheme.Hex(p.Sidebar);
        var bgCanvas = WorkspaceTheme.Hex(p.Canvas);
        var bgSelected = WorkspaceTheme.Hex(p.Selected);
        var bgHover = WorkspaceTheme.Hex(p.Hover);
        var border = WorkspaceTheme.Hex(p.Border);
        var text = WorkspaceTheme.Hex(p.Text);
        var muted = WorkspaceTheme.Hex(p.Muted);
        var accent = WorkspaceTheme.Hex(p.Accent);
        var spark = WorkspaceTheme.Hex(p.Spark);
        var attention = WorkspaceTheme.Hex(p.Attention);
        var card = WorkspaceTheme.Hex(p.CardSurface);
        var input = WorkspaceTheme.Hex(p.InputSurface);
        var green = p.IsNight ? "#4ADE80" : "#15803D";
        var red = p.IsNight ? "#FF6B57" : "#DC2626";

        var sb = new StringBuilder(8192);
        sb.Append($$"""
            window, .tl-window {
                background-color: {{bgCanvas}};
                color: {{text}};
                font-family: "Inter", "Ubuntu", "Cantarell", sans-serif;
                font-size: 13px;
            }
            .tl-rail {
                background-color: {{bgSidebar}};
                border-right: 1px solid {{border}};
            }
            .tl-sidebar {
                background-color: {{bgSidebar}};
                border-right: 1px solid {{border}};
            }
            .tl-agents-panel {
                background-color: {{bgSidebar}};
                border-top: 1px solid {{border}};
            }
            .tl-canvas {
                background-color: {{bgCanvas}};
            }
            .tl-toolbar {
                background-color: {{bgSidebar}};
                border-bottom: 1px solid {{border}};
                padding: 5px 8px;
            }
            .tl-tabbar {
                background-color: {{bgSidebar}};
                border-bottom: 1px solid {{border}};
                padding: 3px 6px;
            }
            .tl-footer-bar {
                background-color: {{bgSidebar}};
                border-top: 1px solid {{border}};
                padding: 5px 8px;
            }
            .tl-card {
                background-color: {{card}};
                border: 1px solid {{border}};
                border-radius: 6px;
                padding: 8px 10px;
            }
            .tl-card-attention {
                background-color: {{card}};
                border: 1px solid {{attention}};
                border-radius: 6px;
                padding: 8px 10px;
            }
            .tl-quote {
                border-left: 3px solid {{accent}};
                padding-left: 10px;
            }
            .tl-table-cell {
                border: 1px solid {{border}};
                padding: 4px 8px;
                background-color: {{card}};
            }
            .tl-table-header {
                border: 1px solid {{border}};
                padding: 5px 8px;
                background-color: {{bgSelected}};
                font-weight: 700;
            }
            .tl-gutter {
                background-color: {{bgSidebar}};
                color: {{muted}};
                border-right: 1px solid {{border}};
            }
            .tl-muted {
                color: {{muted}};
            }
            .tl-small {
                font-size: 11px;
            }
            .tl-bold {
                font-weight: 600;
            }
            .tl-accent {
                color: {{accent}};
                font-weight: 600;
            }
            .tl-spark {
                color: {{spark}};
                font-weight: 700;
            }
            .tl-attention {
                color: {{attention}};
                font-weight: 600;
            }
            .tl-add {
                color: {{green}};
                font-weight: 600;
            }
            .tl-del {
                color: {{red}};
                font-weight: 600;
            }
            .tl-mono {
                font-family: "JetBrains Mono", "Ubuntu Mono", "DejaVu Sans Mono", monospace;
            }
            .tl-machine-badge {
                font-family: "JetBrains Mono", "Ubuntu Mono", monospace;
                font-size: 11px;
                font-weight: 700;
                letter-spacing: 1.1px;
                color: {{spark}};
            }
            .tl-section-title {
                color: {{muted}};
                font-family: "JetBrains Mono", "Ubuntu Mono", monospace;
                font-size: 11px;
                font-weight: 700;
                letter-spacing: 0.6px;
            }
            .tl-h1 {
                font-size: 19px;
                font-weight: 700;
                color: {{text}};
            }
            .tl-h2 {
                font-size: 15px;
                font-weight: 600;
                color: {{text}};
            }
            .tl-h3 {
                font-size: 13.5px;
                font-weight: 600;
                color: {{text}};
            }
            .tl-divider {
                background-color: {{border}};
                min-height: 1px;
                min-width: 1px;
            }
            button, .tl-btn {
                background-image: none;
                background-color: transparent;
                color: {{text}};
                border: 1px solid {{border}};
                border-radius: 6px;
                padding: 4px 9px;
                min-height: 24px;
                min-width: 20px;
                box-shadow: none;
            }
            button:hover, .tl-btn:hover {
                background-color: {{bgHover}};
            }
            button.tl-btn-flat {
                border-color: transparent;
                padding: 3px 7px;
            }
            button.tl-btn-flat:hover {
                background-color: {{bgHover}};
                border-color: transparent;
            }
            button.tl-rail-btn {
                border-color: transparent;
                border-radius: 7px;
                padding: 4px;
                min-width: 34px;
                min-height: 34px;
                font-weight: 700;
            }
            button.tl-rail-btn:hover {
                background-color: {{bgHover}};
            }
            button.tl-rail-btn-active {
                background-color: {{bgSelected}};
                border-color: {{spark}};
            }
            button.tl-btn-selected, .tl-row-selected {
                background-color: {{bgSelected}};
                border-color: {{spark}};
            }
            .tl-sidebar-row {
                border-radius: 5px;
                padding: 2px 4px;
            }
            .tl-sidebar-row:hover {
                background-color: {{bgHover}};
            }
            .tl-sidebar-row-selected {
                background-color: {{bgSelected}};
            }
            button.tl-tab {
                border-color: transparent;
                border-radius: 5px;
                padding: 3px 8px;
                min-height: 24px;
            }
            button.tl-tab-active {
                background-color: {{bgSelected}};
                border-color: {{border}};
                font-weight: 600;
            }
            button.tl-btn-primary {
                background-color: {{accent}};
                color: #101013;
                border-color: {{accent}};
                font-weight: 600;
            }
            button.tl-btn-primary:hover {
                background-color: {{spark}};
                border-color: {{spark}};
                color: #FFFFFF;
            }
            button.tl-btn-danger {
                border-color: {{attention}};
                color: {{attention}};
            }
            entry, textview, .tl-input {
                background-color: {{input}};
                color: {{text}};
                border: 1px solid {{border}};
                border-radius: 6px;
                caret-color: {{spark}};
            }
            textview text {
                background-color: {{input}};
                color: {{text}};
            }
            textview.tl-md-text, textview.tl-md-text text {
                background-color: transparent;
                border-color: transparent;
            }
            entry:focus, textview:focus {
                border-color: {{spark}};
            }
            popover contents, .tl-menu-box {
                background-color: {{bgSidebar}};
                color: {{text}};
                border: 1px solid {{border}};
                border-radius: 6px;
                padding: 4px;
            }
            button.tl-menu-item {
                border-color: transparent;
                border-radius: 4px;
                padding: 5px 10px;
            }
            button.tl-menu-item:hover {
                background-color: {{bgSelected}};
            }
            paned > separator {
                background-color: {{border}};
                min-width: 1px;
                min-height: 1px;
            }
            separator {
                background-color: {{border}};
                min-height: 1px;
                min-width: 1px;
            }
            .tl-pill {
                background-color: {{bgSelected}};
                border-radius: 4px;
                padding: 1px 6px;
                font-size: 11px;
            }
            .tl-pill-live {
                background-color: {{accent}};
                color: #101013;
                border-radius: 4px;
                padding: 1px 6px;
                font-size: 11px;
                font-weight: 700;
            }
            .tl-bubble-user {
                background-color: {{bgSelected}};
                border: 1px solid {{border}};
                border-radius: 8px;
                padding: 8px 12px;
            }
            .tl-code-block {
                background-color: {{input}};
                border: 1px solid {{border}};
                border-radius: 6px;
                padding: 6px;
            }
            button.tl-cto-rail-btn {
                border-color: transparent;
                border-radius: 7px;
                padding: 4px;
                min-width: 34px;
                min-height: 34px;
                font-family: "JetBrains Mono", "Ubuntu Mono", monospace;
                font-size: 11px;
                font-weight: 700;
                color: {{muted}};
            }
            button.tl-cto-rail-btn:hover {
                background-color: {{bgHover}};
                color: {{text}};
            }
            button.tl-cto-rail-btn-active {
                background-color: {{bgSelected}};
                border-color: {{spark}};
                color: {{spark}};
            }
            .tl-cto-workers-strip {
                background-color: {{bgSidebar}};
                border-bottom: 1px solid {{border}};
                padding: 6px 12px;
            }
            .tl-worker-card {
                background-color: {{card}};
                border: 1px solid {{border}};
                border-radius: 9px;
                padding: 6px 8px;
                min-width: 248px;
            }
            .tl-worker-card:hover {
                background-color: {{bgHover}};
            }
            .tl-worker-card-error {
                border-color: {{attention}};
            }
            .tl-worker-bar {
                min-width: 3px;
                border-radius: 2px;
                background-color: {{spark}};
            }
            .tl-worker-elapsed {
                font-family: "JetBrains Mono", "Ubuntu Mono", monospace;
                font-size: 10.5px;
                color: {{muted}};
                background-color: {{bgSelected}};
                border-radius: 4px;
                padding: 1px 5px;
            }
            .tl-cto-queue-bar {
                background-color: {{bgSidebar}};
                border: 1px solid {{border}};
                border-radius: 8px;
                padding: 6px 8px;
            }
            .tl-cto-queue-item {
                background-color: {{card}};
                border: 1px solid {{border}};
                border-radius: 6px;
                padding: 4px 8px;
            }
            .tl-goal-badge {
                color: {{spark}};
                font-family: "JetBrains Mono", "Ubuntu Mono", monospace;
                font-size: 11px;
                font-weight: 700;
            }
            .tl-autocomplete-box {
                background-color: {{bgSidebar}};
                border: 1px solid {{border}};
                border-radius: 8px;
                padding: 4px;
            }
            button.tl-autocomplete-row {
                border-color: transparent;
                border-radius: 5px;
                padding: 5px 8px;
            }
            button.tl-autocomplete-row:hover {
                background-color: {{bgHover}};
            }
            button.tl-autocomplete-row-selected {
                background-color: {{bgSelected}};
                border-color: {{spark}};
            }
            .tl-voice-bar {
                background-color: {{card}};
                border: 1px solid {{spark}};
                border-radius: 8px;
                padding: 6px 10px;
            }
            .tl-settings-nav {
                background-color: {{bgSidebar}};
                border-right: 1px solid {{border}};
                padding: 10px 8px;
            }
            button.tl-settings-nav-btn {
                border-color: transparent;
                border-radius: 6px;
                padding: 6px 10px;
                min-height: 28px;
            }
            button.tl-settings-nav-btn:hover {
                background-color: {{bgHover}};
            }
            button.tl-settings-nav-active {
                background-color: {{bgSelected}};
                font-weight: 600;
            }
            .tl-mcp-dot-on {
                color: {{accent}};
                font-weight: 700;
            }
            .tl-mcp-dot-off {
                color: {{muted}};
            }
            """);

        // Machine rail & CTO worker card accent classes (0..5 + local)
        var localTint = WorkspaceTheme.Hex(MachineColors.Blend(p.Canvas, p.Spark, p.IsNight ? 0.08 : 0.06));
        sb.AppendLine($".tl-worker-local {{ background-color: {localTint}; border-color: {border}; }}");
        sb.AppendLine($".tl-worker-bar-local {{ background-color: {spark}; }}");
        for (var i = 0; i < WorkspaceTheme.MachineAccents.Length; i++)
        {
            var rgb = WorkspaceTheme.MachineAccents[i].Color(p.IsNight);
            var hex = WorkspaceTheme.Hex(rgb);
            var tint = WorkspaceTheme.Hex(MachineColors.Blend(p.Canvas, rgb, p.IsNight ? 0.11 : 0.07));
            sb.AppendLine($".tl-machine-accent-{i} {{ color: {hex}; font-weight: 700; }}");
            sb.AppendLine($"button.tl-machine-rail-{i} {{ color: {hex}; font-family: \"JetBrains Mono\", monospace; font-weight: 700; }}");
            sb.AppendLine($"button.tl-machine-rail-active-{i} {{ background-color: {bgSelected}; border-color: {hex}; color: {hex}; }}");
            sb.AppendLine($".tl-worker-machine-{i} {{ background-color: {tint}; border-color: {hex}; }}");
            sb.AppendLine($".tl-worker-bar-{i} {{ background-color: {hex}; }}");
        }

        LinuxNative.tl_gtk_apply_css(sb.ToString());
    }

    public static nint Box(bool vertical, int spacing = 0, string? cssClass = null)
    {
        var box = LinuxNative.tl_gtk_box_new(vertical ? 1 : 0, spacing);
        if (!string.IsNullOrEmpty(cssClass))
            LinuxNative.tl_gtk_widget_add_css_class(box, cssClass);
        return box;
    }

    public static nint Divider(bool vertical = false)
    {
        var line = Box(vertical: !vertical, spacing: 0, cssClass: "tl-divider");
        if (vertical)
        {
            LinuxNative.tl_gtk_widget_set_size_request(line, 1, -1);
            LinuxNative.tl_gtk_widget_set_expand(line, 0, 1);
        }
        else
        {
            LinuxNative.tl_gtk_widget_set_size_request(line, -1, 1);
            LinuxNative.tl_gtk_widget_set_expand(line, 1, 0);
        }
        return line;
    }

    public static nint Scrolled(nint child, int hPolicy = 0, int vPolicy = 0, bool hexpand = true, bool vexpand = true)
    {
        var sw = LinuxNative.tl_gtk_scrolled_new(hPolicy, vPolicy);
        LinuxNative.tl_gtk_widget_set_expand(sw, hexpand ? 1 : 0, vexpand ? 1 : 0);
        if (child != 0)
            LinuxNative.tl_gtk_scrolled_set_child(sw, child);
        return sw;
    }

    public static nint Label(string text, string? cssClass = null, bool selectable = false, bool wrap = false, float xalign = 0f, bool ellipsize = false)
    {
        var lbl = LinuxNative.tl_gtk_label_new(text, selectable ? 1 : 0, wrap ? 1 : 0, xalign);
        if (ellipsize) LinuxNative.tl_gtk_label_set_ellipsize(lbl, 3);
        if (!string.IsNullOrEmpty(cssClass))
        {
            foreach (var cls in cssClass.Split(' ', StringSplitOptions.RemoveEmptyEntries))
                LinuxNative.tl_gtk_widget_add_css_class(lbl, cls);
        }
        return lbl;
    }

    public static nint Button(string label, Action onClick, string? tooltip = null, string? cssClass = null)
    {
        var cb = Pin<LinuxNative.VoidCb>(_ => onClick());
        var btn = LinuxNative.tl_gtk_button_new(label, cb, 0);
        if (!string.IsNullOrEmpty(tooltip))
            LinuxNative.tl_gtk_widget_set_tooltip(btn, tooltip);
        if (!string.IsNullOrEmpty(cssClass))
        {
            foreach (var cls in cssClass.Split(' ', StringSplitOptions.RemoveEmptyEntries))
                LinuxNative.tl_gtk_widget_add_css_class(btn, cls);
        }
        return btn;
    }

    public static nint LeftButton(string label, Action onClick, string? tooltip = null, string? cssClass = null, string? labelCss = null)
    {
        var lbl = Label(label, cssClass: labelCss, xalign: 0f, ellipsize: true);
        LinuxNative.tl_gtk_widget_set_expand(lbl, 1, 0);
        return IconButton(lbl, onClick, tooltip: tooltip, cssClass: cssClass);
    }

    public static nint IconButton(nint childWidget, Action onClick, string? tooltip = null, string? cssClass = null)
    {
        var cb = Pin<LinuxNative.VoidCb>(_ => onClick());
        var btn = LinuxNative.tl_gtk_button_new(null, cb, 0);
        LinuxNative.tl_gtk_button_set_child(btn, childWidget);
        if (!string.IsNullOrEmpty(tooltip))
            LinuxNative.tl_gtk_widget_set_tooltip(btn, tooltip);
        if (!string.IsNullOrEmpty(cssClass))
        {
            foreach (var cls in cssClass.Split(' ', StringSplitOptions.RemoveEmptyEntries))
                LinuxNative.tl_gtk_widget_add_css_class(btn, cls);
        }
        return btn;
    }

    public static nint Check(string label, bool active, Action<bool>? onToggled = null)
    {
        LinuxNative.IntCb? cb = onToggled is null ? null : Pin<LinuxNative.IntCb>((_, v) => onToggled(v != 0));
        return LinuxNative.tl_gtk_check_new(label, active ? 1 : 0, cb, 0);
    }

    public static nint Entry(string text = "", string? placeholder = null, Action<string>? onChanged = null, Action? onActivate = null)
    {
        LinuxNative.TextCb? ch = onChanged is null ? null : Pin<LinuxNative.TextCb>((_, ptr) => onChanged(LinuxNative.PtrToUtf8(ptr)));
        LinuxNative.VoidCb? act = onActivate is null ? null : Pin<LinuxNative.VoidCb>(_ => onActivate());
        return LinuxNative.tl_gtk_entry_new(text, placeholder, ch, act, 0);
    }

    public static string GetEntryText(nint entry) =>
        LinuxNative.PtrToUtf8(LinuxNative.tl_gtk_entry_get_text(entry));

    public static nint DropDown(IReadOnlyList<string> items, int selected, Action<int>? onChanged = null)
    {
        var ptrs = new nint[items.Count];
        try
        {
            for (var i = 0; i < items.Count; i++)
                ptrs[i] = Marshal.StringToCoTaskMemUTF8(items[i]);
            LinuxNative.IntCb? cb = onChanged is null ? null : Pin<LinuxNative.IntCb>((_, idx) => onChanged(idx));
            fixed (nint* p = ptrs)
                return LinuxNative.tl_gtk_dropdown_new(p, items.Count, selected, cb, 0);
        }
        finally
        {
            foreach (var ptr in ptrs) if (ptr != 0) Marshal.FreeCoTaskMem(ptr);
        }
    }

    public static void SetDropDownItems(nint dropdown, IReadOnlyList<string> items, int selected)
    {
        var ptrs = new nint[items.Count];
        try
        {
            for (var i = 0; i < items.Count; i++)
                ptrs[i] = Marshal.StringToCoTaskMemUTF8(items[i]);
            fixed (nint* p = ptrs)
                LinuxNative.tl_gtk_dropdown_set_items(dropdown, p, items.Count, selected);
        }
        finally
        {
            foreach (var ptr in ptrs) if (ptr != 0) Marshal.FreeCoTaskMem(ptr);
        }
    }

    public static nint TextView(bool monospace, bool editable, bool wrap, Action? onChanged = null, string? cssClass = null)
    {
        LinuxNative.VoidCb? cb = onChanged is null ? null : Pin<LinuxNative.VoidCb>(_ => onChanged());
        var tv = LinuxNative.tl_gtk_textview_new(monospace ? 1 : 0, editable ? 1 : 0, wrap ? 1 : 0, cb, 0);
        if (!string.IsNullOrEmpty(cssClass))
        {
            foreach (var cls in cssClass.Split(' ', StringSplitOptions.RemoveEmptyEntries))
                LinuxNative.tl_gtk_widget_add_css_class(tv, cls);
        }
        return tv;
    }

    public static string GetTextViewText(nint textView)
    {
        var ptr = LinuxNative.tl_gtk_textview_get_text_alloc(textView);
        if (ptr == 0) return "";
        try { return Marshal.PtrToStringUTF8(ptr) ?? ""; }
        finally { LinuxNative.tl_gtk_free(ptr); }
    }

    public static int GetTextViewCursorUtf16Offset(nint textView, string text)
    {
        var runeOffset = Math.Max(0, LinuxNative.tl_gtk_textview_get_cursor_offset(textView));
        if (runeOffset == 0 || string.IsNullOrEmpty(text))
            return 0;
        var idx = 0;
        var runes = 0;
        while (idx < text.Length && runes < runeOffset)
        {
            if (char.IsHighSurrogate(text[idx]) && idx + 1 < text.Length && char.IsLowSurrogate(text[idx + 1]))
                idx += 2;
            else
                idx++;
            runes++;
        }
        return idx;
    }

    public static void SetTextViewCursorUtf16Offset(nint textView, string text, int utf16Offset)
    {
        utf16Offset = Math.Clamp(utf16Offset, 0, text.Length);
        var runes = 0;
        var idx = 0;
        while (idx < utf16Offset)
        {
            if (char.IsHighSurrogate(text[idx]) && idx + 1 < text.Length && char.IsLowSurrogate(text[idx + 1]))
                idx += 2;
            else
                idx++;
            runes++;
        }
        LinuxNative.tl_gtk_textview_set_cursor_offset(textView, runes);
    }

    /// <summary>
    /// Applies rich foreground/background/bold/italic/strikethrough/underline spans to a GtkTextView,
    /// converting UTF-16 char indices to GTK Unicode codepoint offsets safely when surrogate pairs exist.
    /// </summary>
    public static void ApplyTextViewSpans(nint textView, string text, IReadOnlyList<GtkTextStyleSpan> spans)
    {
        if (textView == 0) return;
        if (spans.Count == 0 || string.IsNullOrEmpty(text))
        {
            LinuxNative.tl_gtk_textview_apply_spans(textView, null, null, null, null, null, 0);
            return;
        }

        int[]? runeMap = null;
        for (var i = 0; i < text.Length; i++)
        {
            if (char.IsHighSurrogate(text[i]))
            {
                runeMap = BuildUtf16ToRuneMap(text);
                break;
            }
        }

        var count = spans.Count;
        var starts = new int[count];
        var ends = new int[count];
        var fgs = new uint[count];
        var bgs = new uint[count];
        var flags = new uint[count];
        var valid = 0;

        for (var i = 0; i < count; i++)
        {
            var sp = spans[i];
            var s16 = Math.Clamp(sp.StartUtf16, 0, text.Length);
            var e16 = Math.Clamp(sp.EndUtf16, s16, text.Length);
            if (e16 <= s16) continue;

            var sRune = runeMap is null ? s16 : runeMap[s16];
            var eRune = runeMap is null ? e16 : runeMap[e16];
            if (eRune <= sRune) continue;

            uint fl = 0;
            if (sp.ForegroundRgb is { } fg) { fl |= StyleHasFg; fgs[valid] = fg; }
            if (sp.BackgroundRgb is { } bg) { fl |= StyleHasBg; bgs[valid] = bg; }
            if (sp.Bold) fl |= StyleBold;
            if (sp.Italic) fl |= StyleItalic;
            if (sp.Strikethrough) fl |= StyleStrike;
            if (sp.Underline) fl |= StyleUnderline;
            if (fl == 0) continue;

            starts[valid] = sRune;
            ends[valid] = eRune;
            flags[valid] = fl;
            valid++;
        }

        if (valid == 0)
        {
            LinuxNative.tl_gtk_textview_apply_spans(textView, null, null, null, null, null, 0);
            return;
        }

        fixed (int* pS = starts)
        fixed (int* pE = ends)
        fixed (uint* pFg = fgs)
        fixed (uint* pBg = bgs)
        fixed (uint* pFl = flags)
        {
            LinuxNative.tl_gtk_textview_apply_spans(textView, pS, pE, pFg, pBg, pFl, valid);
        }
    }

    private static int[] BuildUtf16ToRuneMap(string text)
    {
        var map = new int[text.Length + 1];
        var runeOffset = 0;
        var idx = 0;
        while (idx < text.Length)
        {
            map[idx] = runeOffset;
            if (char.IsHighSurrogate(text[idx]) && idx + 1 < text.Length && char.IsLowSurrogate(text[idx + 1]))
            {
                map[idx + 1] = runeOffset;
                idx += 2;
            }
            else
            {
                idx++;
            }
            runeOffset++;
        }
        map[text.Length] = runeOffset;
        return map;
    }

    public static nint PictureFromBytes(byte[] bytes, int width = 0, int height = 0)
    {
        if (bytes.Length == 0) return Box(false);
        fixed (byte* ptr = bytes)
            return LinuxNative.tl_gtk_picture_new_from_bytes(ptr, bytes.Length, width, height);
    }

    public static nint PictureFromSvg(string svgXml, int width, int height) =>
        PictureFromBytes(Encoding.UTF8.GetBytes(svgXml), width, height);

    public static void AttachRightClick(nint widget, Action<double, double> onRightClick, Action? onLeftDoubleClick = null)
    {
        var cb = Pin<LinuxNative.MouseBtnCb>((_, btn, nPress, x, y, _, isRelease) =>
        {
            if (isRelease != 0) return;
            if (btn == 3)
                onRightClick(x, y);
            else if (btn == 1 && nPress == 2 && onLeftDoubleClick is not null)
                onLeftDoubleClick();
        });
        LinuxNative.tl_gtk_attach_mouse(widget, cb, null, null, 0);
    }

    public static void ShowMenu(nint anchorWidget, IReadOnlyList<(string Label, Action? Handler, bool Enabled)> items, double x = -1, double y = -1)
    {
        if (items.Count == 0 || anchorWidget == 0) return;
        var ptrs = new nint[items.Count];
        var enabled = new int[items.Count];
        try
        {
            for (var i = 0; i < items.Count; i++)
            {
                ptrs[i] = Marshal.StringToCoTaskMemUTF8(items[i].Label);
                enabled[i] = items[i].Enabled ? 1 : 0;
            }
            var actions = items.Select(i => i.Handler).ToArray();
            var cb = Pin<LinuxNative.IntCb>((_, idx) =>
            {
                if (idx >= 0 && idx < actions.Length)
                    actions[idx]?.Invoke();
            });
            fixed (nint* pLabels = ptrs)
            fixed (int* pEn = enabled)
                LinuxNative.tl_gtk_popover_menu_show(anchorWidget, x, y, pLabels, pEn, items.Count, cb, 0);
        }
        finally
        {
            foreach (var ptr in ptrs) if (ptr != 0) Marshal.FreeCoTaskMem(ptr);
        }
    }

    public static byte[]? SnapshotPng(nint widget)
    {
        if (widget == 0 || LinuxNative.tl_gtk_widget_snapshot_png(widget, out var ptr, out var len) == 0 || ptr == 0 || len <= 0)
            return null;
        try
        {
            var data = new byte[len];
            Marshal.Copy(ptr, data, 0, len);
            return data;
        }
        finally
        {
            LinuxNative.tl_gtk_free(ptr);
        }
    }

    public static void OpenExternally(string target)
    {
        if (string.IsNullOrWhiteSpace(target)) return;
        try
        {
            var opener = OperatingSystem.IsMacOS() ? "open" : "xdg-open";
            var psi = new ProcessStartInfo(opener)
            {
                UseShellExecute = false,
                CreateNoWindow = true
            };
            psi.ArgumentList.Add(target);
            Process.Start(psi)?.Dispose();
        }
        catch (Exception ex)
        {
            Console.Error.WriteLine($"[Termiable] xdg-open failed for '{target}': {ex.Message}");
        }
    }

    public static void OpenInFileManager(string directoryOrFilePath)
    {
        if (string.IsNullOrWhiteSpace(directoryOrFilePath)) return;
        var expanded = AppChannel.ExpandHome(directoryOrFilePath);
        if (File.Exists(expanded))
            expanded = Path.GetDirectoryName(expanded) ?? expanded;
        OpenExternally(expanded);
    }
}
