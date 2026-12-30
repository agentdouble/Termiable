using System.Text;
using System.Text.Json;
using Termiable.Core.Agents;
using Termiable.Core.Chatable;
using Termiable.Core.Control;
using Termiable.Core.Cto;
using Termiable.Core.Execution;
using Termiable.Core.Markdown;
using Termiable.Core.Workspace;
using Xunit;

namespace Termiable.Core.Tests;

public sealed class CtoLinuxParityTests
{
    [Fact]
    public void GoalMarkerFilter_StripsMarkersOutsideCodeFencesAndKeepsThemInside()
    {
        var input = """
            Tous les critères sont validés.

            <!-- GOAL_COMPLETE -->

            ```markdown
            Exemple conservé : <!-- GOAL_COMPLETE -->
            ```

            <!-- GOAL_CANCELLED reason="stop" -->
            """;

        var cleaned = CtoGoalMarkerFilter.StripInternalGoalComments(input);
        Assert.Contains("Tous les critères sont validés.", cleaned);
        Assert.Contains("Exemple conservé : <!-- GOAL_COMPLETE -->", cleaned);
        Assert.DoesNotContain("GOAL_CANCELLED", cleaned);
        Assert.Equal(1, cleaned.Split("GOAL_COMPLETE").Length - 1);

        var doc = MarkdownParser.Parse("Réponse propre.\n<!-- GOAL_COMPLETE -->");
        var para = Assert.IsType<ParagraphBlock>(Assert.Single(doc.Blocks));
        var txt = Assert.IsType<TextInline>(Assert.Single(para.Inlines));
        Assert.Equal("Réponse propre.", txt.Text);
    }

    [Fact]
    public void WorkerRecord_FormatsLiveAndFrozenElapsedDuration()
    {
        Assert.Equal("0s", CtoWorkerRecord.FormatElapsedDuration(TimeSpan.Zero));
        Assert.Equal("0s", CtoWorkerRecord.FormatElapsedDuration(TimeSpan.FromSeconds(-5)));
        Assert.Equal("42s", CtoWorkerRecord.FormatElapsedDuration(TimeSpan.FromSeconds(42)));
        Assert.Equal("3m 05s", CtoWorkerRecord.FormatElapsedDuration(TimeSpan.FromSeconds(185)));
        Assert.Equal("1h 04m", CtoWorkerRecord.FormatElapsedDuration(TimeSpan.FromMinutes(64) + TimeSpan.FromSeconds(22)));

        var start = new DateTimeOffset(2026, 12, 30, 10, 0, 0, TimeSpan.Zero);
        var worker = new CtoWorkerRecord
        {
            Status = CtoWorkerStatus.Running,
            CreatedAt = start,
            Turns = [new CtoWorkerTurn { StartedAt = start }]
        };
        Assert.Equal("1m 15s", worker.ElapsedDisplay(start.AddSeconds(75)));

        worker.Status = CtoWorkerStatus.Done;
        worker.Turns[0].FinishedAt = start.AddSeconds(50);
        Assert.Equal("50s", worker.ElapsedDisplay(start.AddMinutes(10)));
    }

    [Fact]
    public void CtoNotifications_CleansMarkdownFiltersAndDeduplicates()
    {
        var excerpt = CtoNotificationContentBuilder.CleanExcerpt("""
            ## Synthèse
            Le build **Linux** est vert sur [Termiable](https://example.com).
            <!-- GOAL_COMPLETE -->
            ```cto-action
            {"action":"spawn","prompt":"x"}
            ```
            """);
        Assert.Equal("Synthèse Le build Linux est vert sur Termiable.", excerpt);

        var prefs = new CtoNotificationPreferences
        {
            IsEnabled = true,
            NotifyOnCtoMessage = true,
            NotifyOnWorkerSuccess = true,
            NotifyOnWorkerError = true,
            OnlyWhenInBackground = true
        };
        var appActive = true;
        var now = new DateTimeOffset(2026, 12, 30, 12, 0, 0, TimeSpan.Zero);
        var delivered = new List<CtoNotificationPayload>();
        var tracker = new CtoNotificationTracker(
            () => prefs,
            payload => delivered.Add(payload),
            isAppActiveProvider: () => appActive,
            nowProvider: () => now);

        var tabId = Guid.NewGuid();
        var msgId = Guid.NewGuid();

        // Suppressed when window is active and OnlyWhenInBackground is true
        Assert.False(tracker.NotifyCtoMessage(tabId, msgId, "Bonjour CTO"));
        Assert.Empty(delivered);

        // Delivered in background, deduplicated on repeat
        appActive = false;
        Assert.True(tracker.NotifyCtoMessage(tabId, msgId, "Bonjour CTO"));
        Assert.False(tracker.NotifyCtoMessage(tabId, msgId, "Bonjour CTO"));
        Assert.Single(delivered);

        // Worker finished & error filtering
        var worker = new CtoWorkerRecord
        {
            Name = "Linux Port",
            Agent = ChatableAgentKind.Codex,
            Status = CtoWorkerStatus.Done,
            LastSummary = "Tests verts.\n<!-- GOAL_COMPLETE -->"
        };
        Assert.True(tracker.NotifyWorkerFinished(tabId, worker));
        Assert.Equal(2, delivered.Count);
        Assert.Equal("Linux Port", delivered[1].Title);
        Assert.Equal("Tests verts.", delivered[1].Body);
        Assert.False(delivered[1].IsError);

        prefs.NotifyOnWorkerError = false;
        var errWorker = new CtoWorkerRecord
        {
            Name = "Failing Worker",
            Status = CtoWorkerStatus.Error,
            LastError = "Boom"
        };
        Assert.False(tracker.NotifyWorkerFinished(tabId, errWorker));
    }

