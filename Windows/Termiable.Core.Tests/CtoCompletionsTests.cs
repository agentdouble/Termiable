using System.Text;
using System.Text.Json;
using Termiable.Core.Chatable;
using Termiable.Core.Cto;
using Xunit;

namespace Termiable.Core.Tests;

/// <summary>What is kept of a finished worker, and how CTO hears about it.</summary>
public sealed class CtoCompletionsTests
{
    private const string FirstStep = "Je commence par lire le projet et sa documentation.";
    private const string SecondStep = "Compilation réussie. Je lance les tests.";
    private const string Conclusion = "Le menu s’ouvre maintenant au clavier.\n\n**Vérifié**\n- 15 tests sur 15\n\n- Commit : `5cc4514`";

    // -- The conclusion of a turn --------------------------------------------------------------

    [Fact]
    public void ClaudeConcludesWithItsLastMessage()
    {
        var result = Read(ChatableAgentKind.Claude,
            ClaudeText(FirstStep), ClaudeTool("Read"), ClaudeText(SecondStep), ClaudeTool("Bash"),
            ClaudeText("Le menu s’ouvre maintenant"), ClaudeText(Conclusion["Le menu s’ouvre maintenant".Length..]),
            new { type = "result", subtype = "success", is_error = false, result = Conclusion });
        Assert.Equal(Conclusion, result.Conclusion);
        // The whole turn stays readable in the worker.
        Assert.StartsWith(FirstStep, result.ResponseText);
        Assert.Contains(SecondStep, result.ResponseText);
    }

    [Theory]
    [InlineData("")]
    [InlineData("\n")]
    public void AgyConcludesWithItsLastMessageAlthoughItsResultHoldsTheSteps(string stepEnd)
    {
        var result = Read(ChatableAgentKind.Agy,
            AgyText(FirstStep + stepEnd), AgyTool("ACTIVE"), AgyTool("DONE"),
            AgyText(SecondStep + stepEnd), AgyTool("ACTIVE"), AgyTool("DONE"),
            AgyText(Conclusion[..30]), AgyText(Conclusion[30..] + "\n"),
            new
            {
                @event = "result",
                result = new { conversation_id = "c", status = "SUCCESS", response = $"{FirstStep}\n{SecondStep}\n{Conclusion}\n" }
            });
        Assert.Equal(Conclusion, result.Conclusion);
        Assert.StartsWith(FirstStep, result.ResponseText);
    }

    [Fact]
    public void CodexConcludesWithItsLastMessage()
    {
        var result = Read(ChatableAgentKind.Codex,
            CodexText(FirstStep), CodexText(SecondStep), CodexText(Conclusion), new { type = "turn.completed" });
        Assert.Equal(Conclusion, result.Conclusion);
        Assert.StartsWith(FirstStep, result.ResponseText);
    }

    [Fact]
    public void ATurnWithoutStepsIsItsConclusion()
    {
        var result = Read(ChatableAgentKind.Claude,
            ClaudeTool("Read"), ClaudeText(Conclusion), new { type = "result", subtype = "success", is_error = false, result = Conclusion });
        Assert.Equal(Conclusion, result.Conclusion);
        Assert.Equal(Conclusion, result.ResponseText);
    }

    [Fact]
    public void AResultThatWasNotStreamedIsTheConclusion() =>
        Assert.Equal(Conclusion, Read(ChatableAgentKind.Claude,
            ClaudeText(FirstStep), ClaudeTool("Read"),
            new { type = "result", subtype = "success", is_error = false, result = Conclusion }).Conclusion);

    // -- Workers saved before their conclusion was kept ----------------------------------------

    [Theory]
    [InlineData("\n\n")]
    [InlineData("\n")]
    public void AnEarlierWorkerShowsItsConclusion(string betweenSteps)
    {
        var journal = $"{FirstStep}{betweenSteps}{SecondStep}{betweenSteps}{Conclusion}";
        var worker = Saved(journal, activities: ["Read"]);
        worker.RestoreFromDisk();
        Assert.Equal(Conclusion, worker.LastSummary);
        Assert.Equal(journal, worker.Turns[0].Response);
        worker.RestoreFromDisk();
        Assert.Equal(Conclusion, worker.LastSummary);
    }

