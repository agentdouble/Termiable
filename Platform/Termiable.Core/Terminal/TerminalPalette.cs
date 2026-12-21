namespace Termiable.Core.Terminal;

public sealed record TerminalColors(uint Background, uint Text, uint Selection);

public sealed record TerminalPalette(TerminalColors Colors, uint Cursor, uint[] Ansi)
{
    private static readonly uint[] TermiableNightAnsi =
    [
        0x1C1C22, 0xFF6B57, 0x4ADE80, 0xFBBF24, 0x60A5FA, 0xC084FC, 0x2DD4BF, 0xE4E3DE,
        0x6D6D78, 0xFF8A7A, 0x86EFAC, 0xFDE047, 0x93C5FD, 0xD8B4FE, 0x5EEAD4, 0xFAFAF4
    ];

    private static readonly uint[] TermiableDayAnsi =
    [
        0x18181B, 0xDC2626, 0x15803D, 0xB45309, 0x1D4ED8, 0x7E22CE, 0x0F766E, 0x52525B,
        0x71717A, 0xEF4444, 0x16A34A, 0xD97706, 0x2563EB, 0x9333EA, 0x0D9488, 0x27272A
    ];

    private static readonly uint[] Dark =
    [
        0x20252D, 0xE27079, 0x90C78E, 0xE0BA7A, 0x7DA9E4, 0xC697DD, 0x79C8CA, 0xC5CDD8,
        0x6B7481, 0xFF8992, 0xA3DF9D, 0xF8D28F, 0x96BBFF, 0xDCB1F3, 0x94DFE0, 0xF1F4F8
    ];

    private static readonly uint[] Light =
    [
        0x282621, 0xA12739, 0x2D693D, 0x775309, 0x305E9E, 0x774694, 0x1B6670, 0x62615A,
        0x59554D, 0xB93543, 0x337A3F, 0x855C07, 0x3465A7, 0x884D9C, 0x1E7380, 0x817C72
    ];

    private static readonly uint[] Cube = [0, 95, 135, 175, 215, 255];

    public static readonly string[] Names = ["Termiable", "Midnight", "Forest", "Amber", "Paper", "Custom"];

    public static string NormalizeThemeName(string? name) =>
        name?.Trim().ToLowerInvariant() switch
        {
            "midnight" => "Midnight",
            "forest" => "Forest",
            "amber" => "Amber",
            "paper" => "Paper",
            "custom" => "Custom",
            _ => "Termiable" // Handles "Termiable", "Mimpli", "termia", null
        };

    public static TerminalPalette Create(string? name, bool night, TerminalColors? custom)
    {
        var normalized = NormalizeThemeName(name);
        var defaultNight = new TerminalColors(0x101013, 0xFAFAF4, 0x3A2416);
        var defaultDay = new TerminalColors(0xFBFBF8, 0x18181B, 0xF7D9C6);
        if (normalized == "Termiable")
        {
            return night
                ? new(defaultNight, 0xFF8204, TermiableNightAnsi)
                : new(defaultDay, 0xFA500F, TermiableDayAnsi);
        }

        var colors = normalized switch
        {
            "Midnight" => new(0x101525, 0xDDE7FF, 0x344B76),
            "Forest" => new(0x101E17, 0xD8F3DE, 0x315943),
            "Amber" => new(0x1B140F, 0xFFCB82, 0x593C20),
            "Paper" => new(0xF8F4E9, 0x2B2926, 0xD6E2EF),
            "Custom" => custom ?? defaultNight,
            _ => defaultNight
        };
        var background = colors.Background;
        var brightness = ((background >> 16) & 255) * 299 + ((background >> 8) & 255) * 587 + (background & 255) * 114;
        return new(colors, colors.Text, brightness >= 150000 ? Light : Dark);
    }

    public uint Resolve(uint packed, uint fallback)
    {
        if (packed == 0) return fallback;
        if ((packed & 0x01000000) != 0) return packed & 0xFFFFFF;
        var index = packed - 1;
        if (index < 16) return Ansi[index];
        if (index >= 232) return (8 + (index - 232) * 10) * 0x010101;
        index -= 16;
        return (Cube[index / 36] << 16) | (Cube[index / 6 % 6] << 8) | Cube[index % 6];
    }

    public static uint DimColor(uint rgb, uint background)
    {
        var r = (((rgb >> 16) & 0xFF) * 60 + ((background >> 16) & 0xFF) * 40) / 100;
        var g = (((rgb >> 8) & 0xFF) * 60 + ((background >> 8) & 0xFF) * 40) / 100;
        var b = ((rgb & 0xFF) * 60 + (background & 0xFF) * 40) / 100;
        return (r << 16) | (g << 8) | b;
    }
}
