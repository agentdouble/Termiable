using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Shapes;

namespace Mimpli.Windows.Cto;

/// <summary>
/// The suggestions above the composer. It is part of the page and never takes the keyboard:
/// the composer keeps the caret and passes on the arrows, Enter, Tab and Escape.
/// </summary>
internal sealed class CtoComposerMenu
{
    /// <summary>One suggestion: a project with the dot of its machine, or a command without one.</summary>
    internal sealed record Entry(string Name, string? Detail, Brush? Dot, Action Accept);

    private readonly ListBox list = new()
    {
        Focusable = false,
        MaxHeight = 340,
        BorderThickness = new Thickness(0),
        Background = Brushes.Transparent
    };
    private readonly Border card;

    internal CtoComposerMenu()
    {
        AutomationProperties.SetName(list, "Suggestions");
        ScrollViewer.SetHorizontalScrollBarVisibility(list, ScrollBarVisibility.Disabled);
        card = Ui.Card(list, padding: new Thickness(3), margin: new Thickness(0));
        card.CornerRadius = new CornerRadius(10);
        card.MinWidth = 260;
        card.MaxWidth = 560;
        card.HorizontalAlignment = HorizontalAlignment.Left;
        // Bottom of the conversation, on the left edge of the composer.
        View = new Grid
        {
            MaxWidth = 820,
            Margin = new Thickness(24, 0, 24, 0),
            VerticalAlignment = VerticalAlignment.Bottom,
            Visibility = Visibility.Collapsed,
            Children = { new Border { Child = card } }
        };
    }

    internal Grid View { get; }

    internal IReadOnlyList<Entry> Entries { get; private set; } = [];

    internal bool IsOpen => Entries.Count > 0;

    internal Entry? Selected => list.SelectedIndex >= 0 ? Entries[list.SelectedIndex] : null;

    /// <summary>Shows these suggestions with the first one selected; none closes the menu.</summary>
    internal void Show(IReadOnlyList<Entry> entries)
    {
        Entries = entries;
        list.Items.Clear();
        foreach (var entry in entries)
            list.Items.Add(Row(entry));
        list.SelectedIndex = entries.Count > 0 ? 0 : -1;
        View.Visibility = IsOpen ? Visibility.Visible : Visibility.Collapsed;
    }

    internal void Close() => Show([]);

    internal void Move(int step)
    {
        list.SelectedIndex = (list.SelectedIndex + step + Entries.Count) % Entries.Count;
        list.ScrollIntoView(list.SelectedItem);
    }

    private static ListBoxItem Row(Entry entry)
    {
        var content = new DockPanel();
        if (entry.Dot is not null)
            content.Children.Add(new Ellipse { Width = 8, Height = 8, Fill = entry.Dot, Margin = new Thickness(1, 1, 9, 0) });
        var name = Ui.Label(entry.Name, size: 13, mono: entry.Dot is null);
        // The effects of the commands line up; a machine follows the name of its project.
        name.MinWidth = entry.Dot is null ? 92 : 0;
        name.Margin = new Thickness(0, 0, 12, 0);
        content.Children.Add(name);
        var detail = Ui.Label(entry.Detail ?? "", size: 12, muted: true);
        detail.TextTrimming = TextTrimming.CharacterEllipsis;
        content.Children.Add(detail);

        var row = new ListBoxItem { Content = content, Focusable = false, Cursor = Cursors.Hand };
        AutomationProperties.SetName(row, entry.Detail is null ? entry.Name : $"{entry.Name}, {entry.Detail}");
        row.PreviewMouseLeftButtonDown += (_, e) =>
        {
            e.Handled = true;
            entry.Accept();
        };
        return row;
    }
}
