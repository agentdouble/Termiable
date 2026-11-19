using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;

namespace Mimpli.Windows;

internal static class Ui
{
    internal static SolidColorBrush Brush(uint rgb)
    {
        var brush = new SolidColorBrush(Color.FromRgb((byte)(rgb >> 16), (byte)(rgb >> 8), (byte)rgb));
        brush.Freeze();
        return brush;
    }

    internal static Button Button(string text, Action click, string? tooltip = null)
    {
        var button = new Button { Content = text, Padding = new Thickness(9, 4, 9, 4),
            Margin = new Thickness(2), ToolTip = tooltip, MinHeight = 28 };
        button.Click += (_, _) => click();
        return button;
    }

    internal static MenuItem Item(string text, Action click, string? gesture = null)
    {
        var item = new MenuItem { Header = text, InputGestureText = gesture ?? "" };
        item.Click += (_, _) => click();
        return item;
    }

    internal static void Menu(Button button, params object[] items)
    {
        var menu = new ContextMenu { PlacementTarget = button, Placement = System.Windows.Controls.Primitives.PlacementMode.Bottom };
        foreach (var item in items) menu.Items.Add(item);
        button.ContextMenu = menu;
        menu.IsOpen = true;
    }

    internal static Window Dialog(Window owner, string title, FrameworkElement content, int width = 440)
    {
        return new()
        {
            Owner = owner, Title = title, Width = width, SizeToContent = SizeToContent.Height,
            WindowStartupLocation = WindowStartupLocation.CenterOwner, ResizeMode = ResizeMode.NoResize,
            ShowInTaskbar = false, Content = content, MaxHeight = Math.Max(400, SystemParameters.WorkArea.Height - 80)
        };
    }

    internal static string? Ask(Window owner, string title, string label, string value = "")
    {
        var panel = new StackPanel { Margin = new Thickness(16) };
        var text = new TextBox { Text = value, MinHeight = 28, Margin = new Thickness(0, 4, 0, 12) };
        panel.Children.Add(new TextBlock { Text = label });
        panel.Children.Add(text);
        var dialog = Dialog(owner, title, panel);
        AcceptCancel(panel, dialog, () => text.Text.Trim().Length > 0, "OK");
        dialog.Loaded += (_, _) => { Keyboard.Focus(text); text.SelectAll(); };
        return dialog.ShowDialog() == true ? text.Text.Trim() : null;
    }

    internal static Button AcceptCancel(Panel parent, Window dialog, Func<bool> accept, string label)
    {
        var buttons = new StackPanel { Orientation = Orientation.Horizontal, HorizontalAlignment = HorizontalAlignment.Right };
        var cancel = Button("Cancel", () => dialog.DialogResult = false);
        cancel.IsCancel = true;
        var ok = Button(label, () => { if (accept()) dialog.DialogResult = true; });
        ok.IsDefault = true;
        buttons.Children.Add(cancel);
        buttons.Children.Add(ok);
        parent.Children.Add(buttons);
        return ok;
    }
}
