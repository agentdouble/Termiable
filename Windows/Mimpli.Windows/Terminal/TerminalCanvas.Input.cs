using System.Text;
using System.Text.RegularExpressions;
using System.Windows;
using System.Windows.Input;

namespace Mimpli.Windows.Terminal;

internal sealed partial class TerminalCanvas
{
    private (int Row, int Column)? selectionStart;
    private (int Row, int Column)? selectionEnd;
    private int? mouseButton;
    private (int Row, int Column)? reportedCell;

    protected override void OnGotKeyboardFocus(KeyboardFocusChangedEventArgs e)
    {
        base.OnGotKeyboardFocus(e);
        Activated?.Invoke();
        InvalidateVisual();
    }

    protected override void OnLostKeyboardFocus(KeyboardFocusChangedEventArgs e)
    {
        base.OnLostKeyboardFocus(e);
        InvalidateVisual();
    }

    protected override void OnTextInput(TextCompositionEventArgs e)
    {
        if (e.Text.Length == 0) return;
        var modifiers = Keyboard.Modifiers;
        Send(modifiers.HasFlag(ModifierKeys.Alt) && !modifiers.HasFlag(ModifierKeys.Control) ? "\u001b" + e.Text : e.Text);
        e.Handled = true;
    }

    protected override void OnKeyDown(KeyEventArgs e)
    {
        var key = e.Key == Key.System ? e.SystemKey : e.Key;
        var modifiers = Keyboard.Modifiers;
        var control = modifiers.HasFlag(ModifierKeys.Control);
        var shift = modifiers.HasFlag(ModifierKeys.Shift);
        var alt = modifiers.HasFlag(ModifierKeys.Alt);
        if (control && shift && key is Key.C or Key.V)
        {
            if (key == Key.C) CopySelection();
            else Paste();
            e.Handled = true;
            return;
        }
        if (shift && key is Key.PageUp or Key.PageDown)
        {
            Scroll(key == Key.PageUp ? state.Rows - 1 : 1 - state.Rows);
            e.Handled = true;
            return;
        }
        if (control && !alt && key == Key.C && selectionStart != selectionEnd && selectionEnd is not null)
        {
            CopySelection();
            e.Handled = true;
            return;
        }
        var modifier = 1 + (shift ? 1 : 0) + (alt ? 2 : 0) + (control ? 4 : 0);
        var cursor = key switch
        {
            Key.Up => "A", Key.Down => "B", Key.Right => "C", Key.Left => "D",
            Key.Home => "H", Key.End => "F", _ => null
        };
        var function = key is >= Key.F1 and <= Key.F4 ? ((char)('P' + key - Key.F1)).ToString() : null;
        var tilde = key switch
        {
            Key.Insert => 2, Key.Delete => 3, Key.PageUp => 5, Key.PageDown => 6,
            Key.F5 => 15, Key.F6 => 17, Key.F7 => 18, Key.F8 => 19, Key.F9 => 20,
            Key.F10 => 21, Key.F11 => 23, Key.F12 => 24, _ => 0
        };
        string? sequence = null;
        if (cursor is not null || function is not null)
        {
            var suffix = cursor ?? function;
            sequence = modifier > 1 ? $"\u001b[1;{modifier}{suffix}" :
                (function is not null || state.Modes.HasFlag(TerminalModes.ApplicationCursor) ? "\u001bO" : "\u001b[") + suffix;
        }
        else if (tilde != 0)
            sequence = modifier > 1 ? $"\u001b[{tilde};{modifier}~" : $"\u001b[{tilde}~";
        else if (control && !alt && key is >= Key.A and <= Key.Z)
            sequence = ((char)(1 + key - Key.A)).ToString();
        else
            sequence = key switch
            {
                Key.Enter => "\r", Key.Escape => "\u001b", Key.Back => control ? "\b" : "\u007f",
                Key.Tab => shift ? "\u001b[Z" : "\t", Key.Space when control && !alt => "\0", _ => null
            };
        if (sequence is null) return;
        Send(sequence);
        e.Handled = true;
    }

    internal void Paste()
    {
        if (!Clipboard.ContainsText()) return;
        var value = Clipboard.GetText().Replace("\r\n", "\n");
        if (state.Modes.HasFlag(TerminalModes.BracketedPaste))
            value = "\u001b[200~" + value.Replace("\u001b", "") + "\u001b[201~";
        else value = value.Replace('\n', '\r');
        Send(value);
    }

