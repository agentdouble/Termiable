using System.Text;
using Termiable.Core.Agents;
using Termiable.Core.Chatable;
using Termiable.Core.Execution;
using Termiable.Core.Identity;
using Xunit;
using static Termiable.Core.Chatable.ChatableAgentKind;

namespace Termiable.Core.Tests;

/// <summary>OpenCode and Pi: same behaviour as <c>OpenCodeAndPiAgentTests.swift</c>.</summary>
public sealed class OpenCodePiTests
{
    private static (ChatableTurnOutcome Outcome, List<ChatableStreamUpdate> Updates) Play(
        ChatableAgentKind agent, int exitCode, string stderr, params string[] lines)
    {
        List<ChatableStreamUpdate> updates = [];
        var accumulator = new ChatableAgentClient.StreamAccumulator(agent, null, "", updates.Add);
        foreach (var line in lines) accumulator.HandleLine(Encoding.UTF8.GetBytes(line));
        return (accumulator.Finish(exitCode, stderr), updates);
    }

    private static string[] Log(List<ChatableStreamUpdate> updates) =>
        updates.OfType<ChatableStreamUpdate.ActivityLog>().Select(static log => log.Entry).ToArray();

    // MARK: Streams

    [Fact]
    public void ReadsAnOpenCodeTurn()
    {
        var (outcome, updates) = Play(OpenCode, 0, "",
            """{"type":"step_start","sessionID":"ses_1","part":{"type":"step-start","providerID":"anthropic","modelID":"claude-sonnet-5-6"}}""",
            """{"type":"text","sessionID":"ses_1","part":{"type":"text","text":"Je regarde."}}""",
            """{"type":"tool_use","sessionID":"ses_1","part":{"tool":"read","state":{"status":"completed","input":{"filePath":"C:\\app\\Program.cs"},"output":"a\nb"}}}""",
            """{"type":"tool_use","sessionID":"ses_1","part":{"tool":"bash","state":{"status":"error","input":{"command":"dotnet test\nautre"},"error":"échec"}}}""",
            """{"type":"step_finish","sessionID":"ses_1","part":{"reason":"tool-calls","tokens":{"input":10,"output":5,"reasoning":2,"cache":{"read":100,"write":20}},"cost":0.01}}""",
            "ligne qui n’est pas du JSON",
            """{"type":"text","sessionID":"ses_1","part":{"type":"text","text":"C’est corrigé."}}""",
            """{"type":"step_finish","sessionID":"ses_1","part":{"reason":"stop"}}""");

        var result = Assert.IsType<ChatableTurnOutcome.Succeeded>(outcome).Result;
        Assert.Equal("ses_1", result.ConversationId);
        Assert.Equal("Je regarde.\n\nC’est corrigé.", result.ResponseText);
        Assert.Equal("C’est corrigé.", result.Conclusion);
        Assert.Equal((10, 7, 120, 0.01), (result.Usage!.InputTokens, result.Usage.OutputTokens, result.Usage.CachedInputTokens, result.Usage.CostUsd));
        Assert.Equal(["Lecture de Program.cs", "Commande : dotnet test"], Log(updates));
        Assert.Contains(new ChatableStreamUpdate.LiveOutput("échec"), updates);
        Assert.Contains(new ChatableStreamUpdate.Model("anthropic/claude-sonnet-5-6"), updates);
    }

    [Theory]
    [InlineData("""{"type":"error","sessionID":"s","error":{"name":"APIError","data":{"message":"Crédit épuisé"}}}""", "Crédit épuisé")]
    [InlineData("""{"type":"error","error":{"name":"UnknownError"}}""", "UnknownError")]
    [InlineData("""{"type":"error","error":"Refusé"}""", "Refusé")]
    public void AnOpenCodeErrorFailsTheTurn(string line, string message) =>
        Assert.Equal(new ChatableTurnOutcome.Failed(message), Play(OpenCode, 0, "", line).Outcome);