    [Fact]
    public void McpServerInspector_ParsesAllRuntimesAndSanitizesSecrets()
    {
        var tempHome = Directory.CreateTempSubdirectory("termiable-mcp-test-");
        try
        {
            Directory.CreateDirectory(Path.Combine(tempHome.FullName, ".gemini", "config"));
            File.WriteAllText(
                Path.Combine(tempHome.FullName, ".gemini", "config", "mcp_config.json"),
                """
                {
                  "mcpServers": {
                    "blender": {
                      "command": "npx",
                      "args": ["-y", "--api-key", "sk-secret123", "@blender/mcp-server"],
                      "env": { "SECRET_TOKEN": "topsecret" }
                    },
                    "remote-api": {
                      "url": "https://user:pass@api.example.com:8443/v1/mcp/a1b2c3d4e5f6g7h8i9j0k1l2m3n4o5p6?token=leak#frag"
                    }
                  }
                }
                """);

            Directory.CreateDirectory(Path.Combine(tempHome.FullName, ".codex"));
            File.WriteAllText(
                Path.Combine(tempHome.FullName, ".codex", "config.toml"),
                """
                [mcp_servers.github]
                command = "/usr/local/bin/github-mcp"
                args = ["stdio"]

                [mcp_servers.github.env]
                GITHUB_TOKEN = "ghp_should_never_appear"

                [mcp_servers.disabled_srv]
                url = "http://127.0.0.1:8080/sse"
                enabled = false
                """);

            Directory.CreateDirectory(Path.Combine(tempHome.FullName, ".config", "opencode"));
            File.WriteAllText(
                Path.Combine(tempHome.FullName, ".config", "opencode", "opencode.jsonc"),
                """
                {
                  // comment allowed in JSONC
                  "mcp": {
                    "servers": {
                      "local-oc": { "type": "local", "command": ["uvx", "mcp-server-git"] }
                    }
                  }
                }
                """);

            Directory.CreateDirectory(Path.Combine(tempHome.FullName, ".pi", "agent"));
            File.WriteAllText(
                Path.Combine(tempHome.FullName, ".pi", "agent", "mcp.json"),
                """
                { "mcpServers": { "pi-tools": { "command": "python3", "args": ["server.py"] } } }
                """);

            var settings = new CtoWorkerSettings { IsDynamic = false, Agent = ChatableAgentKind.Codex };
            var ctx = McpInspectionContext.FromCtoState(ChatableAgentKind.Agy, settings);
            var snap = McpServerInspector.Inspect(tempHome.FullName, ctx);

            Assert.Equal(2, snap.CtoServers.Count);
            Assert.Equal(2, snap.WorkerServers.Count);
            Assert.Contains(snap.Servers, s => s.Runtime == ChatableAgentKind.OpenCode && s.Name == "local-oc" && s.TargetSummary == "uvx mcp-server-git");
            Assert.Contains(snap.Servers, s => s.Runtime == ChatableAgentKind.Pi && s.Name == "pi-tools" && s.TargetSummary == "python3 server.py");

            var blender = snap.CtoServers.Single(s => s.Name == "blender");
            Assert.Equal("npx @blender/mcp-server", blender.TargetSummary);
            Assert.DoesNotContain("sk-secret", blender.TargetSummary);

            var remote = snap.CtoServers.Single(s => s.Name == "remote-api");
            Assert.Equal("https://api.example.com:8443/v1/mcp/…", remote.TargetSummary);
            Assert.DoesNotContain("pass", remote.TargetSummary);
            Assert.DoesNotContain("leak", remote.TargetSummary);

            var disabled = snap.WorkerServers.Single(s => s.Name == "disabled_srv");
            Assert.False(disabled.IsEnabled);
            Assert.Equal(McpTransport.Sse, disabled.Transport);
        }
        finally
        {
            tempHome.Delete(recursive: true);
        }
    }

