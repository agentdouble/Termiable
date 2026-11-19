using System.Globalization;
using System.Windows;
using System.Windows.Media;

namespace Mimpli.Windows.Terminal;

internal sealed partial class TerminalCanvas : FrameworkElement
{
    private readonly Typeface regular = new(new FontFamily("Cascadia Mono, Consolas"), FontStyles.Normal, FontWeights.Normal, FontStretches.Normal);
    private readonly Typeface bold = new(new FontFamily("Cascadia Mono, Consolas"), FontStyles.Normal, FontWeights.Bold, FontStretches.Normal);
    private readonly Dictionary<uint, SolidColorBrush> brushes = new();
    private DrawingGroup?[] drawings = [];
    private TerminalCell[]?[] rows = [];
    private TerminalState state;
    private int scrollback;
    private double cellWidth = 8;
    private double cellHeight = 18;
    private double fontSize = 14;
    private bool dark = true;
    private const double Padding = 8;

    internal TerminalEngine Engine { get; }
    internal event Action<int, int>? GridResized;
    internal event Action<string>? Input;
    internal event Action? Activated;
    internal event Action<string>? OpenLink;

    internal TerminalCanvas(TerminalEngine engine)
    {
        Engine = engine;
        Focusable = true;
        ClipToBounds = true;
        TextOptions.SetTextFormattingMode(this, TextFormattingMode.Display);
        Refresh(true);
    }

    internal void SetAppearance(bool night, double size)
    {
        dark = night;
        fontSize = Math.Clamp(size, 9, 30);
        ResizeGrid();
        Refresh(true);
    }

    protected override void OnRenderSizeChanged(SizeChangedInfo sizeInfo)
    {
        base.OnRenderSizeChanged(sizeInfo);
        ResizeGrid();
    }

    protected override void OnDpiChanged(DpiScale oldDpi, DpiScale newDpi)
    {
        base.OnDpiChanged(oldDpi, newDpi);
        ResizeGrid();
        Refresh(true);
    }

    private void ResizeGrid()
    {
        var probe = Format("M", regular, Brushes.White);
        cellWidth = probe.WidthIncludingTrailingWhitespace;
        cellHeight = Math.Ceiling(probe.Height);
        if (ActualWidth <= 2 * Padding || ActualHeight <= 2 * Padding) return;
        var columns = Math.Clamp((int)((ActualWidth - 2 * Padding) / cellWidth), 1, 512);
        var height = Math.Clamp((int)((ActualHeight - 2 * Padding) / cellHeight), 1, 512);
        if (columns == state.Columns && height == state.Rows) return;
        Engine.Resize(columns, height);
        GridResized?.Invoke(columns, height);
        Refresh(true);
    }

    internal void Refresh(bool redraw = false)
    {
        var next = Engine.State();
        if (drawings.Length != next.Rows || next.Columns != state.Columns)
        {
            drawings = new DrawingGroup?[next.Rows];
            rows = new TerminalCell[]?[next.Rows];
            selectionStart = selectionEnd = null;
            redraw = true;
        }
        if (scrollback > next.History)
        {
            scrollback = next.History;
            redraw = true;
        }
        var first = redraw || scrollback > 0 ? 0 : next.FirstDamage;
        var last = redraw || scrollback > 0 ? next.Rows - 1 : next.LastDamage;
        state = next;
        for (var row = first; row >= 0 && row <= last; row++)
        {
            drawings[row] = null;
            rows[row] = null;
        }
        InvalidateVisual();
    }

    protected override void OnRender(DrawingContext drawing)
    {
        drawing.DrawRectangle(Brush(dark ? 0x151d2au : 0xf8f2e7u), null, new Rect(RenderSize));
        for (var row = 0; row < state.Rows; row++)
        {
            drawings[row] ??= DrawRow(row);
            drawing.DrawDrawing(drawings[row]);
        }
        if (scrollback == 0 && state.Modes.HasFlag(TerminalModes.CursorVisible))
        {
            var cursor = CellBounds(state.CursorRow, state.CursorColumn, 1);
            cursor.Width = IsKeyboardFocused ? 2 : 1;
            drawing.DrawRectangle(Brush(dark ? 0xf1e5cfu : 0x26364bu), null, cursor);
        }
    }

