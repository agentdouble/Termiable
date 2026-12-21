using System.Text;
using System.Text.RegularExpressions;
using System.Windows;
using System.Windows.Input;
using Termiable.Core.Terminal;
using static Mimpli.Windows.Terminal.ConsoleNative;

namespace Mimpli.Windows.Terminal;

internal sealed partial class TerminalCanvas
{
    private enum SelectionGranularity
    {
        Character = 1,
        Word = 2,
        WrappedLine = 3
    }

    private (int Row, int Column)? selectionAnchorStart;
    private (int Row, int Column)? selectionAnchorEnd;
    private (int Row, int Column)? selectionStart;
    private (int Row, int Column)? selectionEnd;
    private SelectionGranularity selectionMode = SelectionGranularity.Character;
    private int? mouseButton;
    private (int Row, int Column)? reportedCell;
    private bool suppressNextTextInput;

    [GeneratedRegex(@"(?:https?://|file://|www\.)[^\s<>]+", RegexOptions.IgnoreCase | RegexOptions.CultureInvariant)]
    private static partial Regex UrlCandidateRegex();

    protected override void OnGotKeyboardFocus(KeyboardFocusChangedEventArgs e)
    {
        base.OnGotKeyboardFocus(e);
        Activated?.Invoke();
        if (state.Modes.HasFlag(TerminalModes.FocusReporting))
            RawInput?.Invoke("\u001b[I"u8.ToArray());
        InvalidateVisual();
    }

    protected override void OnLostKeyboardFocus(KeyboardFocusChangedEventArgs e)
    {
        base.OnLostKeyboardFocus(e);
        suppressNextTextInput = false;
        if (state.Modes.HasFlag(TerminalModes.FocusReporting))
            RawInput?.Invoke("\u001b[O"u8.ToArray());
        InvalidateVisual();
    }

    protected override void OnTextInput(TextCompositionEventArgs e)
    {
        if (suppressNextTextInput)
        {
            suppressNextTextInput = false;
            e.Handled = true;
            return;
        }
        if (string.IsNullOrEmpty(e.Text))
            return;

        SendBytes(Encoding.UTF8.GetBytes(e.Text));
        e.Handled = true;
    }

    protected override void OnKeyDown(KeyEventArgs e)
    {
        suppressNextTextInput = false;
        var key = e.Key == Key.System ? e.SystemKey : e.Key;
        if (IsModifierOnlyKey(key))
            return;

        var modifiers = Keyboard.Modifiers;
        var control = modifiers.HasFlag(ModifierKeys.Control);
        var shift = modifiers.HasFlag(ModifierKeys.Shift);
        var alt = modifiers.HasFlag(ModifierKeys.Alt);

        // Local copy / paste / scrollback shortcuts
        if (control && shift && key is Key.C or Key.V)
        {
            if (key == Key.C) CopySelection();
            else Paste();
            suppressNextTextInput = true;
            e.Handled = true;
            return;
        }

        if (shift && !control && !alt && key is Key.PageUp or Key.PageDown &&
            !state.Modes.HasFlag(TerminalModes.AlternateScreen) && state.MouseTracking == 0)
        {
            Scroll(key == Key.PageUp ? Math.Max(1, state.Rows - 1) : -Math.Max(1, state.Rows - 1));
            e.Handled = true;
            return;
        }

        if (control && !alt && !shift && key == Key.C && HasActiveSelection)
        {
            CopySelection();
            suppressNextTextInput = true;
            e.Handled = true;
            return;
        }

        var ext = Engine.ExtendedState();
        var special = MapSpecialKey(key, control, alt, ext.KittyFlags);
        var termMods = MapModifiers(modifiers);
        var eventType = e.IsRepeat ? TerminalKeyEventType.Repeat : TerminalKeyEventType.Press;
        var appCursor = state.Modes.HasFlag(TerminalModes.ApplicationCursor);

        // Detect Windows AltGr (RightAlt + LeftCtrl) producing a printable layout character (e.g. AZERTY # { [ | \ ^ @ ] }).
        var isAltGr = control && alt && Keyboard.IsKeyDown(Key.RightAlt) && !Keyboard.IsKeyDown(Key.RightCtrl);
        var (baseCp, shiftedCp, altGrChar) = QueryLayoutCodepoints(key, queryAltGr: isAltGr);
        if (isAltGr && altGrChar is not null && special == TerminalSpecialKey.None &&
            !ext.KittyFlags.HasFlag(KittyKeyboardFlags.ReportAllKeys))
        {
            // Let Windows deliver the exact composed AltGr character to OnTextInput without ESC/Ctrl mangling.
            return;
        }

        var shouldEncodeInKeyDown =
            special != TerminalSpecialKey.None ||
            control ||
            alt ||
            (ext.KittyFlags != KittyKeyboardFlags.None &&
             (ext.KittyFlags.HasFlag(KittyKeyboardFlags.ReportAllKeys) ||
              (e.IsRepeat && ext.KittyFlags.HasFlag(KittyKeyboardFlags.ReportEventTypes))));

        if (!shouldEncodeInKeyDown)
            return;

        string? textHint = null;
        if (special == TerminalSpecialKey.Space)
        {
            textHint = " ";
        }
        else if (!control && baseCp > 0)
        {
            var cp = shift && shiftedCp > 0 ? shiftedCp : baseCp;
            textHint = char.ConvertFromUtf32(cp);
        }

        var encoded = TerminalKeyboardEncoder.EncodeKey(
            special: special,
            text: textHint,
            baseLayoutCodepoint: baseCp,
            shiftedCodepoint: shiftedCp,
            modifiers: termMods,
            eventType: eventType,
            applicationCursor: appCursor,
            kittyFlags: ext.KittyFlags,
            modifyOtherKeys: ext.ModifyOtherKeys);

        if (encoded is not { Length: > 0 })
            return;

        SendBytes(encoded);
        suppressNextTextInput = true;
        e.Handled = true;
    }

