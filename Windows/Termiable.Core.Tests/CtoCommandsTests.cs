using Termiable.Core.Chatable;
using Termiable.Core.Cto;
using Termiable.Core.Execution;
using Xunit;

namespace Termiable.Core.Tests;

/// <summary>
/// <c>@project</c> and <c>/command</c> in the CTO composer. Same rules as
/// <c>CTOProjectMentionAutocompleteTests.swift</c> and <c>CTOGoalModeTests.swift</c>.
/// </summary>
public sealed class CtoCommandsTests : IDisposable
{
    private readonly DirectoryInfo folder = Directory.CreateTempSubdirectory("termiable-commands-");

    public void Dispose() => folder.Delete(recursive: true);

    // -- Detection: | is the caret -------------------------------------------------------------

    [Theory]
    [InlineData("@|", "", 0)]
    [InlineData("@lum|", "lum", 0)]
    [InlineData("Vérifie @ter| puis lance", "ter", 8)]
    [InlineData("Ligne\n@ter|", "ter", 6)]
    [InlineData("Compare (@lum|", "lum", 9)]
    [InlineData("termia,@lum|", "lum", 7)]
    [InlineData("« @éco|", "éco", 2)]
    public void AMentionStartsAfterSpacePunctuationOrNothing(string text, string query, int start) =>
        Expect(text, ChatableTriggerKind.Project, query, start);

    [Theory]
    [InlineData("/|", "", 0)]
    [InlineData("/go|", "go", 0)]
    [InlineData("  /go|", "go", 2)]
    [InlineData("Corrige le bug /go|", "go", 15)]
    [InlineData("Ligne\n/pl|", "pl", 6)]
    public void ACommandStartsTheMessageOrFollowsSpace(string text, string query, int start) =>
        Expect(text, ChatableTriggerKind.Slash, query, start);

    [Theory]
    [InlineData("|")]
    [InlineData("jeremy@exemple|")]
    [InlineData("@@|")]
    [InlineData("@@ter|")]
    [InlineData("nom_@ter|")]
    [InlineData("@termia |")]
    [InlineData("|@termia")]
    [InlineData("/goal |")]
    [InlineData("et/ou|")]
    [InlineData("https://exemple|")]
    [InlineData("/home/dev|")]
    public void OtherWordsProposeNothing(string text) => Assert.Null(At(text, out _));

    // -- Projects ------------------------------------------------------------------------------

    private static readonly CtoProjectMention[] Projects =
    [
        .. new[]
        {
            new CtoScopeTarget { Label = "termia", Directory = @"C:\Projets\termia" },
            new CtoScopeTarget { Label = "radis:Économie", HostKind = HostKind.Ssh, MachineName = "radis", Directory = "/srv/eco" },
            new CtoScopeTarget { Label = "Ubuntu:api", HostKind = HostKind.Wsl, Distribution = "Ubuntu", Directory = "/home/dev/api" },
            new CtoScopeTarget { HostKind = HostKind.Ssh, Directory = "/srv/outils ouverts" }
        }.Select(CtoProjectMention.For)
    ];

    [Fact]
    public void AProjectIsNamedWithoutItsMachine()
    {
        Assert.Equal(["termia", "Économie", "api", "outils ouverts"], Projects.Select(static project => project.Name));
        Assert.Equal([null, "radis", "Ubuntu", "Distant"], Projects.Select(static project => project.Machine));
        Assert.Equal(["@termia", "@Économie", "@api", "@\"outils ouverts\""], Projects.Select(static project => project.Token));
    }

    [Theory]
    [InlineData("", "termia,Économie,api,outils ouverts")]
    [InlineData("TER", "termia")]
    [InlineData("eco", "Économie")]
    [InlineData("ÉCO", "Économie")]
    [InlineData("ubu", "api")]
    [InlineData("radis:", "Économie")]
    [InlineData("ou", "outils ouverts")]
    [InlineData("srv", "Économie,outils ouverts")]
    [InlineData("rien", "")]
    public void ProjectsAreFoundWhateverCaseAndAccents(string query, string expected) =>
        Assert.Equal(expected, string.Join(',', CtoProjectMention.Filter(Projects, query).Select(static project => project.Name)));

