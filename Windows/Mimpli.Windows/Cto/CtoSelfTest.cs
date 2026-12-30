using System.IO;
using System.Text;
using System.Text.Json;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Media;
using Mimpli.Windows.Markdown;
using Mimpli.Windows.Terminal;
using Mimpli.Windows.Voice;
using Termiable.Core.Chatable;
using Termiable.Core.Cto;
using Termiable.Core.Execution;
using Termiable.Core.Voice;
using Termiable.Core.Workspace;

namespace Mimpli.Windows.Cto;

/// <summary>
/// <c>--verify-cto-conversation</c>: talks to CTO through the composer of the real window, on a disposable
/// profile. A stand-in for the <c>codex</c> command answers, so no account or network is involved.
/// </summary>
internal static class CtoSelfTest
{
    private const string Send = "Envoyer (Entrée)";
    private const string Stop = "Arrêter la réponse";

    // Nobody types this one while the test runs.
    private const string TestShortcut = "Ctrl+Alt+Shift+F22";
    private const string Spoken = "Lance les tests du projet.";

    internal static int Run()
    {
        Console.OutputEncoding = new UTF8Encoding(encoderShouldEmitUTF8Identifier: false);
        var root = Directory.CreateTempSubdirectory("termiable-cto-test-");
        try
        {
            var agent = new StandInAgent(Directory.CreateDirectory(Path.Combine(root.FullName, "bin")).FullName);
            var app = new Application { ShutdownMode = ShutdownMode.OnExplicitShutdown };
            Ui.InstallApplicationStyles(app);
            var store = new WorkspaceStore(Path.Combine(root.FullName, "Profile"));
            var project = new ProjectState { Name = "Essai", Location = new ExecutionLocation(HostKind.Local, root.FullName) };
            store.Save(new WorkspaceState
            {
                Cto = new CtoState { AgentKind = ChatableAgentKind.Codex, EnabledProjectIds = [project.Id] },
                Projects = [project, .. CtoCommandsSelfTest.Projects],
                Connections = [.. CtoCommandsSelfTest.Connections],
                Preferences = new Preferences { GlobalDictation = new GlobalDictationPreferences { Shortcut = TestShortcut } }
            });
            var window = new MainWindow(store, StandInVoice.Saying(Spoken), CtoSampleCatalog.Create())
            {
                Width = 1280,
                Height = 800,
                WindowStartupLocation = WindowStartupLocation.Manual,
                Left = -2400,
                Top = -2400,
                ShowInTaskbar = false,
                ShowActivated = false
            };
            try
            {
                window.Show();
                window.SwitchView(WorkspaceViewKind.Cto);
                Until(() => Find<Button>(window, IsNamed(Send)) is not null, "The CTO composer did not open.");

                VerifyTypedMessage(window, agent);
                VerifyDictatedMessage(window, agent);
                VerifyMessageAfterStop(window, agent);
                VerifyGlobalDictation(window, store, agent);
                CtoCommandsSelfTest.Verify(window, store, agent);
                CtoCompletionsSelfTest.Verify(window, store, agent);
                CtoSettingsSelfTest.Verify(window, store, agent);
            }
            finally
            {
                window.Close();
                TerminalSelfTest.PumpWpfRender();
                app.Shutdown();
            }
            Console.WriteLine("CTO conversation (typed, dictated, sent again after a stop, spoken from another application) passed");
            Console.WriteLine("CTO commands (@project, /new, /clear, /history, /plan, /goal, /model, /effort, /terminal, /help) passed");
            Console.WriteLine("CTO reports of finished workers (conclusion, waiting, grouped, failed) passed");
            Console.WriteLine("CTO settings (AGY, Claude, Codex, OpenCode, Pi and back: lists, default model, effort, saved, launched) passed");
            return 0;
        }
        catch (Exception error)
        {
            Console.Error.WriteLine("CtoSelfTest FAILED: " + error);
            return 1;
        }
        finally
        {
            try { root.Delete(recursive: true); } catch (IOException) { } catch (UnauthorizedAccessException) { }
        }
    }