    protected override void OnKeyUp(KeyEventArgs e)
    {
        base.OnKeyUp(e);
        var ext = Engine.ExtendedState();
        if (ext.KittyFlags == KittyKeyboardFlags.None || !ext.KittyFlags.HasFlag(KittyKeyboardFlags.ReportEventTypes))
            return;

        var key = e.Key == Key.System ? e.SystemKey : e.Key;
        if (IsModifierOnlyKey(key))
            return;

        var modifiers = Keyboard.Modifiers;
        var special = MapSpecialKey(key, modifiers.HasFlag(ModifierKeys.Control), modifiers.HasFlag(ModifierKeys.Alt), ext.KittyFlags);
        var (baseCp, shiftedCp, _) = QueryLayoutCodepoints(key, queryAltGr: false);

        var encoded = TerminalKeyboardEncoder.EncodeKey(
            special: special,
            text: null,
            baseLayoutCodepoint: baseCp,
            shiftedCodepoint: shiftedCp,
            modifiers: MapModifiers(modifiers),
            eventType: TerminalKeyEventType.Release,
            applicationCursor: state.Modes.HasFlag(TerminalModes.ApplicationCursor),
            kittyFlags: ext.KittyFlags,
            modifyOtherKeys: ext.ModifyOtherKeys);

        if (encoded is { Length: > 0 })
        {
            RawInput?.Invoke(encoded);
            e.Handled = true;
        }
    }

    internal void Paste()
    {
        if (!Clipboard.ContainsText())
            return;
        var bytes = TerminalKeyboardEncoder.EncodePaste(
            Clipboard.GetText(),
            state.Modes.HasFlag(TerminalModes.BracketedPaste));
        if (bytes.Length > 0)
            SendBytes(bytes);
    }

    internal void CopySelection()
    {
        if (!HasActiveSelection || selectionStart is not { } first || selectionEnd is not { } last)
            return;
        if (first.CompareTo(last) > 0)
            (first, last) = (last, first);

        var output = new StringBuilder();
        for (var row = first.Row; row <= last.Row; row++)
        {
            var cells = Cells(row);
            var lineText = new StringBuilder();
            var startCol = row == first.Row ? first.Column : 0;
            var endCol = Math.Min(cells.Length - 1, row == last.Row ? last.Column : cells.Length - 1);
            for (var column = startCol; column <= endCol; column++)
            {
                var cell = cells[column];
                if (cell.Width == 0 && cell.Text is not null)
                    continue;
                lineText.Append(string.IsNullOrEmpty(cell.Text) ? " " : cell.Text);
            }

            var wrappedToNext = row < last.Row && Engine.IsWrapped(row, scrollback);
            if (row > first.Row && !Engine.IsWrapped(row - 1, scrollback))
                output.AppendLine();

            output.Append(wrappedToNext ? lineText.ToString() : lineText.ToString().TrimEnd());
        }

        if (output.Length > 0)
        {
            try { Clipboard.SetText(output.ToString()); }
            catch { /* clipboard temporarily busy */ }
        }
    }

