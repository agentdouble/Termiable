using System.IO;
using System.Windows;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using Mimpli.Windows.Cto;
using Mimpli.Windows.Terminal;
using Mimpli.Windows.Voice;
using Termiable.Core.Chatable;
using Termiable.Core.Cto;
using Termiable.Core.Execution;
using Termiable.Core.Identity;
using Termiable.Core.Voice;
using Termiable.Core.Workspace;

namespace Mimpli.Windows;

/// <summary>
/// <c>--capture-preview &lt;folder&gt;</c>: opens the real window on a disposable profile and saves
/// its main views, in the night and day themes.
/// </summary>
internal static class WindowPreviews
{
    private const int PreviewWidth = 1280;
    private const int PreviewHeight = 800;
    private const string Distribution = "Ubuntu-24.04";
    private const string RunningWorker = "Pont terminal WSL";

    private static readonly Guid Server = Guid.NewGuid();
    private static readonly Guid LocalSession = Guid.NewGuid();

    internal static int Capture(string outputDirectory)
    {
        var profile = Directory.CreateTempSubdirectory("termiable-win-preview-");
        try
        {
            Directory.CreateDirectory(outputDirectory);
            var app = new Application { ShutdownMode = ShutdownMode.OnExplicitShutdown };
            Ui.InstallApplicationStyles(app);

            var data = Path.Combine(profile.FullName, "Profile");
            var store = new WorkspaceStore(data);
            var workspace = SampleWorkspace(SampleProject(profile.FullName));
            store.Save(workspace);

            var window = new MainWindow(store, agentCatalog: CtoSampleCatalog.Create())
            {
                Width = PreviewWidth,
                Height = PreviewHeight,
                WindowStartupLocation = WindowStartupLocation.Manual,
                Left = -2400,
                Top = -2400,
                ShowInTaskbar = false,
                ShowActivated = false
            };

            try
            {
                window.Show();
                PumpFor(TimeSpan.FromSeconds(3));
                LayOut(window);
                window.PreviewTerminalInput("cls; Get-ChildItem\r");
                PumpFor(TimeSpan.FromSeconds(2));

                foreach (var (mode, suffix) in new[]
                         {
                             (InterfaceAppearanceMode.Night, "night"),
                             (InterfaceAppearanceMode.Day, "day")
                         })
                {
                    void Save(string name)
                    {
                        PumpFor(TimeSpan.FromMilliseconds(200));
                        LayOut(window);
                        PumpFor(TimeSpan.FromMilliseconds(400));
                        SavePng((FrameworkElement)window.Content, Path.Combine(outputDirectory, $"termiable-windows-{name}-{suffix}.png"));
                    }

                    window.PreviewAppearance(mode);
                    window.PreviewMachine(null, null);
                    window.PreviewSession(LocalSession);
                    window.SwitchView(WorkspaceViewKind.Projects);
                    Save("terminals");

                    window.PreviewToggleSidebar();
                    Save("terminals-compact");
                    window.PreviewToggleSidebar();

                    window.PreviewMachine(null, Distribution);
                    Save("wsl");

                    window.PreviewCtoConversation([]);
                    window.PreviewRunningWorker(RunningWorker, "Vérification des chemins Windows et WSL");
                    Save("cto");

                    CaptureCtoSettings(window, name => Path.Combine(outputDirectory, $"termiable-windows-cto-settings-{name}-{suffix}.png"));

                    window.PreviewCtoConversation(SampleConversation());
                    Save("cto-conversation");

                    window.PreviewCtoConversation(FinishedWorkerConversation());
                    Save("cto-finished");
                    window.PreviewCtoConversation(SampleConversation());

                    window.PreviewCtoComposer("Vérifie les tests sur @");
                    Save("cto-projects");
                    window.PreviewCtoComposer("/");
                    Save("cto-commands");
                    window.PreviewCtoComposer("");

                    window.PreviewDictation(DictationPhase.Recording);
                    Save("cto-dictation");
                    window.PreviewDictation(DictationPhase.Transcribing);
                    Save("cto-transcription");
                    window.PreviewDictation(DictationPhase.Idle, "Aucun microphone n’est branché.");
                    Save("cto-no-microphone");
                    window.PreviewDictation(DictationPhase.Idle);

                    window.SwitchView(WorkspaceViewKind.Settings);
                    Save("settings");
                    window.SwitchView(WorkspaceViewKind.Settings, MainWindow.DictationSettingsIndex);
                    Save("settings-dictation");

                    var overlay = window.PreviewGlobalDictation.Overlay;
                    void SaveOverlay(string name)
                    {
                        PumpFor(TimeSpan.FromMilliseconds(400));
                        SavePng((FrameworkElement)overlay.Content, Path.Combine(outputDirectory, $"termiable-windows-overlay-{name}-{suffix}.png"));
                    }
                    overlay.ShowPhase(DictationPhase.Recording);
                    foreach (var level in SampleVoice())
                        overlay.ShowLevel(level);
                    SaveOverlay("recording");
                    overlay.ShowPhase(DictationPhase.Transcribing);
                    SaveOverlay("transcribing");
                    overlay.ShowSent("Lance les tests du projet, puis ouvre une pull request.", waiting: false);
                    SaveOverlay("sent");
                    overlay.Dismiss();
                }
            }
            finally
            {
                window.Close();
                PumpFor(TimeSpan.FromMilliseconds(300));
                app.Shutdown();
            }
            return 0;
        }
        catch (Exception error)
        {
            Console.Error.WriteLine("Window previews FAILED: " + error);
            return 1;
        }
        finally
        {
            try { profile.Delete(recursive: true); } catch { }
        }
    }

