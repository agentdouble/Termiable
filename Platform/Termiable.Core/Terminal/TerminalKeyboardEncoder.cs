using System.Text;

namespace Termiable.Core.Terminal;

public enum TerminalSpecialKey
{
    None = 0,
    Enter,
    Tab,
    Backspace,
    Escape,
    Up,
    Down,
    Right,
    Left,
    Home,
    End,
    Insert,
    Delete,
    PageUp,
    PageDown,
    F1,
    F2,
    F3,
    F4,
    F5,
    F6,
    F7,
    F8,
    F9,
    F10,
    F11,
    F12,
    Space
}

[Flags]
public enum TerminalKeyModifiers
{
    None = 0,
    Shift = 1,
    Alt = 2,
    Control = 4,
    Super = 8
}

public enum TerminalKeyEventType
{
    Press = 1,
    Repeat = 2,
    Release = 3
}

/// <summary>
/// Full VT / xterm / modifyOtherKeys / Kitty Keyboard Protocol encoder shared between Windows (WPF) and Linux (GTK4).
/// Preserves Alt+Enter, Alt+Backspace, Alt+Escape, Shift+Tab, Shift+Enter, non-alpha Ctrl chords, and AZERTY base keys.
/// </summary>
public static class TerminalKeyboardEncoder
{
    public static byte[] EncodePaste(string text, bool bracketedPaste)
    {
        if (string.IsNullOrEmpty(text)) return [];
        var normalized = text.Replace("\r\n", "\r").Replace('\n', '\r');
        if (!bracketedPaste)
            return Encoding.UTF8.GetBytes(normalized);
        // Strip embedded bracketed-paste end markers for safety.
        var safe = normalized.Replace("\u001b[201~", "", StringComparison.Ordinal)
                             .Replace("\u001b[200~", "", StringComparison.Ordinal);
        return Encoding.UTF8.GetBytes($"\u001b[200~{safe}\u001b[201~");
    }