    protected override void OnMouseDown(MouseButtonEventArgs e)
    {
        Focus();
        var cell = Position(e.GetPosition(this));
        if (e.ChangedButton == MouseButton.Left && Keyboard.Modifiers == ModifierKeys.Control && TryOpenLink(cell))
        {
            e.Handled = true;
            return;
        }

        if (ReportMouse && e.ChangedButton is MouseButton.Left or MouseButton.Middle or MouseButton.Right)
        {
            mouseButton = e.ChangedButton == MouseButton.Left ? 0 : e.ChangedButton == MouseButton.Middle ? 1 : 2;
            reportedCell = cell;
            var pkt = TerminalMouseEncoder.EncodeMouseEvent(
                state.MouseTracking,
                state.Modes.HasFlag(TerminalModes.SgrMouse),
                mouseButton.Value,
                cell.Column,
                cell.Row,
                release: false,
                motion: false,
                MapModifiers(Keyboard.Modifiers));
            if (pkt is not null)
                RawInput?.Invoke(pkt);
            CaptureMouse();
            e.Handled = true;
            return;
        }

        if (e.ChangedButton != MouseButton.Left)
            return;

        if (e.ClickCount >= 3)
        {
            selectionMode = SelectionGranularity.WrappedLine;
            var (start, end) = ExpandWrappedLineRange(cell.Row);
            selectionAnchorStart = selectionStart = start;
            selectionAnchorEnd = selectionEnd = end;
        }
        else if (e.ClickCount == 2)
        {
            selectionMode = SelectionGranularity.Word;
            var (start, end) = ExpandWordRange(cell);
            selectionAnchorStart = selectionStart = start;
            selectionAnchorEnd = selectionEnd = end;
        }
        else
        {
            selectionMode = SelectionGranularity.Character;
            selectionAnchorStart = selectionAnchorEnd = selectionStart = selectionEnd = cell;
        }

        CaptureMouse();
        SelectionChanged();
        e.Handled = true;
    }

    protected override void OnMouseMove(MouseEventArgs e)
    {
        var cell = Position(e.GetPosition(this));
        if (ReportMouse && (state.MouseTracking == 1003 || (state.MouseTracking == 1002 && mouseButton is not null)))
        {
            if (cell != reportedCell)
            {
                reportedCell = cell;
                var pkt = TerminalMouseEncoder.EncodeMouseEvent(
                    state.MouseTracking,
                    state.Modes.HasFlag(TerminalModes.SgrMouse),
                    mouseButton ?? 3,
                    cell.Column,
                    cell.Row,
                    release: false,
                    motion: true,
                    MapModifiers(Keyboard.Modifiers));
                if (pkt is not null)
                    RawInput?.Invoke(pkt);
            }
        }
        else if (IsMouseCaptured && mouseButton is null && selectionAnchorStart is { } aStart && selectionAnchorEnd is { } aEnd)
        {
            (int Row, int Column) nextStart;
            (int Row, int Column) nextEnd;

            switch (selectionMode)
            {
                case SelectionGranularity.WrappedLine:
                {
                    var (cStart, cEnd) = ExpandWrappedLineRange(cell.Row);
                    nextStart = cStart.CompareTo(aStart) < 0 ? cStart : aStart;
                    nextEnd = cEnd.CompareTo(aEnd) > 0 ? cEnd : aEnd;
                    break;
                }
                case SelectionGranularity.Word:
                {
                    var (cStart, cEnd) = ExpandWordRange(cell);
                    nextStart = cStart.CompareTo(aStart) < 0 ? cStart : aStart;
                    nextEnd = cEnd.CompareTo(aEnd) > 0 ? cEnd : aEnd;
                    break;
                }
                default:
                    nextStart = aStart;
                    nextEnd = cell;
                    break;
            }

            if (nextStart != selectionStart || nextEnd != selectionEnd)
            {
                selectionStart = nextStart;
                selectionEnd = nextEnd;
                SelectionChanged();
            }
        }
    }

