using System.Text;
using System.Text.Json;
using Termiable.Core.Control;
using Termiable.Core.Chatable;
using Termiable.Core.Cto;
using Termiable.Core.Execution;
using Termiable.Core.Workspace;
using Xunit;

namespace Termiable.Core.Tests;

/// <summary>Expected files are the ones of <c>CTOStrategyMemoryTests.swift</c>: both apps share the same notes.</summary>
public sealed class CtoStrategyMemoryTests : IDisposable
{
    private readonly DirectoryInfo root = Directory.CreateTempSubdirectory("cto-strategy-");
    private readonly CtoScopeTarget termia = new() { Label = "Termiable", Directory = "/work/termia" };
    private const string Note = "termia/Strategie CTO - termia.md";

    private const string Edited = """
        ---
        created: 2026-12-01
        updated: 2026-12-01
        owner: Jeremy
        ---

        # Ma stratégie

        Texte libre.

        ## Roadmap
        1. Linux
        2. iOS

        ## Idées personnelles

        ```markdown
        ## Blocages
        exemple
        ```

        ## AVANCEMENT

        - 2026-12-01 — Début.
          Détail indenté.
        ## Dette technique

        Un paragraphe.
        """;

    public CtoStrategyMemoryTests() => root.CreateSubdirectory("Projects");

    public void Dispose() => root.Delete(recursive: true);

    private CtoStrategyMemory Memory(int day = 2, CtoStrategySync? sync = null) =>
        new(root.FullName, sync, () => new DateTime(2027, 1, day, 12, 0, 0));

    private string At(string relative) => Path.Combine(root.FullName, "Projects", relative);

    private void Write(string relative, string text)
    {
        Directory.CreateDirectory(Path.GetDirectoryName(At(relative))!);
        File.WriteAllText(At(relative), text);
    }

    private string Text(string relative) => File.ReadAllText(At(relative));

    [Fact]
    public void FirstEntryCreatesOneDedicatedNoteBesideTheExistingOnes()
    {
        Write("termia/termia.md", "# Mimpli\n\n## Roadmap\n\nNotes longues.\n");
        Assert.False(Memory().Read(termia).Exists);
        Assert.Single(Directory.GetFiles(At("termia")));

        Assert.True(Memory().Update(termia, CtoStrategySection.Decisions, "Une fiche par projet.").Changed);
        Assert.Equal("""
            ---
            title: "Stratégie CTO — termia"
            aliases: ["Stratégie CTO termia"]
            created: 2027-01-02
            updated: 2027-01-02
            tags: [projet, strategie, cto]
            ---

            # Stratégie CTO — termia

            Fiche générale : [[Projects/termia/termia|termia]]

            ## Décisions architecturales

            - 2027-01-02 — Une fiche par projet.

            """.ReplaceLineEndings("\n"), Text(Note));
        Assert.Equal("# Mimpli\n\n## Roadmap\n\nNotes longues.\n", Text("termia/termia.md"));
    }

    [Fact]
    public void SectionsAreWrittenInOrderAndReadBack()
    {
        foreach (var section in CtoStrategySections.All.Reverse())
            Memory().Update(termia, section, $"Entrée {section.ToWireName()}");
        var note = Memory().Read(termia);
        Assert.Equal("- Entrée roadmap", note.Bodies[CtoStrategySection.Roadmap]);
        Assert.Equal("- 2027-01-02 — Entrée decisions", note.Bodies[CtoStrategySection.Decisions]);
        Assert.Equal("- Entrée blockers", note.Bodies[CtoStrategySection.Blockers]);
        Assert.Equal(
            ["## Roadmap", "## Décisions architecturales", "## Avancement", "## Dette technique", "## Blocages"],
            Text("Termiable/Strategie CTO - Termiable.md").Split('\n').Where(static line => line.StartsWith("## ")));
    }

    [Fact]
    public void MissingVaultIsReportedAndNeverCreated()
    {
        var absent = Path.Combine(root.FullName, "absent");
        var memory = new CtoStrategyMemory(absent);
        Assert.Null(memory.Index([termia], TimeSpan.FromSeconds(5)));
        Assert.Throws<InvalidOperationException>(() => memory.Read(termia));
        Assert.Throws<InvalidOperationException>(() => memory.Update(termia, CtoStrategySection.Debt, "x"));
        Assert.False(Directory.Exists(absent));
    }

