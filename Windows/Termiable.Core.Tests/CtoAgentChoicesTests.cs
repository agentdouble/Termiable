using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;
using Termiable.Core.Chatable;
using Termiable.Core.Cto;
using Termiable.Core.Execution;
using Termiable.Core.Workspace;
using Xunit;
using static Termiable.Core.Chatable.ChatableAgentKind;

namespace Termiable.Core.Tests;

/// <summary>Agent, model and effort of CTO and its workers. Same rules as <c>CTOWorkerSettingsTests.swift</c>.</summary>
public sealed class CtoAgentChoicesTests : IDisposable
{
    private const string AgyModels = """
        Fetching available models...
        gemini-4-neon-high	Gemini Neon (High)
        gemini-4-neon-xhigh	Gemini Neon (XHigh)
        gemini-4-neon-medium	Gemini Neon (Medium)
        gemini-4-neon-low	Gemini Neon (Low)
        gemini-pro-orchestrator	Orchestrator (Carbon)
        claude-opus-5-5-high	Claude Opus 5.5 (High)
        """;

    private const string CodexCache = """
        {"models":[
          {"slug":"gpt-6.3-astra","display_name":"GPT-6.3-Astra","visibility":"list","supported_reasoning_levels":[{"effort":"low"},{"effort":"medium"},{"effort":"high"},{"effort":"ultra"}]},
          {"slug":"gpt-6.2-sol","display_name":"GPT-6.2-Sol","visibility":"list","supported_reasoning_levels":[{"effort":"low"},{"effort":"medium"},{"effort":"high"}]},
          {"slug":"gpt-6-luna","display_name":"GPT-6-Luna","visibility":"list","supported_reasoning_levels":[{"effort":"low"},{"effort":"medium"}]},
          {"slug":"codex-auto-review","display_name":"Codex Auto Review","visibility":"hide"}
        ]}
        """;

    private readonly string home = Directory.CreateTempSubdirectory("termiable-choices-").FullName;

    public void Dispose() => Directory.Delete(home, recursive: true);

    private static Dictionary<ChatableAgentKind, ChatableAgentConfigSnapshot> Machine() => new()
    {
        [Agy] = new(Agy, "Gemini Neon (XHigh)", "xhigh", ChatableAgentConfig.ParseAgyModelsOutput(AgyModels), ChatableAgentConfig.DefaultEfforts(Agy)),
        [Claude] = new(Claude, null, null, [new("opus", "Opus"), new("sonnet", "Sonnet"), new("haiku", "Haiku")], ChatableAgentConfig.DefaultEfforts(Claude)),
        [Codex] = new(Codex, "gpt-6.2-sol", "high", ChatableAgentConfig.ParseCodexModelsCache(Encoding.UTF8.GetBytes(CodexCache)), ChatableAgentConfig.DefaultEfforts(Codex))
    };

    private static string Command(CtoWorkerLaunch launch) => string.Join(' ', ChatableAgentClient.BuildCliInvocation(
        launch.Agent, "tâche", "/tmp", null, [], launch.Model, launch.Effort, posixPaths: true).Arguments);

    // MARK: Lists

    [Fact]
    public void EachAgentListsItsOwnModelsWithTheirEfforts()
    {
        var machine = Machine();
        Assert.Equal(["high"], machine[Agy].Option("gemini-4-neon-high")!.Efforts);
        Assert.Empty(machine[Agy].Option("gemini-pro-orchestrator")!.Efforts!);
        Assert.Equal(["gpt-6.3-astra", "gpt-6.2-sol", "gpt-6-luna"], machine[Codex].AvailableModels.Select(static model => model.Id));
        Assert.Equal(["low", "medium"], CtoAgentChoices.Efforts(Codex, "gpt-6-luna", machine[Codex]));
        Assert.Equal(ChatableAgentConfig.DefaultEfforts(Claude), CtoAgentChoices.Efforts(Claude, "opus", machine[Claude]));
        // The default model of AGY is written by its display name.
        Assert.Equal(["xhigh"], CtoAgentChoices.Efforts(Agy, null, machine[Agy]));
    }

