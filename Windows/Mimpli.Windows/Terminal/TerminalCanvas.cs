using System.Globalization;
using System.Windows;
using System.Windows.Media;
using Termiable.Core.Terminal;

namespace Mimpli.Windows.Terminal;

internal sealed partial class TerminalCanvas : FrameworkElement
{
    private static readonly FontFamily TerminalFontFamily = new("Cascadia Mono, Consolas, Courier New");
    private readonly Typeface regular = new(TerminalFontFamily, FontStyles.Normal, FontWeights.Normal, FontStretches.Normal);
    private readonly Typeface bold = new(TerminalFontFamily, FontStyles.Normal, FontWeights.Bold, FontStretches.Normal);
    private readonly Typeface italic = new(TerminalFontFamily, FontStyles.Italic, FontWeights.Normal, FontStretches.Normal);
    private readonly Typeface boldItalic = new(TerminalFontFamily, FontStyles.Italic, FontWeights.Bold, FontStretches.Normal);

    private static readonly DashStyle DottedDash = CreateFrozenDash([1.0, 2.0]);
    private static readonly DashStyle DashedDash = CreateFrozenDash([3.0, 2.0]);

    private readonly Dictionary<uint, SolidColorBrush> brushes = [];
    private DrawingGroup?[] drawings = [];
    private TerminalCell[]?[] rows = [];
    private TerminalState state;
    private int scrollback;
    private double cellWidth = 8;
    private double cellHeight = 18;
    private double fontSize = 13.5;
    private TerminalPalette palette = TerminalPalette.Create("Termiable", true, null);
    private const double Padding = 8;

    internal TerminalEngine Engine { get; }
    internal int Columns => Math.Max(1, state.Columns);
    internal int Rows => Math.Max(1, state.Rows);
    internal event Action<int, int, int, int>? GridResized;
    internal event Action<byte[]>? RawInput;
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
        var themeReply = Engine.SetTheme(palette.Colors.Text, palette.Colors.Background, palette.Cursor);
        if (themeReply is { Length: > 0 })
            RawInput?.Invoke(themeReply);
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
        var dpi = VisualTreeHelper.GetDpi(this).PixelsPerDip;
        var probe = Format("M", regular, Brushes.White, dpi);
        cellWidth = Math.Max(4.0, probe.WidthIncludingTrailingWhitespace);
        cellHeight = Math.Max(8.0, Math.Ceiling(probe.Height));
        var pxWidth = Math.Max(1, (int)Math.Round(cellWidth * dpi));
        var pxHeight = Math.Max(1, (int)Math.Round(cellHeight * dpi));
        Engine.SetCellPixels(pxWidth, pxHeight);

        if (ActualWidth <= 2 * Padding || ActualHeight <= 2 * Padding)
            return;

        var columns = Math.Clamp((int)((ActualWidth - 2 * Padding) / cellWidth), 1, 512);
        var rowCount = Math.Clamp((int)((ActualHeight - 2 * Padding) / cellHeight), 1, 512);
        if (columns == state.Columns && rowCount == state.Rows)
            return;

