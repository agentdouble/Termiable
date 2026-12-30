using Termiable.Core.Chatable;
using Termiable.Core.Cto;
using Termiable.Core.Execution;
using Termiable.Core.Workspace;
using Xunit;
using static Termiable.Core.Chatable.ChatableAgentKind;

namespace Termiable.Core.Tests;

/// <summary>Which agent holds the conversation with CTO, and where it runs.</summary>
public sealed class CtoAgentSelectionTests : IDisposable
{
    private readonly string home = Directory.CreateTempSubdirectory("termiable-agent-").FullName;

    public void Dispose() => Directory.Delete(home, recursive: true);

    private static ChatableAgentConfigSnapshot Found(ChatableAgentKind agent, string? distribution = null) =>
        new(agent, null, null, [], ChatableAgentConfig.DefaultEfforts(agent)) { Distribution = distribution };

    private static ChatableAgentConfigSnapshot Missing(ChatableAgentKind agent) => Found(agent) with { IsAvailable = false };

    [Fact]
    public void OffersTheAgentsFoundAndTheOneInUse()
    {
        var pc = new[] { Missing(Agy), Found(Claude), Missing(Codex), Found(OpenCode, "Ubuntu"), Missing(Pi) }.ToDictionary(static found => found.Agent);
        Assert.Equal([Claude, OpenCode], CtoAgentChoices.Selectable(pc));
        Assert.Equal([Claude, Codex, OpenCode], CtoAgentChoices.Selectable(pc, Codex));
        Assert.Equal(["Claude", "OpenCode (WSL · Ubuntu)"], CtoAgentChoices.Selectable(pc).Select(agent => CtoAgentChoices.Title(agent, pc)));
        // Until they are known, none is hidden.
        Assert.Equal([Agy, Claude, Codex, OpenCode, Pi], CtoAgentChoices.Selectable(CtoAgentChoices.Unknown));
    }

    [Theory]
    [InlineData(Agy)]
    [InlineData(Claude)]
    [InlineData(Codex)]
    [InlineData(OpenCode)]
    [InlineData(Pi)]
    public void TheChosenAgentIsKept(ChatableAgentKind agent)
    {
        var store = new WorkspaceStore(Path.Combine(home, "workspace.json"));
        var workspace = store.Load();
        workspace.Cto.AgentKind = agent;
        workspace.Cto.WorkerSettings.Agent = agent;
        workspace.Cto.WorkerSettings.Distribution = "Debian";
        workspace.Cto.SetConversationId(agent, "c1");
        workspace.Cto.SetConversationDistribution(agent, "Ubuntu");
        store.Save(workspace);

        var again = store.Load().Cto;
        Assert.Equal((agent, agent, "Debian"), (again.AgentKind, again.WorkerSettings.Agent, again.WorkerSettings.Distribution));
        Assert.Equal(("Ubuntu", "c1"), again.NextTurn(agent, Found(agent, "Ubuntu")));
    }

    [Fact]
    public void AConversationIsOnlyContinuedWhereItWasHeld()
    {
        var cto = new CtoState();
        cto.SetConversationId(Claude, "c1");
        // Saved before this was recorded.
        Assert.Equal((null, "c1"), cto.NextTurn(Claude, Found(Claude)));

        cto.SetConversationDistribution(Claude, null);
        Assert.Equal((null, "c1"), cto.NextTurn(Claude, Found(Claude)));
        Assert.Equal((null, "c1"), cto.NextTurn(Claude, null));
        cto.OrchestratorDistribution = "Ubuntu";
        Assert.Equal(("Ubuntu", null), cto.NextTurn(Claude, Found(Claude, "Ubuntu")));

        cto.SetConversationDistribution(Claude, "Ubuntu");
        Assert.Equal(("Ubuntu", "c1"), cto.NextTurn(Claude, Found(Claude, "Ubuntu")));
        cto.OrchestratorDistribution = null;
        // Before the lists are read, it goes on where it was; then Windows has the agent.
        Assert.Equal(("Ubuntu", "c1"), cto.NextTurn(Claude, null));
        Assert.Equal((null, null), cto.NextTurn(Claude, Found(Claude)));
    }