    [Fact]
    public void CodexListComesFromItsCacheAndTheConfiguredModelStandsInWithoutIt()
    {
        var folder = Directory.CreateDirectory(Path.Combine(home, ".codex")).FullName;
        File.WriteAllText(Path.Combine(folder, "config.toml"), "model = \"gpt-6.2-sol\"\nmodel_reasoning_effort = \"high\"\n");
        var before = ChatableAgentConfig.LoadLocalQuick(Codex, home);
        Assert.False(before.HasModelCatalog);
        Assert.Contains(before.AvailableModels, static m => m.Id == "gpt-6.2-sol");
        Assert.Contains(before.AvailableModels, static m => m.Id == "gpt-6.1-terra" && m.Label == "GPT-6.1 Terra");
        Assert.Equal(["low", "medium", "high", "xhigh", "max", "ultra"], before.Option("gpt-6.1-terra")!.Efforts);

        File.WriteAllText(Path.Combine(folder, "models_cache.json"), CodexCache);
        var after = ChatableAgentConfig.LoadLocalQuick(Codex, home);
        Assert.True(after.HasModelCatalog);
        Assert.Equal(3, after.AvailableModels.Count);
        Assert.Empty(ChatableAgentConfig.ParseCodexModelsCache("pas du JSON"u8.ToArray()));
    }

    [Theory]
    [InlineData(Claude, "{ \"loggedIn\": false }", 1, true)]
    [InlineData(Claude, "{ \"loggedIn\": true }", 0, false)]
    [InlineData(Codex, "Not logged in", 1, true)]
    [InlineData(Codex, "Logged in using ChatGPT", 0, false)]
    [InlineData(Agy, "Please sign in first", 1, true)]
    [InlineData(Agy, "network timeout", 1, false)]
    public void SignedOutAgentsAreRecognised(ChatableAgentKind agent, string output, int exitCode, bool signedOut) =>
        Assert.Equal(signedOut, ChatableAgentAvailability.SaysSignedOut(agent, output, exitCode));

    // MARK: AGY → Claude → Codex → AGY

    [Fact]
    public void SwitchingALevelBringsTheModelAndEffortOfTheNewAgent()
    {
        var machine = Machine();
        var settings = new CtoWorkerSettings();
        settings.SetDynamic(true);
        var expected = new (ChatableAgentKind Agent, string Model, string Effort, string Command)[]
        {
            (Agy, "gemini-4-neon-medium", "medium", "--model gemini-4-neon-medium --effort medium"),
            (Claude, "sonnet", "medium", "--model sonnet --effort medium"),
            (Codex, "gpt-6.2-sol", "medium", "-m gpt-6.2-sol -c model_reasoning_effort=\"medium\""),
            (Agy, "gemini-4-neon-medium", "medium", "--model gemini-4-neon-medium --effort medium")
        };
        foreach (var (agent, model, effort, command) in expected)
        {
            var standard = CtoWorkerSettings.DefaultProfile(agent, CtoTaskComplexity.Standard, machine);
            settings.SetProfile(CtoTaskComplexity.Standard, agent, standard.Model!, standard.Effort, Agy, machine);

            var level = settings.ResolveProfiles(Agy, machine)[1];
            Assert.Equal((agent, model, effort), (level.Agent, level.Model, level.Effort));
            Assert.Null(level.Notice);
            Assert.NotNull(machine[agent].Option(level.Model));
            // The worker CTO launches without asking for anything runs exactly that.
            Assert.Contains(command, Command(settings.ResolveLaunch(Agy, null, null, null, machine)));
        }
        Assert.False(settings.HasCustomGrid);
    }

    [Fact]
    public void SwitchingTheFixedAgentKeepsOneModelPerAgent()
    {
        var machine = Machine();
        var settings = new CtoWorkerSettings { Agent = Agy };
        settings.ChooseModel(Agy, "gemini-4-neon-low", machine[Agy]);
        Assert.Contains("--model gemini-4-neon-low", Command(settings.ResolveLaunch(Codex, Codex, "gpt-6-luna", "low", machine)));

        settings.Agent = Claude;
        var untouched = settings.ResolveLaunch(Codex, null, null, null, machine);
        Assert.Equal(new CtoWorkerLaunch(Claude, null, null), untouched);
        Assert.DoesNotContain("--model", Command(untouched));
        settings.ChooseModel(Claude, "opus", machine[Claude]);
        settings.SetEffort(Claude, "max");
        Assert.Contains("--model opus --effort max", Command(settings.ResolveLaunch(Codex, null, null, null, machine)));

        settings.Agent = Codex;
        settings.ChooseModel(Codex, "gpt-6.3-astra", machine[Codex]);
        settings.SetEffort(Codex, "ultra");
        Assert.Contains("-m gpt-6.3-astra -c model_reasoning_effort=\"ultra\"", Command(settings.ResolveLaunch(Agy, null, null, null, machine)));

        settings.Agent = Agy;
        Assert.Equal("gemini-4-neon-low", settings.ResolveLaunch(Codex, null, null, null, machine).Model);
    }

