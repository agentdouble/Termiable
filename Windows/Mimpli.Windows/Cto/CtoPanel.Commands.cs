using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using Termiable.Core.Chatable;
using Termiable.Core.Cto;
using Termiable.Core.Execution;

namespace Mimpli.Windows.Cto;

// What @ and / do in the composer: the suggestions, the commands, and the Goal mode.
internal sealed partial class CtoPanel
{
    private readonly CtoComposerMenu suggestions = new();
    private readonly CtoConversations conversations;
    private readonly Action<ChatableAgentKind, string, ExecutionLocation> resumeInTerminal;
    private IReadOnlyList<ChatableSlashCommand> commands = CtoCommands.BuiltIn;
    private ExecutionLocation? commandsLocation;
    private ChatableAutocompleteTrigger? suggested;
    /// <summary>Where the word starts whose suggestions were closed with Escape.</summary>
    private int dismissedAt = -1;

    /// <summary>The last request came with <c>/goal</c>: CTO checks its criteria each time a worker finishes.</summary>
    private bool goalActive;

    private void BuildCommands()
    {
        composer.TextChanged += (_, _) => RefreshSuggestions();
        composer.SelectionChanged += (_, _) => RefreshSuggestions();
        composer.GotKeyboardFocus += (_, _) => RefreshSuggestions(changed: true);
        composer.LostKeyboardFocus += (_, _) => CloseSuggestions();
        root.IsVisibleChanged += (_, _) =>
        {
            if (root.IsVisible) _ = DiscoverSkills();
        };
    }

    // -- Suggestions ---------------------------------------------------------------------------

    /// <param name="changed">The projects or commands changed: list them again for the same word.</param>
    private void RefreshSuggestions(bool changed = false)
    {
        var trigger = composer.SelectionLength == 0 ? CtoCommands.Detect(composer.Text, composer.CaretIndex) : null;
        if (trigger is null)
            dismissedAt = -1;
        if (trigger is null || trigger.StartOffset == dismissedAt)
        {
            CloseSuggestions();
            return;
        }
        // Typing raises both events: the second one must not move the selection back to the top.
        if (trigger == suggested && !changed)
            return;
        suggested = trigger;
        suggestions.Show(trigger.Kind == ChatableTriggerKind.Project ? ProjectEntries(trigger) : CommandEntries(trigger));
    }

    private CtoComposerMenu.Entry[] ProjectEntries(ChatableAutocompleteTrigger trigger) =>
        CtoProjectMention.Filter(getTargets().Select(CtoProjectMention.For), trigger.Query)
            .Select(project => new CtoComposerMenu.Entry(
                project.Name,
                project.Machine,
                project.Machine is null ? Ui.Brush(Ui.Theme.Muted) : Ui.Brush(machineColor(project.Location)),
                () => Write(CtoCommands.Insert(composer.Text, trigger, project.Token))))
            .ToArray();

    private CtoComposerMenu.Entry[] CommandEntries(ChatableAutocompleteTrigger trigger) =>
        CtoCommands.Filter(commands, trigger, composer.Text)
            .Select(command => new CtoComposerMenu.Entry(command.Command, command.Subtitle, null, () => Choose(command, trigger)))
            .ToArray();

    private void Choose(ChatableSlashCommand command, ChatableAutocompleteTrigger trigger)
    {
        if (!CtoCommands.IsImmediate(command.Action))
        {
            Write(CtoCommands.Prefix(composer.Text, trigger, command.Command));
            return;
        }
        Write(CtoCommands.Remove(composer.Text, trigger));
        Run(command.Action);
    }

    private void Write((string Text, int Caret) message)
    {
        composer.Text = message.Text;
        composer.CaretIndex = message.Caret;
        CloseSuggestions();
        composer.Focus();
    }

    /// <summary>Shows a message being written, for the window previews. One arrow down, to see a selection move.</summary>
    internal void PreviewComposer(string text)
    {
        Write((text, text.Length));
        RefreshSuggestions();
        SteerSuggestions(Key.Down);
    }

    private void CloseSuggestions()
    {
        suggested = null;
        if (suggestions.IsOpen)
            suggestions.Close();
    }

    /// <summary>The keys the open suggestions take from the composer.</summary>
    private bool SteerSuggestions(Key key)
    {
        if (!suggestions.IsOpen || Keyboard.Modifiers.HasFlag(ModifierKeys.Shift))
            return false;
        switch (key)
        {
            case Key.Down:
                suggestions.Move(1);
                return true;
            case Key.Up:
                suggestions.Move(-1);
                return true;
            case Key.Enter or Key.Tab:
                suggestions.Selected?.Accept();
                return true;
            case Key.Escape:
                dismissedAt = suggested!.StartOffset;
                CloseSuggestions();
                return true;
            default:
                return false;
        }
    }

