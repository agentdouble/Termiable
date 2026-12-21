using System.Text;
using System.Text.RegularExpressions;
using Termiable.Core.Terminal;
using Termiable.Linux.Native;
using Termiable.Linux.Ui;

namespace Termiable.Linux.Terminal;

internal sealed unsafe partial class LinuxTerminalCanvas : IDisposable
{
    private const uint GdkShiftMask = 1u << 0;
    private const uint GdkControlMask = 1u << 2;
    private const uint GdkAltMask = 1u << 3;
    private const uint GdkSuperMask = 1u << 26;

    private readonly TerminalEngine engine;
    private readonly Func<TerminalPalette> paletteProvider;
    private readonly Func<double> fontSizeProvider;
    private readonly Action<byte[]> sendToPty;
    private readonly Action<string> openLink;
    private readonly Action<double, double> showContextMenu;
    private readonly Action onFocused;

    private readonly LinuxNative.DrawCb drawCb;
    private readonly LinuxNative.ResizeCb resizeCb;
    private readonly LinuxNative.KeyCb keyCb;
    private readonly LinuxNative.TextCb imCommitCb;
    private readonly LinuxNative.MouseBtnCb mouseBtnCb;
    private readonly LinuxNative.MouseMoveCb mouseMoveCb;
    private readonly LinuxNative.ScrollCb scrollCb;
    private readonly LinuxNative.IntCb focusCb;

    private double cellW = 8.0;
    private double cellH = 18.0;
    private double lastFontSize = -1;
    private int scrollback;
    private bool hasFocus;
    private bool selecting;
    private (int Row, int Col)? selStart;
    private (int Row, int Col)? selEnd;
    private double wheelAccumulator;
    private bool disposed;

    public nint Widget { get; }
    public int Columns { get; private set; } = 80;
    public int Rows { get; private set; } = 24;
    public int CellPixelWidth => Math.Max(1, (int)Math.Round(cellW));
    public int CellPixelHeight => Math.Max(1, (int)Math.Round(cellH));
    public event Action<int, int, int, int>? GridResized;

    [GeneratedRegex(@"https?://[^\s<>""'`)\]]+|file://[^\s<>""'`)\]]+", RegexOptions.Compiled)]
    private static partial Regex UrlPattern();

    public LinuxTerminalCanvas(
        TerminalEngine engine,
        Func<TerminalPalette> paletteProvider,
        Func<double> fontSizeProvider,
        Action<byte[]> sendToPty,
        Action<string> openLink,
        Action<double, double> showContextMenu,
        Action onFocused)
    {
        this.engine = engine;
        this.paletteProvider = paletteProvider;
        this.fontSizeProvider = fontSizeProvider;
        this.sendToPty = sendToPty;
        this.openLink = openLink;
        this.showContextMenu = showContextMenu;
        this.onFocused = onFocused;

        drawCb = GtkUi.Pin<LinuxNative.DrawCb>(OnDraw);
        resizeCb = GtkUi.Pin<LinuxNative.ResizeCb>(OnResize);
        keyCb = GtkUi.Pin<LinuxNative.KeyCb>(OnKey);
        imCommitCb = GtkUi.Pin<LinuxNative.TextCb>(OnImCommit);
        mouseBtnCb = GtkUi.Pin<LinuxNative.MouseBtnCb>(OnMouseButton);
        mouseMoveCb = GtkUi.Pin<LinuxNative.MouseMoveCb>(OnMouseMove);
        scrollCb = GtkUi.Pin<LinuxNative.ScrollCb>(OnScroll);
        focusCb = GtkUi.Pin<LinuxNative.IntCb>(OnFocusChanged);

        Widget = LinuxNative.tl_gtk_canvas_new(drawCb, resizeCb, 0);
        LinuxNative.tl_gtk_widget_set_expand(Widget, 1, 1);
        LinuxNative.tl_gtk_attach_terminal_input(Widget, keyCb, imCommitCb, mouseBtnCb, mouseMoveCb, scrollCb, focusCb, 0);

        MeasureMetrics();
        SyncTheme();
    }

    public void SyncTheme()
    {
        if (disposed) return;
        MeasureMetrics();
        var pal = paletteProvider();
        var reply = engine.SetTheme(pal.Colors.Text, pal.Colors.Background, pal.Cursor);
        if (reply is { Length: > 0 })
            sendToPty(reply);
        LinuxNative.tl_gtk_widget_queue_draw(Widget);
    }

