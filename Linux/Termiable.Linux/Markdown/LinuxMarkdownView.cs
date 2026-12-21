using System.Text;
using Termiable.Core.Explorer;
using Termiable.Core.Identity;
using Termiable.Core.Markdown;
using Termiable.Linux.Native;
using Termiable.Linux.Ui;

namespace Termiable.Linux.Markdown;

/// <summary>
/// Rich native GTK4 GitHub-Flavored Markdown view powered by Termiable.Core.Markdown.MarkdownParser
/// and Termiable.Core.Explorer.SyntaxHighlighter (headings, bold/italic/strikethrough/inline-code/link spans,
/// 14-language syntax-highlighted code blocks with Copy button, GFM tables, blockquotes, nested lists &amp; checkboxes).
/// </summary>
internal sealed class LinuxMarkdownView
{
    private readonly Func<ThemePalette> paletteProvider;
    private readonly Action<string> onOpenLink;
    private string currentMarkdown = "";

    public nint RootWidget { get; }

    public LinuxMarkdownView(Func<ThemePalette> paletteProvider, Action<string>? onOpenLink = null)
    {
        this.paletteProvider = paletteProvider;
        this.onOpenLink = onOpenLink ?? GtkUi.OpenExternally;
        RootWidget = GtkUi.Box(vertical: true, spacing: 8);
        LinuxNative.tl_gtk_widget_set_expand(RootWidget, 1, 0);
    }

    public void SetMarkdown(string? markdown)
    {
        var next = markdown ?? "";
        currentMarkdown = next;
        Render();
    }

    public void RefreshTheme() => Render();

    private void Render()
    {
        LinuxNative.tl_gtk_box_clear(RootWidget);
        if (string.IsNullOrWhiteSpace(currentMarkdown))
            return;

        var pal = paletteProvider();
        var doc = MarkdownParser.Parse(currentMarkdown);
        RenderBlocksInto(RootWidget, doc.Blocks, pal);
    }

    private void RenderBlocksInto(nint container, IReadOnlyList<MarkdownBlock> blocks, ThemePalette pal)
    {
        foreach (var block in blocks)
        {
            switch (block)
            {
                case HeadingBlock h:
                {
                    var css = h.Level switch
                    {
                        1 => "tl-h1",
                        2 => "tl-h2",
                        _ => "tl-h3"
                    };
                    var widget = BuildRichInlineWidget(h.Inlines, pal, forceBold: true, extraCss: css);
                    LinuxNative.tl_gtk_box_append(container, widget);
                    break;
                }

                case ParagraphBlock p:
                {
                    LinuxNative.tl_gtk_box_append(container, BuildRichInlineWidget(p.Inlines, pal));
                    break;
                }

                case CodeBlock codeBlock:
                {
                    LinuxNative.tl_gtk_box_append(container, BuildCodeBlockWidget(codeBlock, pal));
                    break;
                }

                case QuoteBlock quote:
                {
                    var quoteBox = GtkUi.Box(vertical: true, spacing: 6, cssClass: "tl-quote");
                    LinuxNative.tl_gtk_widget_set_margins(quoteBox, 2, 2, 4, 0);
                    RenderBlocksInto(quoteBox, quote.Children, pal);
                    LinuxNative.tl_gtk_box_append(container, quoteBox);
                    break;
                }

                case ListBlock list:
                {
                    var listBox = GtkUi.Box(vertical: true, spacing: 4);
                    for (var idx = 0; idx < list.Items.Count; idx++)
                    {
                        var item = list.Items[idx];
                        var row = GtkUi.Box(vertical: false, spacing: 6);
                        var bullet = item.IsChecked switch
                        {
                            true => "☑",
                            false => "☐",
                            null => list.Ordered ? $"{list.StartIndex + idx}." : "•"
                        };
                        var bulletCss = item.IsChecked == true ? "tl-accent tl-mono" : "tl-muted tl-mono";
                        var bulletLbl = GtkUi.Label(bullet, cssClass: bulletCss, xalign: 0f);
                        LinuxNative.tl_gtk_widget_set_align(bulletLbl, 1, 1);
                        LinuxNative.tl_gtk_box_append(row, bulletLbl);

                        var bodyCol = GtkUi.Box(vertical: true, spacing: 4);
                        LinuxNative.tl_gtk_widget_set_expand(bodyCol, 1, 0);
                        if (item.Inlines.Count > 0)
                            LinuxNative.tl_gtk_box_append(bodyCol, BuildRichInlineWidget(item.Inlines, pal));
                        if (item.NestedBlocks.Count > 0)
                            RenderBlocksInto(bodyCol, item.NestedBlocks, pal);

                        LinuxNative.tl_gtk_box_append(row, bodyCol);
                        LinuxNative.tl_gtk_box_append(listBox, row);
                    }
                    LinuxNative.tl_gtk_box_append(container, listBox);
                    break;
                }

                case TableBlock table:
                {
                    LinuxNative.tl_gtk_box_append(container, BuildTableWidget(table, pal));
                    break;
                }

                case ThematicBreakBlock:
                {
                    var sep = GtkUi.Divider();
                    LinuxNative.tl_gtk_widget_set_margins(sep, 4, 4, 0, 0);
                    LinuxNative.tl_gtk_box_append(container, sep);
                    break;
                }
            }
        }
    }