    [Fact]
    public void AnEarlierConversationRemembersWhereItWasHeld()
    {
        var cto = new CtoState { AgentKind = OpenCode };
        cto.SetConversationId(OpenCode, "ses_1");
        cto.SetConversationDistribution(OpenCode, "Ubuntu");
        var conversations = new CtoConversations(new ChatableStore(Path.Combine(home, "chatable")), cto);
        var first = new ChatableTranscriptDocument { Messages = [new() { Role = ChatableMessageRole.User, Agent = OpenCode, Text = "Bonjour" }] };

        var second = conversations.StartNew(first);
        Assert.Empty(cto.ConversationDistributions);
        conversations.Resume(Assert.Single(conversations.Earlier(second)), second);
        Assert.Equal(("Ubuntu", "ses_1"), cto.NextTurn(OpenCode, null));
    }

    [Fact]
    public void WorkersCanUseOpenCodeAndPiWithTheirOwnModel()
    {
        var pc = CtoAgentChoices.Agents.ToDictionary(static agent => agent, static agent => Found(agent));
        pc[Claude] = pc[Claude] with { AvailableModels = [new("haiku", "Haiku"), new("sonnet", "Sonnet"), new("opus", "Opus")] };
        pc[OpenCode] = pc[OpenCode] with { AvailableModels = [new("openai/gpt", "openai/gpt")] };
        var settings = new CtoWorkerSettings();
        settings.SetDynamic(true);
        settings.SetProfile(CtoTaskComplexity.Simple, Pi, null, "minimal", Claude, pc);
        settings.SetProfile(CtoTaskComplexity.Complex, OpenCode, "openai/gpt", "max", Claude, pc);

        var levels = settings.ResolveProfiles(Claude, pc);
        Assert.Equal((Pi, null, "minimal"), (levels[0].Agent, levels[0].Model, levels[0].Effort));
        Assert.Equal((Claude, "sonnet"), (levels[1].Agent, levels[1].Model));
        Assert.Equal((OpenCode, "openai/gpt", "max"), (levels[2].Agent, levels[2].Model, levels[2].Effort));
        Assert.All(levels, static level => Assert.Null(level.Notice));

        var fixedPi = new CtoWorkerSettings { Agent = Pi };
        Assert.Equal(new CtoWorkerLaunch(Pi, null, null), fixedPi.ResolveLaunch(Claude, Codex, "gpt-6-luna", "low", pc));
        pc[Pi] = Missing(Pi);
        Assert.Equal(Claude, fixedPi.ResolveLaunch(Claude, null, null, null, pc).Agent);
    }

    [Fact]
    public void AWorkerOnAWindowsFolderIsTakenBackWhereItsAgentRuns()
    {
        var worker = new CtoWorkerRecord { Directory = @"C:\app", RuntimeDistribution = "Ubuntu" };
        Assert.Equal(new ExecutionLocation(HostKind.Wsl, @"C:\app", "Ubuntu"), worker.AgentLocation);
        Assert.Equal("Ubuntu", worker.ToControlDictionary()["runtime_distribution"]);
        worker.RuntimeDistribution = null;
        Assert.Equal(worker.EffectiveLocation, worker.AgentLocation);
    }

    [Fact]
    public async Task TheCatalogReadsTheFiveAgents()
    {
        var catalog = new CtoAgentCatalog(static (agent, _, _) => Task.FromResult(Found(agent, agent == Pi ? "Ubuntu" : null)));
        await catalog.EnsureLoadedAsync(ExecutionLocation.Home, []);
        Assert.Equal(CtoAgentChoices.Agents.Order(), catalog.Snapshots.Keys.Order());
        Assert.Equal("Pi (WSL · Ubuntu)", CtoAgentChoices.Title(Pi, catalog.Snapshots));
    }
}