    public void QueueRedraw()
    {
        if (!disposed)
            LinuxNative.tl_gtk_widget_queue_draw(Widget);
    }

    public void Focus()
    {
        if (!disposed)
            LinuxNative.tl_gtk_widget_grab_focus(Widget);
    }

    public void ResetScrollback() => scrollback = 0;

    public void Dispose() => disposed = true;

    private void MeasureMetrics()
    {
        if (disposed) return;
        var fs = Math.Clamp(fontSizeProvider(), 9.0, 32.0);
        if (Math.Abs(fs - lastFontSize) < 0.05) return;
        lastFontSize = fs;
        LinuxNative.tl_pango_measure_cell("JetBrains Mono, Ubuntu Mono, DejaVu Sans Mono, Monospace", fs, out var w, out var h);
        cellW = Math.Max(5.0, w);
        cellH = Math.Max(11.0, h);
        engine.SetCellPixels(CellPixelWidth, CellPixelHeight);
    }

    private void OnResize(nint userData, int width, int height)
    {
        if (disposed) return;
        MeasureMetrics();
        if (width <= 10 || height <= 10) return;
        var cols = Math.Clamp((int)((width - 8) / cellW), 8, 512);
        var rows = Math.Clamp((int)((height - 6) / cellH), 2, 512);
        if (cols == Columns && rows == Rows) return;
        Columns = cols;
        Rows = rows;
        GridResized?.Invoke(cols, rows, cols * CellPixelWidth, rows * CellPixelHeight);
    }