    private static void VerifyTypedMessage(MainWindow window, StandInAgent agent)
    {
        agent.WillAnswer("Première réponse.");
        Composer(window).Text = "Bonjour";
        Click(window, Send);
        ExpectRunning(window);
        ExpectAnswer(window, "Première réponse.");
    }

    internal static void Ask(MainWindow window, string question, string answer)
    {
        Submit(window, question);
        ExpectAnswer(window, answer);
    }

    internal static void Submit(MainWindow window, string question)
    {
        Composer(window).Text = question;
        Click(window, Send);
    }

    /// <summary>Everything under <paramref name="root"/>, shown or not: a flyout closes when the window is not active.</summary>
    internal static IEnumerable<T> Parts<T>(DependencyObject root) where T : DependencyObject
    {
        foreach (var child in LogicalTreeHelper.GetChildren(root).OfType<DependencyObject>())
        {
            if (child is T match) yield return match;
            foreach (var part in Parts<T>(child)) yield return part;
        }
    }

    private static void VerifyDictatedMessage(MainWindow window, StandInAgent agent)
    {
        agent.WillAnswer("Deuxième réponse.");
        window.PreviewDictatedText("Où en sont les tests ?");
        Click(window, Send);
        ExpectRunning(window);
        ExpectAnswer(window, "Deuxième réponse.");
        if (!Answers(window).Contains("Première réponse."))
            throw new InvalidOperationException("The first answer left the conversation.");
    }

    private static void VerifyMessageAfterStop(MainWindow window, StandInAgent agent)
    {
        agent.WillAnswer("Jamais lue.");
        Composer(window).Text = "Arrête-toi";
        Click(window, Send);
        PumpFor(TimeSpan.FromMilliseconds(500));
        Click(window, Stop);

        // At once: the stopped turn reports its end while this one runs.
        agent.WillAnswer("Troisième réponse.");
        Composer(window).Text = "Reprends";
        Click(window, Send);
        PumpFor(TimeSpan.FromMilliseconds(700));
        ExpectRunning(window);
        ExpectAnswer(window, "Troisième réponse.");
        if (Answers(window).Contains("Jamais lue."))
            throw new InvalidOperationException("The stopped turn answered.");
    }

    private static void VerifyGlobalDictation(MainWindow window, WorkspaceStore store, StandInAgent agent)
    {
        var global = window.PreviewGlobalDictation;
        if (global.IsTaken)
            throw new InvalidOperationException("Windows refused the test shortcut.");
        var before = Asked(store).Length;

        // From another page: the message leaves although the CTO page is not shown.
        window.SwitchView(WorkspaceViewKind.Settings);
        agent.WillAnswer("Quatrième réponse.");
        Speak(global);
        Until(() => Asked(store).Length == before + 1, "The dictated message did not reach CTO.");
        if (Asked(store)[^1] != Spoken)
            throw new InvalidOperationException($"CTO received « {Asked(store)[^1]} ».");

        // While CTO answers: the next one waits its turn.
        Speak(global);
        window.SwitchView(WorkspaceViewKind.Cto);
        PumpFor(TimeSpan.FromMilliseconds(300));
        if (Asked(store).Length != before + 1)
            throw new InvalidOperationException("The second message did not wait for the end of the answer.");
        ExpectAnswer(window, "Quatrième réponse.");
        Until(() => Asked(store).Length == before + 2, "The waiting message was lost.");
        Until(() => Answers(window).Count(static answer => answer == "Quatrième réponse.") == 2, "The waiting message got no answer.");

        // Escape gives up without sending anything.
        global.Hotkeys.SimulatePress(GlobalDictation.ShortcutId);
        Until(() => global.Phase == DictationPhase.Recording, "The dictation to cancel did not start.");
        global.Hotkeys.SimulatePress(GlobalDictation.EscapeId);
        Until(() => global.Phase == DictationPhase.Idle && !global.Overlay.IsVisible, "Escape did not end the dictation.");
        PumpFor(TimeSpan.FromMilliseconds(500));
        if (Asked(store).Length != before + 2)
            throw new InvalidOperationException("A cancelled dictation was sent.");

        // Over SSH there is no desktop, and Windows does not register shortcuts.
        if (Environment.UserInteractive)
            VerifyTakenShortcut(global);
        else
            Console.WriteLine("Shortcut conflict check skipped: no interactive desktop");
    }

