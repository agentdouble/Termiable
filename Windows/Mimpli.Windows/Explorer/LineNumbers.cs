using System.Globalization;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;

namespace Mimpli.Windows.Explorer;

internal sealed class LineNumbers : FrameworkElement
{
    private readonly TextBox editor;

    internal LineNumbers(TextBox editor)
    {
        this.editor = editor;
        Width = 54;
        editor.TextChanged += (_, _) => InvalidateVisual();
        editor.SelectionChanged += (_, _) => InvalidateVisual();
        editor.SizeChanged += (_, _) => InvalidateVisual();
        editor.AddHandler(ScrollViewer.ScrollChangedEvent, new ScrollChangedEventHandler((_, _) => InvalidateVisual()));
    }

    protected override void OnRender(DrawingContext drawing)
    {
        var palette = Ui.Theme;
        drawing.DrawRectangle(Ui.Brush(palette.Sidebar), null, new Rect(RenderSize));
        var borderPen = new Pen(Ui.Brush(palette.Border), 1.0);
        borderPen.Freeze();
        drawing.DrawLine(borderPen, new Point(ActualWidth - 0.5, 0), new Point(ActualWidth - 0.5, ActualHeight));

        var first = editor.GetFirstVisibleLineIndex();
        var last = editor.GetLastVisibleLineIndex();
        if (first < 0 || last < first)
            return;

        var currentLine = editor.GetLineIndexFromCharacterIndex(editor.CaretIndex);
        var normalTypeface = new Typeface(editor.FontFamily, FontStyles.Normal, FontWeights.Normal, FontStretches.Normal);
        var activeTypeface = new Typeface(editor.FontFamily, FontStyles.Normal, FontWeights.SemiBold, FontStretches.Normal);
        var mutedBrush = Ui.Brush(palette.Muted);
        var activeBrush = Ui.Brush(palette.Text);
        var dpi = VisualTreeHelper.GetDpi(this).PixelsPerDip;

        for (var line = first; line <= last; line++)
        {
            var character = editor.GetCharacterIndexFromLineIndex(line);
            if (character < 0) continue;
            var position = editor.GetRectFromCharacterIndex(character);
            if (position.IsEmpty) continue;
            var isCurrent = line == currentLine;
            var label = new FormattedText(
                (line + 1).ToString(CultureInfo.InvariantCulture),
                CultureInfo.CurrentUICulture,
                FlowDirection.LeftToRight,
                isCurrent ? activeTypeface : normalTypeface,
                editor.FontSize,
                isCurrent ? activeBrush : mutedBrush,
                dpi);
            drawing.DrawText(label, new Point(Math.Max(4, Width - 10 - label.Width), position.Top));
        }
    }
}