    private void OnDraw(nint userData, nint cr, int width, int height)
    {
        if (disposed) return;
        MeasureMetrics();
        var pal = paletteProvider();
        var state = engine.State();
        var ext = engine.ExtendedState();
        scrollback = Math.Clamp(scrollback, 0, state.History);

        LinuxNative.tl_cairo_fill_rect(cr, 0, 0, width, height, pal.Colors.Background, 1.0);

        const double padX = 4.0;
        const double padY = 3.0;
        const string fontFamily = "JetBrains Mono, Ubuntu Mono, DejaVu Sans Mono, Monospace";
        var fontSize = lastFontSize;
        var normSel = NormalizedSelection();

        for (var r = 0; r < state.Rows; r++)
        {
            var y = padY + r * cellH;
            if (y > height) break;
            var cells = engine.Row(r, scrollback, state.Columns);
            var historyRow = state.History - scrollback + r;

            for (var c = 0; c < cells.Length; c++)
            {
                var cell = cells[c];
                if (cell.Width == 0) continue;
                var spanCols = Math.Max(1, cell.Width);
                var x = padX + c * cellW;
                var w = spanCols * cellW;

                var fg = pal.Resolve(cell.Foreground, pal.Colors.Text);
                var bg = pal.Resolve(cell.Background, pal.Colors.Background);
                if (cell.Flags.HasFlag(CellFlags.Inverse))
                    (fg, bg) = (bg, fg);
                if (cell.Flags.HasFlag(CellFlags.Dim))
                    fg = TerminalPalette.DimColor(fg, bg);

                var isSelected = IsCellSelected(normSel, historyRow, c);
                if (isSelected)
                    bg = pal.Colors.Selection;
                if (bg != pal.Colors.Background || isSelected)
                    LinuxNative.tl_cairo_fill_rect(cr, x, y, w, cellH, bg, 1.0);

                if (!cell.Flags.HasFlag(CellFlags.Hidden) && !string.IsNullOrEmpty(cell.Text) && cell.Text != " ")
                {
                    if (TerminalBoxDrawing.IsCustomGlyph(cell.Text, out var cp))
                    {
                        if (cp >= 0x2580)
                        {
                            foreach (var rect in TerminalBoxDrawing.ResolveBlockRects(cp, x, y, w, cellH))
                                LinuxNative.tl_cairo_fill_rect(cr, rect.X, rect.Y, rect.Width, rect.Height, fg, rect.Opacity);
                        }
                        else if (TerminalBoxDrawing.TryResolveBoxLines(cp, x, y, w, cellH, out var lines))
                        {
                            foreach (var ln in lines)
                                LinuxNative.tl_cairo_line(cr, ln.X1, ln.Y1, ln.X2, ln.Y2, fg, 1.0, ln.Thickness);
                        }
                        else
                        {
                            LinuxNative.tl_pango_draw_text(cr, fontFamily, fontSize, x, y + 1, cell.Text, fg, 1.0,
                                cell.Flags.HasFlag(CellFlags.Bold) ? 1 : 0,
                                cell.Flags.HasFlag(CellFlags.Italic) ? 1 : 0);
                        }
                    }
                    else
                    {
                        LinuxNative.tl_pango_draw_text(cr, fontFamily, fontSize, x, y + 1, cell.Text, fg, 1.0,
                            cell.Flags.HasFlag(CellFlags.Bold) ? 1 : 0,
                            cell.Flags.HasFlag(CellFlags.Italic) ? 1 : 0);
                    }
                }

                // Underlines, hyperlinks, strikethrough, overline
                var ulStyle = cell.UnderlineStyle;
                if (ulStyle == TerminalUnderlineStyle.None && cell.Flags.HasFlag(CellFlags.HasHyperlink))
                    ulStyle = TerminalUnderlineStyle.Dotted;

                if (ulStyle != TerminalUnderlineStyle.None)
                {
                    var uy = y + cellH - 2.0;
                    switch (ulStyle)
                    {
                        case TerminalUnderlineStyle.Double:
                            LinuxNative.tl_cairo_line(cr, x, uy - 1.5, x + w, uy - 1.5, fg, 0.9, 1.0);
                            LinuxNative.tl_cairo_line(cr, x, uy + 0.5, x + w, uy + 0.5, fg, 0.9, 1.0);
                            break;
                        case TerminalUnderlineStyle.Curly:
                            LinuxNative.tl_cairo_wavy_underline(cr, x, uy, w, fg, 0.95);
                            break;
                        case TerminalUnderlineStyle.Dotted:
                            for (var dx = x; dx < x + w; dx += 3.0)
                                LinuxNative.tl_cairo_fill_rect(cr, dx, uy - 0.5, 1.3, 1.3, fg, 0.85);
                            break;
                        case TerminalUnderlineStyle.Dashed:
                            for (var dx = x; dx < x + w; dx += 5.0)
                                LinuxNative.tl_cairo_line(cr, dx, uy, Math.Min(x + w, dx + 3.0), uy, fg, 0.9, 1.0);
                            break;
                        default:
                            LinuxNative.tl_cairo_line(cr, x, uy, x + w, uy, fg, 0.95, 1.0);
                            break;
                    }
                }

                if (cell.Flags.HasFlag(CellFlags.Strikethrough))
                {
                    var sy = y + cellH * 0.52;
                    LinuxNative.tl_cairo_line(cr, x, sy, x + w, sy, fg, 0.9, 1.0);
                }
                if (cell.Flags.HasFlag(CellFlags.Overline))
                    LinuxNative.tl_cairo_line(cr, x, y + 0.5, x + w, y + 0.5, fg, 0.9, 1.0);
            }
        }

        // Cursor rendering (when at live bottom and cursorVisible)
        if (scrollback == 0 && state.Modes.HasFlag(TerminalModes.CursorVisible) &&
            state.CursorRow >= 0 && state.CursorRow < state.Rows &&
            state.CursorColumn >= 0 && state.CursorColumn < state.Columns)
        {
            var cx = padX + state.CursorColumn * cellW;
            var cy = padY + state.CursorRow * cellH;
            switch (ext.CursorShape)
            {
                case TerminalCursorShape.Bar:
                    LinuxNative.tl_cairo_fill_rect(cr, cx, cy + 1, 2.0, cellH - 2, pal.Cursor, 0.95);
                    break;
                case TerminalCursorShape.Underline:
                    LinuxNative.tl_cairo_fill_rect(cr, cx, cy + cellH - 2.5, cellW, 2.0, pal.Cursor, 0.95);
                    break;
                default:
                    if (hasFocus)
                        LinuxNative.tl_cairo_fill_rect(cr, cx, cy, cellW, cellH, pal.Cursor, 0.42);
                    else
                        LinuxNative.tl_cairo_rounded_rect(cr, cx + 0.5, cy + 0.5, cellW - 1, cellH - 1, 1.0,
                            0, 0.0, pal.Cursor, 0.85, 1.2);
                    break;
            }
        }
    }

