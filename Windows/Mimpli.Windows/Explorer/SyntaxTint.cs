using System.Globalization;
using System.Text.RegularExpressions;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Documents;
using System.Windows.Media;

namespace Mimpli.Windows.Explorer;

internal sealed partial class SyntaxTint : Adorner
{
    private readonly TextBox editor;
    private readonly Brush literal = Ui.Brush(0x914a34);
    private readonly Brush keyword = Ui.Brush(0x354e9a);
    private readonly Brush comment = Ui.Brush(0x637a65);

    [GeneratedRegex("""(?<comment>//.*|#.*)|(?<literal>"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'|\b\d+(?:\.\d+)?\b)|\b(?:async|await|break|case|catch|class|const|def|else|enum|false|fn|for|func|function|if|import|init|let|match|nil|null|public|return|struct|switch|throw|true|try|var|void|while)\b""")]
    private static partial Regex Tokens();

    private SyntaxTint(TextBox editor) : base(editor)
    {
        this.editor = editor;
        IsHitTestVisible = false;
        editor.TextChanged += (_, _) => InvalidateVisual();
        editor.AddHandler(ScrollViewer.ScrollChangedEvent, new ScrollChangedEventHandler((_, _) => InvalidateVisual()));
    }

    internal static void AddTo(TextBox editor)
    {
        AdornerLayer? layer = null;
        SyntaxTint? adornment = null;
        editor.Loaded += (_, _) =>
        {
            if (layer is not null) return;
            layer = AdornerLayer.GetAdornerLayer(editor);
            if (layer is not null) layer.Add(adornment ??= new SyntaxTint(editor));
        };
        editor.Unloaded += (_, _) =>
        {
            if (layer is not null && adornment is not null) layer.Remove(adornment);
            layer = null;
        };
    }

    protected override void OnRender(DrawingContext drawing)
    {
        var first = editor.GetFirstVisibleLineIndex();
        var last = editor.GetLastVisibleLineIndex();
        if (first < 0 || last < first || editor.Text.Length > 500_000) return;
        var font = new Typeface(editor.FontFamily, editor.FontStyle, editor.FontWeight, editor.FontStretch);
        var scale = VisualTreeHelper.GetDpi(this).PixelsPerDip;
        drawing.PushClip(new RectangleGeometry(new Rect(AdornedElement.RenderSize)));
        for (var line = first; line <= last; line++)
        {
            var start = editor.GetCharacterIndexFromLineIndex(line);
            var text = editor.GetLineText(line);
            if (start < 0 || text is null || text.Length > 5000) continue;
            foreach (Match token in Tokens().Matches(text.TrimEnd('\n', '\r')))
            {
                if (token.Index + start >= editor.SelectionStart &&
                    token.Index + start < editor.SelectionStart + editor.SelectionLength) continue;
                var point = editor.GetRectFromCharacterIndex(start + token.Index);
                if (point.IsEmpty) continue;
                var brush = token.Groups["comment"].Success ? comment : token.Groups["literal"].Success ? literal : keyword;
                var run = new FormattedText(token.Value, CultureInfo.CurrentUICulture, FlowDirection.LeftToRight, font,
                    editor.FontSize, brush, scale);
                drawing.DrawText(run, point.TopLeft);
            }
        }
        drawing.Pop();
    }
}