    protected override void OnMouseUp(MouseButtonEventArgs e)
    {
        if (mouseButton is int button)
        {
            var cell = Position(e.GetPosition(this));
            var pkt = TerminalMouseEncoder.EncodeMouseEvent(
                state.MouseTracking,
                state.Modes.HasFlag(TerminalModes.SgrMouse),
                button,
                cell.Column,
                cell.Row,
                release: true,
                motion: false,
                MapModifiers(Keyboard.Modifiers));
            if (pkt is not null)
                RawInput?.Invoke(pkt);
        }
        mouseButton = null;
        if (IsMouseCaptured)
            ReleaseMouseCapture();
    }

    protected override void OnMouseWheel(MouseWheelEventArgs e)
    {
        var steps = Math.Clamp(Math.Abs(e.Delta) / 120, 1, 16);
        var signedSteps = e.Delta > 0 ? steps : -steps;
        var cell = Position(e.GetPosition(this));

        if (scrollback == 0 && !Keyboard.Modifiers.HasFlag(ModifierKeys.Shift))
        {
            var wheelPacket = TerminalMouseEncoder.EncodeWheel(
                signedSteps * (state.MouseTracking != 0 ? 1 : 3),
                state,
                cell.Column,
                cell.Row,
                MapModifiers(Keyboard.Modifiers));
            if (wheelPacket is not null)
            {
                RawInput?.Invoke(wheelPacket);
                e.Handled = true;
                return;
            }
        }

        Scroll(signedSteps * 3);
        e.Handled = true;
    }

    private void SendBytes(byte[] bytes)
    {
        if (bytes.Length == 0)
            return;
        if (scrollback != 0)
            Scroll(-scrollback);
        if (selectionStart is not null)
        {
            selectionStart = selectionEnd = selectionAnchorStart = selectionAnchorEnd = null;
            SelectionChanged();
        }
        RawInput?.Invoke(bytes);
    }

    private void Scroll(int lines)
    {
        var next = Math.Clamp(scrollback + lines, 0, state.History);
        if (next == scrollback)
            return;
        scrollback = next;
        selectionStart = selectionEnd = selectionAnchorStart = selectionAnchorEnd = null;
        Refresh(true);
    }

    private (int Row, int Column) Position(Point point) => (
        Math.Clamp((int)((point.Y - Padding) / cellHeight), 0, Math.Max(0, state.Rows - 1)),
        Math.Clamp((int)((point.X - Padding) / cellWidth), 0, Math.Max(0, state.Columns - 1)));

    private bool ReportMouse =>
        scrollback == 0 && state.MouseTracking != 0 && !Keyboard.Modifiers.HasFlag(ModifierKeys.Shift);

    private bool HasActiveSelection =>
        selectionStart is { } s && selectionEnd is { } e && (s != e || selectionMode != SelectionGranularity.Character);

    private void SelectionChanged()
    {
        Array.Clear(drawings);
        InvalidateVisual();
    }

    private bool IsSelected(int row, int column)
    {
        if (!HasActiveSelection || selectionStart is not { } start || selectionEnd is not { } end)
            return false;
        if (start.CompareTo(end) > 0)
            (start, end) = (end, start);
        return (row, column).CompareTo(start) >= 0 && (row, column).CompareTo(end) <= 0;
    }

    private ((int Row, int Column) Start, (int Row, int Column) End) ExpandWrappedLineRange(int clickedRow)
    {
        var first = Math.Clamp(clickedRow, 0, Math.Max(0, state.Rows - 1));
        var last = first;
        while (first > 0 && Engine.IsWrapped(first - 1, scrollback))
            first--;
        while (last + 1 < state.Rows && Engine.IsWrapped(last, scrollback))
            last++;
        return ((first, 0), (last, Math.Max(0, state.Columns - 1)));
    }