    public void CopySelection()
    {
        var text = GetSelectedText();
        if (!string.IsNullOrEmpty(text))
            LinuxNative.tl_gtk_clipboard_set_text(text);
    }

    public void PasteClipboard()
    {
        var cb = GtkUi.Pin<LinuxNative.TextCb>((_, ptr) =>
        {
            var text = LinuxNative.PtrToUtf8(ptr);
            if (string.IsNullOrEmpty(text)) return;
            var bracketed = engine.State().Modes.HasFlag(TerminalModes.BracketedPaste);
            var bytes = TerminalKeyboardEncoder.EncodePaste(text, bracketed);
            if (bytes.Length > 0)
            {
                scrollback = 0;
                sendToPty(bytes);
                QueueRedraw();
            }
        });
        LinuxNative.tl_gtk_clipboard_read_text(cb, 0);
    }

    private void OnImCommit(nint userData, nint utf8Ptr)
    {
        if (disposed) return;
        var committed = LinuxNative.PtrToUtf8(utf8Ptr);
        if (string.IsNullOrEmpty(committed)) return;
        ClearSelection();
        scrollback = 0;
        sendToPty(Encoding.UTF8.GetBytes(committed));
        QueueRedraw();
    }

    private int OnKey(nint userData, uint keyval, uint keycode, uint gdkState, int isRelease, nint utf8Ptr)
    {
        if (disposed) return 0;
        var shift = (gdkState & GdkShiftMask) != 0;
        var ctrl = (gdkState & GdkControlMask) != 0;
        var alt = (gdkState & GdkAltMask) != 0;
        var super = (gdkState & GdkSuperMask) != 0;

        if (isRelease == 0)
        {
            // Local terminal shortcuts
            if (ctrl && shift && keyval is 'C' or 'c')
            {
                CopySelection();
                return 1;
            }
            if (ctrl && shift && keyval is 'V' or 'v')
            {
                PasteClipboard();
                return 1;
            }
            if (ctrl && !shift && !alt && keyval is 'c' or 'C' && HasNonEmptySelection())
            {
                CopySelection();
                ClearSelection();
                QueueRedraw();
                return 1;
            }
            if (shift && !ctrl && !alt && keyval == 0xFF55) // Shift+PageUp
            {
                var st = engine.State();
                scrollback = Math.Clamp(scrollback + Math.Max(1, st.Rows - 2), 0, st.History);
                QueueRedraw();
                return 1;
            }
            if (shift && !ctrl && !alt && keyval == 0xFF56) // Shift+PageDown
            {
                var st = engine.State();
                scrollback = Math.Clamp(scrollback - Math.Max(1, st.Rows - 2), 0, st.History);
                QueueRedraw();
                return 1;
            }
        }

        // Ignore bare modifier presses unless Kitty ReportAllKeys is active
        var ext = engine.ExtendedState();
        if (IsBareModifierKeyval(keyval) && !ext.KittyFlags.HasFlag(KittyKeyboardFlags.ReportAllKeys))
            return 0;

        var special = MapSpecialKey(keyval);
        var utf8 = LinuxNative.PtrToUtf8(utf8Ptr);
        var baseCp = HardwareKeycodeToUsBase(keycode, keyval);
        var shiftedCp = shift && utf8.Length > 0 ? FirstCodepoint(utf8) : 0;

        var mods = (shift ? TerminalKeyModifiers.Shift : 0)
                 | (alt ? TerminalKeyModifiers.Alt : 0)
                 | (ctrl ? TerminalKeyModifiers.Control : 0)
                 | (super ? TerminalKeyModifiers.Super : 0);

        var stNow = engine.State();
        var encoded = TerminalKeyboardEncoder.EncodeKey(
            special,
            utf8,
            baseCp,
            shiftedCp,
            mods,
            isRelease != 0 ? TerminalKeyEventType.Release : TerminalKeyEventType.Press,
            stNow.Modes.HasFlag(TerminalModes.ApplicationCursor),
            ext.KittyFlags,
            ext.ModifyOtherKeys);

        if (encoded is { Length: > 0 })
        {
            if (isRelease == 0)
            {
                ClearSelection();
                scrollback = 0;
            }
            sendToPty(encoded);
            QueueRedraw();
            return 1;
        }
        return 0;
    }