        Engine.Resize(columns, rowCount);
        GridResized?.Invoke(columns, rowCount, columns * pxWidth, rowCount * pxHeight);
        Refresh(true);
    }

    internal void Refresh(bool redraw = false) => ApplyState(Engine.State(), redraw);

    internal void ApplyState(TerminalState next, bool redraw = false)
    {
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
        for (var row = first; row >= 0 && row <= last && row < drawings.Length; row++)
        {
            drawings[row] = null;
            rows[row] = null;
        }
        InvalidateVisual();
    }

    protected override void OnRender(DrawingContext drawing)
    {
        drawing.DrawRectangle(Brush(palette.Colors.Background), null, new Rect(RenderSize));
        var dpi = VisualTreeHelper.GetDpi(this).PixelsPerDip;
        for (var row = 0; row < state.Rows && row < drawings.Length; row++)
        {
            drawings[row] ??= DrawRow(row, dpi);
            drawing.DrawDrawing(drawings[row]);
        }

        if (scrollback == 0 && state.Modes.HasFlag(TerminalModes.CursorVisible) &&
            (uint)state.CursorRow < (uint)state.Rows &&
            (uint)state.CursorColumn < (uint)state.Columns)
        {
            var ext = Engine.ExtendedState();
            var cursorCells = Cells(state.CursorRow);
            var cursorCell = (uint)state.CursorColumn < (uint)cursorCells.Length
                ? cursorCells[state.CursorColumn]
                : default;
            var widthCells = Math.Max(1, cursorCell.Width);
            var cursorRect = CellBounds(state.CursorRow, state.CursorColumn, widthCells);
            var cursorBrush = Brush(palette.Cursor);

            switch (ext.CursorShape)
            {
                case TerminalCursorShape.Underline:
                {
                    var barHeight = IsKeyboardFocused ? 2.0 : 1.0;
                    drawing.DrawRectangle(
                        cursorBrush,
                        null,
                        new Rect(cursorRect.Left, cursorRect.Bottom - barHeight, cursorRect.Width, barHeight));
                    break;
                }

                case TerminalCursorShape.Bar:
                {
                    var barWidth = IsKeyboardFocused ? 2.0 : 1.0;
                    drawing.DrawRectangle(
                        cursorBrush,
                        null,
                        new Rect(cursorRect.Left, cursorRect.Top, barWidth, cursorRect.Height));
                    break;
                }

                case TerminalCursorShape.Block:
                default:
                {
                    if (IsKeyboardFocused)
                    {
                        drawing.DrawRectangle(cursorBrush, null, cursorRect);
                        if (!string.IsNullOrEmpty(cursorCell.Text) && !cursorCell.Flags.HasFlag(CellFlags.Hidden))
                        {
                            var contrast = Brush(palette.Colors.Background);
                            var face = SelectTypeface(cursorCell.Flags);
                            drawing.DrawText(Format(cursorCell.Text, face, contrast, dpi), cursorRect.TopLeft);
                        }
                    }
                    else
                    {
                        var pen = new Pen(cursorBrush, 1.0);
                        pen.Freeze();
                        var hollow = new Rect(
                            cursorRect.Left + 0.5,
                            cursorRect.Top + 0.5,
                            Math.Max(1.0, cursorRect.Width - 1.0),
                            Math.Max(1.0, cursorRect.Height - 1.0));
                        drawing.DrawRectangle(null, pen, hollow);
                    }
                    break;
                }
            }
        }
    }

    private DrawingGroup DrawRow(int row, double dpi)
    {
        var group = new DrawingGroup();
        var cells = Cells(row);
        using (var drawing = group.Open())
        {
            for (var column = 0; column < cells.Length; column++)
            {
                var cell = cells[column];
                if (cell.Width == 0 && cell.Text is not null)
                    continue;

                var selected = IsSelected(row, column) || (cell.Width == 2 && IsSelected(row, column + 1));
                if (cell.Text is null && !selected && cell.Background == 0 && !cell.Flags.HasFlag(CellFlags.Inverse))
                    continue;

                var foreground = palette.Resolve(cell.Foreground, palette.Colors.Text);
                var background = palette.Resolve(cell.Background, palette.Colors.Background);
                if (cell.Flags.HasFlag(CellFlags.Inverse))
                    (foreground, background) = (background, foreground);
                if (selected)
                    background = palette.Colors.Selection;

                var rectangle = CellBounds(row, column, Math.Max(1, cell.Width));
                if (selected || cell.Background != 0 || cell.Flags.HasFlag(CellFlags.Inverse))
                    drawing.DrawRectangle(Brush(background), null, rectangle);

                if (cell.Flags.HasFlag(CellFlags.Dim))
                    foreground = TerminalPalette.DimColor(foreground, background);

                var fgBrush = Brush(foreground);

                // Glyph rendering (strictly skipped when CellFlags.Hidden is set).
                if (!cell.Flags.HasFlag(CellFlags.Hidden) && !string.IsNullOrEmpty(cell.Text))
                {
                    var drewVector = false;
                    if (TerminalBoxDrawing.IsCustomGlyph(cell.Text, out var codepoint))
                    {
                        if (codepoint >= 0x2580)
                        {
                            foreach (var box in TerminalBoxDrawing.ResolveBlockRects(
                                         codepoint, rectangle.X, rectangle.Y, rectangle.Width, rectangle.Height))
                            {
                                var rectBrush = box.Opacity >= 0.999 ? fgBrush : BrushWithOpacity(foreground, box.Opacity);
                                drawing.DrawRectangle(rectBrush, null, new Rect(box.X, box.Y, box.Width, box.Height));
                            }
                            drewVector = true;
                        }
                        else if (TerminalBoxDrawing.TryResolveBoxLines(
                                     codepoint, rectangle.X, rectangle.Y, rectangle.Width, rectangle.Height, out var lines))
                        {
                            foreach (var seg in lines)
                            {
                                var pen = new Pen(fgBrush, seg.Thickness);
                                pen.Freeze();
                                drawing.DrawLine(pen, new Point(seg.X1, seg.Y1), new Point(seg.X2, seg.Y2));
                            }
                            drewVector = true;
                        }
                    }

                    if (!drewVector)
                    {
                        var face = SelectTypeface(cell.Flags);
                        var formatted = Format(cell.Text, face, fgBrush, dpi);
                        drawing.DrawText(formatted, rectangle.TopLeft);
                    }
                }

                // Overline
                if (cell.Flags.HasFlag(CellFlags.Overline))
                {
                    var pen = new Pen(fgBrush, 1.0);
                    pen.Freeze();
                    var oy = rectangle.Top + 1.0;
                    drawing.DrawLine(pen, new Point(rectangle.Left, oy), new Point(rectangle.Right, oy));
                }

                // Strikethrough
                if (cell.Flags.HasFlag(CellFlags.Strikethrough))
                {
                    var pen = new Pen(fgBrush, 1.0);
                    pen.Freeze();
                    var sy = Math.Round(rectangle.Top + rectangle.Height * 0.52) + 0.5;
                    drawing.DrawLine(pen, new Point(rectangle.Left, sy), new Point(rectangle.Right, sy));
                }

                // All 5 Underline Styles + Hyperlink Dotted Underline
                var underlineStyle = ResolveUnderlineStyle(cell);
                if (underlineStyle != TerminalUnderlineStyle.None)
                    DrawUnderline(drawing, underlineStyle, fgBrush, rectangle);
            }
        }
        group.Freeze();
        return group;
    }

    private static TerminalUnderlineStyle ResolveUnderlineStyle(TerminalCell cell)
    {
        var style = cell.UnderlineStyle;
        if (style != TerminalUnderlineStyle.None)
            return style;
        if (cell.Flags.HasFlag(CellFlags.Underline))
            return TerminalUnderlineStyle.Single;
        if (cell.Flags.HasFlag(CellFlags.HasHyperlink))
            return TerminalUnderlineStyle.Dotted;
        return TerminalUnderlineStyle.None;
    }

    private static void DrawUnderline(DrawingContext drawing, TerminalUnderlineStyle style, Brush brush, Rect rect)
    {
        var y = rect.Bottom - 1.5;
        switch (style)
        {
            case TerminalUnderlineStyle.Single:
            {
                var pen = new Pen(brush, 1.0);
                pen.Freeze();
                drawing.DrawLine(pen, new Point(rect.Left, y), new Point(rect.Right, y));
                break;
            }
            case TerminalUnderlineStyle.Double:
            {
                var pen = new Pen(brush, 1.0);
                pen.Freeze();
                drawing.DrawLine(pen, new Point(rect.Left, y - 2.0), new Point(rect.Right, y - 2.0));
                drawing.DrawLine(pen, new Point(rect.Left, y), new Point(rect.Right, y));
                break;
            }
            case TerminalUnderlineStyle.Dotted:
            {
                var pen = new Pen(brush, 1.0) { DashStyle = DottedDash };
                pen.Freeze();
                drawing.DrawLine(pen, new Point(rect.Left, y), new Point(rect.Right, y));
                break;
            }
            case TerminalUnderlineStyle.Dashed:
            {
                var pen = new Pen(brush, 1.0) { DashStyle = DashedDash };
                pen.Freeze();
                drawing.DrawLine(pen, new Point(rect.Left, y), new Point(rect.Right, y));
                break;
            }
            case TerminalUnderlineStyle.Curly:
            {
                var geo = new StreamGeometry();
                using (var ctx = geo.Open())
                {
                    const double step = 2.0;
                    const double amp = 1.25;
                    var x = rect.Left;
                    ctx.BeginFigure(new Point(x, y), isFilled: false, isClosed: false);
                    var up = true;
                    while (x < rect.Right)
                    {
                        var nextX = Math.Min(rect.Right, x + step);
                        var midY = y + (up ? -amp : amp);
                        ctx.LineTo(new Point(nextX, midY), isStroked: true, isSmoothJoin: true);
                        x = nextX;
                        up = !up;
                    }
                }
                geo.Freeze();
                var pen = new Pen(brush, 1.0);
                pen.Freeze();
                drawing.DrawGeometry(null, pen, geo);
                break;
            }
        }
    }

    private Typeface SelectTypeface(CellFlags flags) =>
        (flags.HasFlag(CellFlags.Bold), flags.HasFlag(CellFlags.Italic)) switch
        {
            (true, true) => boldItalic,
            (true, false) => bold,
            (false, true) => italic,
            _ => regular
        };

    private TerminalCell[] Cells(int row) => rows[row] ??= Engine.Row(row, scrollback, state.Columns);

    private Rect CellBounds(int row, int column, int width) =>
        new(Padding + column * cellWidth, Padding + row * cellHeight, width * cellWidth, cellHeight);

    private FormattedText Format(string text, Typeface face, Brush brush, double dpi) =>
        new(text, CultureInfo.CurrentUICulture, FlowDirection.LeftToRight, face, fontSize, brush, dpi);

    private SolidColorBrush Brush(uint rgb)
    {
        if (brushes.TryGetValue(rgb, out var brush))
            return brush;
        brush = new SolidColorBrush(Color.FromRgb((byte)(rgb >> 16), (byte)(rgb >> 8), (byte)rgb));
        brush.Freeze();
        if (brushes.Count >= 1024)
            brushes.Clear();
        brushes[rgb] = brush;
        return brush;
    }

    private static SolidColorBrush BrushWithOpacity(uint rgb, double opacity)
    {
        var alpha = (byte)Math.Clamp((int)Math.Round(opacity * 255.0), 0, 255);
        var brush = new SolidColorBrush(Color.FromArgb(alpha, (byte)(rgb >> 16), (byte)(rgb >> 8), (byte)rgb));
        brush.Freeze();
        return brush;
    }

    private static DashStyle CreateFrozenDash(double[] dashes)
    {
        var ds = new DashStyle(dashes, 0);
        ds.Freeze();
        return ds;
    }
}