    [Fact]
    public void ChangingTheModelDropsAnEffortItRefuses()
    {
        var machine = Machine();
        var settings = new CtoWorkerSettings { Agent = Codex };
        settings.ChooseModel(Codex, "gpt-6.3-astra", machine[Codex]);
        settings.SetEffort(Codex, "ultra");
        settings.ChooseModel(Codex, "gpt-6.2-sol", machine[Codex]);
        Assert.Null(settings.GetEffort(Codex));

        var cto = new CtoState { AgentKind = Codex };
        cto.ChooseModel(Codex, "gpt-6.3-astra", machine[Codex]);
        cto.SetEffortOverride(Codex, "high");
        cto.ChooseModel(Codex, "gpt-6.2-sol", machine[Codex]);
        Assert.Equal("high", cto.GetEffortOverride(Codex));
        cto.ChooseModel(Codex, "gpt-6-luna", machine[Codex]);
        Assert.Null(cto.GetEffortOverride(Codex));
    }

    [Fact]
    public void ChoicesSurviveARestart()
    {
        var machine = Machine();
        var store = new WorkspaceStore(home);
        var state = new WorkspaceState { Cto = new CtoState { AgentKind = Claude } };
        state.Cto.ChooseModel(Claude, "opus", machine[Claude]);
        state.Cto.SetEffortOverride(Claude, "max");
        state.Cto.WorkerSettings.Agent = Codex;
        state.Cto.WorkerSettings.ChooseModel(Codex, "gpt-6-luna", machine[Codex]);
        state.Cto.WorkerSettings.SetDynamic(true);
        state.Cto.WorkerSettings.SetProfile(CtoTaskComplexity.Complex, Claude, "opus", "xhigh", Claude, machine);
        store.Save(state);

        var cto = store.Load().Cto;
        Assert.Equal((Claude, "opus", "max"), (cto.AgentKind, cto.GetModelOverride(Claude), cto.GetEffortOverride(Claude)));
        var workers = cto.WorkerSettings;
        Assert.Equal((true, Codex, "gpt-6-luna"), (workers.IsDynamic, workers.Agent, workers.GetModel(Codex)));
        var levels = workers.ResolveProfiles(Agy, machine);
        Assert.Equal((Codex, "gpt-6-luna"), (levels[0].Agent, levels[0].Model));
        Assert.Equal((Claude, "opus", "xhigh"), (levels[2].Agent, levels[2].Model, levels[2].Effort));
    }

    // MARK: Values typed by hand before the lists existed

    [Fact]
    public void AModelOfAnotherAgentGivesWayToTheOneOfTheLevel()
    {
        var machine = Machine();
        var settings = new CtoWorkerSettings
        {
            IsDynamic = true,
            Grid = { ["standard"] = new CtoWorkerProfileChoice { Agent = Claude, Model = "gemini-4-neon-medium", Effort = "medium" } }
        };
        var level = settings.ResolveProfiles(Agy, machine)[1];
        Assert.Equal((Claude, "sonnet", "medium"), (level.Agent, level.Model, level.Effort));
        Assert.Equal("Le modèle gemini-4-neon-medium n’est pas disponible.", level.Notice);

        var fixedLaunch = CtoAgentChoices.Validate(Codex, "claude-opus-5-6", "max", machine);
        Assert.Equal((Codex, null, null), (fixedLaunch.Agent, fixedLaunch.Model, fixedLaunch.Effort));
        Assert.NotNull(fixedLaunch.Notice);
        // Claude takes full identifiers beyond its three aliases.
        Assert.Equal("claude-opus-5-6", CtoAgentChoices.Validate(Claude, "claude-opus-5-6", null, machine).Model);
    }

    [Fact]
    public void AnAgyModelOnlyTakesTheEffortOfItsName()
    {
        var machine = Machine();
        var launch = CtoAgentChoices.Validate(Agy, "gemini-4-neon-high", "low", machine);
        Assert.Equal(("gemini-4-neon-high", null), (launch.Model, launch.Effort));
        Assert.Null(CtoAgentChoices.Validate(Agy, "gemini-pro-orchestrator", "high", machine).Effort);
        Assert.Equal("gemini-4-neon-low", CtoAgentChoices.Validate(Agy, "Gemini Neon (Low)", null, machine).Model);
    }