    private void OnMouseButton(nint userData, int button, int nPress, double x, double y, uint gdkState, int isRelease)
    {
        if (disposed) return;
        onFocused();
        if (button == 3 && isRelease == 0)
        {
            showContextMenu(x, y);
            return;
        }

        var st = engine.State();
        var col = Math.Clamp((int)((x - 4.0) / cellW), 0, Math.Max(0, st.Columns - 1));
        var row = Math.Clamp((int)((y - 3.0) / cellH), 0, Math.Max(0, st.Rows - 1));
        var shift = (gdkState & GdkShiftMask) != 0;
        var ctrl = (gdkState & GdkControlMask) != 0;
        var alt = (gdkState & GdkAltMask) != 0;
        var mods = (shift ? TerminalKeyModifiers.Shift : 0)
                 | (alt ? TerminalKeyModifiers.Alt : 0)
                 | (ctrl ? TerminalKeyModifiers.Control : 0);

        // Ctrl+Click opens OSC 8 or plain-text URLs
        if (button == 1 && isRelease == 0 && ctrl && TryResolveLinkAt(row, col) is { } targetUrl)
        {
            openLink(targetUrl);
            return;
        }

        // Mouse tracking forwarding (unless Shift is held to force local selection)
        if (!shift && st.MouseTracking != 0)
        {
            var btnCode = button switch { 1 => 0, 2 => 1, 3 => 2, _ => 0 };
            var pkt = TerminalMouseEncoder.EncodeMouseEvent(
                st.MouseTracking, st.Modes.HasFlag(TerminalModes.SgrMouse),
                btnCode, col, row, isRelease != 0, motion: false, mods);
            if (pkt is not null) sendToPty(pkt);
            return;
        }

        if (button != 1) return;
        var absRow = st.History - scrollback + row;

        if (isRelease == 0)
        {
            if (nPress == 3)
            {
                // Triple-click selects whole logical wrapped line
                selecting = false;
                selStart = (absRow, 0);
                selEnd = (absRow, st.Columns - 1);
                QueueRedraw();
                return;
            }
            if (nPress == 2)
            {
                // Double-click selects word
                selecting = false;
                SelectWordAt(r: row, absRow: absRow, col: col, cols: st.Columns);
                QueueRedraw();
                return;
            }
            selecting = true;
            selStart = (absRow, col);
            selEnd = (absRow, col);
            QueueRedraw();
        }
        else if (selecting)
        {
            selecting = false;
            selEnd = (absRow, col);
            if (selStart == selEnd) ClearSelection();
            QueueRedraw();
        }
    }

    private void OnMouseMove(nint userData, double x, double y, uint gdkState)
    {
        if (disposed) return;
        var st = engine.State();
        var col = Math.Clamp((int)((x - 4.0) / cellW), 0, Math.Max(0, st.Columns - 1));
        var row = Math.Clamp((int)((y - 3.0) / cellH), 0, Math.Max(0, st.Rows - 1));
        var shift = (gdkState & GdkShiftMask) != 0;

        if (selecting)
        {
            var absRow = st.History - scrollback + row;
            selEnd = (absRow, col);
            QueueRedraw();
            return;
        }

        if (!shift && st.MouseTracking is 1002 or 1003)
        {
            var leftDown = (gdkState & (1u << 8)) != 0;
            if (st.MouseTracking == 1002 && !leftDown) return;
            var mods = (shift ? TerminalKeyModifiers.Shift : 0)
                     | ((gdkState & GdkAltMask) != 0 ? TerminalKeyModifiers.Alt : 0)
                     | ((gdkState & GdkControlMask) != 0 ? TerminalKeyModifiers.Control : 0);
            var pkt = TerminalMouseEncoder.EncodeMouseEvent(
                st.MouseTracking, st.Modes.HasFlag(TerminalModes.SgrMouse),
                leftDown ? 0 : 3, col, row, release: false, motion: true, mods);
            if (pkt is not null) sendToPty(pkt);
        }
    }

