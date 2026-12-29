using System.Runtime.InteropServices;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Data;
using System.Windows.Documents;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Media.Animation;
using System.Windows.Shapes;
using Termiable.Core.Agents;
using Termiable.Core.Identity;

namespace Mimpli.Windows;

/// <summary>What an agent row or a worker card says about its agent, without words.</summary>
internal enum ActivitySign
{
    None,
    Working,
    Waiting,
    Paused
}

// Building blocks of the window shell: quiet buttons, pills, segmented choices, composer frame.
internal static partial class Ui
{
    internal const string KeyMessage = "Mistral.Message";

    /// <summary>Marks the tree row of the session on screen; also what a screen reader announces.</summary>
    internal const string CurrentRowStatus = "Affichée";
    internal const string SelectedTabStatus = "Sélectionné";

    internal static ResourceDictionary LoadShellStyles() => new()
    {
        Source = new Uri("pack://application:,,,/Mimpli;component/Theme/Shell.xaml", UriKind.Absolute)
    };

    internal static Style ShellStyle(string name) =>
        (Style)Application.Current.FindResource("Shell." + name);

    /// <summary>Makes a shape follow the Foreground inherited from the control that hosts it.</summary>
    private static void FollowForeground(Shape shape, DependencyProperty property) =>
        shape.SetBinding(property, new Binding
        {
            Path = new PropertyPath(TextElement.ForegroundProperty),
            RelativeSource = RelativeSource.Self
        });

    /// <summary>A stroke icon that stays muted next to a label drawn in full ink.</summary>
    internal static FrameworkElement MutedIcon(string icon, double size, double thickness = 1.6)
    {
        var view = StrokeIcon(icon, size, thickness: thickness);
        view.SetResourceReference(TextElement.ForegroundProperty, KeyMuted);
        return view;
    }

    internal static Button IconButton(string icon, Action click, string tooltip, double iconSize = 15, double size = 28) =>
        IconButton(StrokeIcon(icon, iconSize), click, tooltip, size);

    /// <summary>The filled square of a stop button, in the colour of the text around it.</summary>
    internal static FrameworkElement StopIcon(double size)
    {
        var square = new Rectangle { Width = size, Height = size, RadiusX = size / 5, RadiusY = size / 5 };
        FollowForeground(square, Shape.FillProperty);
        return square;
    }

    internal static Button IconButton(UIElement icon, Action click, string tooltip, double size = 28)
    {
        var button = new Button
        {
            Content = icon,
            Style = ShellStyle("IconButton"),
            Width = size,
            Height = size,
            ToolTip = tooltip
        };
        AutomationProperties.SetName(button, tooltip);
        button.Click += (_, _) => click();
        return button;
    }

    internal static void SetIconButtonOn(Button button, bool on) =>
        button.Style = ShellStyle(on ? "IconButton.On" : "IconButton");

    /// <summary>Header pill: icon, short label, and a chevron when it opens a menu.</summary>
    internal static Button Pill(UIElement? icon, TextBlock label, Action click, string tooltip, bool chevron = true)
    {
        var row = new StackPanel { Orientation = Orientation.Horizontal };
        if (icon is FrameworkElement element)
        {
            element.Margin = new Thickness(0, 0, 6, 0);
            element.VerticalAlignment = VerticalAlignment.Center;
            row.Children.Add(element);
        }
        label.VerticalAlignment = VerticalAlignment.Center;
        row.Children.Add(label);
        if (chevron)
        {
            var arrow = StrokeIcon(Icons.ChevronDown, 11);
            arrow.Margin = new Thickness(5, 1, 0, 0);
            arrow.Opacity = 0.6;
            row.Children.Add(arrow);
        }

        var button = new Button { Content = row, Style = ShellStyle("Pill"), ToolTip = tooltip };
        button.Click += (_, _) => click();
        return button;
    }

    /// <summary>One choice among a few, all visible at once.</summary>
    internal static Border Segmented<T>(IReadOnlyList<(string Label, T Value)> choices, T current, Action<T> changed)
    {
        var row = new StackPanel { Orientation = Orientation.Horizontal };
        var group = Guid.NewGuid().ToString("N");
        foreach (var (label, value) in choices)
        {
            var segment = new RadioButton
            {
                Content = label,
                GroupName = group,
                Style = ShellStyle("Segment"),
                IsChecked = EqualityComparer<T>.Default.Equals(value, current)
            };
            segment.Checked += (_, _) => changed(value);
            row.Children.Add(segment);
        }

        var frame = new Border
        {
            CornerRadius = new CornerRadius(7),
            BorderThickness = new Thickness(1),
            Padding = new Thickness(1),
            HorizontalAlignment = HorizontalAlignment.Left,
            Child = row
        };
        frame.SetResourceReference(Border.BackgroundProperty, KeyCanvas);
        frame.SetResourceReference(Border.BorderBrushProperty, KeyBorder);
        return frame;
    }

