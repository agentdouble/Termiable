using System.Diagnostics;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Documents;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Threading;
using Termiable.Core.Explorer;
using Termiable.Core.Markdown;

namespace Mimpli.Windows.Markdown;

/// <summary>
/// Native WPF renderer for <see cref="MarkdownDocument"/> (headings, inline code pills,
/// 14-language syntax-highlighted code blocks with Copy button, GFM tables, blockquotes,
/// nested ordered/unordered/task lists, thematic breaks, and clickable links).
/// </summary>
internal sealed class MarkdownView : Border
{
    private readonly StackPanel root = new();
    private string currentMarkdown = "";
    private Action<string>? linkHandler;

    internal MarkdownView(string? markdown = null, Action<string>? onLinkClicked = null)
    {
        linkHandler = onLinkClicked;
        Child = root;
        if (!string.IsNullOrEmpty(markdown))
            SetMarkdown(markdown);
    }

    internal Action<string>? OnLinkClicked
    {
        get => linkHandler;
        set => linkHandler = value;
    }

    internal string MarkdownText => currentMarkdown;

    internal void SetMarkdown(string? markdown, bool force = false)
    {
        var next = markdown ?? "";
        if (!force && string.Equals(currentMarkdown, next, StringComparison.Ordinal))
            return;

        currentMarkdown = next;
        Rebuild();
    }

    internal void ApplyTheme() => Rebuild();

    private void Rebuild()
    {
        root.Children.Clear();
        if (string.IsNullOrWhiteSpace(currentMarkdown))
            return;

        var document = MarkdownParser.Parse(currentMarkdown);
        for (var i = 0; i < document.Blocks.Count; i++)
        {
            var isLast = i == document.Blocks.Count - 1;
            root.Children.Add(RenderBlock(document.Blocks[i], isLast));
        }
    }

    private FrameworkElement RenderBlock(MarkdownBlock block, bool isLast)
    {
        var bottomMargin = isLast ? 0 : 10;
        return block switch
        {
            HeadingBlock h => RenderHeading(h, bottomMargin),
            ParagraphBlock p => RenderParagraph(p.Inlines, 13.5, bottomMargin),
            CodeBlock c => RenderCodeBlock(c, bottomMargin),
            QuoteBlock q => RenderQuoteBlock(q, bottomMargin),
            ListBlock l => RenderListBlock(l, bottomMargin),
            TableBlock t => RenderTableBlock(t, bottomMargin),
            ThematicBreakBlock => RenderThematicBreak(bottomMargin),
            _ => new Border()
        };
    }

    private FrameworkElement RenderHeading(HeadingBlock heading, double bottomMargin)
    {
        var size = heading.Level switch
        {
            1 => 20.0,
            2 => 17.0,
            3 => 15.0,
            4 => 14.0,
            _ => 13.0
        };

        var tb = BuildInlineTextBlock(heading.Inlines, size, FontWeights.SemiBold);
        if (heading.Level <= 2)
        {
            var container = new Border
            {
                BorderThickness = new Thickness(0, 0, 0, 1),
                Padding = new Thickness(0, 4, 0, 5),
                Margin = new Thickness(0, 4, 0, bottomMargin),
                Child = tb
            };
            container.SetResourceReference(Border.BorderBrushProperty, Ui.KeyBorder);
            return container;
        }

        tb.Margin = new Thickness(0, 3, 0, bottomMargin);
        return tb;
    }

    private FrameworkElement RenderParagraph(IReadOnlyList<MarkdownInline> inlines, double fontSize, double bottomMargin)
    {
        var tb = BuildInlineTextBlock(inlines, fontSize, FontWeights.Normal);
        tb.Margin = new Thickness(0, 0, 0, bottomMargin);
        return tb;
    }