    [Fact]
    public void TheClosestNameComesFirst()
    {
        var projects = new[] { "site-api", "api-linux", "API", "outil" }
            .Select(static name => CtoProjectMention.For(new CtoScopeTarget { Label = name, Directory = "/api/" + name }));
        Assert.Equal(["API", "api-linux", "site-api", "outil"], CtoProjectMention.Filter(projects, "api").Select(static project => project.Name));
    }

    // -- Commands ------------------------------------------------------------------------------

    [Fact]
    public void EveryCommandIsProposedAndSkillsFollow()
    {
        var skill = new ChatableSlashCommand("/revue", "Relire le code", "", ChatableSlashActionKind.Skill, "revue", "/skills/revue/SKILL.md");
        var sameName = skill with { Command = "/Help" };
        var commands = CtoCommands.With([.. ChatableAutocomplete.BuiltInCommands, skill, sameName]);

        Assert.Equal(
            ["/goal", "/compact", "/plan", "/new", "/clear", "/history", "/model", "/effort", "/terminal", "/help", "/revue"],
            commands.Select(static command => command.Command));
        Assert.Equal(CtoCommands.BuiltIn, Proposed(commands, "/|"));
        Assert.Equal("/revue", Proposed(commands, "/rev|")[0].Command);
        Assert.Equal("Utilise le skill `revue` (/skills/revue/SKILL.md).\n\nle diff",
            CtoCommands.Expand(CtoGoalCommand.Parse("/revue le diff"), commands));
    }

    [Theory]
    [InlineData("/GO|", "/goal")]
    [InlineData("/mo|", "/model")]
    [InlineData("Corrige /pl|", "/plan")]
    public void TypingNarrowsTheCommands(string text, string first) =>
        Assert.Equal(first, Proposed(CtoCommands.BuiltIn, text)[0].Command);

    [Theory]
    [InlineData("Regarde /etc|")]
    [InlineData("Regarde /conversation|")]
    public void AfterWordsOnlyANameIsProposed(string text) => Assert.Empty(Proposed(CtoCommands.BuiltIn, text));

    [Theory]
    [InlineData("/new", ChatableSlashActionKind.NewConversation)]
    [InlineData(" /CLEAR ", ChatableSlashActionKind.NewConversation)]
    [InlineData("/history", ChatableSlashActionKind.OpenHistory)]
    [InlineData("/model", ChatableSlashActionKind.OpenModelPicker)]
    [InlineData("/effort", ChatableSlashActionKind.OpenEffortPicker)]
    [InlineData("/terminal", ChatableSlashActionKind.OpenTerminal)]
    [InlineData("/help", ChatableSlashActionKind.Help)]
    public void ACommandTypedByHandActsAtOnce(string message, ChatableSlashActionKind action) =>
        Assert.Equal(action, CtoCommands.ImmediateIn(message)?.Action);

    [Theory]
    [InlineData("/goal")]
    [InlineData("/plan")]
    [InlineData("/compact")]
    [InlineData("/new projet")]
    [InlineData("new")]
    public void OtherMessagesAreSent(string message) => Assert.Null(CtoCommands.ImmediateIn(message));

    // -- Insertion -----------------------------------------------------------------------------

    [Theory]
    [InlineData("@ter|", "@termia |")]
    [InlineData("Compare (@lum|", "Compare (@termia |")]
    [InlineData("Vérifie @ter| puis lance", "Vérifie @termia |puis lance")]
    [InlineData("Vérifie @ter|\nLance", "Vérifie @termia |\nLance")]
    public void AProjectReplacesTheWordAndOneSpaceFollows(string text, string expected) =>
        Assert.Equal(expected, Shown(CtoCommands.Insert(Plain(text), At(text, out _)!, "@termia")));