    private DrawingGroup DrawRow(int row)
    {
        var group = new DrawingGroup();
        var cells = Cells(row);
        using (var drawing = group.Open())
        {
            for (var column = 0; column < cells.Length; column++)
            {
                var cell = cells[column];
                if (cell.Width == 0 && cell.Text is not null) continue;
                var selected = IsSelected(row, column) || cell.Width == 2 && IsSelected(row, column + 1);
                if (cell.Text is null && !selected) continue;
                var foreground = Resolve(cell.Foreground, dark ? 0xf1e5cfu : 0x253142u);
                var background = Resolve(cell.Background, dark ? 0x151d2au : 0xf8f2e7u);
                if (cell.Flags.HasFlag(CellFlags.Inverse)) (foreground, background) = (background, foreground);
                if (selected) background = dark ? 0x405775u : 0xc8d6e7u;
                var rectangle = CellBounds(row, column, Math.Max(1, cell.Width));
                if (selected || cell.Background != 0 || cell.Flags.HasFlag(CellFlags.Inverse))
                    drawing.DrawRectangle(Brush(background), null, rectangle);
                if (string.IsNullOrEmpty(cell.Text)) continue;
                if (cell.Flags.HasFlag(CellFlags.Dim)) foreground = Mix(foreground, background);
                var face = cell.Flags.HasFlag(CellFlags.Bold) ? bold : regular;
                var text = Format(cell.Text, face, Brush(foreground));
                if (cell.Flags.HasFlag(CellFlags.Underline)) text.SetTextDecorations(TextDecorations.Underline);
                drawing.DrawText(text, rectangle.TopLeft);
            }
        }
        group.Freeze();
        return group;
    }

    private TerminalCell[] Cells(int row) => rows[row] ??= Engine.Row(row, scrollback, state.Columns);

    private Rect CellBounds(int row, int column, int width) =>
        new(Padding + column * cellWidth, Padding + row * cellHeight, width * cellWidth, cellHeight);

    private FormattedText Format(string text, Typeface face, Brush brush) => new(text, CultureInfo.CurrentUICulture,
        FlowDirection.LeftToRight, face, fontSize, brush, VisualTreeHelper.GetDpi(this).PixelsPerDip);

    private SolidColorBrush Brush(uint rgb)
    {
        if (brushes.TryGetValue(rgb, out var brush)) return brush;
        brush = new(Color.FromRgb((byte)(rgb >> 16), (byte)(rgb >> 8), (byte)rgb));
        brush.Freeze();
        if (brushes.Count >= 1024) brushes.Clear();
        brushes[rgb] = brush;
        return brush;
    }

    private static readonly uint[] Ansi = [0x282c34, 0xe06c75, 0x98c379, 0xe5c07b, 0x61afef, 0xc678dd,
        0x56b6c2, 0xabb2bf, 0x636d83, 0xff7a85, 0xb0dc92, 0xffd48c, 0x7ac1ff, 0xe099f2, 0x70d4df, 0xffffff];
    private static readonly uint[] Cube = [0, 95, 135, 175, 215, 255];

    private static uint Resolve(uint packed, uint fallback)
    {
        if (packed == 0) return fallback;
        if ((packed & 0x01000000) != 0) return packed & 0xffffff;
        var index = packed - 1;
        if (index < 16) return Ansi[index];
        if (index >= 232) return (8 + (index - 232) * 10) * 0x010101;
        index -= 16;
        return (Cube[index / 36] << 16) | (Cube[index / 6 % 6] << 8) | Cube[index % 6];
    }

    private static uint Mix(uint a, uint b) => ((a & 0xfefefe) >> 1) + ((b & 0xfefefe) >> 1);
}
