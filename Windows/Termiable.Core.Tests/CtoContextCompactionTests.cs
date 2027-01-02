using System.Text;
using System.Text.Json;
using Termiable.Core.Chatable;
using Termiable.Core.Cto;
using Xunit;

namespace Termiable.Core.Tests;

public sealed class CtoContextCompactionTests
{
    [Fact]
    public void SettingsDefaultAndJsonRoundTripPreserveThresholdAndHandoff()
    {
        var fresh = new CtoState();
        Assert.Equal(200_000, fresh.AutoCompactThresholdTokens);

        // Legacy JSON without autoCompactThresholdTokens defaults to 200k
        var legacy = JsonSerializer.Deserialize<CtoState>("""{"Agent":"claude"}""")!;
        Assert.Equal(200_000, legacy.AutoCompactThresholdTokens);

        fresh.AutoCompactThresholdTokens = 0;
        var disabledRoundTrip = JsonSerializer.Deserialize<CtoState>(JsonSerializer.Serialize(fresh))!;
        Assert.Equal(0, disabledRoundTrip.AutoCompactThresholdTokens);

        var handoff = new CtoContextCompactionHandoff(
            summary: "- Objectif : migration",
            recentExchanges: [new CtoCompactionExchange("Question", "Réponse")],
            previousContextTokens: 182_000);
        var transcript = new ChatableTranscriptDocument { PendingCompactionHandoff = handoff };
        var reloaded = JsonSerializer.Deserialize<ChatableTranscriptDocument>(JsonSerializer.Serialize(transcript))!;
        Assert.Equal("- Objectif : migration", reloaded.PendingCompactionHandoff?.Summary);
        Assert.Single(reloaded.PendingCompactionHandoff!.RecentExchanges);
        Assert.Equal(182_000, reloaded.PendingCompactionHandoff.PreviousContextTokens);

        transcript.MergeUsage(new ChatableUsageSummary(inputTokens: 190_000, outputTokens: 200), ChatableAgentKind.Claude);
        transcript.MergeUsage(new ChatableUsageSummary(inputTokens: 50_000, outputTokens: 100), ChatableAgentKind.Agy);
        transcript.ClearUsage(ChatableAgentKind.Claude);
        Assert.Null(transcript.GetUsage(ChatableAgentKind.Claude));
        Assert.Equal(50_000, transcript.GetUsage(ChatableAgentKind.Agy)?.TotalContextTokens);
    }

    [Fact]
    public void EffectiveThresholdClampsAt85PercentAcrossAllAgents()
    {
        Assert.Equal(
            ["Désactivé", "100 k", "150 k", "200 k", "300 k", "500 k"],
            CtoContextCompaction.PresetThresholds.Select(CtoContextCompaction.ThresholdLabel));

        // Disabled
        var disabled = CtoContextCompaction.Evaluate(
            new ChatableUsageSummary(inputTokens: 800_000),
            ChatableAgentKind.Agy,
            "gemini-4-neon-high",
            configuredThreshold: 0);
        Assert.False(disabled.ShouldCompact);
        Assert.Null(disabled.EffectiveThreshold);

        // AGY (1M window) uses full 200k threshold
        var agy = CtoContextCompaction.Evaluate(
            new ChatableUsageSummary(inputTokens: 199_999),
            ChatableAgentKind.Agy,
            "gemini-4-neon-high",
            configuredThreshold: 200_000);
        Assert.Equal(200_000, agy.EffectiveThreshold);
        Assert.False(agy.ShouldCompact);

        // Claude / Codex / OpenCode / Pi (200k window) clamp 200k threshold to 170k
        foreach (var agent in new[] { ChatableAgentKind.Claude, ChatableAgentKind.Codex, ChatableAgentKind.OpenCode, ChatableAgentKind.Pi })
        {
            var below = CtoContextCompaction.Evaluate(
                new ChatableUsageSummary(inputTokens: 169_999, cachedIncludedInInput: agent == ChatableAgentKind.Codex ? true : null),
                agent,
                modelHint: null,
                configuredThreshold: 200_000);
            Assert.Equal(170_000, below.EffectiveThreshold);
            Assert.False(below.ShouldCompact);

            var atClamp = CtoContextCompaction.Evaluate(
                new ChatableUsageSummary(inputTokens: 170_000, cachedIncludedInInput: agent == ChatableAgentKind.Codex ? true : null),
                agent,
                modelHint: null,
                configuredThreshold: 200_000);
            Assert.True(atClamp.ShouldCompact);
        }
    }