    public static byte[]? EncodeKey(
        TerminalSpecialKey special,
        string? text,
        int baseLayoutCodepoint,
        int shiftedCodepoint,
        TerminalKeyModifiers modifiers,
        TerminalKeyEventType eventType,
        bool applicationCursor,
        KittyKeyboardFlags kittyFlags,
        int modifyOtherKeys)
    {
        var reportEvents = kittyFlags.HasFlag(KittyKeyboardFlags.ReportEventTypes);
        if (eventType == TerminalKeyEventType.Release && (!reportEvents || kittyFlags == KittyKeyboardFlags.None))
            return null;

        // 1. Kitty Keyboard Protocol (progressive enhancement used by agy, Helix, Bubble Tea v2, modern TUIs).
        if (kittyFlags != KittyKeyboardFlags.None)
        {
            var kitty = EncodeKitty(special, text, baseLayoutCodepoint, shiftedCodepoint, modifiers, eventType, kittyFlags);
            if (kitty is not null)
                return Encoding.UTF8.GetBytes(kitty);
        }

        if (eventType == TerminalKeyEventType.Release)
            return null;

        var shift = modifiers.HasFlag(TerminalKeyModifiers.Shift);
        var alt = modifiers.HasFlag(TerminalKeyModifiers.Alt);
        var ctrl = modifiers.HasFlag(TerminalKeyModifiers.Control);
        var modParam = 1 + (shift ? 1 : 0) + (alt ? 2 : 0) + (ctrl ? 4 : 0);

        // 2. Special / Functional keys
        if (special != TerminalSpecialKey.None)
        {
            switch (special)
            {
                case TerminalSpecialKey.Enter:
                    if (modifyOtherKeys >= 1 && (shift || ctrl))
                        return Encoding.ASCII.GetBytes($"\u001b[27;{modParam};13~");
                    if (shift && !ctrl && !alt)
                        return Encoding.ASCII.GetBytes("\r");
                    return Encoding.ASCII.GetBytes(alt ? "\u001b\r" : "\r");

                case TerminalSpecialKey.Tab:
                    if (shift)
                        return Encoding.ASCII.GetBytes(alt ? "\u001b\u001b[Z" : "\u001b[Z");
                    if (modifyOtherKeys >= 2 && ctrl)
                        return Encoding.ASCII.GetBytes($"\u001b[27;{modParam};9~");
                    return Encoding.ASCII.GetBytes(alt ? "\u001b\t" : "\t");

                case TerminalSpecialKey.Backspace:
                    if (ctrl)
                        return Encoding.ASCII.GetBytes(alt ? "\u001b\u0008" : "\u0008");
                    return Encoding.ASCII.GetBytes(alt ? "\u001b\u007f" : "\u007f");

                case TerminalSpecialKey.Escape:
                    if (modifyOtherKeys >= 1 && (shift || ctrl))
                        return Encoding.ASCII.GetBytes($"\u001b[27;{modParam};27~");
                    return Encoding.ASCII.GetBytes(alt ? "\u001b\u001b" : "\u001b");

                case TerminalSpecialKey.Space:
                    if (ctrl)
                        return alt ? [0x1b, 0x00] : [0x00];
                    return Encoding.ASCII.GetBytes(alt ? "\u001b " : " ");

                case TerminalSpecialKey.Up:
                case TerminalSpecialKey.Down:
                case TerminalSpecialKey.Right:
                case TerminalSpecialKey.Left:
                case TerminalSpecialKey.Home:
                case TerminalSpecialKey.End:
                {
                    var letter = special switch
                    {
                        TerminalSpecialKey.Up => 'A',
                        TerminalSpecialKey.Down => 'B',
                        TerminalSpecialKey.Right => 'C',
                        TerminalSpecialKey.Left => 'D',
                        TerminalSpecialKey.Home => 'H',
                        _ => 'F'
                    };
                    if (modParam > 1)
                        return Encoding.ASCII.GetBytes($"\u001b[1;{modParam}{letter}");
                    return Encoding.ASCII.GetBytes(applicationCursor ? $"\u001bO{letter}" : $"\u001b[{letter}");
                }

                case TerminalSpecialKey.Insert:
                case TerminalSpecialKey.Delete:
                case TerminalSpecialKey.PageUp:
                case TerminalSpecialKey.PageDown:
                case TerminalSpecialKey.F5:
                case TerminalSpecialKey.F6:
                case TerminalSpecialKey.F7:
                case TerminalSpecialKey.F8:
                case TerminalSpecialKey.F9:
                case TerminalSpecialKey.F10:
                case TerminalSpecialKey.F11:
                case TerminalSpecialKey.F12:
                {
                    var tildeCode = special switch
                    {
                        TerminalSpecialKey.Insert => 2,
                        TerminalSpecialKey.Delete => 3,
                        TerminalSpecialKey.PageUp => 5,
                        TerminalSpecialKey.PageDown => 6,
                        TerminalSpecialKey.F5 => 15,
                        TerminalSpecialKey.F6 => 17,
                        TerminalSpecialKey.F7 => 18,
                        TerminalSpecialKey.F8 => 19,
                        TerminalSpecialKey.F9 => 20,
                        TerminalSpecialKey.F10 => 21,
                        TerminalSpecialKey.F11 => 23,
                        _ => 24
                    };
                    return Encoding.ASCII.GetBytes(modParam > 1
                        ? $"\u001b[{tildeCode};{modParam}~"
                        : $"\u001b[{tildeCode}~");
                }

                case TerminalSpecialKey.F1:
                case TerminalSpecialKey.F2:
                case TerminalSpecialKey.F3:
                case TerminalSpecialKey.F4:
                {
                    var pf = (char)('P' + (special - TerminalSpecialKey.F1));
                    return Encoding.ASCII.GetBytes(modParam > 1
                        ? $"\u001b[1;{modParam}{pf}"
                        : $"\u001bO{pf}");
                }
            }
        }

        // 3. Control chords (Ctrl+A..Z, Ctrl+[, Ctrl+\, Ctrl+], Ctrl+^, Ctrl+_, Ctrl+/, Ctrl+?)
        if (ctrl)
        {
            var cp = baseLayoutCodepoint > 0 ? baseLayoutCodepoint : FirstScalar(text);
            if (cp > 0)
            {
                if (modifyOtherKeys == 2 && shift)
                    return Encoding.ASCII.GetBytes($"\u001b[27;{modParam};{cp}~");

                var controlByte = ControlByteFor(cp);
                if (controlByte is byte b)
                    return alt ? [0x1b, b] : [b];

                if (modifyOtherKeys >= 1)
                    return Encoding.ASCII.GetBytes($"\u001b[27;{modParam};{cp}~");
            }
        }

        // 4. Printable text (with optional Alt ESC prefix)
        if (!string.IsNullOrEmpty(text))
        {
            if (alt && text.Length == 1 && text[0] < 0x80)
                return Encoding.UTF8.GetBytes("\u001b" + text);
            return Encoding.UTF8.GetBytes(text);
        }

        if (alt && baseLayoutCodepoint is >= 0x20 and <= 0x7E)
            return [0x1b, (byte)baseLayoutCodepoint];

        return null;
    }