    private FrameworkElement RenderCodeBlock(CodeBlock code, double bottomMargin)
    {
        var card = new Border
        {
            CornerRadius = new CornerRadius(6),
            BorderThickness = new Thickness(1),
            Margin = new Thickness(0, 2, 0, bottomMargin),
            ClipToBounds = true
        };
        card.SetResourceReference(Border.BackgroundProperty, Ui.KeyInput);
        card.SetResourceReference(Border.BorderBrushProperty, Ui.KeyBorder);

        var dock = new StackPanel();

        var header = new Border
        {
            BorderThickness = new Thickness(0, 0, 0, 1),
            CornerRadius = new CornerRadius(5, 5, 0, 0),
            Padding = new Thickness(10, 4, 6, 4)
        };
        header.SetResourceReference(Border.BackgroundProperty, Ui.KeySidebar);
        header.SetResourceReference(Border.BorderBrushProperty, Ui.KeyBorder);

        var headerRow = new DockPanel();
        var langText = string.IsNullOrWhiteSpace(code.Language) ? "code" : code.Language.Trim();
        var langLabel = Ui.Label(langText, size: 11.5, muted: true, mono: true);

        Button? copyButton = null;
        copyButton = Ui.FlatButton("Copier", () =>
        {
            try
            {
                Clipboard.SetText(code.Code);
                if (copyButton is not null)
                {
                    copyButton.Content = "Copié";
                    var reset = new DispatcherTimer { Interval = TimeSpan.FromSeconds(1.4) };
                    reset.Tick += (_, _) =>
                    {
                        reset.Stop();
                        copyButton.Content = "Copier";
                    };
                    reset.Start();
                }
            }
            catch
            {
                // Ignore clipboard lock contention.
            }
        }, "Copier le code");
        copyButton.FontSize = 11.5;
        copyButton.MinHeight = 22;
        copyButton.Padding = new Thickness(8, 2, 8, 2);
        DockPanel.SetDock(copyButton, Dock.Right);

        headerRow.Children.Add(copyButton);
        headerRow.Children.Add(langLabel);
        header.Child = headerRow;
        dock.Children.Add(header);

        var codeBlock = BuildHighlightedCodeTextBlock(code.Code, code.Language);
        var scroll = new ScrollViewer
        {
            HorizontalScrollBarVisibility = ScrollBarVisibility.Auto,
            VerticalScrollBarVisibility = ScrollBarVisibility.Disabled,
            Padding = new Thickness(12, 9, 12, 10),
            Content = codeBlock
        };
        dock.Children.Add(scroll);

        card.Child = dock;
        return card;
    }

    private static TextBlock BuildHighlightedCodeTextBlock(string source, string languageHint)
    {
        var palette = Ui.Theme;
        var tb = new TextBlock
        {
            FontFamily = Ui.MonoFont,
            FontSize = 12.5,
            LineHeight = 18.5,
            TextWrapping = TextWrapping.NoWrap
        };
        tb.SetResourceReference(TextBlock.ForegroundProperty, Ui.KeyText);

        if (string.IsNullOrEmpty(source))
            return tb;

        var spans = SyntaxHighlighter.Highlight(source, languageHint);
        if (spans.Count == 0)
        {
            tb.Text = source;
            return tb;
        }

        var cursor = 0;
        foreach (var span in spans)
        {
            if (span.Start > cursor)
                tb.Inlines.Add(new Run(source[cursor..span.Start]));

            var end = Math.Min(source.Length, span.End);
            if (end > span.Start)
            {
                var tokenRun = new Run(source[span.Start..end])
                {
                    Foreground = Ui.Brush(SyntaxHighlighter.RgbFor(span.Kind, palette.IsNight))
                };
                tb.Inlines.Add(tokenRun);
                cursor = end;
            }
        }
        if (cursor < source.Length)
            tb.Inlines.Add(new Run(source[cursor..]));

        return tb;
    }

    private FrameworkElement RenderQuoteBlock(QuoteBlock quote, double bottomMargin)
    {
        var outer = new Border
        {
            CornerRadius = new CornerRadius(4),
            BorderThickness = new Thickness(3, 0, 0, 0),
            Padding = new Thickness(12, 6, 10, 6),
            Margin = new Thickness(0, 2, 0, bottomMargin)
        };
        outer.SetResourceReference(Border.BorderBrushProperty, Ui.KeyAccent);
        outer.SetResourceReference(Border.BackgroundProperty, Ui.KeyCard);

        var inner = new StackPanel();
        for (var i = 0; i < quote.Children.Count; i++)
            inner.Children.Add(RenderBlock(quote.Children[i], i == quote.Children.Count - 1));
        outer.Child = inner;
        return outer;
    }

    private FrameworkElement RenderListBlock(ListBlock list, double bottomMargin)
    {
        var panel = new StackPanel { Margin = new Thickness(0, 0, 0, bottomMargin) };
        for (var idx = 0; idx < list.Items.Count; idx++)
        {
            var item = list.Items[idx];
            var row = new Grid { Margin = new Thickness(0, 0, 0, idx == list.Items.Count - 1 ? 0 : 4) };
            row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
            row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });

            FrameworkElement marker;
            if (item.IsChecked is bool checkedVal)
            {
                var box = new Border
                {
                    Width = 15,
                    Height = 15,
                    CornerRadius = new CornerRadius(3.5),
                    BorderThickness = new Thickness(1),
                    Margin = new Thickness(2, 2, 8, 0),
                    VerticalAlignment = VerticalAlignment.Top
                };
                if (checkedVal)
                {
                    box.SetResourceReference(Border.BackgroundProperty, Ui.KeyAccent);
                    box.SetResourceReference(Border.BorderBrushProperty, Ui.KeyAccent);
                    var tick = new TextBlock
                    {
                        Text = "✓",
                        FontSize = 10,
                        FontWeight = FontWeights.Bold,
                        HorizontalAlignment = HorizontalAlignment.Center,
                        VerticalAlignment = VerticalAlignment.Center
                    };
                    tick.SetResourceReference(TextBlock.ForegroundProperty, Ui.KeyOnAccent);
                    box.Child = tick;
                }
                else
                {
                    box.SetResourceReference(Border.BackgroundProperty, Ui.KeyInput);
                    box.SetResourceReference(Border.BorderBrushProperty, Ui.KeyBorder);
                }
                marker = box;
            }
            else
            {
                var bulletText = list.Ordered ? $"{list.StartIndex + idx}." : "•";
                var bullet = Ui.Label(bulletText, size: 13, muted: true);
                bullet.VerticalAlignment = VerticalAlignment.Top;
                bullet.Margin = new Thickness(2, 0, 8, 0);
                bullet.MinWidth = list.Ordered ? 18 : 10;
                marker = bullet;
            }

            Grid.SetColumn(marker, 0);
            row.Children.Add(marker);

            var bodyStack = new StackPanel();
            if (item.Inlines.Count > 0)
            {
                var head = BuildInlineTextBlock(item.Inlines, 13.5, FontWeights.Normal);
                if (item.IsChecked == true)
                {
                    head.TextDecorations = TextDecorations.Strikethrough;
                    head.SetResourceReference(TextBlock.ForegroundProperty, Ui.KeyMuted);
                }
                if (item.NestedBlocks.Count > 0)
                    head.Margin = new Thickness(0, 0, 0, 4);
                bodyStack.Children.Add(head);
            }

            for (var c = 0; c < item.NestedBlocks.Count; c++)
                bodyStack.Children.Add(RenderBlock(item.NestedBlocks[c], c == item.NestedBlocks.Count - 1));