    [Fact]
    public void PerStepUsageAvoidsCumulativeInflationForAgyClaudeAndCodex()
    {
        // AGY step_update with both text_delta and usage + cumulative result
        var agy = new ChatableAgentClient.StreamAccumulator(ChatableAgentKind.Agy, null, "", static _ => { });
        agy.HandleLine("""{"event":"step_update","step_update":{"conversation_id":"c1","step_type":"agent_response","state":"DONE","text_delta":"\n","usage":{"input_tokens":2120,"output_tokens":3,"cache_read_tokens":14260}}}"""u8);
        agy.HandleLine("""{"event":"result","result":{"conversation_id":"c1","status":"SUCCESS","response":"OK","usage":{"input_tokens":22666,"output_tokens":47,"cache_read_tokens":41987}}}"""u8);
        var agyOk = Assert.IsType<ChatableTurnOutcome.Succeeded>(agy.Finish(0, ""));
        Assert.Equal(16_380, agyOk.Result.Usage?.TotalContextTokens);

        // Claude top-level assistant preserved, subagent ignored, result metadata merged
        var claude = new ChatableAgentClient.StreamAccumulator(ChatableAgentKind.Claude, null, "", static _ => { });
        claude.HandleLine("""{"type":"assistant","session_id":"s1","message":{"usage":{"input_tokens":1000,"cache_read_input_tokens":49000,"output_tokens":120},"content":[{"type":"text","text":"Fait"}]}}"""u8);
        claude.HandleLine("""{"type":"assistant","session_id":"s1","parent_tool_use_id":"toolu_sub","message":{"usage":{"input_tokens":200,"cache_read_input_tokens":3000,"output_tokens":40},"content":[{"type":"text","text":"Sub"}]}}"""u8);
        claude.HandleLine("""{"type":"result","is_error":false,"session_id":"s1","result":"Fait","total_cost_usd":0.12,"usage":{"input_tokens":4000,"cache_read_input_tokens":196000,"output_tokens":500},"modelUsage":{"claude-sonnet-4-6":{"contextWindow":200000}}}"""u8);
        var claudeOk = Assert.IsType<ChatableTurnOutcome.Succeeded>(claude.Finish(0, ""));
        Assert.Equal(50_000, claudeOk.Result.Usage?.TotalContextTokens);
        Assert.Equal(200_000, claudeOk.Result.Usage?.ContextWindow);
        Assert.Equal(0.12, claudeOk.Result.Usage?.CostUsd);

        // Codex rollout JSONL reader extracts exact last_token_usage + model_context_window
        var rollout = Encoding.UTF8.GetBytes("""{"type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":83806,"cached_input_tokens":74065,"output_tokens":44},"last_token_usage":{"input_tokens":20996,"cached_input_tokens":20924,"output_tokens":6,"reasoning_output_tokens":0},"model_context_window":258400}}}""");
        var codexUsage = CodexSessionUsageReader.ParseRolloutBytes(rollout);
        Assert.NotNull(codexUsage);
        Assert.Equal(20_996, codexUsage.TotalContextTokens);
        Assert.Equal(258_400, codexUsage.ContextWindow);
    }