    private static string? EncodeKitty(
        TerminalSpecialKey special,
        string? text,
        int baseLayoutCodepoint,
        int shiftedCodepoint,
        TerminalKeyModifiers modifiers,
        TerminalKeyEventType eventType,
        KittyKeyboardFlags flags)
    {
        var shift = modifiers.HasFlag(TerminalKeyModifiers.Shift);
        var alt = modifiers.HasFlag(TerminalKeyModifiers.Alt);
        var ctrl = modifiers.HasFlag(TerminalKeyModifiers.Control);
        var super = modifiers.HasFlag(TerminalKeyModifiers.Super);
        var mod = 1 + (shift ? 1 : 0) + (alt ? 2 : 0) + (ctrl ? 4 : 0) + (super ? 8 : 0);

        var reportEvents = flags.HasFlag(KittyKeyboardFlags.ReportEventTypes);
        var reportAlt = flags.HasFlag(KittyKeyboardFlags.ReportAlternateKeys);
        var reportAll = flags.HasFlag(KittyKeyboardFlags.ReportAllKeys);
        var reportText = flags.HasFlag(KittyKeyboardFlags.ReportAssociatedText);

        // Functional keys in Kitty protocol
        if (special != TerminalSpecialKey.None && special != TerminalSpecialKey.Space)
        {
            var (code, suffix) = KittyFunctionalKey(special);
            if (!reportAll && mod == 1 && eventType == TerminalKeyEventType.Press)
            {
                if (special == TerminalSpecialKey.Enter) return "\r";
                if (special == TerminalSpecialKey.Tab) return "\t";
                if (special == TerminalSpecialKey.Backspace) return "\u007f";
            }

            if (suffix != 'u' && code == 1 && mod == 1 && (!reportEvents || eventType == TerminalKeyEventType.Press))
                return $"\u001b[{suffix}";

            var modPart = mod > 1 || (reportEvents && eventType != TerminalKeyEventType.Press)
                ? (reportEvents && eventType != TerminalKeyEventType.Press ? $"{mod}:{(int)eventType}" : $"{mod}")
                : "";

            if (suffix == 'u')
                return modPart.Length > 0 ? $"\u001b[{code};{modPart}u" : $"\u001b[{code}u";
            if (code == 1)
                return modPart.Length > 0 ? $"\u001b[1;{modPart}{suffix}" : $"\u001b[{suffix}";
            return modPart.Length > 0 ? $"\u001b[{code};{modPart}{suffix}" : $"\u001b[{code}{suffix}";
        }

        // Printable / Space / Character keys
        var keyCp = special == TerminalSpecialKey.Space ? 32 :
            (baseLayoutCodepoint > 0 ? char.ToLowerInvariant((char)Math.Min(baseLayoutCodepoint, char.MaxValue)) : FirstScalar(text));
        if (keyCp <= 0) return null;

        var plainPress = !alt && !ctrl && !super && eventType == TerminalKeyEventType.Press;
        if (!reportAll && plainPress && !string.IsNullOrEmpty(text))
            return text;

        var keyField = new StringBuilder();
        keyField.Append(keyCp);
        if (reportAlt)
        {
            var hasShift = shift && shiftedCodepoint > 0 && shiftedCodepoint != keyCp;
            var hasBase = baseLayoutCodepoint > 0 && baseLayoutCodepoint != keyCp;
            if (hasShift || hasBase)
            {
                keyField.Append(':');
                if (hasShift) keyField.Append(shiftedCodepoint);
                if (hasBase)
                {
                    keyField.Append(':');
                    keyField.Append(baseLayoutCodepoint);
                }
            }
        }

        var hasEvent = reportEvents && eventType != TerminalKeyEventType.Press;
        var associatedText = reportText && !ctrl && !alt && !super && eventType != TerminalKeyEventType.Release && !string.IsNullOrEmpty(text)
            ? string.Join(':', text.EnumerateRunes().Select(r => r.Value))
            : "";

        var sb = new StringBuilder("\u001b[");
        sb.Append(keyField);
        if (mod > 1 || hasEvent || associatedText.Length > 0)
        {
            sb.Append(';');
            if (mod > 1 || hasEvent) sb.Append(mod);
            if (hasEvent)
            {
                sb.Append(':');
                sb.Append((int)eventType);
            }
            if (associatedText.Length > 0)
            {
                sb.Append(';');
                sb.Append(associatedText);
            }
        }
        sb.Append('u');
        return sb.ToString();
    }

