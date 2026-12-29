using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Threading;
using Termiable.Core.Voice;

namespace Mimpli.Windows.Voice;

/// <summary>
/// The dictation to CTO as seen from other applications: a small strip at the bottom of the screen in use.
/// It never takes the keyboard, and clicks go through it.
/// </summary>
internal sealed class DictationOverlay : Window
{
    private readonly VoiceTrace trace = new() { Height = 20, VerticalAlignment = VerticalAlignment.Center };
    private readonly TextBlock text = Ui.Label("", size: 13);
    private readonly TextBlock time = Ui.Label("", size: 12, muted: true, mono: true);
    private readonly ContentControl sign = new() { Focusable = false, VerticalAlignment = VerticalAlignment.Center };
    private readonly Border escape;
    private readonly FrameworkElement spinner = Ui.SignView(ActivitySign.Working, 15);
    private readonly DispatcherTimer clock = new() { Interval = TimeSpan.FromMilliseconds(250) };
    private readonly DispatcherTimer farewell = new();
    private readonly Stopwatch elapsed = new();

    internal DictationOverlay()
    {
        Title = "Dictée à CTO";
        WindowStyle = WindowStyle.None;
        ResizeMode = ResizeMode.NoResize;
        AllowsTransparency = true;
        Background = Brushes.Transparent;
        ShowInTaskbar = false;
        ShowActivated = false;
        Focusable = false;
        IsHitTestVisible = false;
        Topmost = true;
        Width = 380;
        SizeToContent = SizeToContent.Height;
        WindowStartupLocation = WindowStartupLocation.Manual;
        FontFamily = Ui.SansFont;
        UseLayoutRounding = true;

        var label = Ui.Label("Échap", size: 11, muted: true);
        escape = new Border { CornerRadius = new CornerRadius(4), BorderThickness = new Thickness(1), Padding = new Thickness(6, 1, 6, 2), Child = label };
        escape.SetResourceReference(Border.BorderBrushProperty, Ui.KeyBorder);
        AutomationProperties.SetName(label, "Échap annule la dictée");
        AutomationProperties.SetLiveSetting(text, AutomationLiveSetting.Polite);
        text.TextTrimming = TextTrimming.CharacterEllipsis;

        var row = new Grid { Height = 24 };
        foreach (var width in new[] { GridLength.Auto, new GridLength(1, GridUnitType.Star), GridLength.Auto, GridLength.Auto })
            row.ColumnDefinitions.Add(new ColumnDefinition { Width = width });
        void Place(FrameworkElement element, int column, Thickness margin)
        {
            element.Margin = margin;
            element.VerticalAlignment = VerticalAlignment.Center;
            Grid.SetColumn(element, column);
            row.Children.Add(element);
        }
        Place(sign, 0, new Thickness(0, 0, 10, 0));
        Place(trace, 1, new Thickness(0, 0, 12, 0));
        Place(text, 1, new Thickness(0, 0, 12, 0));
        Place(time, 2, new Thickness(0, 0, 10, 0));
        Place(escape, 3, new Thickness(0));

        var strip = new Border { CornerRadius = new CornerRadius(14), BorderThickness = new Thickness(1), Padding = new Thickness(14, 9, 12, 9), Child = row };
        strip.SetResourceReference(Border.BackgroundProperty, Ui.KeyCard);
        strip.SetResourceReference(Border.BorderBrushProperty, Ui.KeyBorder);
        Content = strip;

        clock.Tick += (_, _) => ShowTime();
        farewell.Tick += (_, _) =>
        {
            farewell.Stop();
            clock.Stop();
            Hide();
        };
        SourceInitialized += (_, _) => StayInTheBackground();
    }

    /// <summary>Follows a running dictation.</summary>
    internal void ShowPhase(DictationPhase phase)
    {
        if (phase == DictationPhase.Idle)
            return;
        var recording = phase == DictationPhase.Recording;
        Arrange(
            recording ? Ui.StrokeIcon(Icons.Microphone, 16, Ui.Brush(Ui.Theme.Spark)) : spinner,
            phase switch
            {
                DictationPhase.Starting => "Ouverture du microphone…",
                DictationPhase.Transcribing => "Transcription…",
                DictationPhase.Downloading => "Téléchargement du modèle de dictée…",
                _ => ""
            },
            recording,
            canCancel: true);
        if (!recording)
            return;
        trace.Clear();
        elapsed.Restart();
        ShowTime();
        clock.Start();
    }