    [Fact]
    public async Task CtoProjectDiscoveryAndControl_SupportsListSearchCreateToggleArchiveRemove()
    {
        var spec1 = CtoProjectDiscovery.ParseGitHubSpec("agentdouble/termia");
        Assert.Equal("agentdouble/termia", spec1.FullName);
        var spec2 = CtoProjectDiscovery.ParseGitHubSpec("https://github.com/agentdouble/termia.git");
        Assert.Equal(spec1, spec2);
        var spec3 = CtoProjectDiscovery.ParseGitHubSpec("git@github.com:agentdouble/termia.git");
        Assert.Equal(spec1, spec3);

        var root = Directory.CreateTempSubdirectory("termiable-cto-proj-");
        try
        {
            var existingDir = Directory.CreateDirectory(Path.Combine(root.FullName, "alpha-api"));
            Directory.CreateDirectory(Path.Combine(existingDir.FullName, ".git"));
            Directory.CreateDirectory(Path.Combine(root.FullName, "node_modules"));

            var state = new WorkspaceState
            {
                Preferences = new Preferences { ProjectsRoot = root.FullName }
            };

            // Search local
            var hits = CtoProjectDiscovery.SearchLocal("alpha", [root.FullName]);
            var hit = Assert.Single(hits);
            Assert.Equal("alpha-api", hit.Name);
            Assert.True(hit.IsGitRepo);

            // Create new blank project & enable in CTO
            var (created, _) = await CtoProjectControl.CreateProjectAsync(state, "beta-app", root.FullName, null, enableInCto: true);
            Assert.True(Directory.Exists(created.Location.Directory));
            Assert.Contains(created.Id, state.Cto.EnabledProjectIds);

            // Add existing local folder
            var (added, _) = await CtoProjectControl.AddProjectAsync(state, existingDir.FullName, null, null, null, explicitEnabled: true);
            Assert.Equal(2, CtoProjectControl.CountEnabledTargets(state));

            // Disable via toggle/set_enabled
            CtoProjectControl.ToggleOrSetEnabled(state, added.Id, null, null, desiredEnabled: false);
            Assert.Equal(1, CtoProjectControl.CountEnabledTargets(state));

            // Archive automatically unchecks
            CtoProjectControl.ArchiveOrRestore(state, created.Id, archived: true);
            Assert.True(created.IsArchived);
            Assert.Equal(0, CtoProjectControl.CountEnabledTargets(state));

            // Restore
            CtoProjectControl.ArchiveOrRestore(state, created.Id, archived: false);
            Assert.False(created.IsArchived);

            // Schema validation for all new cto_project_* and cto_state/send/stop tools
            ToolSchemas.Validate(ToolSchemas.Control, "mimpli_cto_state", JsonSerializer.SerializeToElement(new { limit = 50 }));
            ToolSchemas.Validate(ToolSchemas.Control, "mimpli_cto_send", JsonSerializer.SerializeToElement(new { prompt = "Bonjour" }));
            ToolSchemas.Validate(ToolSchemas.Control, "mimpli_cto_stop", JsonSerializer.SerializeToElement(new { }));
            ToolSchemas.Validate(ToolSchemas.Control, "mimpli_cto_project_list", JsonSerializer.SerializeToElement(new { }));
            ToolSchemas.Validate(ToolSchemas.Control, "mimpli_cto_project_search", JsonSerializer.SerializeToElement(new { query = "alpha", source = "local", limit = 10 }));
            ToolSchemas.Validate(ToolSchemas.Control, "mimpli_cto_project_create", JsonSerializer.SerializeToElement(new { name = "demo", enabled = true }));
            ToolSchemas.Validate(ToolSchemas.Control, "mimpli_cto_project_add", JsonSerializer.SerializeToElement(new { path = existingDir.FullName, enabled = true }));
            ToolSchemas.Validate(ToolSchemas.Control, "mimpli_cto_project_toggle", JsonSerializer.SerializeToElement(new { target_id = added.Id.ToString("D") }));
            ToolSchemas.Validate(ToolSchemas.Control, "mimpli_cto_project_set_enabled", JsonSerializer.SerializeToElement(new { target_id = added.Id.ToString("D"), enabled = true }));
            ToolSchemas.Validate(ToolSchemas.Control, "mimpli_cto_project_archive", JsonSerializer.SerializeToElement(new { target_id = added.Id.ToString("D"), archived = true }));
            ToolSchemas.Validate(ToolSchemas.Control, "mimpli_cto_project_remove", JsonSerializer.SerializeToElement(new { target_id = added.Id.ToString("D") }));
        }
        finally
        {
            root.Delete(recursive: true);
        }
    }
}