    private nint BuildRichInlineWidget(
        IReadOnlyList<MarkdownInline> inlines,
        ThemePalette pal,
        bool forceBold = false,
        string? extraCss = null)
    {
        var sb = new StringBuilder();
        var spans = new List<GtkTextStyleSpan>();
        var links = new List<(string Label, string Url)>();

        void Flatten(
            IReadOnlyList<MarkdownInline> nodes,
            bool bold,
            bool italic,
            bool strike,
            bool underline,
            uint? fg,
            uint? bg)
        {
            foreach (var node in nodes)
            {
                switch (node)
                {
                    case TextInline t:
                    {
                        var start = sb.Length;
                        sb.Append(t.Text);
                        if (bold || italic || strike || underline || fg.HasValue || bg.HasValue)
                        {
                            spans.Add(new GtkTextStyleSpan(start, sb.Length, fg, bg, bold, italic, strike, underline));
                        }
                        break;
                    }
                    case BoldInline b:
                        Flatten(b.Children, bold: true, italic, strike, underline, fg, bg);
                        break;
                    case ItalicInline it:
                        Flatten(it.Children, bold, italic: true, strike, underline, fg, bg);
                        break;
                    case StrikethroughInline st:
                        Flatten(st.Children, bold, italic, strike: true, underline, fg, bg);
                        break;
                    case CodeInline code:
                    {
                        var start = sb.Length;
                        sb.Append(' ').Append(code.Code).Append(' ');
                        spans.Add(new GtkTextStyleSpan(
                            start,
                            sb.Length,
                            ForegroundRgb: pal.Accent,
                            BackgroundRgb: pal.Selected,
                            Bold: bold,
                            Italic: italic,
                            Strikethrough: strike,
                            Underline: underline));
                        break;
                    }
                    case LinkInline link:
                    {
                        links.Add((link.Label, link.Url));
                        Flatten(
                            link.LabelInlines,
                            bold,
                            italic,
                            strike,
                            underline: true,
                            fg: pal.Spark,
                            bg: bg);
                        break;
                    }
                }
            }
        }

        Flatten(inlines, forceBold, italic: false, strike: false, underline: false, fg: null, bg: null);
        var rendered = sb.ToString();

        // Fast path for plain unstyled text without links
        if (spans.Count == 0 && links.Count == 0)
        {
            var lbl = GtkUi.Label(rendered, cssClass: extraCss, selectable: true, wrap: true, xalign: 0f);
            LinuxNative.tl_gtk_widget_set_expand(lbl, 1, 0);
            return lbl;
        }

        var css = string.IsNullOrEmpty(extraCss) ? "tl-md-text" : $"tl-md-text {extraCss}";
        var tv = GtkUi.TextView(monospace: false, editable: false, wrap: true, cssClass: css);
        LinuxNative.tl_gtk_widget_set_expand(tv, 1, 0);
        LinuxNative.tl_gtk_textview_set_text(tv, rendered);
        GtkUi.ApplyTextViewSpans(tv, rendered, spans);

        if (links.Count == 0)
            return tv;

        var wrapper = GtkUi.Box(vertical: true, spacing: 4);
        LinuxNative.tl_gtk_widget_set_expand(wrapper, 1, 0);
        LinuxNative.tl_gtk_box_append(wrapper, tv);

        var linksRow = GtkUi.Box(vertical: false, spacing: 6);
        foreach (var (lblText, url) in links.DistinctBy(l => l.Url).Take(6))
        {
            var targetUrl = url;
            var shortLbl = lblText.Length > 36 ? lblText[..33] + "…" : lblText;
            var btn = GtkUi.Button($"↗ {shortLbl}", () => onOpenLink(targetUrl), tooltip: targetUrl, cssClass: "tl-pill");
            LinuxNative.tl_gtk_box_append(linksRow, btn);
        }
        LinuxNative.tl_gtk_box_append(wrapper, linksRow);
        return wrapper;
    }

