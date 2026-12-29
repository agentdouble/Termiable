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
using Termiable.Core.Chatable;
using Termiable.Core.Cto;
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
            store.Save(new WorkspaceState { Cto = new CtoState { AgentKind = ChatableAgentKind.Codex } });
            var window = new MainWindow(store)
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
            }
            finally
            {
                window.Close();
                TerminalSelfTest.PumpWpfRender();
                app.Shutdown();
            }
            Console.WriteLine("CTO conversation (typed, dictated, sent again after a stop) passed");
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

    private static void ExpectRunning(MainWindow window)
    {
        TerminalSelfTest.PumpWpfRender();
        if (Find<Button>(window, IsNamed(Stop)) is null)
            throw new InvalidOperationException("The running turn has no stop button.");
        if (Find<TextBlock>(window, static text => text.Text == "Réflexion…") is null)
            throw new InvalidOperationException("The running turn is not shown in the conversation.");
    }

    private static void ExpectAnswer(MainWindow window, string answer)
    {
        Until(() => Answers(window).Contains(answer), $"CTO did not show « {answer} ».");
        Until(() => Find<Button>(window, IsNamed(Send)) is not null, "The composer did not become available again.");
    }

    private static TextBox Composer(MainWindow window) =>
        Find<TextBox>(window, static box => box.AcceptsReturn) ?? throw new InvalidOperationException("The composer is missing.");

    private static string[] Answers(MainWindow window) =>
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

    private static IEnumerable<T> All<T>(DependencyObject root) where T : UIElement
    {
        if (root is T { IsVisible: true } match)
            yield return match;
        for (var i = 0; i < VisualTreeHelper.GetChildrenCount(root); i++)
        {
            foreach (var element in All<T>(VisualTreeHelper.GetChild(root, i)))
                yield return element;
        }
    }

    private static void Until(Func<bool> reached, string failure)
    {
        var deadline = DateTime.UtcNow + TimeSpan.FromSeconds(15);
        while (!reached())
        {
            if (DateTime.UtcNow > deadline)
                throw new TimeoutException(failure);
            PumpFor(TimeSpan.FromMilliseconds(50));
        }
    }

    private static void PumpFor(TimeSpan duration)
    {
        var deadline = DateTime.UtcNow + duration;
        do
        {
            TerminalSelfTest.PumpWpfRender();
            Thread.Sleep(20);
        } while (DateTime.UtcNow < deadline);
    }

    /// <summary>A <c>codex</c> command, first on the PATH of this process, that answers after two seconds.</summary>
    private sealed class StandInAgent
    {
        private readonly string reply;

        internal StandInAgent(string folder)
        {
            reply = Path.Combine(folder, "reply.jsonl");
            // It keeps the answer chosen when it starts, whatever the next turn is told to say.
            File.WriteAllText(Path.Combine(folder, "codex.cmd"), """
                @echo off
                set "MINE=%~dp0reply-%RANDOM%%RANDOM%.jsonl"
                copy /y "%~dp0reply.jsonl" "%MINE%" >nul
                "%SystemRoot%\System32\ping.exe" -n 3 127.0.0.1 >nul
                type "%MINE%"
                """.ReplaceLineEndings("\r\n") + "\r\n", Encoding.ASCII);
            Environment.SetEnvironmentVariable("PATH", folder + Path.PathSeparator + Environment.GetEnvironmentVariable("PATH"));
        }

        internal void WillAnswer(string text) => File.WriteAllLines(reply,
        [
            """{"type":"thread.started","thread_id":"stand-in"}""",
            JsonSerializer.Serialize(new { type = "item.completed", item = new { type = "agent_message", text } }),
            """{"type":"turn.completed"}"""
        ]);
    }
}