    private ((int Row, int Column) Start, (int Row, int Column) End) ExpandWordRange((int Row, int Column) clicked)
    {
        var cells = Cells(clicked.Row);
        if (cells.Length == 0)
            return (clicked, clicked);

        var col = Math.Clamp(clicked.Column, 0, cells.Length - 1);
        if (cells[col].Width == 0 && col > 0)
            col--;

        var targetClass = ClassifyCellChar(cells[col].Text);
        int left = col, right = col;
        while (left > 0 && ClassifyCellChar(cells[left - 1].Text) == targetClass)
            left--;
        while (right + 1 < cells.Length &&
               (cells[right + 1].Width == 0 || ClassifyCellChar(cells[right + 1].Text) == targetClass))
        {
            right++;
        }
        return ((clicked.Row, left), (clicked.Row, right));
    }

    private static int ClassifyCellChar(string? glyph)
    {
        if (string.IsNullOrEmpty(glyph) || glyph.All(char.IsWhiteSpace))
            return 0;
        var first = glyph[0];
        if (char.IsLetterOrDigit(first) || "_-./:~@+$%".Contains(first))
            return 1;
        return 2;
    }

    private bool TryOpenLink((int Row, int Column) cell)
    {
        var address = Engine.Link(cell.Row, cell.Column, scrollback);
        if (address is null && Engine.LinkText(cell.Row, cell.Column, scrollback) is { } logicalLine)
        {
            foreach (Match match in UrlCandidateRegex().Matches(logicalLine.Text))
            {
                if (logicalLine.Offset >= match.Index && logicalLine.Offset < match.Index + match.Length)
                {
                    address = match.Value.TrimEnd('.', ',', ';', ')', ']', '}');
                    if (address.StartsWith("www.", StringComparison.OrdinalIgnoreCase))
                        address = "https://" + address;
                    break;
                }
            }
        }
        if (string.IsNullOrEmpty(address) || address.Any(char.IsControl) ||
            !Uri.TryCreate(address, UriKind.Absolute, out var url) ||
            !((url.Scheme is "http" or "https" && url.Host.Length > 0) ||
              (url.IsFile && (url.Host.Length == 0 || url.Host.Equals("localhost", StringComparison.OrdinalIgnoreCase)))))
        {
            return false;
        }
        OpenLink?.Invoke(url.AbsoluteUri);
        return true;
    }

    private static bool IsModifierOnlyKey(Key key) => key is
        Key.LeftShift or Key.RightShift or
        Key.LeftCtrl or Key.RightCtrl or
        Key.LeftAlt or Key.RightAlt or
        Key.LWin or Key.RWin or
        Key.System or Key.DeadCharProcessed;

    private static TerminalKeyModifiers MapModifiers(ModifierKeys modifiers)
    {
        var flags = TerminalKeyModifiers.None;
        if (modifiers.HasFlag(ModifierKeys.Shift)) flags |= TerminalKeyModifiers.Shift;
        if (modifiers.HasFlag(ModifierKeys.Alt)) flags |= TerminalKeyModifiers.Alt;
        if (modifiers.HasFlag(ModifierKeys.Control)) flags |= TerminalKeyModifiers.Control;
        if (modifiers.HasFlag(ModifierKeys.Windows)) flags |= TerminalKeyModifiers.Super;
        return flags;
    }

    private static TerminalSpecialKey MapSpecialKey(Key key, bool ctrl, bool alt, KittyKeyboardFlags kittyFlags) => key switch
    {
        Key.Enter => TerminalSpecialKey.Enter,
        Key.Tab => TerminalSpecialKey.Tab,
        Key.Back => TerminalSpecialKey.Backspace,
        Key.Escape => TerminalSpecialKey.Escape,
        Key.Up => TerminalSpecialKey.Up,
        Key.Down => TerminalSpecialKey.Down,
        Key.Right => TerminalSpecialKey.Right,
        Key.Left => TerminalSpecialKey.Left,
        Key.Home => TerminalSpecialKey.Home,
        Key.End => TerminalSpecialKey.End,
        Key.Insert => TerminalSpecialKey.Insert,
        Key.Delete => TerminalSpecialKey.Delete,
        Key.PageUp => TerminalSpecialKey.PageUp,
        Key.PageDown => TerminalSpecialKey.PageDown,
        Key.F1 => TerminalSpecialKey.F1,
        Key.F2 => TerminalSpecialKey.F2,
        Key.F3 => TerminalSpecialKey.F3,
        Key.F4 => TerminalSpecialKey.F4,
        Key.F5 => TerminalSpecialKey.F5,
        Key.F6 => TerminalSpecialKey.F6,
        Key.F7 => TerminalSpecialKey.F7,
        Key.F8 => TerminalSpecialKey.F8,
        Key.F9 => TerminalSpecialKey.F9,
        Key.F10 => TerminalSpecialKey.F10,
        Key.F11 => TerminalSpecialKey.F11,
        Key.F12 => TerminalSpecialKey.F12,
        Key.Space when ctrl || alt || kittyFlags != KittyKeyboardFlags.None => TerminalSpecialKey.Space,
        _ => TerminalSpecialKey.None
    };