    [Fact]
    public void OnlyAJournalIsShortened()
    {
        const string answer = "Un premier paragraphe.\n\nUn deuxième.\n\n- une liste";
        var withoutTools = Saved(answer, activities: []);
        withoutTools.RestoreFromDisk();
        Assert.Equal(answer, withoutTools.LastSummary);

        var recent = Saved(answer, activities: ["Read"]);
        recent.Turns[0].Conclusion = answer;
        recent.RestoreFromDisk();
        Assert.Equal(answer, recent.LastSummary);
    }

    [Theory]
    [InlineData(null, "")]
    [InlineData("Une étape.\n\nLa fin.", "La fin.")]
    [InlineData("## Fait\n\nTout passe.", "## Fait\n\nTout passe.")]
    public void TheConclusionIsFoundInAJournal(string? journal, string conclusion) =>
        Assert.Equal(conclusion, CtoText.ConclusionIn(journal));

    // -- Short forms ---------------------------------------------------------------------------

    [Theory]
    [InlineData("court", 10, "court")]
    [InlineData("exactement", 10, "exactement")]
    [InlineData("deux mots", 4, "deux…")]
    [InlineData("deux mots", 6, "deux…")]
    [InlineData("Un, deux, trois", 9, "Un, deux…")]
    [InlineData("anticonstitutionnellement", 4, "anti…")]
    public void ATextIsCutBetweenWords(string text, int limit, string expected) =>
        Assert.Equal(expected, CtoText.Shorten(text, limit));