    [Theory]
    [InlineData("/go|", "/goal |")]
    [InlineData("Corrige le bug /go|", "/goal Corrige le bug|")]
    [InlineData("Corrige /go| le bug", "/goal Corrige |le bug")]
    [InlineData("Corrige\n/go|", "/goal Corrige\n|")]
    public void ACommandGoesWhereItTakesEffect(string text, string expected) =>
        Assert.Equal(expected, Shown(CtoCommands.Prefix(Plain(text), At(text, out _)!, "/goal")));

    [Fact]
    public void AnImmediateCommandLeavesTheRestOfTheMessage()
    {
        Assert.Equal("|", Shown(CtoCommands.Remove("/new", At("/new|", out _)!)));
        Assert.Equal("Corrige |le bug", Shown(CtoCommands.Remove("Corrige /model le bug", At("Corrige /model| le bug", out _)!)));
    }

    // -- Goal ----------------------------------------------------------------------------------

    [Theory]
    [InlineData("/goal", true, "")]
    [InlineData("  /GOAL  ", true, "")]
    [InlineData("/goal Rends les tests verts", true, "Rends les tests verts")]
    [InlineData("/goal\nRends les tests verts", true, "Rends les tests verts")]
    [InlineData("/goals", false, "/goals")]
    [InlineData("Voici le /goal", false, "Voici le /goal")]
    [InlineData("/plan", false, "/plan")]
    [InlineData("", false, "")]
    public void OnlyALeadingGoalIsOne(string message, bool isGoal, string body) =>
        Assert.Equal(new CtoGoalCommand(isGoal, body), CtoGoalCommand.Parse(message));

    [Theory]
    [InlineData("/goal", "Applique le mode Goal à l’objectif courant.")]
    [InlineData("/goal Rends les tests verts", "Rends les tests verts")]
    [InlineData("/goal /plan la migration", "Propose un plan détaillé étape par étape avant d’implémenter : la migration")]
    [InlineData("/plan", "Propose un plan détaillé étape par étape avant d’implémenter.")]
    [InlineData("Bonjour", "Bonjour")]
    public void TheAgentIsAskedInPlainWords(string message, string request) =>
        Assert.Equal(request, CtoCommands.Expand(CtoGoalCommand.Parse(message), CtoCommands.BuiltIn));

