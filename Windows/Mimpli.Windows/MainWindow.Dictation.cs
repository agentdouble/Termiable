using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Input;
using Mimpli.Windows.Voice;
using Termiable.Core.Voice;

namespace Mimpli.Windows;

// Speaking to CTO from any application, and its settings.
internal sealed partial class MainWindow
{
    internal const int DictationSettingsIndex = 3;

    private readonly DictationService dictation;
    private GlobalDictation? globalDictation;
    private bool choosingGlobalShortcut;

    private void StartGlobalDictation()
    {
        globalDictation = new GlobalDictation(
            dictation.NewClient(),
            () => EnsureCtoPanel().DictationPrompt(),
            // Whatever page is shown, and without bringing the window forward.
            words => closing || EnsureCtoPanel().SendOrQueue(words),
            words => EnsureCtoPanel().InsertDictation(words));
        globalDictation.Apply(state.Preferences.GlobalDictation);
    }

    private FrameworkElement BuildDictationSettings()
    {
        var preferences = state.Preferences.GlobalDictation;
        var card = new StackPanel();
        card.Children.Add(Ui.Label("Dicter à CTO depuis n’importe quelle application", size: 14, bold: true));

        var enabled = new CheckBox
        {
            Content = "Utiliser un raccourci global",
            IsChecked = preferences.Enabled,
            Margin = new Thickness(0, 10, 0, 12)
        };
        card.Children.Add(enabled);

        var details = new StackPanel();
        var status = Ui.Label("", size: 12);
        status.TextWrapping = TextWrapping.Wrap;
        AutomationProperties.SetLiveSetting(status, AutomationLiveSetting.Polite);

        void ShowStatus(string message = "")
        {
            if (message.Length == 0 && globalDictation?.IsTaken == true)
                message = "Windows ou une autre application utilise déjà ce raccourci. Choisis une autre combinaison.";
            status.Text = message;
            status.Visibility = message.Length == 0 ? Visibility.Collapsed : Visibility.Visible;
        }

        void Apply()
        {
            details.IsEnabled = preferences.Enabled;
            details.Opacity = preferences.Enabled ? 1 : 0.5;
            globalDictation?.Apply(preferences);
            ShowStatus();
            QueueSave();
        }

        var field = GlobalShortcutField(preferences, Apply, ShowStatus);
        var reset = Ui.Button("Rétablir", () =>
        {
            preferences.Gesture = GlobalShortcut.Default;
            field.Text = GlobalShortcut.Default.Label(HotkeyWindow.Character);
            Apply();
        });
        reset.Margin = new Thickness(8, 0, 0, 0);
        var row = new StackPanel { Orientation = Orientation.Horizontal };
        row.Children.Add(field);
        row.Children.Add(reset);
        Field(details, "Raccourci", row);

        var modes = Ui.Segmented(
            [("Appuyer pour parler, puis pour envoyer", GlobalDictationMode.Toggle), ("Maintenir pour parler", GlobalDictationMode.Hold)],
            preferences.Mode,
            mode =>
            {
                preferences.Mode = mode;
                Apply();
            });
        details.Children.Add(modes);
        status.Margin = new Thickness(0, 12, 0, 0);
        status.SetResourceReference(TextBlock.ForegroundProperty, Ui.KeyAttention);
        details.Children.Add(status);
        card.Children.Add(details);

        void Enable(bool on)
        {
            preferences.Enabled = on;
            Apply();
        }
        // Not Click, which screen readers do not raise.
        enabled.Checked += (_, _) => Enable(true);
        enabled.Unchecked += (_, _) => Enable(false);
        details.IsEnabled = preferences.Enabled;
        details.Opacity = preferences.Enabled ? 1 : 0.5;
        ShowStatus();

        var panel = new StackPanel { MaxWidth = 680, Margin = new Thickness(20, 16, 20, 24), HorizontalAlignment = HorizontalAlignment.Left };
        panel.Children.Add(Ui.Card(card));
        return new ScrollViewer { Content = panel, VerticalScrollBarVisibility = ScrollBarVisibility.Auto };
    }

    /// <summary>Listens for a combination while it has the keyboard, and keeps it once its key is released.</summary>
    private TextBox GlobalShortcutField(GlobalDictationPreferences preferences, Action apply, Action<string> explain)
    {
        var field = new TextBox { IsReadOnly = true, IsReadOnlyCaretVisible = false, Width = 260, FontFamily = Ui.MonoFont };
        AutomationProperties.SetName(field, "Raccourci global de la dictée");
        GlobalShortcut? chosen = null;
        void ShowSaved() => field.Text = preferences.Gesture.Label(HotkeyWindow.Character);
        ShowSaved();

        field.GotKeyboardFocus += (_, _) =>
        {
            choosingGlobalShortcut = true;
            chosen = null;
            // Otherwise the current shortcut would start a dictation instead of being typed here.
            globalDictation?.Suspend();
            field.Text = "Tape une combinaison…";
        };
        field.LostKeyboardFocus += (_, _) =>
        {
            choosingGlobalShortcut = false;
            ShowSaved();
            globalDictation?.Apply(preferences);
        };
        field.PreviewKeyDown += (_, e) =>
        {
            var key = KeyInterop.VirtualKeyFromKey(e.Key == Key.System ? e.SystemKey : e.Key);
            var modifiers = HeldModifiers();
            if (modifiers == ShortcutModifiers.None && key == 0x09)
                return;
            e.Handled = true;
            if (modifiers == ShortcutModifiers.None && key == GlobalShortcut.Escape)
            {
                Keyboard.ClearFocus();
                return;
            }
            if (e.IsRepeat || GlobalShortcut.IsModifier(key))
                return;

            var candidate = new GlobalShortcut(modifiers, key);
            chosen = null;
            if (!candidate.IsAllowed)
                explain("Ajoute Ctrl, Alt ou Windows à cette touche.");
            else if (HotkeyWindow.AltGrCharacter(candidate) is { } character)
                explain($"Ctrl+Alt écrit « {character} » avec cette touche. Choisis une autre combinaison.");
            else
            {
                chosen = candidate;
                field.Text = candidate.Label(HotkeyWindow.Character);
                explain("");
            }
        };
        // Not before the key is up: Windows would take its repetition for a first press.
        field.PreviewKeyUp += (_, e) =>
        {
            if (chosen is not { } shortcut || KeyInterop.VirtualKeyFromKey(e.Key == Key.System ? e.SystemKey : e.Key) != shortcut.Key)
                return;
            e.Handled = true;
            preferences.Gesture = shortcut;
            Keyboard.ClearFocus();
            apply();
        };
        return field;
    }

    private static ShortcutModifiers HeldModifiers()
    {
        static ShortcutModifiers When(ShortcutModifiers modifier, Key left, Key right) =>
            Keyboard.IsKeyDown(left) || Keyboard.IsKeyDown(right) ? modifier : ShortcutModifiers.None;
        return When(ShortcutModifiers.Control, Key.LeftCtrl, Key.RightCtrl) |
               When(ShortcutModifiers.Alt, Key.LeftAlt, Key.RightAlt) |
               When(ShortcutModifiers.Shift, Key.LeftShift, Key.RightShift) |
               When(ShortcutModifiers.Windows, Key.LWin, Key.RWin);
    }
}