    [Fact]
    public void NoLimitCutsAWordOrACharacter()
    {
        var words = Conclusion.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries);
        for (var limit = 5; limit < Conclusion.Length; limit++)
        {
            var kept = CtoText.Shorten(Conclusion, limit, "").Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries);
            Assert.Equal(words.Take(kept.Length - 1), kept.SkipLast(1));
            Assert.StartsWith(kept[^1], words[kept.Length - 1]);
            Assert.True(words[kept.Length - 1].TrimEnd(',', ';', ':', '—') == kept[^1].TrimEnd(',', ';', ':', '—') || kept.Length == 1);
        }
        Assert.Equal("🙂…", CtoText.Shorten("🙂🙂🙂", 3));
    }

    [Theory]
    [InlineData("## Résultat\n\n**Menu** ouvert avec [le guide](https://exemple.test) et `Entrée`.", "Menu ouvert avec le guide et Entrée.")]
    [InlineData("## Résultat", "Résultat")]
    [InlineData("  \n", null)]
    public void ACardShowsPlainText(string text, string? headline) => Assert.Equal(headline, CtoText.Headline(text));

    [Fact]
    public void WhatTheControlToolsReturnIsCutBetweenWords()
    {
        var worker = new CtoWorkerRecord { Status = CtoWorkerStatus.Done, LastSummary = string.Join(' ', Enumerable.Repeat("conclusion", 200)) };
        var summary = (string)worker.ToControlDictionary()["last_summary"]!;
        Assert.EndsWith("conclusion\n… [tronqué]", summary);
        Assert.DoesNotContain("conclusio ", CtoPromptBuilder.FormatWorkerRoster([worker]));
        Assert.EndsWith("conclusion…", CtoPromptBuilder.FormatWorkerRoster([worker]));
    }

    // -- Waking CTO ----------------------------------------------------------------------------

    [Fact]
    public void FinishedWorkersWaitForTheEndOfTheAnswerAndAreReportedTogether()
    {
        var completions = new CtoCompletions();
        var first = Finished("Tests");
        var second = Finished("Build", CtoWorkerStatus.Error);
        completions.Add(first);
        completions.Add(second);
        completions.Add(first);

        Assert.Empty(completions.Take(answering: true));
        Assert.Equal([second, first], completions.Take(answering: false));
        Assert.Empty(completions.Take(answering: false));
    }

    [Fact]
    public void AWorkerSentBackToWorkReportsWhenItFinishesAgain()
    {
        var completions = new CtoCompletions();
        var worker = Finished("Tests");
        completions.Add(worker);
        worker.Status = CtoWorkerStatus.Running;
        Assert.Empty(completions.Take(answering: false));
        worker.Status = CtoWorkerStatus.Done;
        completions.Add(worker);
        Assert.Equal([worker], completions.Take(answering: false));
    }

    [Fact]
    public void ANewConversationForgetsThem()
    {
        var completions = new CtoCompletions();
        completions.Add(Finished("Tests"));
        completions.Clear();
        Assert.Empty(completions.Take(answering: false));
    }

    [Fact]
    public void TheConversationKeepsOneLine()
    {
        var done = Finished("Tests");
        var failed = Finished("Build", CtoWorkerStatus.Error);
        Assert.Equal("↳ Tests (Claude) terminé", CtoCompletions.Describe([done]));
        Assert.Equal("↳ Build (Claude) en erreur", CtoCompletions.Describe([failed]));
        Assert.Equal("↳ 2 agents terminés : Tests, Build (en erreur)", CtoCompletions.Describe([done, failed]));
    }

    [Theory]
    [InlineData(false, false)]
    [InlineData(false, true)]
    [InlineData(true, false)]
    public void CtoIsAskedToReportTheConclusion(bool detailed, bool goal)
    {
        var worker = Finished("Tests");
        worker.LastSummary = Conclusion;
        worker.Turns = [new CtoWorkerTurn { Response = $"{FirstStep}\n\n{Conclusion}", Conclusion = Conclusion }];
        var prompt = CtoPromptBuilder.BuildWorkerCompletion(
            [worker], [worker], Guid.NewGuid(), detailed, new CtoWorkerSettings(), ChatableAgentKind.Claude, goalMode: goal);

        Assert.StartsWith("[Événement CTO — Fin d’exécution d’agent(s)", prompt);
        Assert.Contains(Conclusion, prompt);
        Assert.DoesNotContain(FirstStep, prompt);
        Assert.Contains(detailed ? "compte-rendu complet et détaillé" : "compte-rendu court et direct", prompt);
        Assert.Equal(goal, prompt.Contains("[Mode Goal actif]", StringComparison.Ordinal));
    }

    [Fact]
    public void WithoutCtoTheConclusionsAreShown()
    {
        var done = Finished("Tests");
        done.LastSummary = Conclusion;
        var failed = Finished("Build", CtoWorkerStatus.Error);
        failed.LastError = "code 1";
        Assert.Equal($"**Tests**\n\n{Conclusion}\n\n**Build**\n\ncode 1", CtoCompletions.Results([done, failed]));
    }

    [Fact]
    public void AnEventKeepsItsRoleOnDisk()
    {
        var json = JsonSerializer.Serialize(new ChatableMessage { Role = ChatableMessageRole.System, Text = "↳" });
        Assert.Contains("\"system\"", json);
        Assert.Equal(ChatableMessageRole.System, JsonSerializer.Deserialize<ChatableMessage>(json)!.Role);
    }

    // -- What the agents print -----------------------------------------------------------------

    private static ChatableTurnResult Read(ChatableAgentKind agent, params object[] events)
    {
        var turn = new ChatableAgentClient.StreamAccumulator(agent, null, "", static _ => { });
        foreach (var entry in events)
            turn.HandleLine(Encoding.UTF8.GetBytes(JsonSerializer.Serialize(entry)));
        return Assert.IsType<ChatableTurnOutcome.Succeeded>(turn.Finish(0, "")).Result;
    }

    private static object ClaudeText(string text) => new
    {
        type = "stream_event",
        @event = new { type = "content_block_delta", index = 0, delta = new { type = "text_delta", text } }
    };

    private static object ClaudeTool(string name) => new
    {
        type = "assistant",
        message = new { content = new[] { new { type = "tool_use", id = "t", name, input = new { file_path = "a.txt" } } } }
    };

    private static object AgyText(string text) => new
    {
        @event = "step_update",
        step_update = new { conversation_id = "c", state = "ACTIVE", step_type = "agent_response", text_delta = text }
    };

    private static object AgyTool(string state) => new
    {
        @event = "step_update",
        step_update = new { conversation_id = "c", state, step_type = "tool", tool_name = "read_file", tool_info = new { name = "read_file" } }
    };

    private static object CodexText(string text) => new { type = "item.completed", item = new { type = "agent_message", text } };

    private static CtoWorkerRecord Saved(string journal, List<string> activities) => new()
    {
        Status = CtoWorkerStatus.Done,
        LastSummary = journal,
        Turns = [new CtoWorkerTurn { Response = journal, Activities = activities }]
    };

    private static CtoWorkerRecord Finished(string name, CtoWorkerStatus status = CtoWorkerStatus.Done) =>
        new() { Name = name, Agent = ChatableAgentKind.Claude, Status = status };
}