    private static nint BuildCodeBlockWidget(CodeBlock block, ThemePalette pal)
    {
        var card = GtkUi.Box(vertical: true, spacing: 4, cssClass: "tl-code-block");
        LinuxNative.tl_gtk_widget_set_expand(card, 1, 0);

        var header = GtkUi.Box(vertical: false, spacing: 6);
        var langText = string.IsNullOrWhiteSpace(block.Language) ? "code" : block.Language;
        var langLbl = GtkUi.Label(langText, cssClass: "tl-section-title");
        LinuxNative.tl_gtk_widget_set_expand(langLbl, 1, 0);

        nint copyBtn = 0;
        var rawCode = block.Code;
        copyBtn = GtkUi.Button("Copy", () =>
        {
            LinuxNative.tl_gtk_clipboard_set_text(rawCode);
            LinuxNative.tl_gtk_button_set_label(copyBtn, "Copied ✓");
            _ = GtkUi.StartTimer(1400, () =>
            {
                LinuxNative.tl_gtk_button_set_label(copyBtn, "Copy");
                return false;
            });
        }, cssClass: "tl-btn-flat tl-small");

        LinuxNative.tl_gtk_box_append(header, langLbl);
        LinuxNative.tl_gtk_box_append(header, copyBtn);
        LinuxNative.tl_gtk_box_append(card, header);

        var codeView = GtkUi.TextView(monospace: true, editable: false, wrap: false);
        LinuxNative.tl_gtk_textview_set_text(codeView, rawCode);

        var syntaxSpans = SyntaxHighlighter.Highlight(rawCode, block.Language);
        if (syntaxSpans.Count > 0)
        {
            var gtkSpans = new List<GtkTextStyleSpan>(syntaxSpans.Count);
            foreach (var sp in syntaxSpans)
            {
                gtkSpans.Add(new GtkTextStyleSpan(
                    sp.Start,
                    sp.End,
                    ForegroundRgb: SyntaxHighlighter.RgbFor(sp.Kind, pal.IsNight),
                    Bold: sp.Kind is SyntaxTokenKind.Keyword or SyntaxTokenKind.Heading,
                    Italic: sp.Kind == SyntaxTokenKind.Comment));
            }
            GtkUi.ApplyTextViewSpans(codeView, rawCode, gtkSpans);
        }

        var hScroll = GtkUi.Scrolled(codeView, hPolicy: 0, vPolicy: 1, hexpand: true, vexpand: false);
        LinuxNative.tl_gtk_box_append(card, hScroll);
        return card;
    }

