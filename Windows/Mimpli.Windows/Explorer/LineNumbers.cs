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
        Width = 52;
        editor.TextChanged += (_, _) => InvalidateVisual();
        editor.SizeChanged += (_, _) => InvalidateVisual();
        editor.AddHandler(ScrollViewer.ScrollChangedEvent, new ScrollChangedEventHandler((_, _) => InvalidateVisual()));
    }

    protected override void OnRender(DrawingContext drawing)
    {
        drawing.DrawRectangle(Ui.Brush(0xe8e4dc), null, new Rect(RenderSize));
        var first = editor.GetFirstVisibleLineIndex();
        var last = editor.GetLastVisibleLineIndex();
        if (first < 0 || last < first) return;
        var typeface = new Typeface(editor.FontFamily, FontStyles.Normal, FontWeights.Normal, FontStretches.Normal);
        var foreground = Ui.Brush(0x586274);
        var dpi = VisualTreeHelper.GetDpi(this).PixelsPerDip;
        for (var line = first; line <= last; line++)
        {
            var character = editor.GetCharacterIndexFromLineIndex(line);
            if (character < 0) continue;
            var position = editor.GetRectFromCharacterIndex(character);
            if (position.IsEmpty) continue;
            var label = new FormattedText((line + 1).ToString(CultureInfo.InvariantCulture),
                CultureInfo.CurrentUICulture, FlowDirection.LeftToRight, typeface, editor.FontSize, foreground, dpi);
            drawing.DrawText(label, new Point(Math.Max(2, Width - 7 - label.Width), position.Top));
        }
    }
}
