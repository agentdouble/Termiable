using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using Termiable.Core.Chatable;
using Termiable.Core.Cto;
using Termiable.Core.Workspace;
using static Termiable.Core.Chatable.ChatableAgentKind;

namespace Mimpli.Windows.Cto;

/// <summary>
/// Goes through every agent and back to AGY in the CTO settings of the real window: the lists, the default model and the
/// effort must follow at once, be saved, and reach the command that starts the agent.
/// </summary>
internal static class CtoSettingsSelfTest
{
    private static readonly ChatableAgentKind[] Tour = [Agy, Claude, Codex, OpenCode, Pi, Agy];

    internal static void Verify(MainWindow window, WorkspaceStore store, CtoSelfTest.StandInAgent agent)
    {
        var settings = new Settings(window.PreviewCtoSettings());
        VerifyAgentMenu(window, store);
        VerifyOrchestrator(window, store, agent, settings);
        VerifyFixedWorkers(window, store, agent, settings);
        VerifyLevels(window, store, agent, settings);
    }

    /// <summary>The menu of the page itself: the same agents, named with the place they run in, and saved at once.</summary>
    private static void VerifyAgentMenu(MainWindow window, WorkspaceStore store)
    {
        var titles = window.PreviewCtoAgentItems().Select(static item => (string)item.Header).ToArray();
        if (!titles.SequenceEqual(["AGY", "Claude", "Codex", "OpenCode (WSL · Ubuntu)", "Pi"]))
            throw new InvalidOperationException($"The agent menu offers: {string.Join(", ", titles)}.");
        foreach (var kind in Tour)
        {
            window.PreviewCtoAgentItems()[CtoAgentChoices.Agents.ToList().IndexOf(kind)]
                .RaiseEvent(new RoutedEventArgs(MenuItem.ClickEvent));
            if (window.PreviewCtoAgentItems().Single(static item => item.IsChecked).Header is not string shown ||
                !shown.StartsWith(kind.DisplayTitle(), StringComparison.Ordinal))
                throw new InvalidOperationException($"{kind} is not checked in the agent menu.");
            CtoSelfTest.Until(() => store.Load().Cto.AgentKind == kind, $"{kind} was not saved from the agent menu.");
        }
    }

    private static void VerifyOrchestrator(MainWindow window, WorkspaceStore store, CtoSelfTest.StandInAgent agent, Settings settings)
    {
        foreach (var kind in Tour)
        {
            settings.Pick(kind, workers: false);
            var model = settings.Box("Modèle de l’orchestrateur");
            ExpectModelsOf(kind, model);
            CtoSelfTest.Until(() => store.Load().Cto.AgentKind == kind, $"{kind} was not saved for CTO.");
        }

        settings.Pick(Codex, workers: false);
        settings.Choose("Modèle de l’orchestrateur", "gpt-6.3-astra");
        settings.Choose("Effort de l’orchestrateur", "ultra");
        agent.WillAnswer("Réponse avec le modèle choisi.");
        CtoSelfTest.Ask(window, "Quel modèle ?", "Réponse avec le modèle choisi.");
        Expect(agent.Command(Codex), "-m gpt-6.3-astra", "model_reasoning_effort=\\\"ultra\\\"");

        // This model stops at « max »: the effort goes back to the default one instead of failing the launch.
        settings.Choose("Modèle de l’orchestrateur", "gpt-6-luna");
        if (settings.Box("Effort de l’orchestrateur").Value is not null)
            throw new InvalidOperationException("The refused effort is still selected.");
        CtoSelfTest.Until(() => store.Load().Cto is var cto && cto.GetModelOverride(Codex) == "gpt-6-luna" && cto.GetEffortOverride(Codex) is null,
            "The model of CTO was not saved.");
    }

    private static void VerifyFixedWorkers(MainWindow window, WorkspaceStore store, CtoSelfTest.StandInAgent agent, Settings settings)
    {
        var choices = new Dictionary<ChatableAgentKind, (string Model, string? Effort, string[] Command)>
        {
            [Agy] = ("gemini-4-carbon-high", null, ["--model gemini-4-carbon-high"]),
            [Claude] = ("opus", "max", ["--model opus", "--effort max"]),
            [Codex] = ("gpt-6.3-astra", "xhigh", ["-m gpt-6.3-astra", "model_reasoning_effort=\\\"xhigh\\\""]),
            [OpenCode] = ("openai/gpt-6.2-sol", "high", ["run --format json --auto", "--model openai/gpt-6.2-sol#high"]),
            [Pi] = ("openai/gpt-6-luna", "minimal", ["--mode json -p", "--model openai/gpt-6-luna", "--thinking minimal"])
        };
        var chosen = new HashSet<ChatableAgentKind>();
        foreach (var kind in Tour)
        {
            settings.Pick(kind, workers: true);
            var model = settings.Box("Modèle des workers");
            ExpectModelsOf(kind, model);
            var (id, effort, command) = choices[kind];
            // Coming back to an agent finds its own model again.
            if (model.Value != (chosen.Contains(kind) ? id : null))
                throw new InvalidOperationException($"{kind} came with the model « {model.Value} ».");
            if (chosen.Add(kind))
            {
                settings.Choose("Modèle des workers", id);
                if (effort is not null) settings.Choose("Effort des workers", effort);
                else if (settings.IsShown("Effort des workers")) throw new InvalidOperationException("AGY carries the effort in its model.");
            }
            Expect(Launch(window, store, agent, kind), command);
            CtoSelfTest.Until(() => store.Load().Cto.WorkerSettings is var saved && saved.Agent == kind && saved.GetModel(kind) == id,
                $"The model of the {kind} workers was not saved.");
        }
    }