    private static (int BaseCodepoint, int ShiftedCodepoint, string? AltGrText) QueryLayoutCodepoints(Key key, bool queryAltGr)
    {
        if (!OperatingSystem.IsWindows())
            return FallbackCodepoints(key);

        try
        {
            var vk = (uint)KeyInterop.VirtualKeyFromKey(key);
            if (vk == 0)
                return (0, 0, null);

            var hkl = GetKeyboardLayout(0);
            var mapped = MapVirtualKeyExW(vk, MAPVK_VK_TO_CHAR, hkl);
            // High bit 0x80000000 indicates a dead key (e.g., ^ or ¨ on AZERTY); never call ToUnicodeEx without flag 4 on dead keys!
            var isDeadKey = (mapped & 0x8000_0000u) != 0;
            var baseChar = (int)(mapped & 0x7FFF_FFFFu);
            if (baseChar is >= 'A' and <= 'Z')
                baseChar = char.ToLowerInvariant((char)baseChar);

            if (isDeadKey)
                return (baseChar, 0, null);

            var scanCode = MapVirtualKeyExW(vk, MAPVK_VK_TO_VSC, hkl);
            var sb = new StringBuilder(8);
            var state = new byte[256];

            // Flag 0x4 (Windows 10 1607+ / Windows 11): do not modify keyboard dead-key state!
            const uint NoModifyDeadKeyFlag = 0x4;

            // Unshifted base character via ToUnicodeEx for exact layout lowercase / symbol
            var rcBase = ToUnicodeEx(vk, scanCode, state, sb, sb.Capacity, NoModifyDeadKeyFlag, hkl);
            if (rcBase >= 1 && !char.IsControl(sb[0]))
                baseChar = char.ConvertToUtf32(sb.ToString(0, rcBase), 0);

            // Shifted character
            int shiftedChar = 0;
            sb.Clear();
            state[0x10] = 0x80; // VK_SHIFT
            var rcShift = ToUnicodeEx(vk, scanCode, state, sb, sb.Capacity, NoModifyDeadKeyFlag, hkl);
            if (rcShift >= 1 && !char.IsControl(sb[0]))
                shiftedChar = char.ConvertToUtf32(sb.ToString(0, rcShift), 0);

            string? altGrText = null;
            if (queryAltGr)
            {
                Array.Clear(state);
                state[0x11] = 0x80; // VK_CONTROL
                state[0x12] = 0x80; // VK_MENU (Alt)
                if (Keyboard.Modifiers.HasFlag(ModifierKeys.Shift))
                    state[0x10] = 0x80;
                sb.Clear();
                var rcAltGr = ToUnicodeEx(vk, scanCode, state, sb, sb.Capacity, NoModifyDeadKeyFlag, hkl);
                if (rcAltGr >= 1 && !char.IsControl(sb[0]))
                    altGrText = sb.ToString(0, rcAltGr);
            }

            return (baseChar, shiftedChar, altGrText);
        }
        catch
        {
            return FallbackCodepoints(key);
        }
    }

    private static (int BaseCodepoint, int ShiftedCodepoint, string? AltGrText) FallbackCodepoints(Key key)
    {
        if (key is >= Key.A and <= Key.Z)
        {
            var lower = 'a' + (key - Key.A);
            var upper = 'A' + (key - Key.A);
            return (lower, upper, null);
        }
        if (key is >= Key.D0 and <= Key.D9)
            return ('0' + (key - Key.D0), 0, null);
        return (0, 0, null);
    }
}
