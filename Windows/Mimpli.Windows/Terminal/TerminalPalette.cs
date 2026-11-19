namespace Mimpli.Windows.Terminal;

internal sealed record TerminalColors(uint Background, uint Text, uint Selection);

internal sealed record TerminalPalette(TerminalColors Colors, uint Cursor, uint[] Ansi)
{
    private static readonly uint[] Ink = [0x1c2a3c, 0xf08a7e, 0x9fd39a, 0xf2dc8c, 0x8ab4e8, 0xc9a8e8, 0x86d0cc, 0xd6d8c6,
        0x5d7280, 0xff9f94, 0xb6e4ad, 0xfbe9a8, 0xa9c9f2, 0xdcc0f2, 0xa4e2dd, 0xf4f2de];
    private static readonly uint[] Paper = [0x0e1a33, 0xb23a2c, 0x2f6e3a, 0x8a6200, 0x255a9e, 0x7a3f96, 0x19656f, 0x5d6a6c,
        0x5a6b72, 0xc8483a, 0x3a8246, 0x9c7200, 0x3270b4, 0x8c52aa, 0x217783, 0x7d8a8a];
    private static readonly uint[] Dark = [0x20252d, 0xe27079, 0x90c78e, 0xe0ba7a, 0x7da9e4, 0xc697dd, 0x79c8ca, 0xc5cdd8,
        0x6b7481, 0xff8992, 0xa3df9d, 0xf8d28f, 0x96bbff, 0xdcb1f3, 0x94dfe0, 0xf1f4f8];
    private static readonly uint[] Light = [0x282621, 0xa12739, 0x2d693d, 0x775309, 0x305e9e, 0x774694, 0x1b6670, 0x62615a,
        0x59554d, 0xb93543, 0x337a3f, 0x855c07, 0x3465a7, 0x884d9c, 0x1e7380, 0x817c72];
    private static readonly uint[] Cube = [0, 95, 135, 175, 215, 255];

    internal static readonly string[] Names = ["Mimpli", "Midnight", "Forest", "Amber", "Paper", "Custom"];

    internal static TerminalPalette Create(string name, bool night, TerminalColors? custom)
    {
        var ink = new TerminalColors(0x070d20, 0xedebd5, 0x243c52);
        if (name == "Mimpli")
            return night ? new(ink, 0xf5dc78, Ink) : new(new(0xf6f3e4, 0x0e1a33, 0xd5dccd), 0x1f5160, Paper);
        var colors = name switch
        {
            "Midnight" => new(0x101525, 0xdde7ff, 0x344b76),
            "Forest" => new(0x101e17, 0xd8f3de, 0x315943),
            "Amber" => new(0x1b140f, 0xffcb82, 0x593c20),
            "Paper" => new(0xf8f4e9, 0x2b2926, 0xd6e2ef),
            "Custom" => custom ?? ink, _ => ink
        };
        var background = colors.Background;
        var brightness = ((background >> 16) & 255) * 299 + ((background >> 8) & 255) * 587 + (background & 255) * 114;
        return new(colors, colors.Text, brightness >= 150000 ? Light : Dark);
    }

    internal uint Resolve(uint packed, uint fallback)
    {
        if (packed == 0) return fallback;
        if ((packed & 0x01000000) != 0) return packed & 0xffffff;
        var index = packed - 1;
        if (index < 16) return Ansi[index];
        if (index >= 232) return (8 + (index - 232) * 10) * 0x010101;
        index -= 16;
        return (Cube[index / 36] << 16) | (Cube[index / 6 % 6] << 8) | Cube[index % 6];
    }
}