    private static void VerifyTakenShortcut(GlobalDictation global)
    {
        const string shortcut = "Ctrl+Alt+Shift+F23";
        using var other = new HotkeyWindow();
        if (!other.Register(1, GlobalShortcut.Parse(shortcut)!.Value, static () => { }))
            throw new InvalidOperationException("Windows refused the second test shortcut.");
        global.Apply(new GlobalDictationPreferences { Shortcut = shortcut });
        if (!global.IsTaken)
            throw new InvalidOperationException("A shortcut owned by another window was not reported.");
        global.Apply(new GlobalDictationPreferences { Shortcut = shortcut, Enabled = false });
        if (global.IsTaken)
            throw new InvalidOperationException("A disabled shortcut was reported as taken.");
    }

    private static void Speak(GlobalDictation global)
    {
        global.Hotkeys.SimulatePress(GlobalDictation.ShortcutId);
        Until(() => global.Phase == DictationPhase.Recording && global.Overlay.IsVisible, "The shortcut did not start a dictation.");
        global.Hotkeys.SimulatePress(GlobalDictation.ShortcutId);
        Until(() => global.Phase == DictationPhase.Idle, "The second press did not end the dictation.");
    }

    /// <summary>What CTO was asked, as saved on disk.</summary>
    internal static string[] Asked(WorkspaceStore store) => Said(store, ChatableMessageRole.User);

    internal static string[] Said(WorkspaceStore store, ChatableMessageRole role) =>
        Messages(store).Where(message => message.Role == role).Select(static message => message.Text).ToArray();

    internal static ChatableMessage[] Messages(WorkspaceStore store) =>
        [.. new ChatableStore(store.DirectoryPath).LoadTranscript(store.Load().Cto.TabId).Messages];

    private static void ExpectRunning(MainWindow window)
    {
        TerminalSelfTest.PumpWpfRender();
        if (Find<Button>(window, IsNamed(Stop)) is null)
            throw new InvalidOperationException("The running turn has no stop button.");
        if (Find<TextBlock>(window, static text => text.Text == "Réflexion…") is null)
            throw new InvalidOperationException("The running turn is not shown in the conversation.");
    }

    internal static void ExpectAnswer(MainWindow window, string answer)
    {
        Until(() => Answers(window).Contains(answer), $"CTO did not show « {answer} ».");
        Until(() => Find<Button>(window, IsNamed(Send)) is not null, "The composer did not become available again.");
    }

    internal static bool Shows(MainWindow window, string text) => Find<TextBlock>(window, block => block.Text == text) is not null;

    internal static TextBox Composer(MainWindow window) =>
        Find<TextBox>(window, static box => box.AcceptsReturn) ?? throw new InvalidOperationException("The composer is missing.");

    internal static string[] Answers(MainWindow window) =>
        All<MarkdownView>(window).Select(static view => view.MarkdownText).ToArray();

    private static void Click(MainWindow window, string name)
    {
        var button = Find<Button>(window, IsNamed(name)) ?? throw new InvalidOperationException($"The button « {name} » is missing.");
        if (!button.IsEnabled)
            throw new InvalidOperationException($"The button « {name} » is disabled.");
        button.RaiseEvent(new RoutedEventArgs(ButtonBase.ClickEvent));
    }

    private static Func<Button, bool> IsNamed(string name) => button => AutomationProperties.GetName(button) == name;

    private static T? Find<T>(DependencyObject root, Func<T, bool> matches) where T : UIElement =>
        All<T>(root).FirstOrDefault(matches);

    internal static IEnumerable<T> All<T>(DependencyObject root) where T : UIElement
    {
        if (root is T { IsVisible: true } match)
            yield return match;
        for (var i = 0; i < VisualTreeHelper.GetChildrenCount(root); i++)
        {
            foreach (var element in All<T>(VisualTreeHelper.GetChild(root, i)))
                yield return element;
        }
    }

