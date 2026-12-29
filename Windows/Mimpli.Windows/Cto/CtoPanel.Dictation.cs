using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Threading;
using Mimpli.Windows.Voice;
using Termiable.Core.Voice;

namespace Mimpli.Windows.Cto;

// Dictation into the composer. The text is inserted for the user to read; it is never sent by itself.
internal sealed partial class CtoPanel
{
    private readonly DictationClient dictation;
    private readonly DictationBar dictationBar;
    private readonly Button microphoneButton;
    private readonly TextBlock dictationNote = Ui.Label("", size: 12, muted: true);
    private readonly DispatcherTimer dictationNoteTimer = new() { Interval = TimeSpan.FromSeconds(7) };
    private FrameworkElement? composerRow;

    private (DictationClient, DictationBar, Button) BuildDictation(DictationClient service)
    {
        var bar = new DictationBar(service.Cancel, service.Finish);
        var button = Ui.IconButton(Icons.Microphone, ToggleDictation, "Dicter (Ctrl+Maj+M)", iconSize: 18, size: 32);

        service.PhaseChanged += () => ShowDictationPhase(dictation.Phase);
        service.LevelChanged += bar.ShowLevel;
        service.DownloadProgressed += bar.ShowDownload;
        service.Transcribed += InsertDictation;
        service.Noticed += ShowDictationNote;
        dictationNote.HorizontalAlignment = HorizontalAlignment.Center;
        dictationNote.TextWrapping = TextWrapping.Wrap;
        dictationNote.Margin = new Thickness(0, 0, 0, 8);
        dictationNote.Visibility = Visibility.Collapsed;
        dictationNoteTimer.Tick += (_, _) => ShowDictationNote("");
        return (service, bar, button);
    }

    /// <summary>The field and the dictation bar share the same frame, one at a time.</summary>
    private Grid BuildComposerContent()
    {
        composerRow = Ui.ComposerRow(leading: null, composer, composerHint, sendButton, stopButton, microphoneButton);
        var content = new Grid();
        content.Children.Add(composerRow);
        content.Children.Add(dictationBar.View);
        content.PreviewKeyDown += (_, e) =>
        {
            if (e.Key != Key.Escape || dictation.Phase == DictationPhase.Idle)
                return;
            dictation.Cancel();
            e.Handled = true;
        };
        // Nobody should be recorded from a page they no longer see.
        root.IsVisibleChanged += (_, _) =>
        {
            if (root.IsVisible)
                dictation.Prepare();
            else
                dictation.Finish();
        };
        return content;
    }

    internal void ToggleDictation()
    {
        if (dictation.Phase != DictationPhase.Idle)
        {
            dictation.Finish();
            return;
        }
        ShowDictationNote("");
        dictation.Start(DictationPrompt());
    }

    /// <summary>The projects, machines and workers CTO knows, so that their names are spelled right.</summary>
    internal string DictationPrompt() => VoiceText.Prompt(getTargets()
        .SelectMany(static target => new[] { target.Label.Split(':')[^1], target.MachineName ?? "" })
        .Concat(workerManager.Workers.Where(static worker => worker.ClosedAt is null).Select(static worker => worker.Name)));

    private void ShowDictationPhase(DictationPhase phase)
    {
        dictationBar.Show(phase);
        // Hidden, not collapsed: the frame keeps the height of what is already written.
        composerRow!.Visibility = phase == DictationPhase.Idle ? Visibility.Visible : Visibility.Hidden;
        if (phase == DictationPhase.Idle && root.IsVisible)
            composer.Focus();
    }

    /// <summary>Shows a state of the dictation without a microphone, for the window previews.</summary>
    internal void PreviewDictation(DictationPhase phase, string note = "")
    {
        ShowDictationNote(note);
        ShowDictationPhase(phase);
        if (phase != DictationPhase.Recording)
            return;
        foreach (var level in WindowPreviews.SampleVoice())
            dictationBar.ShowLevel(level);
    }

    internal void InsertDictation(string words)
    {
        var (text, caret) = VoiceText.Insert(composer.Text, composer.SelectionStart, composer.SelectionLength, words);
        composer.Text = text;
        composer.CaretIndex = caret;
        composer.ScrollToEnd();
    }

    private void ShowDictationNote(string message)
    {
        dictationNoteTimer.Stop();
        dictationNote.Text = message;
        dictationNote.Visibility = message.Length == 0 ? Visibility.Collapsed : Visibility.Visible;
        if (message.Length > 0)
            dictationNoteTimer.Start();
    }
}