    private int OnScroll(nint userData, double dx, double dy, uint gdkState)
    {
        if (disposed) return 0;
        var st = engine.State();
        var shift = (gdkState & GdkShiftMask) != 0;
        wheelAccumulator += -dy * 3.0;
        var steps = (int)Math.Truncate(wheelAccumulator);
        if (steps == 0) return 1;
        wheelAccumulator -= steps;

        if (!shift)
        {
            var mods = ((gdkState & GdkAltMask) != 0 ? TerminalKeyModifiers.Alt : 0)
                     | ((gdkState & GdkControlMask) != 0 ? TerminalKeyModifiers.Control : 0);
            var forwarded = TerminalMouseEncoder.EncodeWheel(steps, st, 0, 0, mods);
            if (forwarded is not null)
            {
                sendToPty(forwarded);
                return 1;
            }
        }

        scrollback = Math.Clamp(scrollback + steps, 0, st.History);
        QueueRedraw();
        return 1;
    }

    private void OnFocusChanged(nint userData, int focused)
    {
        if (disposed) return;
        hasFocus = focused != 0;
        if (hasFocus) onFocused();
        if (engine.State().Modes.HasFlag(TerminalModes.FocusReporting))
            sendToPty(Encoding.ASCII.GetBytes(hasFocus ? "\u001b[I" : "\u001b[O"));
        QueueRedraw();
    }

    private string? TryResolveLinkAt(int row, int col)
    {
        if (engine.Link(row, col, scrollback) is { Length: > 0 } osc8)
            return osc8;
        if (engine.LinkText(row, col, scrollback) is { } logical)
        {
            foreach (Match match in UrlPattern().Matches(logical.Text))
            {
                if (logical.Offset >= match.Index && logical.Offset < match.Index + match.Length)
                    return match.Value.TrimEnd('.', ',', ';', ':');
            }
        }
        return null;
    }

    private void SelectWordAt(int r, int absRow, int col, int cols)
    {
        var cells = engine.Row(r, scrollback, cols);
        if (col < 0 || col >= cells.Length) return;
        static bool IsWord(TerminalCell c) => !string.IsNullOrWhiteSpace(c.Text) &&
            c.Text.Any(ch => char.IsLetterOrDigit(ch) || "_-./:~@".Contains(ch));
        if (!IsWord(cells[col]))
        {
            selStart = (absRow, col);
            selEnd = (absRow, col);
            return;
        }
        var left = col;
        while (left > 0 && IsWord(cells[left - 1])) left--;
        var right = col;
        while (right + 1 < cells.Length && IsWord(cells[right + 1])) right++;
        selStart = (absRow, left);
        selEnd = (absRow, right);
    }

    private bool HasNonEmptySelection() => selStart.HasValue && selEnd.HasValue && selStart != selEnd;

    private void ClearSelection()
    {
        selecting = false;
        selStart = null;
        selEnd = null;
    }

    private ((int Row, int Col) A, (int Row, int Col) B)? NormalizedSelection()
    {
        if (selStart is not { } a || selEnd is not { } b) return null;
        return (a.Row < b.Row || (a.Row == b.Row && a.Col <= b.Col)) ? (a, b) : (b, a);
    }

    private static bool IsCellSelected(((int Row, int Col) A, (int Row, int Col) B)? sel, int absRow, int col)
    {
        if (sel is not { } s) return false;
        if (absRow < s.A.Row || absRow > s.B.Row) return false;
        if (s.A.Row == s.B.Row) return col >= s.A.Col && col <= s.B.Col;
        if (absRow == s.A.Row) return col >= s.A.Col;
        if (absRow == s.B.Row) return col <= s.B.Col;
        return true;
    }

    private string GetSelectedText()
    {
        if (NormalizedSelection() is not { } s) return "";
        var st = engine.State();
        var sb = new StringBuilder();
        for (var absRow = s.A.Row; absRow <= s.B.Row; absRow++)
        {
            var targetScroll = st.History - absRow;
            int viewRow;
            int rowScroll;
            if (targetScroll >= 0)
            {
                viewRow = 0;
                rowScroll = Math.Min(st.History, targetScroll);
            }
            else
            {
                viewRow = -targetScroll;
                rowScroll = 0;
            }
            if (viewRow < 0 || viewRow >= st.Rows) continue;

            var cells = engine.Row(viewRow, rowScroll, st.Columns);
            var cStart = absRow == s.A.Row ? Math.Max(0, s.A.Col) : 0;
            var cEnd = absRow == s.B.Row ? Math.Min(cells.Length - 1, s.B.Col) : cells.Length - 1;
            var lineBuilder = new StringBuilder();
            for (var c = cStart; c <= cEnd; c++)
            {
                if (cells[c].Width == 0) continue;
                lineBuilder.Append(string.IsNullOrEmpty(cells[c].Text) ? " " : cells[c].Text);
            }
            var trimmed = absRow < s.B.Row && engine.IsWrapped(viewRow, rowScroll)
                ? lineBuilder.ToString()
                : lineBuilder.ToString().TrimEnd(' ');
            sb.Append(trimmed);
            if (absRow < s.B.Row && !engine.IsWrapped(viewRow, rowScroll))
                sb.Append('\n');
        }
        return sb.ToString();
    }