    /// <summary>The settings under the CTO pill: each agent for CTO and fixed workers, then the grid.</summary>
    private static void CaptureCtoSettings(MainWindow window, Func<string, string> path)
    {
        var card = window.PreviewCtoSettings();
        var settings = new CtoSettingsSelfTest.Settings(card);
        void Save(string name)
        {
            PumpFor(TimeSpan.FromMilliseconds(300));
            card.Measure(new Size(double.PositiveInfinity, double.PositiveInfinity));
            card.Arrange(new Rect(card.DesiredSize));
            card.UpdateLayout();
            SavePng(card, path(name));
        }

        settings.Dynamic.IsChecked = false;
        foreach (var agent in CtoAgentChoices.Agents)
        {
            settings.Pick(agent, workers: false);
            settings.Pick(agent, workers: true);
            Save(agent.ToWireName());
        }
        settings.Pick(ChatableAgentKind.Agy, workers: false);
        settings.Dynamic.IsChecked = true;
        foreach (var (level, agent) in CtoTaskComplexityExtensions.All.Zip(CtoAgentChoices.Agents))
            settings.Choose($"Agent, niveau {level.ToTitle()}", agent.ToWireName());
        Save("dynamic");
    }

    internal static IEnumerable<double> SampleVoice() => Enumerable.Range(0, 220).Select(static i =>
        i % 60 > 44 ? 0.03 : Math.Abs(Math.Sin(i * 0.9) * Math.Sin(i * 0.13)) * 0.9 + 0.08);

    private static string SampleProject(string root)
    {
        var project = Directory.CreateDirectory(Path.Combine(root, "TermiableWin")).FullName;
        foreach (var folder in new[] { "Platform", "Sources", "Windows" })
            Directory.CreateDirectory(Path.Combine(project, folder));
        File.WriteAllText(Path.Combine(project, "README.md"), "# TermiableWin\n");
        File.WriteAllText(Path.Combine(project, "global.json"), "{}\n");
        return project;
    }

    private static WorkspaceState SampleWorkspace(string directory)
    {
        var local = new ProjectState { Name = "TermiableWin", Location = new ExecutionLocation(HostKind.Local, directory) };
        var site = new ProjectState { Name = "Documentation", Location = new ExecutionLocation(HostKind.Local, directory) };
        var linux = new ProjectState
        {
            Name = "api-linux",
            Location = new ExecutionLocation(HostKind.Wsl, "/home/dev/api-linux", Distribution: Distribution)
        };
        var remote = new ProjectState
        {
            Name = "prod-cluster",
            Location = new ExecutionLocation(HostKind.Ssh, "/srv/prod-cluster", ConnectionId: Server)
        };

        SessionState Session(ProjectState project, string name, Guid? id = null) => new()
        {
            Id = id ?? Guid.NewGuid(),
            Name = name,
            ProjectId = project.Id,
            Location = project.Location
        };

        var main = Session(local, "Refonte de l’interface", LocalSession);
        main.Tabs = [new TerminalTabState(), new TerminalTabState { Name = "Tests" }];

        var now = DateTimeOffset.UtcNow;
        return new WorkspaceState
        {
            Preferences = new Preferences
            {
                AppearanceMode = InterfaceAppearanceMode.Night,
                SidebarWidth = 232,
                WindowsShell = WindowsShellPreference.Auto
            },
            Connections =
            [
                new SshConnection(Server, "serveur", "192.0.2.10", "dev", 22, "", "/srv", RemoteHostPlatform.Posix)
            ],
            Projects = [local, site, linux, remote],
            Sessions =
            [
                main,
                Session(local, "Moteur terminal"),
                Session(site, "Guide d’installation"),
                // No WSL session: opening one starts wsl.exe, which offers to install WSL where it is missing.
                Session(remote, "Journaux")
            ],
            SelectedSession = main.Id,
            Cto = new CtoState
            {
                ScreenAccessMode = CtoScreenAccessMode.ViewOnly,
                EnabledProjectIds = [local.Id, linux.Id, remote.Id],
                Workers =
                [
                    new CtoWorkerRecord
                    {
                        Name = RunningWorker,
                        Agent = ChatableAgentKind.Agy,
                        HostKind = HostKind.Wsl,
                        Distribution = Distribution,
                        Directory = linux.Location.Directory,
                        CreatedAt = now.AddMinutes(-4)
                    },
                    new CtoWorkerRecord
                    {
                        Name = "Diagnostic SSH",
                        Agent = ChatableAgentKind.Claude,
                        HostKind = HostKind.Ssh,
                        ConnectionId = Server,
                        MachineName = "serveur",
                        Directory = remote.Location.Directory,
                        Status = CtoWorkerStatus.Cancelled,
                        LastSummary = "En attente d’un accord pour redémarrer le service.",
                        CreatedAt = now.AddMinutes(-9)
                    },
                    new CtoWorkerRecord
                    {
                        Name = "Tests du moteur",
                        Agent = ChatableAgentKind.Codex,
                        HostKind = HostKind.Local,
                        Directory = directory,
                        Status = CtoWorkerStatus.Done,
                        LastSummary = "La suite passe sur cette machine.",
                        CreatedAt = now.AddMinutes(-12)
                    }
                ]
            }
        };
    }

