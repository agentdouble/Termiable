using System.Diagnostics;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Media;
using System.Windows.Threading;

namespace Mimpli.Windows.Voice;

/// <summary>
/// Takes the place of the message field while a dictation runs: the voice as a moving trace, the time,
/// and one button on each side to give up or to finish.
/// </summary>
internal sealed class DictationBar
{
    private readonly Grid root = new() { Visibility = Visibility.Collapsed };
    private readonly VoiceTrace trace = new() { Height = 22, VerticalAlignment = VerticalAlignment.Center };
    private readonly TextBlock status = Ui.Label("", size: 13.5, muted: true);
    private readonly TextBlock time = Ui.Label("", size: 12, muted: true, mono: true);
    private readonly FrameworkElement spinner = Ui.SignView(ActivitySign.Working, 15);
    private readonly DispatcherTimer clock = new() { Interval = TimeSpan.FromMilliseconds(250) };
    private readonly Stopwatch elapsed = new();
    private readonly Button cancel;
    private readonly Button finish;

    internal FrameworkElement View => root;

    internal DictationBar(Action onCancel, Action onFinish)
    {
        cancel = Ui.IconButton(Icons.Close, onCancel, "Annuler la dictée (Échap)", iconSize: 14, size: 32);
        finish = Ui.IconButton(Icons.Check, onFinish, "Insérer le texte (Entrée)", iconSize: 18, size: 32);
        finish.SetResourceReference(Control.ForegroundProperty, Ui.KeyText);

        root.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        root.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        root.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        root.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

        void Place(FrameworkElement element, int column, Thickness margin)
        {
            element.Margin = margin;
            element.VerticalAlignment = VerticalAlignment.Center;
            Grid.SetColumn(element, column);
            root.Children.Add(element);
        }
        Place(cancel, 0, new Thickness(8, 0, 4, 0));
        Place(trace, 1, new Thickness(6, 0, 12, 0));
        var working = new StackPanel { Orientation = Orientation.Horizontal };
        spinner.Margin = new Thickness(0, 0, 9, 0);
        working.Children.Add(spinner);
        working.Children.Add(status);
        Place(working, 1, new Thickness(8, 0, 12, 0));
        Place(time, 2, new Thickness(0, 0, 8, 0));
        Place(finish, 3, new Thickness(0, 0, 8, 0));

        // Screen readers announce each change of state.
        AutomationProperties.SetLiveSetting(status, AutomationLiveSetting.Polite);
        clock.Tick += (_, _) => ShowTime();
    }

    internal void Show(DictationPhase phase)
    {
        var recording = phase == DictationPhase.Recording;
        root.Visibility = phase == DictationPhase.Idle ? Visibility.Collapsed : Visibility.Visible;
        trace.Visibility = recording ? Visibility.Visible : Visibility.Collapsed;
        time.Visibility = trace.Visibility;
        finish.Visibility = trace.Visibility;
        spinner.Visibility = phase is DictationPhase.Transcribing or DictationPhase.Downloading or DictationPhase.Starting
            ? Visibility.Visible
            : Visibility.Collapsed;
        status.Text = phase switch
        {
            DictationPhase.Starting => "Ouverture du microphone…",
            DictationPhase.Transcribing => "Transcription…",
            DictationPhase.Downloading => "Téléchargement du modèle de dictée…",
            _ => ""
        };

        if (recording)
        {
            trace.Clear();
            elapsed.Restart();
            ShowTime();
            clock.Start();
            finish.Focus();
        }
        else
        {
            clock.Stop();
        }
    }

    internal void ShowLevel(double level) => trace.Add(level);

    internal void ShowDownload(double share) =>
        status.Text = $"Téléchargement du modèle de dictée · {share * 100:0} %";

    private void ShowTime() => time.Text = elapsed.Elapsed.ToString(@"m\:ss");

    /// <summary>The last readings as thin bars, the newest on the right.</summary>
    private sealed class VoiceTrace : FrameworkElement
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
}
