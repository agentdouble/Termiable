using System.Globalization;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Documents;
using System.Windows.Media;
using Termiable.Core.Explorer;

namespace Mimpli.Windows.Explorer;

/// <summary>
/// Crisp single-pass syntax highlighter adorner powered by <see cref="SyntaxHighlighter"/>.
/// Sets the underlying <see cref="TextBox.Foreground"/> to <see cref="Brushes.Transparent"/> while active
/// and draws both syntax spans and plain-text gap segments once per visible line—eliminating double-rendered shadows.
/// </summary>
internal sealed class SyntaxTint : Adorner
{
    private const int MaxHighlightedLength = 400_000;

    private readonly TextBox editor;
    private readonly SyntaxLanguage language;
    private string cachedText = "";
    private IReadOnlyList<SyntaxSpan> cachedSpans = [];
    private bool attached;

    private SyntaxTint(TextBox editor, SyntaxLanguage language) : base(editor)
    {
        this.editor = editor;
        this.language = language;
        IsHitTestVisible = false;
        TextOptions.SetTextFormattingMode(this, TextFormattingMode.Display);

        editor.TextChanged += (_, _) =>
        {
            SyncEditorForeground();
            InvalidateVisual();
        };
        editor.SizeChanged += (_, _) => InvalidateVisual();
        editor.AddHandler(ScrollViewer.ScrollChangedEvent, new ScrollChangedEventHandler((_, _) => InvalidateVisual()));
    }

    internal static SyntaxTint? AddTo(TextBox editor, string filePath)
    {
        var language = SyntaxHighlighter.DetectLanguage(filePath);
        if (language == SyntaxLanguage.PlainText)
            return null;

        AdornerLayer? layer = null;
        var adornment = new SyntaxTint(editor, language);

        editor.Loaded += (_, _) =>
        {
            if (layer is not null)
            {
                adornment.SyncEditorForeground();
                adornment.InvalidateVisual();
                return;
            }
            layer = AdornerLayer.GetAdornerLayer(editor);
            if (layer is not null)
            {
                layer.Add(adornment);
                adornment.attached = true;
                adornment.SyncEditorForeground();
            }
        };
        editor.Unloaded += (_, _) =>
        {
            if (layer is not null)
                layer.Remove(adornment);
            layer = null;
            adornment.attached = false;
            editor.SetResourceReference(Control.ForegroundProperty, Ui.KeyText);
        };
        return adornment;
    }

    internal void RefreshTheme()
    {
        SyncEditorForeground();
        InvalidateVisual();
    }

    private bool IsActive => attached && language != SyntaxLanguage.PlainText && editor.Text.Length <= MaxHighlightedLength;

    private void SyncEditorForeground()
    {
        if (IsActive)
            editor.Foreground = Brushes.Transparent;
        else
            editor.SetResourceReference(Control.ForegroundProperty, Ui.KeyText);
    }

    private IReadOnlyList<SyntaxSpan> GetSpans(string fullText)
    {
        if (ReferenceEquals(fullText, cachedText) || string.Equals(fullText, cachedText, StringComparison.Ordinal))
            return cachedSpans;
        cachedText = fullText;
        cachedSpans = SyntaxHighlighter.Highlight(fullText, language);
        return cachedSpans;
    }

    protected override void OnRender(DrawingContext drawing)
    {
        if (!IsActive)
            return;

        var firstLine = editor.GetFirstVisibleLineIndex();
        var lastLine = editor.GetLastVisibleLineIndex();
        if (firstLine < 0 || lastLine < firstLine)
            return;

        var fullText = editor.Text;
        var spans = GetSpans(fullText);
        var palette = Ui.Theme;
        var defaultBrush = Ui.Brush(palette.Text);
        var typeface = new Typeface(editor.FontFamily, editor.FontStyle, editor.FontWeight, editor.FontStretch);
        var dpi = VisualTreeHelper.GetDpi(this).PixelsPerDip;

        drawing.PushClip(new RectangleGeometry(new Rect(AdornedElement.RenderSize)));

        var firstLineStart = editor.GetCharacterIndexFromLineIndex(firstLine);
        var spanIdx = LowerBoundSpan(spans, Math.Max(0, firstLineStart));

        for (var line = firstLine; line <= lastLine; line++)
        {
            var lineStart = editor.GetCharacterIndexFromLineIndex(line);
            var rawLine = editor.GetLineText(line);
            if (lineStart < 0 || string.IsNullOrEmpty(rawLine))
                continue;

            var cleanLine = rawLine.TrimEnd('\r', '\n');
            if (cleanLine.Length == 0 || cleanLine.Length > 4000)
                continue;

            var lineEnd = lineStart + cleanLine.Length;
            while (spanIdx < spans.Count && spans[spanIdx].End <= lineStart)
                spanIdx++;

            var cursor = lineStart;
            var localIdx = spanIdx;
            while (localIdx < spans.Count && spans[localIdx].Start < lineEnd)
            {
                var span = spans[localIdx];
                var segStart = Math.Max(lineStart, span.Start);
                var segEnd = Math.Min(lineEnd, span.End);

                if (segStart > cursor)
                    DrawRun(drawing, fullText, cursor, segStart - cursor, defaultBrush, typeface, dpi);

                if (segEnd > segStart)
                {
                    var tokenBrush = Ui.Brush(SyntaxHighlighter.RgbFor(span.Kind, palette.IsNight));
                    DrawRun(drawing, fullText, segStart, segEnd - segStart, tokenBrush, typeface, dpi);
                    cursor = segEnd;
                }
                localIdx++;
            }

            if (cursor < lineEnd)
                DrawRun(drawing, fullText, cursor, lineEnd - cursor, defaultBrush, typeface, dpi);
        }

        drawing.Pop();
    }

    private void DrawRun(DrawingContext drawing, string fullText, int start, int length, Brush brush, Typeface typeface, double dpi)
    {
        if (length <= 0 || start < 0 || start + length > fullText.Length)
            return;

        // Expand tabs segment-by-segment using exact TextBox character positions so tab stops align pixel-perfectly!
        var segment = fullText.Substring(start, length);
        if (!segment.Contains('\t'))
        {
            var rect = editor.GetRectFromCharacterIndex(start);
            if (rect.IsEmpty) return;
            var run = new FormattedText(segment, CultureInfo.CurrentUICulture, FlowDirection.LeftToRight,
                typeface, editor.FontSize, brush, dpi);
            drawing.DrawText(run, rect.TopLeft);
            return;
        }

        var offset = 0;
        while (offset < length)
        {
            if (fullText[start + offset] == '\t')
            {
                offset++;
                continue;
            }
            var runStart = offset;
            while (offset < length && fullText[start + offset] != '\t')
                offset++;
            var sub = fullText.Substring(start + runStart, offset - runStart);
            var rect = editor.GetRectFromCharacterIndex(start + runStart);
            if (!rect.IsEmpty)
            {
                var formatted = new FormattedText(sub, CultureInfo.CurrentUICulture, FlowDirection.LeftToRight,
                    typeface, editor.FontSize, brush, dpi);
                drawing.DrawText(formatted, rect.TopLeft);
            }
        }
    }

    private static int LowerBoundSpan(IReadOnlyList<SyntaxSpan> spans, int charIndex)
    {
        int lo = 0, hi = spans.Count;
        while (lo < hi)
        {
            var mid = lo + ((hi - lo) >> 1);
            if (spans[mid].End <= charIndex)
                lo = mid + 1;
            else
                hi = mid;
        }
        return lo;
    }
}