    [Fact]
    public void CompactAsksForASummary()
    {
        string Ask(string message) => CtoCommands.Expand(CtoGoalCommand.Parse(message), CtoCommands.BuiltIn);
        Assert.StartsWith("Résume et compacte l’état actuel", Ask("/compact"));
        Assert.EndsWith("en mettant l’accent sur : les tests", Ask("/compact les tests"));
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public void TheGoalDirectiveComesOnlyWithAGoal(bool firstTurn)
    {
        string Prompt(bool goal) => CtoPromptBuilder.WrapUserPrompt(
            "Rends les tests verts", Guid.NewGuid(), [], [], firstTurn, detailedReplies: false,
            CtoScreenAccessMode.Off, null, new CtoWorkerSettings(), ChatableAgentKind.Codex, goalMode: goal);

        Assert.Contains(CtoPromptBuilder.GoalModeDirective, Prompt(true));
        Assert.DoesNotContain("[Mode Goal actif]", Prompt(false));
        Assert.EndsWith("[Message utilisateur]" + Environment.NewLine + "Rends les tests verts", Prompt(true));
    }

    [Fact]
    public void AGoalGetsTheReportsOfItsWorkers()
    {
        var done = new CtoWorkerRecord
        {
            Name = "Tests", Status = CtoWorkerStatus.Done, LastSummary = new string('x', 5000),
            TestLinks = [new CtoWorkerLink { Title = "PR", Target = "https://exemple.test/1" }]
        };
        var failed = new CtoWorkerRecord { Name = "Build", Status = CtoWorkerStatus.Error, LastError = "code 1" };
        var running = new CtoWorkerRecord { Name = "Docs" };

        var report = CtoPromptBuilder.BuildWorkerCompletion(
            [done, failed], [done, failed, running], Guid.NewGuid(), false, new CtoWorkerSettings(), ChatableAgentKind.Codex, goalMode: true);

        Assert.Contains("1 autre(s) agent(s) encore en cours : Docs", report);
        Assert.Contains($"worker_id: `{done.Id:D}`", report);
        Assert.Contains("[PR](https://exemple.test/1)", report);
        Assert.Contains("[utilise `cto_worker_read` pour la suite]", report);
        Assert.Contains("- erreur: code 1", report);
        Assert.Contains(CtoPromptBuilder.GoalWorkerCompletionReminder, report);
    }

    [Fact]
    public void ManyReportsStillFitOnACommandLine()
    {
        var finished = Enumerable.Range(0, 12)
            .Select(static _ => new CtoWorkerRecord { LastSummary = new string('x', 9000), LastError = new string('y', 9000), Status = CtoWorkerStatus.Error })
            .ToArray();
        var report = CtoPromptBuilder.BuildWorkerCompletion(
            finished, finished, Guid.NewGuid(), false, new CtoWorkerSettings(), ChatableAgentKind.Claude, goalMode: true);
        Assert.InRange(report.Length, 12_000, 30_000);
    }

    // -- Conversations -------------------------------------------------------------------------

    [Fact]
    public void ANewConversationKeepsTheOneBefore()
    {
        var store = new ChatableStore(folder.FullName);
        var cto = new CtoState { AgentKind = ChatableAgentKind.Codex, ConversationIds = { ["codex"] = "premier" } };
        var conversations = new CtoConversations(store, cto);
        var first = new ChatableTranscriptDocument { ThreadId = cto.TabId };
        first.Messages.Add(new ChatableMessage { Text = "Première\n  question" });
        first.Messages.Add(new ChatableMessage { Role = ChatableMessageRole.Assistant, Text = "Réponse" });
        first.Messages.Add(new ChatableMessage { Role = ChatableMessageRole.Assistant });

        var second = conversations.StartNew(first);
        Assert.Empty(second.Messages);
        Assert.Empty(cto.ConversationIds);
        Assert.Empty(store.LoadTranscript(cto.TabId).Messages);
        var earlier = Assert.Single(conversations.Earlier(second));
        Assert.Equal("Première question", earlier.Title);

        cto.AgentKind = ChatableAgentKind.Claude;
        cto.ConversationIds["claude"] = "second";
        second.Messages.Add(new ChatableMessage { Text = "Autre sujet" });
        var resumed = conversations.Resume(earlier, second);
        Assert.Equal(["Première\n  question", "Réponse"], resumed.Messages.Select(static message => message.Text));
        Assert.Equal(ChatableAgentKind.Codex, cto.AgentKind);
        Assert.Equal("premier", cto.GetConversationId(ChatableAgentKind.Codex));
        Assert.Equal("Autre sujet", Assert.Single(conversations.Earlier(resumed)).Title);
        Assert.Equal(2, store.LoadTranscript(cto.TabId).Messages.Count);
    }

    [Fact]
    public void AnEmptyConversationIsNotKept()
    {
        var conversations = new CtoConversations(new ChatableStore(folder.FullName), new CtoState());
        var help = new ChatableTranscriptDocument();
        help.Messages.Add(new ChatableMessage { Role = ChatableMessageRole.Assistant, Text = CtoCommands.Help() });
        Assert.Empty(conversations.Earlier(conversations.StartNew(help)));
    }

    // -- Helpers -------------------------------------------------------------------------------

    private static string Plain(string marked) => marked.Replace("|", "");

    private static string Shown((string Text, int Caret) message) => message.Text.Insert(message.Caret, "|");

    private static ChatableAutocompleteTrigger? At(string marked, out string text)
    {
        text = Plain(marked);
        return CtoCommands.Detect(text, marked.IndexOf('|'));
    }

    private static void Expect(string marked, ChatableTriggerKind kind, string query, int start) =>
        Assert.Equal(new ChatableAutocompleteTrigger(kind, query, start, query.Length + 1), At(marked, out _));

    private static IReadOnlyList<ChatableSlashCommand> Proposed(IReadOnlyList<ChatableSlashCommand> commands, string marked) =>
        CtoCommands.Filter(commands, At(marked, out var text)!, text);
}