    private nint BuildTableWidget(TableBlock table, ThemePalette pal)
    {
        var colCount = Math.Max(
            table.Header.Count,
            table.Rows.Count > 0 ? table.Rows.Max(r => r.Count) : 0);
        if (colCount == 0)
            return GtkUi.Box(false);

        // Column-major layout guarantees aligned column widths across header and all rows!
        var columnsRow = GtkUi.Box(vertical: false, spacing: 0);
        for (var col = 0; col < colCount; col++)
        {
            var align = col < table.Alignments.Count ? table.Alignments[col] : MarkdownTableAlign.Left;
            var xalign = align switch
            {
                MarkdownTableAlign.Center => 0.5f,
                MarkdownTableAlign.Right => 1.0f,
                _ => 0.0f
            };

            var colBox = GtkUi.Box(vertical: true, spacing: 0);
            LinuxNative.tl_gtk_widget_set_expand(colBox, 1, 0);

            var hdrInlines = col < table.Header.Count ? table.Header[col] : [];
            var hdrCell = GtkUi.Box(vertical: false, spacing: 0, cssClass: "tl-table-header");
            var hdrText = FlattenPlain(hdrInlines);
            var hdrLbl = GtkUi.Label(hdrText, cssClass: "tl-bold", selectable: true, wrap: false, xalign: xalign);
            LinuxNative.tl_gtk_widget_set_expand(hdrLbl, 1, 0);
            LinuxNative.tl_gtk_box_append(hdrCell, hdrLbl);
            LinuxNative.tl_gtk_box_append(colBox, hdrCell);

            foreach (var row in table.Rows)
            {
                var cellInlines = col < row.Count ? row[col] : [];
                var cellBox = GtkUi.Box(vertical: false, spacing: 0, cssClass: "tl-table-cell");
                var cellText = FlattenPlain(cellInlines);
                var cellLbl = GtkUi.Label(cellText, selectable: true, wrap: false, xalign: xalign);
                LinuxNative.tl_gtk_widget_set_expand(cellLbl, 1, 0);
                LinuxNative.tl_gtk_box_append(cellBox, cellLbl);
                LinuxNative.tl_gtk_box_append(colBox, cellBox);

                // Extract any link in cell as tooltip
                var firstLink = FindFirstLink(cellInlines);
                if (firstLink is not null)
                {
                    LinuxNative.tl_gtk_widget_set_tooltip(cellBox, firstLink);
                    var target = firstLink;
                    GtkUi.AttachRightClick(cellBox, (x, y) =>
                    {
                        GtkUi.ShowMenu(cellBox, [("Open Link", () => onOpenLink(target), true)], x, y);
                    });
                }
            }

            LinuxNative.tl_gtk_box_append(columnsRow, colBox);
        }

        _ = pal;
        return GtkUi.Scrolled(columnsRow, hPolicy: 0, vPolicy: 1, hexpand: true, vexpand: false);
    }

    private static string FlattenPlain(IReadOnlyList<MarkdownInline> inlines)
    {
        var sb = new StringBuilder();
        void Walk(IReadOnlyList<MarkdownInline> list)
        {
            foreach (var item in list)
            {
                switch (item)
                {
                    case TextInline t: sb.Append(t.Text); break;
                    case CodeInline c: sb.Append(c.Code); break;
                    case BoldInline b: Walk(b.Children); break;
                    case ItalicInline i: Walk(i.Children); break;
                    case StrikethroughInline s: Walk(s.Children); break;
                    case LinkInline l: Walk(l.LabelInlines); break;
                }
            }
        }
        Walk(inlines);
        return sb.ToString();
    }

    private static string? FindFirstLink(IReadOnlyList<MarkdownInline> inlines)
    {
        foreach (var item in inlines)
        {
            switch (item)
            {
                case LinkInline l: return l.Url;
                case BoldInline b when FindFirstLink(b.Children) is { } u: return u;
                case ItalicInline i when FindFirstLink(i.Children) is { } u: return u;
                case StrikethroughInline s when FindFirstLink(s.Children) is { } u: return u;
            }
        }
        return null;
    }
}