    [Fact]
    public void ErrorsLoseTheirColours() => Assert.Equal(
        new ChatableTurnOutcome.Failed("Error: modèle inconnu"), Play(OpenCode, 1, "\u001b[91m\u001b[1mError: \u001b[0mmodèle inconnu\n").Outcome);

    [Fact]
    public void ReadsAPiTurn()
    {
        var (outcome, updates) = Play(Pi, 0, "",
            """{"type":"session","version":3,"id":"0198-abc","cwd":"/tmp"}""",
            """{"type":"message_start","message":{"role":"assistant","provider":"openai","model":"gpt-6-luna"}}""",
            """{"type":"message_update","assistantMessageEvent":{"type":"thinking_delta","delta":"…"}}""",
            """{"type":"message_update","assistantMessageEvent":{"type":"text_delta","delta":"Je "}}""",
            """{"type":"message_update","assistantMessageEvent":{"type":"text_delta","delta":"cherche."}}""",
            """{"type":"tool_execution_start","toolName":"grep","args":{"pattern":"TODO"}}""",
            """{"type":"tool_execution_end","toolName":"grep","result":{"content":[{"type":"text","text":"a.cs:1"}]}}""",
            """{"type":"message_end","message":{"role":"user","content":"non"}}""",
            """{"type":"message_update","assistantMessageEvent":{"type":"text_delta","delta":"Terminé."}}""",
            """{"type":"message_end","message":{"role":"assistant","content":[{"type":"text","text":"Terminé."}],"usage":{"input":3,"output":4,"cacheRead":5,"cacheWrite":6,"cost":{"total":0.2}}}}""",
            """{"type":"agent_end","messages":[]}""");

        var result = Assert.IsType<ChatableTurnOutcome.Succeeded>(outcome).Result;
        Assert.Equal(("0198-abc", "Je cherche.\n\nTerminé.", "Terminé."), (result.ConversationId, result.ResponseText, result.Conclusion));
        Assert.Equal((3, 4, 11, 0.2), (result.Usage!.InputTokens, result.Usage.OutputTokens, result.Usage.CachedInputTokens, result.Usage.CostUsd));
        Assert.Equal(["Recherche « TODO »"], Log(updates));
        Assert.Contains(new ChatableStreamUpdate.LiveOutput("a.cs:1"), updates);
        Assert.Contains(new ChatableStreamUpdate.Model("openai/gpt-6-luna"), updates);
    }

    [Fact]
    public void PiMessagesCanComeInOnePiece()
    {
        var (outcome, _) = Play(Pi, 0, "",
            """{"type":"message_end","message":{"role":"assistant","content":"Bonjour"}}""", """{"type":"agent_settled"}""");
        Assert.Equal("Bonjour", Assert.IsType<ChatableTurnOutcome.Succeeded>(outcome).Result.ResponseText);
    }

    private const string PiFailure = """{"type":"message_end","message":{"role":"assistant","stopReason":"error","errorMessage":"Surcharge"}}""";

    [Fact]
    public void APiErrorFailsTheTurnUnlessARetrySucceeds()
    {
        Assert.Equal(new ChatableTurnOutcome.Failed("Surcharge"), Play(Pi, 0, "", PiFailure, """{"type":"agent_end"}""").Outcome);

        var (outcome, updates) = Play(Pi, 0, "", PiFailure,
            """{"type":"agent_end","willRetry":true}""",
            """{"type":"auto_retry_start","attempt":1,"maxAttempts":3}""",
            """{"type":"message_update","assistantMessageEvent":{"type":"text_delta","delta":"Voilà."}}""",
            """{"type":"auto_retry_end","success":true}""",
            """{"type":"agent_end"}""");
        Assert.IsType<ChatableTurnOutcome.Succeeded>(outcome);
        Assert.Contains(new ChatableStreamUpdate.Activity("Nouvelle tentative (1/3)…"), updates);

        Assert.Equal(new ChatableTurnOutcome.Failed("Abandon"), Play(Pi, 0, "", PiFailure,
            """{"type":"auto_retry_start"}""", """{"type":"auto_retry_end","success":false,"finalError":"Abandon"}""", """{"type":"agent_end"}""").Outcome);
    }