    /// <summary>Small panel anchored under a button; closes on an outside click.</summary>
    internal static Popup Flyout(FrameworkElement target, UIElement content, double width)
    {
        var card = new Border
        {
            Width = width,
            CornerRadius = new CornerRadius(9),
            BorderThickness = new Thickness(1),
            Padding = new Thickness(14),
            Child = content
        };
        card.SetResourceReference(Border.BackgroundProperty, KeyCard);
        card.SetResourceReference(Border.BorderBrushProperty, KeyBorder);
        TextElement.SetFontFamily(card, SansFont);
        card.SetResourceReference(TextElement.ForegroundProperty, KeyText);

        return new Popup
        {
            PlacementTarget = target,
            Placement = PlacementMode.Bottom,
            VerticalOffset = 5,
            AllowsTransparency = true,
            StaysOpen = false,
            PopupAnimation = PopupAnimation.Fade,
            Child = card
        };
    }

    /// <summary>The single rounded frame that holds a message field and its actions.</summary>
    internal static Border ComposerFrame(UIElement content)
    {
        var frame = new Border
        {
            MaxWidth = 820,
            CornerRadius = new CornerRadius(16),
            BorderThickness = new Thickness(1),
            Child = content
        };
        frame.SetResourceReference(Border.BackgroundProperty, KeySidebar);
        frame.SetResourceReference(Border.BorderBrushProperty, KeyBorder);
        return frame;
    }

    internal static TextBox ComposerField(double maxHeight = 220) => new()
    {
        Style = ShellStyle("BareTextBox"),
        FontFamily = SansFont,
        FontSize = 13.5,
        AcceptsReturn = true,
        TextWrapping = TextWrapping.Wrap,
        VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
        VerticalContentAlignment = VerticalAlignment.Center,
        MinHeight = 46,
        MaxHeight = maxHeight,
        Padding = new Thickness(0, 13, 0, 13)
    };

    /// <summary>Send and stop share one place: the bottom right corner of the composer.</summary>
    internal static (Button Send, Button Stop) ComposerButtons(TextBox field, Action send, Action stop)
    {
        var sendButton = IconButton(Icons.ArrowUp, send, "Envoyer (Entrée)", iconSize: 18, size: 32);
        sendButton.SetResourceReference(Control.ForegroundProperty, KeyText);
        void Update() => sendButton.IsEnabled = !string.IsNullOrWhiteSpace(field.Text);
        field.TextChanged += (_, _) => Update();
        Update();

        var stopButton = IconButton(StopIcon(11), stop, "Arrêter la réponse", size: 32);
        stopButton.SetResourceReference(Control.ForegroundProperty, KeyText);
        stopButton.Visibility = Visibility.Collapsed;
        return (sendButton, stopButton);
    }

    /// <summary>Lays out a composer: leading action, field with its placeholder, microphone, send or stop.</summary>
    internal static Grid ComposerRow(FrameworkElement? leading, TextBox field, TextBlock hint, Button send, Button stop, Button? microphone = null)
    {
        var row = new Grid();
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        if (leading is not null)
        {
            leading.VerticalAlignment = VerticalAlignment.Bottom;
            leading.Margin = new Thickness(8, 0, 0, 7);
            row.Children.Add(leading);
        }
        Grid.SetColumn(field, 1);
        Grid.SetColumn(hint, 1);
        row.Children.Add(field);
        row.Children.Add(hint);
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        if (microphone is not null)
        {
            microphone.VerticalAlignment = VerticalAlignment.Bottom;
            microphone.Margin = new Thickness(4, 0, 0, 7);
            Grid.SetColumn(microphone, 2);
            row.Children.Add(microphone);
        }
        foreach (var button in new[] { send, stop })
        {
            button.VerticalAlignment = VerticalAlignment.Bottom;
            button.Margin = new Thickness(4, 0, 8, 7);
            Grid.SetColumn(button, 3);
            row.Children.Add(button);
        }
        return row;
    }

    /// <summary>Placeholder drawn over an empty field. It never takes a click.</summary>
    internal static TextBlock Placeholder(TextBox field, string text)
    {
        var hint = Label(text, size: field.FontSize, muted: true);
        hint.IsHitTestVisible = false;
        hint.Margin = new Thickness(field.Padding.Left + 2, field.Padding.Top, field.Padding.Right, 0);
        hint.VerticalAlignment = VerticalAlignment.Top;
        hint.TextTrimming = TextTrimming.CharacterEllipsis;
        void Update() => hint.Visibility = field.Text.Length == 0 ? Visibility.Visible : Visibility.Collapsed;
        field.TextChanged += (_, _) => Update();
        Update();
        return hint;
    }