    [Fact]
    public void SavedChoicesAreTrustedUntilTheListsAreKnown()
    {
        var settings = new CtoWorkerSettings
        {
            IsDynamic = true,
            Grid = { ["simple"] = new CtoWorkerProfileChoice { Agent = Codex, Model = "gpt-7-nova", Effort = "low" } }
        };
        var level = settings.ResolveProfiles(Agy)[0];
        Assert.Equal(("gpt-7-nova", "low", null), (level.Model, level.Effort, level.Notice));
        Assert.Null(settings.ResolveProfiles(Agy)[1].Model);
    }

    // MARK: What CTO asks for

    [Fact]
    public void AnAgentLeftOutIsTheOneOfferingTheModel()
    {
        var machine = Machine();
        var settings = new CtoWorkerSettings { IsDynamic = true };
        Assert.Equal(new CtoWorkerLaunch(Codex, "gpt-6.3-astra", "high"), settings.ResolveLaunch(Agy, null, "gpt-6.3-astra", "high", machine));
        Assert.Equal(new CtoWorkerLaunch(Claude, "opus", null), settings.ResolveLaunch(Agy, null, "opus", null, machine));
        Assert.Equal(Agy, settings.ResolveLaunch(Codex, null, "claude-opus-5-5-high", null, machine).Agent);
        // Free choice: nothing asked, CTO's own agent with its default model.
        Assert.Equal(new CtoWorkerLaunch(Claude, null, null), new CtoWorkerSettings().ResolveLaunch(Claude, null, null, null, machine));
    }

    [Fact]
    public void AnUnavailableAgentIsReplacedVisibly()
    {
        var machine = Machine();
        machine[Claude] = machine[Claude] with { IsAvailable = false };
        var settings = new CtoWorkerSettings
        {
            IsDynamic = true,
            Grid = { ["complex"] = new CtoWorkerProfileChoice { Agent = Claude, Model = "opus", Effort = "high" } }
        };
        var level = settings.ResolveProfiles(Agy, machine)[2];
        Assert.Equal((Agy, "gemini-4-neon-high"), (level.Agent, level.Model));
        Assert.Equal("Claude n’est pas disponible.", level.Notice);
        Assert.Equal(Codex, new CtoWorkerSettings { Agent = Claude }.ResolveLaunch(Codex, null, null, null, machine).Agent);
    }

    [Fact]
    public void AGridSavedWithThreeLevelsGetsACoherentMaximalLevel()
    {
        var machine = Machine();
        var untouched = new CtoWorkerSettings { IsDynamic = true, GridAgent = Claude };
        var levels = untouched.ResolveProfiles(Agy, machine);
        Assert.Equal(CtoTaskComplexityExtensions.All, levels.Select(static level => level.Complexity));
        Assert.Equal(new CtoWorkerProfile(CtoTaskComplexity.Maximal, Claude, "opus", "max"), levels[3]);

        // Complex changed: same agent and model, at least at the Maximal effort.
        var changed = JsonSerializer.Deserialize<CtoWorkerSettings>(
            """{"IsDynamic":true,"GridAgent":"Claude","Grid":{"complex":{"Agent":"Codex","Model":"gpt-6.3-astra","Effort":"high"}}}""",
            new JsonSerializerOptions { Converters = { new JsonStringEnumConverter() } })!;
        var maximal = changed.ResolveProfiles(Agy, machine)[3];
        Assert.Equal((Codex, "gpt-6.3-astra", "ultra"), (maximal.Agent, maximal.Model, maximal.Effort));
    }

    [Fact]
    public void TheMaximalLevelCanBeSetApartFromTheComplexOne()
    {
        var machine = Machine();
        var settings = new CtoWorkerSettings { IsDynamic = true };
        void Set(string model, string effort, CtoTaskComplexity level) => settings.SetProfile(level, Claude, model, effort, Claude, machine);
        (string?, string?) Maximal() => settings.ResolveProfiles(Claude, machine)[3] is var level ? (level.Model, level.Effort) : default;

        Set("sonnet", "high", CtoTaskComplexity.Complex);
        Assert.Equal(("sonnet", "max"), Maximal());
        Set("opus", "max", CtoTaskComplexity.Maximal);
        Assert.Equal(("opus", "max"), Maximal());
        // Choosing what it would be anyway records nothing: it follows Complex again.
        Set("sonnet", "max", CtoTaskComplexity.Maximal);
        Assert.False(settings.Grid.ContainsKey("maximal"));
        Set("haiku", "low", CtoTaskComplexity.Complex);
        Assert.Equal(("haiku", "max"), Maximal());

        var directive = CtoPromptBuilder.BuildWorkerSettingsDirective(settings, Claude, machine)!;
        Assert.Contains("- Maximal (réservé aux tâches critiques", directive);
    }