    // MARK: Commands

    private static string Command(ChatableAgentKind agent, string? model, string? effort, params string[] images) =>
        string.Join(' ', ChatableAgentClient.BuildCliInvocation(agent, "tâche", "/tmp", "id-1", images, model, effort, posixPaths: true).Arguments);

    [Fact]
    public void BuildsTheirCommands()
    {
        Assert.Equal("run --format json --auto --session id-1 --model a/b#high --file /i.png", Command(OpenCode, "a/b", "high", "/i.png"));
        Assert.Equal("run --format json --auto --session id-1 --model a/b#low", Command(OpenCode, "a/b#low", "high"));
        Assert.Equal("run --format json --auto --session id-1", Command(OpenCode, null, "high"));
        Assert.Equal("--mode json -p --session id-1 --model a/b --thinking high @/i.png", Command(Pi, "a/b", "high", "/i.png"));
    }

    /// <summary>As an argument, OpenCode quotes the message and Pi can take it for a file.</summary>
    [Theory]
    [InlineData(OpenCode)]
    [InlineData(Pi)]
    public void ReadTheirMessageFromTheStandardInput(ChatableAgentKind agent)
    {
        var (arguments, input) = ChatableAgentClient.BuildCliInvocation(agent, "@a.cs explique", "/tmp", null, [], null, null, posixPaths: false);
        Assert.Equal("@a.cs explique", input);
        Assert.DoesNotContain(arguments, static argument => argument.Contains("explique", StringComparison.Ordinal));
    }

    [Fact]
    public void ResumesTheirConversations()
    {
        Assert.Equal("cd '/tmp' && opencode --session 'x'", ChatableAgentClient.BuildResumeTerminalCommand("opencode", "x", "/tmp", usesPowerShell: false));
        Assert.EndsWith("pi --session 'x'", ChatableAgentClient.BuildResumeTerminalCommand("pi", "x", @"C:\tmp", usesPowerShell: true));
    }

    [Theory]
    [InlineData("""endLocal & goto #_undefined_# 2>NUL || title %COMSPEC% & "%_prog%"  "%dp0%\node_modules\@openai\codex\bin\codex.js" %*""", @"node_modules\@openai\codex\bin\codex.js")]
    [InlineData("""  "%~dp0\node.exe"  "%~dp0\node_modules\pi\dist\cli.mjs" %*""", @"node_modules\pi\dist\cli.mjs")]
    [InlineData("""& "%_prog%"  "%dp0%\node_modules\opencode-ai\bin\opencode" %*""", @"node_modules\opencode-ai\bin\opencode")]
    [InlineData("""& "%dp0%\node_modules\opencode-ai\bin\opencode.exe"   %*""", @"node_modules\opencode-ai\bin\opencode.exe")]
    [InlineData("""& "%_prog%" "%dp0%\node_modules\outil\run.sh" %*""", null)]
    [InlineData("""@"C:\Outils\codex.exe" %*""", null)]
    public void ReadsTheProgramBehindAnNpmCommand(string shim, string? target) =>
        Assert.Equal(target, NpmShim.Target("@ECHO off\r\n  SET \"_prog=%dp0%\\node.exe\"\r\n" + shim + "\r\n"));

    // MARK: Settings and models

