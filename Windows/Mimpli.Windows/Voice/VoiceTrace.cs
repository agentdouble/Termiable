using System.Windows;
using System.Windows.Media;

namespace Mimpli.Windows.Voice;

/// <summary>The last loudness readings as thin bars, the newest on the right.</summary>
internal sealed class VoiceTrace : FrameworkElement
{
    private const double Bar = 2.5;
    private const double Step = 5;
    private readonly List<double> levels = [];

    internal void Add(double level)
    {
        levels.Add(level);
        if (levels.Count > 400)
            levels.RemoveRange(0, 200);
        InvalidateVisual();
    }

    internal void Clear()
    {
        levels.Clear();
        InvalidateVisual();
    }

    protected override void OnRender(DrawingContext drawing)
    {
        var brush = Ui.Brush(Ui.Theme.Text);
        var quiet = Ui.Brush(Ui.Theme.Muted, 0.45);
        var count = (int)(ActualWidth / Step);
        for (var i = 0; i < count; i++)
        {
            var index = levels.Count - 1 - i;
            var level = index >= 0 ? levels[index] : 0;
            var height = Math.Max(Bar, level * ActualHeight);
            var x = ActualWidth - i * Step - Bar;
            drawing.DrawRoundedRectangle(
                level > 0.08 ? brush : quiet,
                null,
                new Rect(x, (ActualHeight - height) / 2, Bar, height),
                Bar / 2,
                Bar / 2);
        }
    }
}