    [Fact]
    public void TheDirectiveNamesTheGridInUse()
    {
        var machine = Machine();
        var settings = new CtoWorkerSettings { IsDynamic = true };
        settings.SetProfile(CtoTaskComplexity.Complex, Codex, "gpt-6.3-astra", "high", Agy, machine);
        var text = CtoPromptBuilder.BuildWorkerSettingsDirective(settings, Agy, machine)!;
        Assert.Contains("""`"agent":"agy"`, `"model":"gemini-4-neon-low"`, `"effort":"low"`""", text);
        Assert.Contains("""`"agent":"codex"`, `"model":"gpt-6.3-astra"`, `"effort":"high"`""", text);
        Assert.Null(CtoPromptBuilder.BuildWorkerSettingsDirective(new CtoWorkerSettings(), Agy, machine));
    }

    [Fact]
    public void ScreenWorkersFollowTheirOwnAgent()
    {
        var machine = Machine();
        var settings = new CtoComputerUseSettings();
        Assert.Equal(new CtoWorkerLaunch(Agy, "gemini-4-neon-low", "low"), settings.Resolve(Agy, snapshots: machine));
        settings.Strategy = CtoComputerUseStrategy.Custom;
        settings.Agent = Codex;
        Assert.Equal(new CtoWorkerLaunch(Codex, "gpt-6-luna", "low"), settings.Resolve(Agy, snapshots: machine));
        settings.SetModel(Codex, "gpt-6.3-astra", machine[Codex]);
        settings.SetEffort(Codex, "ultra");
        Assert.Equal(new CtoWorkerLaunch(Codex, "gpt-6.3-astra", "ultra"), settings.Resolve(Agy, snapshots: machine));
        settings.SetModel(Codex, "gpt-6-luna", machine[Codex]);
        Assert.Null(settings.GetEffort(Codex));
        settings.Strategy = CtoComputerUseStrategy.SameAsCto;
        Assert.Equal(new CtoWorkerLaunch(Claude, "opus", "max"), settings.Resolve(Claude, "opus", "max", machine));

        var withTerra = new Dictionary<ChatableAgentKind, ChatableAgentConfigSnapshot>(machine)
        {
            [Codex] = new(Codex, "gpt-6.1-terra", "low", ChatableAgentConfig.BuiltInCodexModels, ChatableAgentConfig.DefaultEfforts(Codex))
        };
        var terraAuto = new CtoComputerUseSettings();
        Assert.Equal(new CtoWorkerLaunch(Codex, "gpt-6.1-terra", "low"), terraAuto.Resolve(Codex, snapshots: withTerra));
        var terraCustom = new CtoComputerUseSettings { Strategy = CtoComputerUseStrategy.Custom, Agent = Codex };
        terraCustom.SetModel(Codex, "gpt-6.1-terra", withTerra[Codex]);
        terraCustom.SetEffort(Codex, "ultra");
        Assert.Equal(new CtoWorkerLaunch(Codex, "gpt-6.1-terra", "ultra"), terraCustom.Resolve(Agy, snapshots: withTerra));
    }

    // MARK: Discovery

    [Fact]
    public async Task AFailedReadingKeepsTheListAndAnotherMachineOnlyGetsHints()
    {
        var machine = Machine();
        var working = true;
        var catalog = new CtoAgentCatalog((agent, _, _) => Task.FromResult(working
            ? machine[agent]
            : machine[agent] with { AvailableModels = [], HasModelCatalog = false }));
        var changes = 0;
        catalog.Changed += () => Interlocked.Increment(ref changes);
        await catalog.EnsureLoadedAsync(ExecutionLocation.Home, []);
        Assert.Equal(3, changes);

        working = false;
        await catalog.RefreshAsync(ExecutionLocation.Home, []);
        Assert.True(catalog.Snapshots[Agy].HasModelCatalog);
        Assert.NotNull(catalog.Snapshots[Agy].Option("gemini-4-neon-high"));

        var elsewhere = catalog.For(new ExecutionLocation(HostKind.Wsl, "~", "Ubuntu"));
        Assert.Equal("gpt-7-nova", CtoAgentChoices.Validate(Codex, "gpt-7-nova", null, elsewhere).Model);
        Assert.Null(CtoAgentChoices.Validate(Codex, "gpt-7-nova", null, catalog.For(ExecutionLocation.Home)).Model);
    }
}