    [Fact]
    public void HandoffKeepsFourRecentExchangesDeterministicFallbackAndManualCommandParsing()
    {
        Assert.True(CtoContextCompaction.TryParseManualCommand("/compact", out var bareFocus));
        Assert.Null(bareFocus);
        Assert.True(CtoContextCompaction.TryParseManualCommand("  /COMPACT les tests ", out var focus));
        Assert.Equal("les tests", focus);
        Assert.False(CtoContextCompaction.TryParseManualCommand("/compactor", out _));
        Assert.False(CtoContextCompaction.TryParseManualCommand("lance /compact", out _));

        var messages = new List<ChatableMessage>();
        for (var i = 1; i <= 6; i++)
        {
            messages.Add(new ChatableMessage
            {
                Role = ChatableMessageRole.User,
                Text = i == 5 ? "Long " + new string('X', 2000) : $"Demande {i}"
            });
            messages.Add(new ChatableMessage
            {
                Role = ChatableMessageRole.Assistant,
                Text = $"Réponse {i}"
            });
        }
        messages.Add(new ChatableMessage { Role = ChatableMessageRole.System, Text = "↳ Worker terminé" });

        var handoff = CtoContextCompaction.MakeHandoff(
            rawSummary: null,
            messages: messages,
            workers: [new CtoWorkerRecord { Name = "Build", Status = CtoWorkerStatus.Running, RelativePath = "app" }],
            focus: "le build",
            previousContextTokens: 205_400);

        Assert.Contains("le build", handoff.Summary);
        Assert.Contains("Build", handoff.Summary);
        Assert.Equal(4, handoff.RecentExchanges.Count);
        Assert.Equal("Demande 3", handoff.RecentExchanges[0].User);
        Assert.EndsWith("… [tronqué]", handoff.RecentExchanges[2].User);
        Assert.Equal("Demande 6", handoff.RecentExchanges[3].User);

        var formatted = CtoContextCompaction.FormatHandoffSection(handoff);
        Assert.Contains("[Reprise de contexte CTO — Session précédente compactée]", formatted);
        Assert.Contains("Demande 3", formatted);
        var exchangesIdx = formatted.IndexOf("### Derniers échanges récents", StringComparison.Ordinal);
        Assert.True(exchangesIdx > 0);
        Assert.DoesNotContain("Demande 1", formatted[exchangesIdx..]);
        Assert.DoesNotContain("Demande 2", formatted[exchangesIdx..]);
        Assert.Equal("Contexte compacté · nouveau thread (205.4k tok)", CtoContextCompaction.SeparatorText(205_400));
        Assert.True(CtoContextCompaction.IsCompactionSeparator(CtoContextCompaction.SeparatorText(205_400)));
    }

    [Fact]
    public void FormatWorkerRosterCapsClosedWorkersTo15MostRecentAndKeepsAllOpenWorkers()
    {
        var baseTime = new DateTimeOffset(2027, 1, 1, 10, 0, 0, TimeSpan.Zero);
        var active = new CtoWorkerRecord { Name = "Actif", Status = CtoWorkerStatus.Running, UpdatedAt = baseTime };
        var errored = new CtoWorkerRecord { Name = "Erreur", Status = CtoWorkerStatus.Error, UpdatedAt = baseTime };
        var closed = Enumerable.Range(1, 19).Select(i => new CtoWorkerRecord
        {
            Name = $"Closed {i:D2}",
            Status = CtoWorkerStatus.Done,
            UpdatedAt = baseTime.AddMinutes(i),
            ClosedAt = baseTime.AddMinutes(i)
        }).ToArray();

        var roster = CtoPromptBuilder.FormatWorkerRoster([active, errored, .. closed.Reverse()]);
        Assert.Contains("`Actif`", roster);
        Assert.Contains("`Erreur`", roster);
        for (var i = 19; i >= 5; i--)
            Assert.Contains($"`Closed {i:D2}`", roster);
        for (var i = 1; i <= 4; i++)
            Assert.DoesNotContain($"`Closed {i:D2}`", roster);
        Assert.Contains("4 autres workers clôturés masqués", roster);
        Assert.Contains("cto_worker_list", roster);
        Assert.Contains("cto_worker_read", roster);

        var exact15 = CtoPromptBuilder.FormatWorkerRoster(closed.Take(15).ToArray());
        Assert.DoesNotContain("masqué", exact15);
    }
}
