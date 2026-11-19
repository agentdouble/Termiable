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
    private TerminalPalette palette = TerminalPalette.Create("Mimpli", true, null);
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

    internal void SetAppearance(TerminalPalette newPalette, double size)
    {
        palette = newPalette;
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
        drawing.DrawRectangle(Brush(palette.Colors.Background), null, new Rect(RenderSize));
        for (var row = 0; row < state.Rows; row++)
        {
            drawings[row] ??= DrawRow(row);
            drawing.DrawDrawing(drawings[row]);
        }
        if (scrollback == 0 && state.Modes.HasFlag(TerminalModes.CursorVisible))
        {
            var cursor = CellBounds(state.CursorRow, state.CursorColumn, 1);
            cursor.Width = IsKeyboardFocused ? 2 : 1;
            drawing.DrawRectangle(Brush(palette.Cursor), null, cursor);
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
                var foreground = palette.Resolve(cell.Foreground, palette.Colors.Text);
                var background = palette.Resolve(cell.Background, palette.Colors.Background);
                if (cell.Flags.HasFlag(CellFlags.Inverse)) (foreground, background) = (background, foreground);
                if (selected) background = palette.Colors.Selection;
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

    private static uint Mix(uint a, uint b) => ((a & 0xfefefe) >> 1) + ((b & 0xfefefe) >> 1);
}