    private static (int Code, char Suffix) KittyFunctionalKey(TerminalSpecialKey key) => key switch
    {
        TerminalSpecialKey.Escape => (27, 'u'),
        TerminalSpecialKey.Enter => (13, 'u'),
        TerminalSpecialKey.Tab => (9, 'u'),
        TerminalSpecialKey.Backspace => (127, 'u'),
        TerminalSpecialKey.Insert => (2, '~'),
        TerminalSpecialKey.Delete => (3, '~'),
        TerminalSpecialKey.Left => (1, 'D'),
        TerminalSpecialKey.Right => (1, 'C'),
        TerminalSpecialKey.Up => (1, 'A'),
        TerminalSpecialKey.Down => (1, 'B'),
        TerminalSpecialKey.PageUp => (5, '~'),
        TerminalSpecialKey.PageDown => (6, '~'),
        TerminalSpecialKey.Home => (1, 'H'),
        TerminalSpecialKey.End => (1, 'F'),
        TerminalSpecialKey.F1 => (1, 'P'),
        TerminalSpecialKey.F2 => (1, 'Q'),
        TerminalSpecialKey.F3 => (13, '~'),
        TerminalSpecialKey.F4 => (1, 'S'),
        TerminalSpecialKey.F5 => (15, '~'),
        TerminalSpecialKey.F6 => (17, '~'),
        TerminalSpecialKey.F7 => (18, '~'),
        TerminalSpecialKey.F8 => (19, '~'),
        TerminalSpecialKey.F9 => (20, '~'),
        TerminalSpecialKey.F10 => (21, '~'),
        TerminalSpecialKey.F11 => (23, '~'),
        TerminalSpecialKey.F12 => (24, '~'),
        _ => (0, 'u')
    };

    private static byte? ControlByteFor(int cp)
    {
        var c = char.ToUpperInvariant((char)Math.Clamp(cp, 0, 0xFFFF));
        if (c is >= 'A' and <= 'Z') return (byte)(c - 'A' + 1);
        return c switch
        {
            '@' or '2' or ' ' => 0x00,
            '[' or '3' => 0x1b,
            '\\' or '4' => 0x1c,
            ']' or '5' => 0x1d,
            '^' or '6' => 0x1e,
            '_' or '/' or '7' => 0x1f,
            '?' or '8' => 0x7f,
            _ => null
        };
    }

    private static int FirstScalar(string? text)
    {
        if (string.IsNullOrEmpty(text)) return 0;
        foreach (var rune in text.EnumerateRunes())
            return rune.Value;
        return 0;
    }
}