    internal static FrameworkElement SignView(ActivitySign sign, double size = 14)
    {
        switch (sign)
        {
            case ActivitySign.Working:
                return Spinner(size);
            case ActivitySign.Waiting:
                var dot = new Ellipse { Width = 7, Height = 7 };
                dot.SetResourceReference(Shape.FillProperty, KeyAttention);
                return Centered(dot, size);
            case ActivitySign.Paused:
                var pause = StrokeIcon(Icons.Pause, size - 2, thickness: 2);
                pause.Opacity = 0.6;
                return Centered(pause, size);
            default:
                return new Border { Width = 0, Height = 0 };
        }
    }

    private static Grid Centered(FrameworkElement child, double size)
    {
        child.HorizontalAlignment = HorizontalAlignment.Center;
        child.VerticalAlignment = VerticalAlignment.Center;
        var host = new Grid { Width = size, Height = size, VerticalAlignment = VerticalAlignment.Center };
        host.Children.Add(child);
        return host;
    }

    private static Grid Spinner(double size)
    {
        const int spokes = 8;
        var dial = new Grid
        {
            Width = size,
            Height = size,
            VerticalAlignment = VerticalAlignment.Center,
            RenderTransformOrigin = new Point(0.5, 0.5)
        };
        for (var i = 0; i < spokes; i++)
        {
            var spoke = new Line
            {
                X1 = size / 2,
                X2 = size / 2,
                Y1 = size * 0.06,
                Y2 = size * 0.28,
                StrokeThickness = size * 0.1,
                StrokeStartLineCap = PenLineCap.Round,
                StrokeEndLineCap = PenLineCap.Round,
                Opacity = 0.2 + 0.8 * i / (spokes - 1),
                RenderTransform = new RotateTransform(360.0 * i / spokes, size / 2, size / 2)
            };
            spoke.SetResourceReference(Shape.StrokeProperty, KeyMuted);
            dial.Children.Add(spoke);
        }

        var turn = new RotateTransform();
        dial.RenderTransform = turn;
        if (SystemParameters.ClientAreaAnimation)
        {
            // Eight discrete steps: cheaper than a smooth rotation, and calmer to look at.
            var steps = new DoubleAnimationUsingKeyFrames
            {
                Duration = TimeSpan.FromSeconds(0.9),
                RepeatBehavior = RepeatBehavior.Forever
            };
            for (var i = 0; i < spokes; i++)
                steps.KeyFrames.Add(new DiscreteDoubleKeyFrame(360.0 * i / spokes, KeyTime.FromPercent((double)i / spokes)));
            Timeline.SetDesiredFrameRate(steps, 10);
            // The clock only runs while the sign is on screen.
            dial.IsVisibleChanged += (_, _) =>
                turn.BeginAnimation(RotateTransform.AngleProperty, dial.IsVisible ? steps : null);
        }
        return dial;
    }

    internal static ActivitySign SignFor(AgentProgramState state) => state switch
    {
        AgentProgramState.Working => ActivitySign.Working,
        AgentProgramState.Idle => ActivitySign.None,
        _ => ActivitySign.Waiting
    };

    /// <summary>Tints a surface with a machine colour, the way every machine-owned card does.</summary>
    internal static Color MachineTint(uint accent, double nightAmount, double dayAmount) =>
        ColorOf(MachineColors.Blend(Theme.Sidebar, accent, Theme.IsNight ? nightAmount : dayAmount));

    // The title bar of a system-framed window follows the theme, not the Windows setting.
    internal static void ThemeTitleBar(Window window)
    {
        void Apply()
        {
            if (!OperatingSystem.IsWindows() || new WindowInteropHelper(window).Handle is var handle && handle == 0)
                return;
            var dark = Theme.IsNight ? 1 : 0;
            _ = DwmSetWindowAttribute(handle, DwmUseImmersiveDarkMode, ref dark, sizeof(int));
            var caption = ToColorRef(Theme.Sidebar);
            _ = DwmSetWindowAttribute(handle, DwmCaptionColor, ref caption, sizeof(int));
            var border = ToColorRef(Theme.Border);
            _ = DwmSetWindowAttribute(handle, DwmBorderColor, ref border, sizeof(int));
        }

        window.SourceInitialized += (_, _) => Apply();
        Apply();
    }

    private const int DwmUseImmersiveDarkMode = 20;
    private const int DwmBorderColor = 34;
    private const int DwmCaptionColor = 35;

    private static int ToColorRef(uint rgb) =>
        (int)(((rgb & 0xFF) << 16) | (rgb & 0xFF00) | ((rgb >> 16) & 0xFF));

    [DllImport("dwmapi.dll")]
    private static extern int DwmSetWindowAttribute(nint window, int attribute, ref int value, int size);
}