    internal static void Until(Func<bool> reached, string failure)
    {
        var deadline = DateTime.UtcNow + TimeSpan.FromSeconds(15);
        while (!reached())
        {
            if (DateTime.UtcNow > deadline)
                throw new TimeoutException(failure);
            PumpFor(TimeSpan.FromMilliseconds(50));
        }
    }

    internal static void PumpFor(TimeSpan duration)
    {
        var deadline = DateTime.UtcNow + duration;
        do
        {
            TerminalSelfTest.PumpWpfRender();
            Thread.Sleep(20);
        } while (DateTime.UtcNow < deadline);
    }

    /// <summary>
    /// The three agent commands, first on the PATH of this process. Each notes how it was started;
    /// <c>codex</c> also answers, after two seconds.
    /// </summary>
    internal sealed class StandInAgent
    {
        private readonly string folder;
        private readonly string reply;

        internal StandInAgent(string folder)
        {
            this.folder = folder;
            reply = Path.Combine(folder, "reply.jsonl");
            foreach (var kind in new[] { ChatableAgentKind.Agy, ChatableAgentKind.Claude, ChatableAgentKind.OpenCode, ChatableAgentKind.Pi })
            {
                File.WriteAllText(Path.Combine(folder, kind.ToWireName() + ".cmd"),
                    $"@echo off\r\n>\"%~dp0{kind.ToWireName()}.args\" echo(%*\r\n", Encoding.ASCII);
            }
            // It keeps the answer chosen when it starts, whatever the next turn is told to say.
            File.WriteAllText(Path.Combine(folder, "codex.cmd"), """
                @echo off
                >"%~dp0codex.args" echo(%*
                "%SystemRoot%\System32\findstr.exe" /c:"resume stand-in --cd" "%~dp0codex.args" >nul && exit /b
                set "MINE=%~dp0reply-%RANDOM%%RANDOM%.jsonl"
                copy /y "%~dp0reply.jsonl" "%MINE%" >nul
                "%SystemRoot%\System32\findstr.exe" "^" >"%~dp0codex.prompt"
                "%SystemRoot%\System32\ping.exe" -n 3 127.0.0.1 >nul
                type "%MINE%"
                """.ReplaceLineEndings("\r\n") + "\r\n", Encoding.ASCII);
            Environment.SetEnvironmentVariable("PATH", folder + Path.PathSeparator + Environment.GetEnvironmentVariable("PATH"));
        }

        internal void Forget(ChatableAgentKind kind) => File.Delete(ArgumentsOf(kind));

        /// <summary>The arguments this agent was last started with.</summary>
        internal string Command(ChatableAgentKind kind)
        {
            var text = "";
            Until(() =>
            {
                try { text = File.Exists(ArgumentsOf(kind)) ? File.ReadAllText(ArgumentsOf(kind)) : ""; }
                catch (IOException) { }
                return text.Contains('\n');
            }, $"{kind} was not started.");
            return text;
        }

        /// <summary>What <c>codex</c> was last asked, once it holds <paramref name="text"/>.</summary>
        internal string Prompt(string text)
        {
            var prompt = "";
            Until(() =>
            {
                try { prompt = File.ReadAllText(Path.Combine(folder, "codex.prompt")); }
                catch (IOException) { }
                return prompt.Contains(text, StringComparison.Ordinal);
            }, $"codex was not asked « {text} ».");
            return prompt;
        }

        private string ArgumentsOf(ChatableAgentKind kind) => Path.Combine(folder, kind.ToWireName() + ".args");

        /// <summary>The messages of its next turns: the last one is its conclusion.</summary>
        internal void WillAnswer(params string[] texts) => File.WriteAllLines(reply,
        [
            """{"type":"thread.started","thread_id":"stand-in"}""",
            .. texts.Select(static text => JsonSerializer.Serialize(new { type = "item.completed", item = new { type = "agent_message", text } })),
            """{"type":"turn.completed"}"""
        ]);

        internal void WillFail(string message) =>
            File.WriteAllLines(reply, [JsonSerializer.Serialize(new { type = "turn.failed", error = new { message } })]);
    }
}
