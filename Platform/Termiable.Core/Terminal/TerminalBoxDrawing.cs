namespace Termiable.Core.Terminal;

public readonly record struct BoxRect(double X, double Y, double Width, double Height, double Opacity = 1.0);
public readonly record struct BoxLine(double X1, double Y1, double X2, double Y2, double Thickness);

/// <summary>
/// Vector box-drawing (U+2500..U+257F) and block-element (U+2580..U+259F) geometry solver.
/// Ensures gap-free TUI borders and crisp AGY/Codex/Claude block art across WPF and GTK4/Cairo.
/// </summary>
public static class TerminalBoxDrawing
{
    public static bool IsCustomGlyph(string? text, out int codepoint)
    {
        codepoint = 0;
        if (string.IsNullOrEmpty(text)) return false;
        var enumerator = text.EnumerateRunes();
        if (!enumerator.MoveNext()) return false;
        var first = enumerator.Current.Value;
        if (enumerator.MoveNext()) return false;
        if (first is >= 0x2500 and <= 0x259F)
        {
            codepoint = first;
            return true;
        }
        return false;
    }

    public static List<BoxRect> ResolveBlockRects(int cp, double x, double y, double w, double h)
    {
        var list = new List<BoxRect>(4);
        if (cp is < 0x2580 or > 0x259F) return list;
        var hw = w * 0.5;
        var hh = h * 0.5;
        switch (cp)
        {
            case 0x2580: list.Add(new(x, y, w, hh)); break; // ▀
            case >= 0x2581 and <= 0x2587:
            {
                var frac = (cp - 0x2580) / 8.0;
                var bh = h * frac;
                list.Add(new(x, y + h - bh, w, bh));
                break;
            }
            case 0x2588: list.Add(new(x, y, w, h)); break; // █
            case >= 0x2589 and <= 0x258F:
            {
                var frac = (0x2590 - cp) / 8.0;
                list.Add(new(x, y, w * frac, h));
                break;
            }
            case 0x2590: list.Add(new(x + hw, y, w - hw, h)); break; // ▐
            case 0x2591: list.Add(new(x, y, w, h, 0.25)); break; // ░
            case 0x2592: list.Add(new(x, y, w, h, 0.50)); break; // ▒
            case 0x2593: list.Add(new(x, y, w, h, 0.75)); break; // ▓
            case 0x2594: list.Add(new(x, y, w, h / 8.0)); break; // ▔
            case 0x2595: list.Add(new(x + w * 7.0 / 8.0, y, w / 8.0, h)); break; // ▕
            default:
            {
                // Quadrants U+2596..U+259F
                var mask = cp switch
                {
                    0x2596 => 0b0100, // ▖ LL
                    0x2597 => 0b1000, // ▗ LR
                    0x2598 => 0b0001, // ▘ UL
                    0x2599 => 0b1101, // ▙ UL+LL+LR
                    0x259A => 0b1001, // ▚ UL+LR
                    0x259B => 0b0111, // ▛ UL+UR+LL
                    0x259C => 0b1011, // ▜ UL+UR+LR
                    0x259D => 0b0010, // ▝ UR
                    0x259E => 0b0110, // ▞ UR+LL
                    0x259F => 0b1110, // ▟ UR+LL+LR
                    _ => 0
                };
                if ((mask & 1) != 0) list.Add(new(x, y, hw, hh));
                if ((mask & 2) != 0) list.Add(new(x + hw, y, w - hw, hh));
                if ((mask & 4) != 0) list.Add(new(x, y + hh, hw, h - hh));
                if ((mask & 8) != 0) list.Add(new(x + hw, y + hh, w - hw, h - hh));
                break;
            }
        }
        return list;
    }