    [Fact]
    public void ReadsTheOpenCodeSettingsWithTheirComments()
    {
        const string settings = """
            {
              // Modèle habituel
              "model": "anthropic/claude-sonnet-5-6#high", /* et son effort */
              "provider": {
                "local": { "models": { "qwen": { "name": "Qwen // local" }, "llama": {}, } },
              },
            }
            """;
        var unknown = OpenCodePiConfig.OpenCodeSnapshot(settings, null);
        Assert.Equal(("anthropic/claude-sonnet-5-6", "high", false), (unknown.ConfiguredModel, unknown.ConfiguredEffort, unknown.HasModelCatalog));
        Assert.Equal(["anthropic/claude-sonnet-5-6", "local/llama", "Qwen // local (local)"], unknown.AvailableModels.Select(static model => model.Label));

        var listed = OpenCodePiConfig.OpenCodeSnapshot(settings, "opencode/big-pickle\r\n\u001b[1mopenai/gpt\u001b[0m\nMise à jour : https://opencode.ai/x\nopenai/gpt\n");
        Assert.True(listed.HasModelCatalog);
        Assert.Equal(["opencode/big-pickle", "openai/gpt"], listed.AvailableModels.Select(static model => model.Id));
        Assert.Equal(["low", "medium", "high", "xhigh", "max"], listed.AvailableEfforts);
        Assert.Empty(OpenCodePiConfig.OpenCodeSnapshot("{ cassé", null).AvailableModels);
    }

    [Fact]
    public void ReadsThePiSettingsAndTable()
    {
        const string table = """
            provider   model              context  max-out  thinking  images
            anthropic  claude-sonnet-5-6  1M       64K      yes       yes
            local      qwen               32K      8K       no        no
            Warning: réseau absent
            """;
        var pi = OpenCodePiConfig.PiSnapshot("""{"defaultProvider":"local","defaultModel":"qwen","defaultThinkingLevel":"off"}""", null, table);
        Assert.Equal(("local/qwen", "off", true), (pi.ConfiguredModel, pi.ConfiguredEffort, pi.HasModelCatalog));
        Assert.Equal(["anthropic/claude-sonnet-5-6", "local/qwen"], pi.AvailableModels.Select(static model => model.Id));
        Assert.Null(pi.Option("anthropic/claude-sonnet-5-6")!.Efforts);
        Assert.Empty(pi.Option("local/qwen")!.Efforts!);
        Assert.Equal("Désactivé", ChatableAgentConfig.FormatEffortLabel("off"));

        var custom = OpenCodePiConfig.PiSnapshot(null, """{"providers":{"local":{"models":[{"id":"qwen","reasoning":false}]}}}""", "No models available. Use /login");
        Assert.False(custom.HasModelCatalog);
        Assert.Equal("local/qwen", Assert.Single(custom.AvailableModels).Id);
    }

    [Theory]
    [InlineData(Pi, "No models available. Use /login to log into a provider", 0, true)]
    [InlineData(Pi, "provider model\nopenai gpt", 0, false)]
    [InlineData(Pi, "Missing API key", 1, true)]
    [InlineData(OpenCode, "Error: No providers configured", 1, true)]
    [InlineData(OpenCode, "opencode/login-model", 0, false)]
    public void KnowsWhenTheyAreSignedOut(ChatableAgentKind agent, string output, int code, bool signedOut) =>
        Assert.Equal(signedOut, ChatableAgentAvailability.SaysSignedOut(agent, output, code));

    // MARK: Names

    [Fact]
    public void AreAgentsLikeTheOthersExceptForQuotas()
    {
        foreach (var (kind, slug, title) in new[] { (OpenCode, "opencode", "OpenCode"), (Pi, "pi", "Pi") })
        {
            Assert.Equal(kind, ChatableAgentExtensions.TryParseAgent(slug));
            Assert.Equal((slug, title, slug), (kind.ToWireName(), kind.DisplayTitle(), kind.ProgramApplication()));
            Assert.True(SessionAgentKindExtensions.TryParse(slug, out var session));
            Assert.Equal((slug, title), (session.ToSlug(), session.ToDisplayName()));
            Assert.DoesNotContain(session, SessionAgentKindExtensions.UsageProviders);
            Assert.NotEqual(AgentVectorIcons.PathFor("codex"), AgentVectorIcons.PathFor(slug));
        }
        Assert.Equal(Pi, ChatableAgentExtensions.ParseAgent("pi-coding-agent"));
        Assert.Equal(5, SessionAgentKindExtensions.All.Count);
    }
}