    [Theory]
    [InlineData("\n")]
    [InlineData("\r\n")]
    public void AppendOnlyAddsItsLinesToANoteEditedInObsidian(string newline)
    {
        var edited = Edited.ReplaceLineEndings("\n");
        Write(Note, edited.ReplaceLineEndings(newline));
        Memory().Update(termia, CtoStrategySection.Progress, "Livré.\nAvec preuve.");
        Memory().Update(termia, CtoStrategySection.Debt, "- Tests lents");
        Memory().Update(termia, CtoStrategySection.Blockers, "Compte Apple");
        var expected = edited
            .Replace("updated: 2026-12-01", "updated: 2027-01-02")
            .Replace("  Détail indenté.\n", "  Détail indenté.\n- 2027-01-02 — Livré.\n  Avec preuve.\n\n")
            + "\n\n- Tests lents\n\n## Blocages\n\n- Compte Apple\n";
        Assert.Equal(expected.ReplaceLineEndings(newline), Text(Note));
    }

    [Fact]
    public void ReplaceNeedsTheRevisionOfTheCurrentSection()
    {
        Write(Note, Edited.ReplaceLineEndings("\n"));
        Assert.Contains("revision", Assert.Throws<InvalidOperationException>(
            () => Memory().Update(termia, CtoStrategySection.Roadmap, "iOS", replace: true)).Message);
        var outdated = Memory().Read(termia).Revision(CtoStrategySection.Roadmap);
        Write(Note, Text(Note).Replace("2. iOS", "2. Android"));
        Assert.Contains("a changé", Assert.Throws<InvalidOperationException>(
            () => Memory().Update(termia, CtoStrategySection.Roadmap, "iOS", replace: true, outdated)).Message);
        Assert.Contains("2. Android", Text(Note));

        var current = Memory().Read(termia).Revision(CtoStrategySection.Roadmap);
        Memory().Update(termia, CtoStrategySection.Roadmap, "1. iOS", replace: true, current);
        Assert.Contains("## Roadmap\n\n1. iOS\n\n## Idées personnelles\n\n```markdown\n## Blocages\nexemple\n```", Text(Note));
        Assert.Contains("owner: Jeremy", Text(Note));

        Memory().Update(termia, CtoStrategySection.Progress, "", replace: true, Memory().Read(termia).Revision(CtoStrategySection.Progress));
        Assert.DoesNotContain("AVANCEMENT", Text(Note));
        Assert.Equal("Un paragraphe.", Memory().Read(termia).Bodies[CtoStrategySection.Debt]);
    }

    [Fact]
    public void SectionDuplicatedByAMergeIsReadWholeAndReplacedOnce()
    {
        Write(Note, "# S\n\n## Blocages\n\n- A\n\n## Roadmap\n\n- R\n\n## Blocages\n\n- B\n");
        var note = Memory().Read(termia);
        Assert.Equal("- A\n- B", note.Bodies[CtoStrategySection.Blockers]);
        Memory().Update(termia, CtoStrategySection.Blockers, "- C", replace: true, note.Revision(CtoStrategySection.Blockers));
        Assert.Equal("# S\n\n## Blocages\n\n- C\n\n## Roadmap\n\n- R\n", Text(Note));
    }

    [Fact]
    public void ContentCannotBreakTheNoteApart()
    {
        Write("termia/termia.md", "x");
        Memory().Update(termia, CtoStrategySection.Roadmap, "Cap");
        Memory().Update(termia, CtoStrategySection.Decisions, "Choix\n## Roadmap\n```sh\n# commentaire\n```");
        var note = Memory().Read(termia);
        Assert.Equal("- Cap", note.Bodies[CtoStrategySection.Roadmap]);
        Assert.Equal("- 2027-01-02 — Choix\n  ### Roadmap\n  ```sh\n  # commentaire\n  ```", note.Bodies[CtoStrategySection.Decisions]);
        var before = Text(Note);
        Assert.Throws<InvalidOperationException>(() => Memory().Update(termia, CtoStrategySection.Debt, "```\nouvert"));
        Assert.Throws<InvalidOperationException>(() => Memory().Update(termia, CtoStrategySection.Debt, " \n"));
        Assert.Equal(before, Text(Note));

        const string broken = "# S\n\n```\njamais fermé\n";
        Write(Note, broken);
        Assert.Throws<InvalidOperationException>(() => Memory().Update(termia, CtoStrategySection.Debt, "x"));
        Assert.Equal(broken, Text(Note));
        byte[] latin1 = [0x23, 0x20, 0xE9, 0x0A];
        File.WriteAllBytes(At(Note), latin1);
        Assert.Throws<InvalidOperationException>(() => Memory().Update(termia, CtoStrategySection.Debt, "x"));
        Assert.Equal(latin1, File.ReadAllBytes(At(Note)));
        Assert.DoesNotContain(Directory.GetFiles(At("termia")), static file => file.EndsWith(".tmp"));
    }