    private async Task DiscoverSkills()
    {
        var location = workspace.Cto.OrchestratorLocation;
        if (location == commandsLocation)
            return;
        commandsLocation = location;
        var connections = workspace.Connections.ToArray();
        var found = await Task.Run(() => ChatableAutocomplete.DiscoverSlashCommandsAsync(location, connections));
        if (disposed || location != commandsLocation)
            return;
        commands = CtoCommands.With(found);
        if (suggestions.IsOpen)
            RefreshSuggestions(changed: true);
    }

    // -- Commands ------------------------------------------------------------------------------

    private void Run(ChatableSlashActionKind action)
    {
        switch (action)
        {
            case ChatableSlashActionKind.NewConversation:
                ResetConversation();
                break;
            case ChatableSlashActionKind.OpenHistory:
                ShowHistoryMenu();
                break;
            case ChatableSlashActionKind.OpenModelPicker or ChatableSlashActionKind.OpenEffortPicker:
                ShowSettingsFlyout();
                break;
            case ChatableSlashActionKind.OpenTerminal:
                var agent = workspace.Cto.AgentKind;
                var (distribution, conversation) = workspace.Cto.NextTurn(agent, workerManager.Catalog.Snapshots.GetValueOrDefault(agent));
                resumeInTerminal(agent, conversation ?? "", distribution is null
                    ? workspace.Cto.OrchestratorLocation
                    : new ExecutionLocation(HostKind.Wsl, workspace.Cto.OrchestratorLocation.Directory, distribution));
                break;
            case ChatableSlashActionKind.Help:
                ShowHelp();
                break;
        }
    }

    private void ResetConversation()
    {
        LeaveConversation();
        transcript = conversations.StartNew(transcript);
        ShowConversation();
    }

    private void ResumeConversation(ChatableArchivedConversation earlier)
    {
        LeaveConversation();
        transcript = conversations.Resume(earlier, transcript);
        ShowConversation();
    }

    /// <summary>Whatever still runs or waits belongs to the conversation being left.</summary>
    private void LeaveConversation()
    {
        waiting.Clear();
        goalActive = false;
        activeTurnHandoff = null;
        ForgetCompletions();
        CancelContextCompaction();
        CancelTurn();
        streamThrottle.Stop();
        streamingMessage = null;
        streamingMarkdownView = null;
        streamingActivityText = null;
    }

    private void ShowConversation()
    {
        RefreshHeaderControls();
        RenderTranscript();
        queueSave();
    }

    private void ShowHistoryMenu() => Ui.Menu(moreButton, [.. HistoryItems()]);

    private MenuItem HistoryMenu()
    {
        var menu = Ui.Item("Conversations précédentes", static () => { });
        foreach (var item in HistoryItems())
            menu.Items.Add(item);
        return menu;
    }

    internal IReadOnlyList<MenuItem> HistoryItems()
    {
        var earlier = conversations.Earlier(transcript);
        if (earlier.Count == 0)
            return [new MenuItem { Header = "Aucune conversation précédente", IsEnabled = false }];
        return earlier
            .Select(conversation => Ui.Item(
                // A menu reads one underscore as a shortcut.
                conversation.Title.Replace("_", "__"),
                () => ResumeConversation(conversation),
                gesture: conversation.UpdatedAt.ToLocalTime().ToString("d MMM HH:mm")))
            .ToArray();
    }

    private void ShowHelp()
    {
        var help = new ChatableMessage { Role = ChatableMessageRole.Assistant, Text = CtoCommands.Help() };
        transcript.Messages.Add(help);
        chatableStore.SaveTranscript(workspace.Cto.TabId, transcript);
        if (activeTurn is null)
        {
            RenderTranscript();
            return;
        }
        // The answer being written keeps its view.
        transcriptStack.Children.Add(BuildMessageElement(help));
        transcriptScroll.ScrollToEnd();
    }

    private static Border GoalBadge()
    {
        var row = new StackPanel { Orientation = Orientation.Horizontal };
        row.Children.Add(Ui.StrokeIcon(Icons.Target, 12));
        var name = Ui.Label("Goal", size: 11.5, bold: true);
        name.Margin = new Thickness(5, 0, 0, 0);
        name.SetResourceReference(TextBlock.ForegroundProperty, Ui.KeyAccent);
        row.Children.Add(name);
        var badge = new Border { Child = row, HorizontalAlignment = HorizontalAlignment.Left };
        badge.SetResourceReference(System.Windows.Documents.TextElement.ForegroundProperty, Ui.KeyAccent);
        return badge;
    }
}