    private static ChatableMessage[] SampleConversation() =>
    [
        new() { Text = "Vérifie les chemins entre Windows et WSL, puis relance le diagnostic SSH." },
        new()
        {
            Role = ChatableMessageRole.Assistant,
            Agent = ChatableAgentKind.Agy,
            Text = """
                Deux workers avancent en parallèle.

                - **Pont terminal WSL** vérifie la traduction des chemins dans `api-linux`.
                - **Diagnostic SSH** attend ton accord avant de redémarrer le service.

                ```powershell
                wslpath -w /home/dev/api-linux
                ```
                """
        },
        new() { Text = "/goal Redémarre le service et vérifie qu’il répond." },
        new()
        {
            Role = ChatableMessageRole.Assistant,
            Agent = ChatableAgentKind.Agy,
            Text = "Le service redémarre. Je te préviens dès que la reconnexion est vérifiée."
        }
    ];

    private static ChatableMessage[] FinishedWorkerConversation() =>
    [
        new() { Text = "Répare l’ouverture du menu au clavier et lance les tests du moteur." },
        new()
        {
            Role = ChatableMessageRole.Assistant,
            Agent = ChatableAgentKind.Claude,
            Text = "Deux workers sont partis. Je te fais un retour dès qu’ils ont fini."
        },
        new()
        {
            Role = ChatableMessageRole.System,
            Text = CtoCompletions.Describe(
            [
                new() { Name = "Menu au clavier", Status = CtoWorkerStatus.Done },
                new() { Name = "Tests du moteur", Status = CtoWorkerStatus.Done }
            ])
        },
        new()
        {
            Role = ChatableMessageRole.Assistant,
            Agent = ChatableAgentKind.Claude,
            Text = "Le menu s’ouvre au clavier et les 15 tests du moteur passent. Tu peux le vérifier sur [la capture du menu](https://exemple.test/menu.png)."
        }
    ];

    /// <summary>
    /// Windows caps a window to the desktop, and an SSH session only gets a small one: lay the content
    /// out at the preview size, whatever size the window obtained.
    /// </summary>
    private static void LayOut(Window window)
    {
        var content = (FrameworkElement)window.Content;
        var size = new Size(PreviewWidth, PreviewHeight);
        content.Measure(size);
        content.Arrange(new Rect(size));
        content.UpdateLayout();
    }

    private static void PumpFor(TimeSpan duration)
    {
        var deadline = DateTime.UtcNow + duration;
        while (DateTime.UtcNow < deadline)
        {
            TerminalSelfTest.PumpWpfRender();
            Thread.Sleep(25);
        }
    }

    /// <summary>Renders the client area only, at twice its size. The native frame is not part of the visual tree.</summary>
    private static void SavePng(FrameworkElement content, string path)
    {
        var bitmap = new RenderTargetBitmap(
            (int)Math.Ceiling(content.ActualWidth * 2),
            (int)Math.Ceiling(content.ActualHeight * 2),
            192, 192, PixelFormats.Pbgra32);
        bitmap.Render(content);
        var encoder = new PngBitmapEncoder();
        encoder.Frames.Add(BitmapFrame.Create(bitmap));
        using var file = File.Create(path);
        encoder.Save(file);
        Console.WriteLine($"{path} ({content.ActualWidth:0}×{content.ActualHeight:0})");
    }
}
