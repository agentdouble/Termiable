using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using Termiable.Core.Chatable;
using Termiable.Core.Cto;
using Termiable.Core.Execution;
using Termiable.Core.Workspace;

namespace Mimpli.Windows.Cto;

/// <summary>
/// The part of <c>--verify-cto-conversation</c> that types <c>@</c> and <c>/</c> in the composer:
/// suggestions, keys, click, then what each command really does.
/// </summary>
internal static class CtoCommandsSelfTest
{
    private static readonly SshConnection Machine = new(Guid.NewGuid(), "atelier", "192.0.2.10", "dev", 22, "", "/srv", RemoteHostPlatform.Posix);

    /// <summary>Not enabled for CTO at first: with a single project, its workers need no target.</summary>
    private static readonly ProjectState Remote = new()
    {
        Name = "Écran", Location = new ExecutionLocation(HostKind.Ssh, "/srv/ecran", ConnectionId: Machine.Id)
    };

    private static readonly ProjectState Spaced = new() { Name = "Site web", Location = ExecutionLocation.Home };

    internal static IReadOnlyList<ProjectState> Projects => [Remote, Spaced];
    internal static IReadOnlyList<SshConnection> Connections => [Machine];

    internal static void Verify(MainWindow window, WorkspaceStore store, CtoSelfTest.StandInAgent agent)
    {
        VerifyMentions(window);
        VerifyCommandMenu(window);
        VerifyConversations(window, store, agent);
        VerifyGoal(window, store, agent);
        VerifySettings(window);
        VerifyTerminal(window, agent);
    }

    private static void VerifyMentions(MainWindow window)
    {
        Type(window, "@");
        Expect(window, "Essai");
        // The open menu follows the projects of CTO.
        window.PreviewCtoProject(Remote, enabled: true);
        window.PreviewCtoProject(Spaced, enabled: true);
        Expect(window, "Essai", "Écran, atelier", "Site web");

        Press(window, Key.Down);
        ExpectSelected(window, "Écran, atelier");
        Press(window, Key.Up);
        Press(window, Key.Up);
        ExpectSelected(window, "Site web");
        Press(window, Key.Enter);
        ExpectText(window, "@\"Site web\" ");
        Expect(window);

        Type(window, "Compare (@ECR");
        Expect(window, "Écran, atelier");
        Press(window, Key.Tab);
        ExpectText(window, "Compare (@Écran ");

        Type(window, "Vérifie @es puis lance les tests", caret: 11);
        Expect(window, "Essai");
        Rows(window).Single().RaiseEvent(new MouseButtonEventArgs(Mouse.PrimaryDevice, Environment.TickCount, MouseButton.Left)
        {
            RoutedEvent = UIElement.PreviewMouseLeftButtonDownEvent
        });
        ExpectText(window, "Vérifie @Essai puis lance les tests");
        Expect(window);

        Type(window, "Analyse @es");
        Press(window, Key.Escape);
        ExpectText(window, "Analyse @es");
        Expect(window);
        // Closed for this word only.
        TypeMore(window, "s");
        Expect(window);
        TypeMore(window, " et @");
        Expect(window, "Essai", "Écran, atelier", "Site web");

        foreach (var other in new[] { "dev@es", "@@", "@inconnu" })
        {
            Type(window, other);
            Expect(window);
        }
        window.PreviewCtoProject(Remote, enabled: false);
        window.PreviewCtoProject(Spaced, enabled: false);
        Type(window, "");
    }

    private static void VerifyCommandMenu(MainWindow window)
    {
        Type(window, "/");
        Expect(window, CtoCommands.BuiltIn.Select(static command => $"{command.Command}, {command.Subtitle}").ToArray());
        Type(window, "/go");
        Press(window, Key.Enter);
        ExpectText(window, "/goal ");
        Type(window, "Corrige le bug /pla");
        Press(window, Key.Tab);
        ExpectText(window, "/plan Corrige le bug");
        Expect(window);
        Type(window, "Regarde /etc");
        Expect(window);
        Type(window, "");
    }