    /// <summary>
    /// Resolves common light/heavy/double/rounded box-drawing characters (U+2500..U+257F) into crisp segments.
    /// Returns false for rare diagonal/dashed glyphs so callers can fall back to font rendering.
    /// </summary>
    public static bool TryResolveBoxLines(int cp, double x, double y, double w, double h, out List<BoxLine> lines)
    {
        lines = [];
        if (cp is < 0x2500 or > 0x257F) return false;
        var cx = x + Math.Floor(w * 0.5) + 0.5;
        var cy = y + Math.Floor(h * 0.5) + 0.5;
        var light = Math.Max(1.0, Math.Round(h / 16.0));
        var heavy = Math.Max(2.0, light * 2.0);

        // Encode arms: 0=none, 1=light, 2=heavy, 3=double for (Left, Right, Up, Down)
        var arms = cp switch
        {
            0x2500 => (1, 1, 0, 0), // ─
            0x2501 => (2, 2, 0, 0), // ━
            0x2502 => (0, 0, 1, 1), // │
            0x2503 => (0, 0, 2, 2), // ┃
            0x250C or 0x256D => (0, 1, 0, 1), // ┌ ╭
            0x250F => (0, 2, 0, 2), // ┏
            0x2510 or 0x256E => (1, 0, 0, 1), // ┐ ╮
            0x2513 => (2, 0, 0, 2), // ┓
            0x2514 or 0x2570 => (0, 1, 1, 0), // └ ╰
            0x2517 => (0, 2, 2, 0), // ┗
            0x2518 or 0x256F => (1, 0, 1, 0), // ┘ ╯
            0x251B => (2, 0, 2, 0), // ┛
            0x251C => (0, 1, 1, 1), // ├
            0x2523 => (0, 2, 2, 2), // ┣
            0x2524 => (1, 0, 1, 1), // ┤
            0x252B => (2, 0, 2, 2), // ┫
            0x252C => (1, 1, 0, 1), // ┬
            0x2533 => (2, 2, 0, 2), // ┳
            0x2534 => (1, 1, 1, 0), // ┴
            0x253B => (2, 2, 2, 0), // ┻
            0x253C => (1, 1, 1, 1), // ┼
            0x254B => (2, 2, 2, 2), // ╋
            0x2550 => (3, 3, 0, 0), // ═
            0x2551 => (0, 0, 3, 3), // ║
            0x2554 => (0, 3, 0, 3), // ╔
            0x2557 => (3, 0, 0, 3), // ╗
            0x255A => (0, 3, 3, 0), // ╚
            0x255D => (3, 0, 3, 0), // ╝
            0x2560 => (0, 3, 3, 3), // ╠
            0x2563 => (3, 0, 3, 3), // ╣
            0x2566 => (3, 3, 0, 3), // ╦
            0x2569 => (3, 3, 3, 0), // ╩
            0x256C => (3, 3, 3, 3), // ╬
            0x2574 => (1, 0, 0, 0), // ╴
            0x2575 => (0, 0, 1, 0), // ╵
            0x2576 => (0, 1, 0, 0), // ╶
            0x2577 => (0, 0, 0, 1), // ╷
            0x2578 => (2, 0, 0, 0), // ╸
            0x2579 => (0, 0, 2, 0), // ╹
            0x257A => (0, 2, 0, 0), // ╺
            0x257B => (0, 0, 0, 2), // ╻
            _ => (0, 0, 0, 0)
        };

        if (arms == (0, 0, 0, 0)) return false;
        var (left, right, up, down) = arms;
        var gap = Math.Max(1.5, light * 1.4);

        AddHorizontal(lines, left, x, cx, cy, light, heavy, gap);
        AddHorizontal(lines, right, cx, x + w, cy, light, heavy, gap);
        AddVertical(lines, up, y, cy, cx, light, heavy, gap);
        AddVertical(lines, down, cy, y + h, cx, light, heavy, gap);
        return true;
    }

    private static void AddHorizontal(List<BoxLine> lines, int style, double x1, double x2, double cy, double light, double heavy, double gap)
    {
        switch (style)
        {
            case 1: lines.Add(new(x1, cy, x2, cy, light)); break;
            case 2: lines.Add(new(x1, cy, x2, cy, heavy)); break;
            case 3:
                lines.Add(new(x1, cy - gap, x2, cy - gap, light));
                lines.Add(new(x1, cy + gap, x2, cy + gap, light));
                break;
        }
    }

    private static void AddVertical(List<BoxLine> lines, int style, double y1, double y2, double cx, double light, double heavy, double gap)
    {
        switch (style)
        {
            case 1: lines.Add(new(cx, y1, cx, y2, light)); break;
            case 2: lines.Add(new(cx, y1, cx, y2, heavy)); break;
            case 3:
                lines.Add(new(cx - gap, y1, cx - gap, y2, light));
                lines.Add(new(cx + gap, y1, cx + gap, y2, light));
                break;
        }
    }
}