    private static TerminalSpecialKey MapSpecialKey(uint kv) => kv switch
    {
        0xFF0D or 0xFF8D => TerminalSpecialKey.Enter,
        0xFF09 or 0xFE20 => TerminalSpecialKey.Tab, // Tab or ISO_Left_Tab
        0xFF08 => TerminalSpecialKey.Backspace,
        0xFF1B => TerminalSpecialKey.Escape,
        0xFF52 => TerminalSpecialKey.Up,
        0xFF54 => TerminalSpecialKey.Down,
        0xFF53 => TerminalSpecialKey.Right,
        0xFF51 => TerminalSpecialKey.Left,
        0xFF50 => TerminalSpecialKey.Home,
        0xFF57 => TerminalSpecialKey.End,
        0xFF63 => TerminalSpecialKey.Insert,
        0xFFFF => TerminalSpecialKey.Delete,
        0xFF55 => TerminalSpecialKey.PageUp,
        0xFF56 => TerminalSpecialKey.PageDown,
        0xFFBE => TerminalSpecialKey.F1,
        0xFFBF => TerminalSpecialKey.F2,
        0xFFC0 => TerminalSpecialKey.F3,
        0xFFC1 => TerminalSpecialKey.F4,
        0xFFC2 => TerminalSpecialKey.F5,
        0xFFC3 => TerminalSpecialKey.F6,
        0xFFC4 => TerminalSpecialKey.F7,
        0xFFC5 => TerminalSpecialKey.F8,
        0xFFC6 => TerminalSpecialKey.F9,
        0xFFC7 => TerminalSpecialKey.F10,
        0xFFC8 => TerminalSpecialKey.F11,
        0xFFC9 => TerminalSpecialKey.F12,
        0x0020 => TerminalSpecialKey.Space,
        _ => TerminalSpecialKey.None
    };

    private static bool IsBareModifierKeyval(uint kv) => kv is >= 0xFFE1 and <= 0xFFEE or 0xFE03;

    // Linux evdev+8 XKB hardware keycodes -> US QWERTY base codepoint (matches TerminalKeyboard.swift for AZERTY/non-US layouts)
    private static int HardwareKeycodeToUsBase(uint keycode, uint keyval)
    {
        var mapped = keycode switch
        {
            10 => '1', 11 => '2', 12 => '3', 13 => '4', 14 => '5',
            15 => '6', 16 => '7', 17 => '8', 18 => '9', 19 => '0',
            20 => '-', 21 => '=',
            24 => 'q', 25 => 'w', 26 => 'e', 27 => 'r', 28 => 't',
            29 => 'y', 30 => 'u', 31 => 'i', 32 => 'o', 33 => 'p',
            34 => '[', 35 => ']', 51 => '\\',
            38 => 'a', 39 => 's', 40 => 'd', 41 => 'f', 42 => 'g',
            43 => 'h', 44 => 'j', 45 => 'k', 46 => 'l', 47 => ';', 48 => '\'',
            49 => '`',
            52 => 'z', 53 => 'x', 54 => 'c', 55 => 'v', 56 => 'b',
            57 => 'n', 58 => 'm', 59 => ',', 60 => '.', 61 => '/',
            65 => ' ',
            _ => 0
        };
        if (mapped != 0) return mapped;
        return keyval is >= 0x20 and <= 0x7E ? (int)char.ToLowerInvariant((char)keyval) : 0;
    }

    private static int FirstCodepoint(string s)
    {
        foreach (var r in s.EnumerateRunes()) return r.Value;
        return 0;
    }
}