    internal void CopySelection()
    {
        if (selectionStart is not { } first || selectionEnd is not { } last) return;
        if (first.CompareTo(last) > 0) (first, last) = (last, first);
        var output = new StringBuilder();
        for (var row = first.Row; row <= last.Row; row++)
        {
            var cells = Cells(row);
            var text = new StringBuilder();
            for (var column = row == first.Row ? first.Column : 0;
                 column <= (row == last.Row ? last.Column : cells.Length - 1); column++)
            {
                var cell = cells[column];
                if (cell.Width == 0 && cell.Text is not null) continue;
                text.Append(string.IsNullOrEmpty(cell.Text) ? " " : cell.Text);
            }
            if (row > first.Row) output.AppendLine();
            output.Append(text.ToString().TrimEnd());
        }
        if (output.Length > 0) Clipboard.SetText(output.ToString());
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
            MouseReport(mouseButton.Value, cell);
            CaptureMouse();
            e.Handled = true;
            return;
        }
        if (e.ChangedButton != MouseButton.Left) return;
        selectionStart = selectionEnd = cell;
        CaptureMouse();
        SelectionChanged();
        e.Handled = true;
    }

    protected override void OnMouseMove(MouseEventArgs e)
    {
        var cell = Position(e.GetPosition(this));
        if (ReportMouse && (state.MouseTracking == 1003 || state.MouseTracking == 1002 && mouseButton is not null))
        {
            if (cell != reportedCell) MouseReport((mouseButton ?? 3) + 32, cell);
        }
        else if (IsMouseCaptured && mouseButton is null && cell != selectionEnd)
        {
            selectionEnd = cell;
            SelectionChanged();
        }
    }

    protected override void OnMouseUp(MouseButtonEventArgs e)
    {
        if (mouseButton is int button) MouseReport(button, Position(e.GetPosition(this)), release: true);
        mouseButton = null;
        if (IsMouseCaptured) ReleaseMouseCapture();
    }

    protected override void OnMouseWheel(MouseWheelEventArgs e)
    {
        var steps = Math.Clamp(Math.Abs(e.Delta) / 120, 1, 16);
        var direction = e.Delta > 0 ? 1 : -1;
        if (ReportMouse)
        {
            var cell = Position(e.GetPosition(this));
            for (var step = 0; step < steps; step++) MouseReport(direction > 0 ? 64 : 65, cell);
        }
        else if (state.Modes.HasFlag(TerminalModes.AlternateScroll) && state.Modes.HasFlag(TerminalModes.AlternateScreen) &&
            !Keyboard.Modifiers.HasFlag(ModifierKeys.Shift))
        {
            var prefix = state.Modes.HasFlag(TerminalModes.ApplicationCursor) ? "\u001bO" : "\u001b[";
            Send(string.Concat(Enumerable.Repeat(prefix + (direction > 0 ? "A" : "B"), steps * 3)));
        }
        else Scroll(direction * steps * 3);
        e.Handled = true;
    }

    private void Send(string text)
    {
        if (scrollback != 0) Scroll(-scrollback);
        if (selectionStart is not null)
        {
            selectionStart = selectionEnd = null;
            SelectionChanged();
        }
        Input?.Invoke(text);
    }

    private void Scroll(int lines)
    {
        var next = Math.Clamp(scrollback + lines, 0, state.History);
        if (next == scrollback) return;
        scrollback = next;
        selectionStart = selectionEnd = null;
        Refresh(true);
    }

    private (int Row, int Column) Position(Point point) => (
        Math.Clamp((int)((point.Y - Padding) / cellHeight), 0, state.Rows - 1),
        Math.Clamp((int)((point.X - Padding) / cellWidth), 0, state.Columns - 1));

    private bool ReportMouse => scrollback == 0 && state.MouseTracking != 0 && !Keyboard.Modifiers.HasFlag(ModifierKeys.Shift);

    private void MouseReport(int code, (int Row, int Column) position, bool release = false)
    {
        reportedCell = position;
        var modifiers = Keyboard.Modifiers;
        var mask = (modifiers.HasFlag(ModifierKeys.Shift) ? 4 : 0) |
                   (modifiers.HasFlag(ModifierKeys.Alt) ? 8 : 0) | (modifiers.HasFlag(ModifierKeys.Control) ? 16 : 0);
        if (state.Modes.HasFlag(TerminalModes.SgrMouse))
            Input?.Invoke($"\u001b[<{code | mask};{position.Column + 1};{position.Row + 1}{(release ? 'm' : 'M')}");
        else if (position.Column < 95 && position.Row < 95)
            Input?.Invoke($"\u001b[M{(char)(32 + ((release ? 3 : code) | mask))}{(char)(33 + position.Column)}{(char)(33 + position.Row)}");
    }

    private void SelectionChanged()
    {
        Array.Clear(drawings);
        InvalidateVisual();
    }

    private bool IsSelected(int row, int column)
    {
        if (selectionStart is not { } start || selectionEnd is not { } end || start == end) return false;
        if (start.CompareTo(end) > 0) (start, end) = (end, start);
        return (row, column).CompareTo(start) >= 0 && (row, column).CompareTo(end) <= 0;
    }

    private bool TryOpenLink((int Row, int Column) cell)
    {
        var address = Engine.Link(cell.Row, cell.Column, scrollback);
        if (address is null && Engine.LinkText(cell.Row, cell.Column, scrollback) is { } logicalLine)
        {
            foreach (Match match in Regex.Matches(logicalLine.Text, @"(?:https?://|file://|www\.)[^\s<>]+", RegexOptions.IgnoreCase))
                if (logicalLine.Offset >= match.Index && logicalLine.Offset < match.Index + match.Length)
                {
                    address = match.Value.TrimEnd('.', ',', ')', ']', '}');
                    if (address.StartsWith("www.", StringComparison.OrdinalIgnoreCase)) address = "https://" + address;
                    break;
                }
        }
        if (string.IsNullOrEmpty(address) || address.Any(char.IsControl) ||
            !Uri.TryCreate(address, UriKind.Absolute, out var url) ||
            !(url.Scheme is "http" or "https" && url.Host.Length > 0 ||
              url.IsFile && (url.Host.Length == 0 || url.Host.Equals("localhost", StringComparison.OrdinalIgnoreCase))))
            return false;
        OpenLink?.Invoke(url.AbsoluteUri);
        return true;
    }
}