    private static void VerifyConversations(MainWindow window, WorkspaceStore store, CtoSelfTest.StandInAgent agent)
    {
        var before = CtoSelfTest.Asked(store);

        Type(window, "/hel");
        Press(window, Key.Enter);
        ExpectText(window, "");
        Until(() => CtoSelfTest.Answers(window).Contains(CtoCommands.Help()), "/help did not show the commands.");

        Type(window, "/new");
        Press(window, Key.Enter);
        ExpectText(window, "");
        Until(() => CtoSelfTest.Answers(window).Length == 0 && CtoSelfTest.Asked(store).Length == 0, "/new did not start a conversation.");
        Until(() => store.Load().Cto.ConversationIds.Count == 0, "/new kept the conversation of the agent.");

        agent.WillAnswer("Autre conversation.");
        CtoSelfTest.Ask(window, "Un autre sujet", "Autre conversation.");
        ExpectPrompt(agent.Prompt("Un autre sujet"), contains: "Tu es le CTO orchestrateur");

        // Typed whole and sent, with the menu closed.
        Type(window, "/clear");
        Press(window, Key.Escape);
        Press(window, Key.Enter);
        Until(() => CtoSelfTest.Asked(store).Length == 0, "/clear did not start a conversation.");

        var earlier = window.PreviewCtoHistory();
        if (earlier.Count != 2 || (string)earlier[0].Header != "Un autre sujet")
            throw new InvalidOperationException($"/history lists {string.Join(" | ", earlier.Select(static item => item.Header))}.");
        earlier[1].RaiseEvent(new RoutedEventArgs(MenuItem.ClickEvent));
        Until(() => CtoSelfTest.Asked(store).SequenceEqual(before), "/history did not bring the conversation back.");

        // The agent goes on with the conversation it knows.
        agent.WillAnswer("Je m’en souviens.");
        CtoSelfTest.Ask(window, "/plan la suite", "Je m’en souviens.");
        ExpectPrompt(
            agent.Prompt("Propose un plan détaillé étape par étape avant d’implémenter : la suite"),
            contains: "[Réponse courte]", without: "Tu es le CTO orchestrateur");
        if (!agent.Command(ChatableAgentKind.Codex).Contains("stand-in", StringComparison.Ordinal))
            throw new InvalidOperationException("The agent did not resume its conversation.");
        if (CtoSelfTest.Asked(store)[^1] != "/plan la suite")
            throw new InvalidOperationException("The conversation did not keep the message as written.");
    }

    private static void VerifyGoal(MainWindow window, WorkspaceStore store, CtoSelfTest.StandInAgent agent)
    {
        const string goal = "Rends les tests verts";
        agent.WillAnswer("Objectif compris.");
        CtoSelfTest.Ask(window, "/goal " + goal, "Objectif compris.");
        ExpectPrompt(agent.Prompt(goal), contains: "1. Critères de validation", without: "/goal");
        if (!CtoSelfTest.Shows(window, "Goal") || !CtoSelfTest.Shows(window, goal))
            throw new InvalidOperationException("The message does not show its Goal badge.");

        // A finished worker wakes CTO, which checks its criteria.
        agent.WillAnswer("Rapport du worker.");
        _ = window.PreviewSpawnWorker("Lance la suite de tests");
        agent.Prompt("Lance la suite de tests");
        agent.WillAnswer("Critères vérifiés.");
        Until(() => CtoSelfTest.Answers(window).Contains("Critères vérifiés."), "The goal did not go on after its worker.");
        ExpectPrompt(agent.Prompt("Rapport du worker."), contains: "Évalue chaque critère de validation");

        // The next ordinary message ends it.
        agent.WillAnswer("Sans objectif.");
        CtoSelfTest.Ask(window, "Merci", "Sans objectif.");
        ExpectPrompt(agent.Prompt("Merci"), without: "[Mode Goal actif]");
    }