    private static void VerifyLevels(MainWindow window, WorkspaceStore store, CtoSelfTest.StandInAgent agent, Settings settings)
    {
        settings.Dynamic.IsChecked = true;
        foreach (var kind in Tour)
        {
            settings.Choose("Agent, niveau Standard", kind.ToWireName());
            var expected = CtoWorkerSettings.Preferred(kind, CtoTaskComplexity.Standard);
            var model = settings.Box("Modèle, niveau Standard");
            ExpectModelsOf(kind, model);
            if (model.Value != expected.Model)
                throw new InvalidOperationException($"The Standard level of {kind} came with « {model.Value} ».");
            if (kind != Agy && settings.Box("Effort, niveau Standard").Value != expected.Effort)
                throw new InvalidOperationException($"The Standard level of {kind} came with another effort.");
            // CTO asks for nothing: the Standard level applies.
            Expect(Launch(window, store, agent, kind), kind switch
            {
                OpenCode => "run --format json --auto",
                Pi => $"--thinking {expected.Effort}",
                Codex => $"-m {expected.Model}",
                _ => $"--model {expected.Model}"
            });
            CtoSelfTest.Until(() => store.Load().Cto.WorkerSettings is var saved && saved.IsDynamic &&
                                    saved.ResolveProfiles(Codex, CtoSampleCatalog.Snapshots)[1] is var level && level.Agent == kind && level.Model == expected.Model,
                $"The Standard level of {kind} was not saved.");
        }
    }

    private static string Launch(MainWindow window, WorkspaceStore store, CtoSelfTest.StandInAgent agent, ChatableAgentKind kind)
    {
        agent.Forget(kind);
        var reports = CtoCompletionsSelfTest.Reports(store);
        var spawn = window.PreviewSpawnWorker("Vérifie le modèle");
        CtoSelfTest.Until(() => spawn.IsCompleted, "The worker did not start.");
        spawn.GetAwaiter().GetResult();
        var command = agent.Command(kind);
        // CTO starts an agent too once the worker is done.
        CtoCompletionsSelfTest.UntilReported(store, reports);
        return command;
    }

    private static void ExpectModelsOf(ChatableAgentKind kind, ChoiceBox model)
    {
        var prefixes = kind switch
        {
            Agy => new[] { "gemini-", "claude-opus-5-5-" },
            Claude => ["opus", "sonnet", "haiku", "fable", "claude-"],
            OpenCode => ["opencode/", "anthropic/", "openai/"],
            Pi => ["anthropic/", "openai/"],
            _ => ["gpt-"]
        };
        var offered = model.Choices.Select(static choice => choice.Value).OfType<string>()
            .Where(static id => id != ClaudeModelCatalog.CustomModelValue).ToArray();
        if (offered.Length < 2 || !offered.All(id => prefixes.Any(prefix => id.StartsWith(prefix, StringComparison.Ordinal))))
            throw new InvalidOperationException($"{kind} offers: {string.Join(", ", offered)}.");
        if (model.IsEditable || model.SelectedItem is null)
            throw new InvalidOperationException($"The model of {kind} is not a closed list with a selection.");
    }

    private static void Expect(string command, params string[] parts)
    {
        foreach (var part in parts)
        {
            if (!command.Contains(part, StringComparison.Ordinal))
                throw new InvalidOperationException($"« {part} » is missing from the command: {command}");
        }
    }

    /// <summary>The settings as a user sees them: named menus and segments.</summary>
    internal sealed class Settings(FrameworkElement view)
    {
        internal CheckBox Dynamic => CtoSelfTest.Parts<CheckBox>(view).Single();

        internal ChoiceBox Box(string name) =>
            CtoSelfTest.Parts<ChoiceBox>(view).Single(box => AutomationProperties.GetName(box) == name);

        internal bool IsShown(string name)
        {
            for (DependencyObject? part = Box(name); part is not null && part != view; part = LogicalTreeHelper.GetParent(part))
            {
                if (part is UIElement { Visibility: not Visibility.Visible }) return false;
            }
            return true;
        }

        internal void Choose(string name, string value)
        {
            var box = Box(name);
            box.SelectedItem = box.Choices.FirstOrDefault(choice => choice.Value == value)
                               ?? throw new InvalidOperationException($"« {name} » does not offer « {value} ».");
        }

        internal void Pick(ChatableAgentKind agent, bool workers) =>
            Choose(workers ? "Agent des workers" : "Agent de l’orchestrateur", agent.ToWireName());
    }
}
