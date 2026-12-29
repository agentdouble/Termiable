using System.Globalization;

namespace Termiable.Core.Voice;

/// <summary>The values Windows itself uses to register a shortcut.</summary>
[Flags]
public enum ShortcutModifiers { None = 0, Alt = 1, Control = 2, Shift = 4, Windows = 8 }

/// <summary>A combination that works from any application. <paramref name="Key"/> is a Windows virtual key.</summary>
public readonly record struct GlobalShortcut(ShortcutModifiers Modifiers, int Key)
{
    public const int Escape = 0x1B;

    // Saved name, French label.
    private static readonly Dictionary<int, (string Name, string Label)> Named = new()
    {
        [0x08] = ("Backspace", "Retour arrière"), [0x09] = ("Tab", "Tab"), [0x0D] = ("Enter", "Entrée"),
        [0x13] = ("Pause", "Pause"), [0x20] = ("Space", "Espace"), [0x21] = ("PageUp", "Page préc."),
        [0x22] = ("PageDown", "Page suiv."), [0x23] = ("End", "Fin"), [0x24] = ("Home", "Origine"),
        [0x25] = ("Left", "←"), [0x26] = ("Up", "↑"), [0x27] = ("Right", "→"), [0x28] = ("Down", "↓"),
        [0x2D] = ("Insert", "Inser"), [0x2E] = ("Delete", "Suppr"), [0x91] = ("ScrollLock", "Arrêt défil")
    };

    private static readonly (ShortcutModifiers Modifier, string Name, string Label)[] ModifierNames =
    [
        (ShortcutModifiers.Control, "Ctrl", "Ctrl"), (ShortcutModifiers.Alt, "Alt", "Alt"),
        (ShortcutModifiers.Shift, "Shift", "Maj"), (ShortcutModifiers.Windows, "Win", "Win")
    ];

    public static GlobalShortcut Default { get; } = new(ShortcutModifiers.Control | ShortcutModifiers.Alt, 0x20);

    private bool IsFunctionKey => Key is >= 0x70 and <= 0x87;

    /// <summary>A key used for typing needs Ctrl, Alt or Windows: alone, it could no longer be typed anywhere.</summary>
    public bool IsAllowed =>
        Key is > 0x07 and < 0xFF and not Escape && !IsModifier(Key) &&
        ((Modifiers & ~ShortcutModifiers.Shift) != 0 || IsFunctionKey || Key is 0x13 or 0x91);

    public static bool IsModifier(int key) =>
        key is >= 0x10 and <= 0x12 or 0x14 or 0x5B or 0x5C or >= 0xA0 and <= 0xA5;

    /// <summary>The saved form, such as <c>Ctrl+Alt+Space</c>.</summary>
    public override string ToString() => Join(static names => names.Name, KeyName(Key));

    /// <summary>The form shown to the user. <paramref name="character"/> names the keys that depend on the layout.</summary>
    public string Label(Func<int, string?>? character = null) =>
        Join(static names => names.Label, Named.TryGetValue(Key, out var names) ? names.Label : character?.Invoke(Key) ?? KeyName(Key));

    /// <summary>Null when the text is not a shortcut that can be used.</summary>
    public static GlobalShortcut? Parse(string? text)
    {
        var parts = (text ?? "").Split('+', StringSplitOptions.TrimEntries);
        var modifiers = ShortcutModifiers.None;
        foreach (var part in parts[..^1])
        {
            var found = ModifierNames.FirstOrDefault(names => names.Name.Equals(part, StringComparison.OrdinalIgnoreCase));
            if (found.Name is null)
                return null;
            modifiers |= found.Modifier;
        }
        return KeyFrom(parts[^1]) is { } key && new GlobalShortcut(modifiers, key) is { IsAllowed: true } shortcut ? shortcut : null;
    }

    private string Join(Func<(ShortcutModifiers Modifier, string Name, string Label), string> select, string key)
    {
        var modifiers = Modifiers;
        return string.Join('+', ModifierNames.Where(names => modifiers.HasFlag(names.Modifier)).Select(select).Append(key));
    }

    private static string KeyName(int key) => key switch
    {
        _ when Named.TryGetValue(key, out var names) => names.Name,
        >= '0' and <= '9' or >= 'A' and <= 'Z' => ((char)key).ToString(),
        >= 0x60 and <= 0x69 => "Num" + (key - 0x60),
        >= 0x70 and <= 0x87 => "F" + (key - 0x6F),
        _ => "VK" + key.ToString("X2", CultureInfo.InvariantCulture)
    };

    private static int? KeyFrom(string name)
    {
        for (var key = 1; key < 0xFF; key++)
        {
            if (KeyName(key).Equals(name, StringComparison.OrdinalIgnoreCase))
                return key;
        }
        return null;
    }
}