    private static void VerifySettings(MainWindow window)
    {
        foreach (var command in new[] { "/model", "/effort" })
        {
            var opened = window.PreviewCtoSettingsOpened;
            Type(window, command);
            Press(window, Key.Enter);
            ExpectText(window, "");
            if (window.PreviewCtoSettingsOpened != opened + 1)
                throw new InvalidOperationException($"{command} did not open the settings of CTO.");
        }
    }

    private static void VerifyTerminal(MainWindow window, CtoSelfTest.StandInAgent agent)
    {
        agent.Forget(ChatableAgentKind.Codex);
        Type(window, "/terminal");
        Press(window, Key.Enter);
        var command = agent.Command(ChatableAgentKind.Codex);
        if (!command.StartsWith("resume", StringComparison.Ordinal) || !command.Contains("stand-in", StringComparison.Ordinal))
            throw new InvalidOperationException($"/terminal started « codex {command.Trim()} ».");
        window.SwitchView(WorkspaceViewKind.Cto);
        Until(() => CtoSelfTest.Shows(window, "Merci"), "The CTO page did not come back.");
    }

    // -- The composer --------------------------------------------------------------------------

    private static void Type(MainWindow window, string text, int? caret = null)
    {
        var composer = CtoSelfTest.Composer(window);
        composer.Text = text;
        composer.CaretIndex = caret ?? text.Length;
    }

    private static void TypeMore(MainWindow window, string text)
    {
        var composer = CtoSelfTest.Composer(window);
        composer.AppendText(text);
        composer.CaretIndex = composer.Text.Length;
    }

    private static void Press(MainWindow window, Key key)
    {
        var composer = CtoSelfTest.Composer(window);
        composer.RaiseEvent(new KeyEventArgs(Keyboard.PrimaryDevice, PresentationSource.FromVisual(composer)!, Environment.TickCount, key)
        {
            RoutedEvent = Keyboard.PreviewKeyDownEvent
        });
    }

    private static ListBoxItem[] Rows(MainWindow window)
    {
        Terminal.TerminalSelfTest.PumpWpfRender();
        return CtoSelfTest.All<ListBoxItem>(window).ToArray();
    }

    private static string NameOf(ListBoxItem row) => System.Windows.Automation.AutomationProperties.GetName(row);

    private static void Expect(MainWindow window, params string[] suggestions)
    {
        var shown = Rows(window).Select(NameOf).ToArray();
        if (!shown.SequenceEqual(suggestions))
            throw new InvalidOperationException(
                $"« {CtoSelfTest.Composer(window).Text} » proposes [{string.Join(" | ", shown)}] instead of [{string.Join(" | ", suggestions)}].");
    }

    private static void ExpectSelected(MainWindow window, string suggestion)
    {
        if (Rows(window).SingleOrDefault(static row => row.IsSelected) is not { } row || NameOf(row) != suggestion)
            throw new InvalidOperationException($"« {suggestion} » is not selected.");
    }

    private static void ExpectText(MainWindow window, string text)
    {
        if (CtoSelfTest.Composer(window).Text is var shown && shown != text)
            throw new InvalidOperationException($"The composer holds « {shown} » instead of « {text} ».");
    }

    private static void ExpectPrompt(string prompt, string? contains = null, string? without = null)
    {
        if (contains is not null && !prompt.Contains(contains, StringComparison.Ordinal))
            throw new InvalidOperationException($"The agent was not told « {contains} »:\n{prompt}");
        if (without is not null && prompt.Contains(without, StringComparison.Ordinal))
            throw new InvalidOperationException($"The agent was told « {without} »:\n{prompt}");
    }

    private static void Until(Func<bool> reached, string failure) => CtoSelfTest.Until(reached, failure);
}