    internal void ShowLevel(double level) => trace.Add(level);

    internal void ShowDownload(double share) => text.Text = $"Téléchargement du modèle de dictée · {share * 100:0} %";

    /// <summary>What CTO just received, or will receive once it has finished its answer.</summary>
    internal void ShowSent(string words, bool waiting)
    {
        Arrange(Ui.StrokeIcon(waiting ? Icons.Clock : Icons.Check, 16, Ui.Brush(Ui.Theme.Spark)), words, recording: false, canCancel: false);
        DismissAfter(TimeSpan.FromSeconds(3));
    }

    internal void ShowNote(string message)
    {
        Arrange(Ui.StrokeIcon(Icons.Microphone, 16, Ui.Brush(Ui.Theme.Muted)), message, recording: false, canCancel: false);
        DismissAfter(TimeSpan.FromSeconds(4));
    }

    /// <summary>Leaves unless a result or a note comes right behind, so that the strip does not blink.</summary>
    internal void Dismiss() => DismissAfter(TimeSpan.FromMilliseconds(60));

    private void Arrange(UIElement icon, string message, bool recording, bool canCancel)
    {
        farewell.Stop();
        clock.Stop();
        sign.Content = icon;
        text.Text = message;
        text.Visibility = recording ? Visibility.Collapsed : Visibility.Visible;
        trace.Visibility = time.Visibility = recording ? Visibility.Visible : Visibility.Collapsed;
        escape.Visibility = canCancel ? Visibility.Visible : Visibility.Collapsed;
        if (IsVisible)
            return;
        Show();
        UpdateLayout();
        MoveToScreenInUse();
    }

    private void DismissAfter(TimeSpan delay)
    {
        farewell.Interval = delay;
        farewell.Start();
    }

    private void ShowTime() => time.Text = elapsed.Elapsed.ToString(@"m\:ss");

    private void StayInTheBackground()
    {
        const int extendedStyle = -20;
        const int clicksGoThrough = 0x20, noTaskSwitcher = 0x80, neverActive = 0x08000000;
        var window = new WindowInteropHelper(this).Handle;
        _ = SetWindowLongPtr(window, extendedStyle, GetWindowLongPtr(window, extendedStyle) | clicksGoThrough | noTaskSwitcher | neverActive);
    }

    /// <summary>In screen pixels, because each screen may have its own scale.</summary>
    private void MoveToScreenInUse()
    {
        var window = new WindowInteropHelper(this).Handle;
        var screen = new MonitorInfo { Size = Marshal.SizeOf<MonitorInfo>() };
        if (!GetMonitorInfo(MonitorFromWindow(GetForegroundWindow(), 1), ref screen) || !GetWindowRect(window, out var own))
            return;
        var work = screen.Work;
        var left = work.Left + (work.Right - work.Left - (own.Right - own.Left)) / 2;
        var top = work.Bottom - (own.Bottom - own.Top) - (work.Bottom - work.Top) / 30;
        const uint keepSize = 0x1, noActivation = 0x10;
        const nint aboveOthers = -1;
        _ = SetWindowPos(window, aboveOthers, left, top, 0, 0, keepSize | noActivation);
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct Bounds { public int Left, Top, Right, Bottom; }

    [StructLayout(LayoutKind.Sequential)]
    private struct MonitorInfo { public int Size; public Bounds Screen; public Bounds Work; public uint Flags; }

    [DllImport("user32.dll")] private static extern nint GetForegroundWindow();
    [DllImport("user32.dll")] private static extern nint MonitorFromWindow(nint window, uint fallback);
    [DllImport("user32.dll", EntryPoint = "GetMonitorInfoW")] private static extern bool GetMonitorInfo(nint monitor, ref MonitorInfo info);
    [DllImport("user32.dll")] private static extern bool GetWindowRect(nint window, out Bounds bounds);
    [DllImport("user32.dll")] private static extern bool SetWindowPos(nint window, nint after, int x, int y, int width, int height, uint flags);
    [DllImport("user32.dll", EntryPoint = "GetWindowLongPtrW")] private static extern nint GetWindowLongPtr(nint window, int index);
    [DllImport("user32.dll", EntryPoint = "SetWindowLongPtrW")] private static extern nint SetWindowLongPtr(nint window, int index, nint value);
}