            Grid.SetColumn(bodyStack, 1);
            row.Children.Add(bodyStack);
            panel.Children.Add(row);
        }
        return panel;
    }

    private FrameworkElement RenderTableBlock(TableBlock table, double bottomMargin)
    {
        var columnCount = Math.Max(
            table.Header.Count,
            table.Rows.Count > 0 ? table.Rows.Max(static r => r.Count) : 0);
        if (columnCount == 0)
            return new Border();

        var grid = new Grid();
        for (var col = 0; col < columnCount; col++)
            grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto, MinWidth = 72 });

        var totalRows = 1 + table.Rows.Count;
        for (var r = 0; r < totalRows; r++)
            grid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });

        // Header cells
        for (var col = 0; col < columnCount; col++)
        {
            var cellInlines = col < table.Header.Count ? table.Header[col] : [];
            var align = col < table.Alignments.Count ? table.Alignments[col] : MarkdownTableAlign.Left;
            var cellBorder = new Border
            {
                Padding = new Thickness(10, 6, 10, 6),
                BorderThickness = new Thickness(col == 0 ? 0 : 1, 0, 0, 1)
            };
            cellBorder.SetResourceReference(Border.BackgroundProperty, Ui.KeySidebar);
            cellBorder.SetResourceReference(Border.BorderBrushProperty, Ui.KeyBorder);

            var tb = BuildInlineTextBlock(cellInlines, 12.5, FontWeights.SemiBold);
            tb.TextAlignment = MapAlignment(align);
            cellBorder.Child = tb;
            Grid.SetRow(cellBorder, 0);
            Grid.SetColumn(cellBorder, col);
            grid.Children.Add(cellBorder);
        }

        // Body rows
        for (var r = 0; r < table.Rows.Count; r++)
        {
            var rowCells = table.Rows[r];
            var isLastRow = r == table.Rows.Count - 1;
            for (var col = 0; col < columnCount; col++)
            {
                var cellInlines = col < rowCells.Count ? rowCells[col] : [];
                var align = col < table.Alignments.Count ? table.Alignments[col] : MarkdownTableAlign.Left;
                var cellBorder = new Border
                {
                    Padding = new Thickness(10, 5, 10, 5),
                    BorderThickness = new Thickness(col == 0 ? 0 : 1, 0, 0, isLastRow ? 0 : 1)
                };
                if ((r % 2) == 1)
                    cellBorder.SetResourceReference(Border.BackgroundProperty, Ui.KeyCard);
                cellBorder.SetResourceReference(Border.BorderBrushProperty, Ui.KeyBorder);

                var tb = BuildInlineTextBlock(cellInlines, 12.5, FontWeights.Normal);
                tb.TextAlignment = MapAlignment(align);
                cellBorder.Child = tb;
                Grid.SetRow(cellBorder, r + 1);
                Grid.SetColumn(cellBorder, col);
                grid.Children.Add(cellBorder);
            }
        }

        var outer = new Border
        {
            CornerRadius = new CornerRadius(6),
            BorderThickness = new Thickness(1),
            Margin = new Thickness(0, 2, 0, bottomMargin),
            ClipToBounds = true,
            Child = new ScrollViewer
            {
                HorizontalScrollBarVisibility = ScrollBarVisibility.Auto,
                VerticalScrollBarVisibility = ScrollBarVisibility.Disabled,
                Content = grid
            }
        };
        outer.SetResourceReference(Border.BorderBrushProperty, Ui.KeyBorder);
        outer.SetResourceReference(Border.BackgroundProperty, Ui.KeyInput);
        return outer;
    }

    private static TextAlignment MapAlignment(MarkdownTableAlign align) => align switch
    {
        MarkdownTableAlign.Center => TextAlignment.Center,
        MarkdownTableAlign.Right => TextAlignment.Right,
        _ => TextAlignment.Left
    };

    private static FrameworkElement RenderThematicBreak(double bottomMargin)
    {
        var rule = new Border
        {
            Height = 1,
            Margin = new Thickness(0, 6, 0, bottomMargin)
        };
        rule.SetResourceReference(Border.BackgroundProperty, Ui.KeyBorder);
        return rule;
    }

    private TextBlock BuildInlineTextBlock(IReadOnlyList<MarkdownInline> inlines, double fontSize, FontWeight weight)
    {
        var tb = new TextBlock
        {
            FontFamily = Ui.SansFont,
            FontSize = fontSize,
            FontWeight = weight,
            LineHeight = Math.Round(fontSize * 1.44),
            TextWrapping = TextWrapping.Wrap
        };
        tb.SetResourceReference(TextBlock.ForegroundProperty, Ui.KeyText);

        foreach (var item in inlines)
            tb.Inlines.Add(RenderInline(item, fontSize));

        return tb;
    }

    private Inline RenderInline(MarkdownInline item, double fontSize)
    {
        switch (item)
        {
            case TextInline t:
                return new Run(t.Text);

            case BoldInline b:
            {
                var span = new Span { FontWeight = FontWeights.SemiBold };
                foreach (var child in b.Children)
                    span.Inlines.Add(RenderInline(child, fontSize));
                return span;
            }

            case ItalicInline it:
            {
                var span = new Span { FontStyle = FontStyles.Italic };
                foreach (var child in it.Children)
                    span.Inlines.Add(RenderInline(child, fontSize));
                return span;
            }

            case StrikethroughInline st:
            {
                var span = new Span { TextDecorations = TextDecorations.Strikethrough };
                foreach (var child in st.Children)
                    span.Inlines.Add(RenderInline(child, fontSize));
                return span;
            }

            case CodeInline c:
            {
                var codeSize = Math.Max(11.0, fontSize - 1.2);
                var pill = new Border
                {
                    CornerRadius = new CornerRadius(4),
                    BorderThickness = new Thickness(1),
                    Padding = new Thickness(5, 0, 5, 1),
                    Margin = new Thickness(1, 0, 1, 0),
                    Child = new TextBlock
                    {
                        Text = c.Code,
                        FontFamily = Ui.MonoFont,
                        FontSize = codeSize
                    }
                };
                pill.SetResourceReference(Border.BackgroundProperty, Ui.KeySelected);
                pill.SetResourceReference(Border.BorderBrushProperty, Ui.KeyBorder);
                ((TextBlock)pill.Child).SetResourceReference(TextBlock.ForegroundProperty, Ui.KeyText);
                // Without it, the bottom of the pill sits on the baseline and lifts the code above the sentence.
                TextBlock.SetBaselineOffset(pill, pill.BorderThickness.Top + codeSize * Ui.MonoFont.Baseline);
                return new InlineUIContainer(pill) { BaselineAlignment = BaselineAlignment.Baseline };
            }

            case LinkInline link:
            {
                var span = new Span
                {
                    TextDecorations = TextDecorations.Underline,
                    Cursor = Cursors.Hand
                };
                span.SetResourceReference(TextElement.ForegroundProperty, Ui.KeyAccent);
                foreach (var child in link.LabelInlines)
                    span.Inlines.Add(RenderInline(child, fontSize));
                span.ToolTip = $"{link.Url} (Click or Ctrl+Click to open)";
                span.MouseLeftButtonDown += (_, e) =>
                {
                    OpenLinkTarget(link.Url);
                    e.Handled = true;
                };
                return span;
            }

            default:
                return new Run("");
        }
    }

    private void OpenLinkTarget(string url)
    {
        if (string.IsNullOrWhiteSpace(url))
            return;
        if (linkHandler is not null)
        {
            linkHandler(url);
            return;
        }
        if (Uri.TryCreate(url, UriKind.Absolute, out var parsed) && parsed.Scheme is "http" or "https")
        {
            try { Process.Start(new ProcessStartInfo(parsed.AbsoluteUri) { UseShellExecute = true }); }
            catch { }
        }
    }
}