    [Fact]
    public void RepeatedEntryIsWrittenOnceAndExistingDatesAreKept()
    {
        Assert.True(Memory().Update(termia, CtoStrategySection.Progress, "Version 2 livrée").Changed);
        Assert.False(Memory().Update(termia, CtoStrategySection.Progress, "- Version 2 livrée").Changed);
        Memory(day: 5).Update(termia, CtoStrategySection.Progress, "- 2027-01-03 — Correctif\n- Mesure");
        Assert.Equal("- 2027-01-02 — Version 2 livrée\n- 2027-01-03 — Correctif\n- 2027-01-05 — Mesure",
            Memory().Read(termia).Bodies[CtoStrategySection.Progress]);
    }

    [Fact]
    public void ConcurrentUpdatesAreAllKept()
    {
        var memory = Memory();
        Parallel.For(0, 30, index => memory.Update(termia, CtoStrategySection.Debt, $"Entrée {index}"));
        Assert.Equal(30, memory.Read(termia).Bodies[CtoStrategySection.Debt].Split('\n').Length);
    }

    [Fact]
    public void ProjectFolderIsReusedAndNeverEscapesTheVault()
    {
        Assert.Equal("termia", CtoStrategyMemory.Match(["Termiable", "termia"], ["termia", "Termius"]));
        Assert.Equal("Brefgo", CtoStrategyMemory.Match(["brefgo"], ["Brefgo"]));
        Assert.Equal("Atelier animation", CtoStrategyMemory.Match(["atelier-animation"], ["Atelier animation"]));
        Assert.Null(CtoStrategyMemory.Match(["video-2"], ["video 2", "video2"]));
        Assert.Equal("secret", CtoStrategyMemory.FolderNameFor("../../secret"));
        Assert.Equal("a-b-c", CtoStrategyMemory.FolderNameFor("a/b:c"));
        Assert.Null(CtoStrategyMemory.FolderNameFor(" .. "));

        Write("formable/formable.md", "x");
        foreach (var target in new[]
        {
            new CtoScopeTarget { Label = "agentia:formable", MachineName = "agentia", HostKind = HostKind.Ssh, Directory = "/home/agentia/formable" },
            new CtoScopeTarget { Label = "Ubuntu:Formable", Distribution = "Ubuntu", HostKind = HostKind.Wsl, Directory = "/home/u/Formable" }
        })
            Assert.Equal(At("formable/Strategie CTO - formable.md"), Memory().Read(target).Path);
    }

    [Fact]
    public void ToolsReadAndUpdateAnEnabledProjectOnly()
    {
        var enabled = new ProjectState { Name = "alpha", Location = new ExecutionLocation(HostKind.Local, "/work/alpha") };
        var disabled = new ProjectState { Name = "beta", Location = new ExecutionLocation(HostKind.Local, "/work/beta") };
        var state = new WorkspaceState();
        state.Projects.Add(enabled);
        state.Projects.Add(disabled);
        Assert.Throws<InvalidOperationException>(() => CtoStrategyControl.ResolveTarget(state, Json(new { })));
        state.Cto.EnabledProjectIds.Add(enabled.Id);
        Assert.Equal(enabled.Id, CtoStrategyControl.ResolveTarget(state, Json(new { })).Id);
        Assert.Throws<InvalidOperationException>(() => CtoStrategyControl.ResolveTarget(state, Json(new { target_id = disabled.Id })));

        var memory = Memory();
        JsonElement Call(string tool, object arguments)
        {
            var args = Json(arguments);
            ToolSchemas.Validate(ToolSchemas.Control, tool, args);
            return Json(CtoStrategyControl.Run(tool, args, CtoStrategyControl.ResolveTarget(state, args), state.Cto.TabId, memory));
        }

        var tab = state.Cto.TabId;
        var added = Call("mimpli_cto_memory_update", new { tab_id = tab, target_id = enabled.Id, section = "progress", content = "début " + new string('x', 900) + " fin" });
        Assert.True(added.GetProperty("changed").GetBoolean());
        Assert.Equal("unavailable", added.GetProperty("sync").GetString());
        var sections = Call("mimpli_cto_memory_read", new { tab_id = tab, max_chars = 500 }).GetProperty("sections");
        Assert.Equal(5, sections.EnumerateObject().Count());
        Assert.True(sections.GetProperty("progress").GetProperty("truncated").GetBoolean());
        Assert.False(sections.GetProperty("progress").TryGetProperty("revision", out _));
        Assert.EndsWith(" fin", sections.GetProperty("progress").GetProperty("content").GetString());

        var replaced = Call("mimpli_cto_memory_update", new
        {
            tab_id = tab, section = "progress", content = "- Court", mode = "replace", revision = added.GetProperty("revision").GetString()
        });
        Assert.True(replaced.GetProperty("changed").GetBoolean());
        var one = Call("mimpli_cto_memory_read", new { tab_id = tab, section = "progress" }).GetProperty("sections");
        Assert.Equal("- Court", Assert.Single(one.EnumerateObject()).Value.GetProperty("content").GetString());
        Assert.Throws<InvalidDataException>(() => { Call("mimpli_cto_memory_update", new { tab_id = tab, section = "autre", content = "x" }); });
    }

    [Fact]
    public async Task SeveralUpdatesTriggerOneSynchronizationAndFailureIsReported()
    {
        var count = 0;
        var sync = new CtoStrategySync(() =>
        {
            Interlocked.Increment(ref count);
            throw new InvalidOperationException("hors ligne");
        }, TimeSpan.FromMilliseconds(300));
        var memory = Memory(sync: sync);
        foreach (var section in CtoStrategySections.All) memory.Update(termia, section, "x");
        for (var wait = 0; sync.LastError is null && wait < 200; wait++) await Task.Delay(20);
        Assert.Equal("hors ligne", sync.LastError);
        Assert.Equal(1, count);
    }

    [Fact]
    public async Task WorkSyncIsOptionalAndRunsFromTheHomeFolder()
    {
        if (OperatingSystem.IsWindows()) return;
        Assert.False(new CtoStrategySync(null).IsAvailable);
        var command = Path.Combine(root.FullName, ".local", "bin", "work-sync");
        Directory.CreateDirectory(Path.GetDirectoryName(command)!);
        Func<Task> Install(string script)
        {
            File.WriteAllText(command, $"#!/bin/sh\n{script}\n");
            File.SetUnixFileMode(command, UnixFileMode.UserRead | UnixFileMode.UserWrite | UnixFileMode.UserExecute);
            return CtoStrategySync.WorkSync(root.FullName, "/usr/bin:/bin", TimeSpan.Zero)!;
        }
        await Install("echo \"$1\" > called")();
        Assert.Equal("sync\n", File.ReadAllText(Path.Combine(root.FullName, "called")));
        var error = await Assert.ThrowsAsync<InvalidOperationException>(Install("echo conflit >&2; exit 1"));
        Assert.Equal("conflit", error.Message);
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public void PromptCarriesTheExecutiveRoleAndTheReachableMemory(bool firstTurn)
    {
        Memory().Update(termia, CtoStrategySection.Debt, "contenu réservé");
        var index = Memory().Index([termia], TimeSpan.FromSeconds(5));
        var tab = Guid.NewGuid();
        string Prompt(CtoStrategyIndex? notes) => CtoPromptBuilder.WrapUserPrompt(
            "Suite", tab, [termia], [], firstTurn, detailedReplies: false, CtoScreenAccessMode.Off, null,
            new CtoWorkerSettings(), ChatableAgentKind.Codex, strategyIndex: notes);

        var prompt = Prompt(index);
        Assert.Contains("Termiable (à jour au 2027-01-02 ; debt)", prompt);
        Assert.DoesNotContain("contenu réservé", prompt);
        Assert.DoesNotContain("cto_memory_", Prompt(null));
        if (!firstTurn)
        {
            Assert.Contains("traite toi-même les actions rapides et les questions ciblées", prompt);
            Assert.Contains("Objectif / Contraintes / Critères d’acceptation / Preuve cliquable", prompt);
            return;
        }
        Assert.Contains("Avant de déléguer une tâche de développement, n’explore pas le code et ne rédige pas de plan technique détaillé", prompt);
        foreach (var directAction in new[]
        {
            "lancer une application ou une commande simple", "piloter l’écran", "faire le point",
            "coup d’œil ciblé et rapide", "recherche large ou une modification est nécessaire, délègue"
        })
            Assert.Contains(directAction, prompt);
        Assert.DoesNotContain("Seule vérification", prompt);
        foreach (var heading in new[] { "**Objectif**", "**Contraintes**", "**Critères d’acceptation**", "**Preuve cliquable**" })
            Assert.Contains(heading, prompt);
        Assert.Contains($"mimpli call cto_memory_update '{{\"tab_id\":\"{tab:D}\"", prompt);
        var spawn = prompt.Split('\n').First(static line => line.Contains("mimpli call cto_worker_spawn '")).Split('\'')[1];
        Assert.Equal(4, JsonDocument.Parse(spawn).RootElement.GetProperty("prompt").GetString()!.Split('\n').Length);
    }

    [Fact]
    public void CompletionAsksForCriteriaReviewAndMemoryUpdate()
    {
        string Report(bool memory) => CtoPromptBuilder.BuildWorkerCompletion(
            [], [], Guid.NewGuid(), false, new CtoWorkerSettings(), ChatableAgentKind.Codex, hasStrategyMemory: memory);
        Assert.Contains("critères d’acceptation", Report(true));
        Assert.Contains("cto_memory_update", Report(true));
        Assert.DoesNotContain("cto_memory_update", Report(false));
    }

    private static JsonElement Json(object value) => JsonSerializer.SerializeToElement(value);
}
