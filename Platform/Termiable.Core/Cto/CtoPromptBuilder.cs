using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;
using Termiable.Core.Chatable;

namespace Termiable.Core.Cto;

public abstract record CtoActionDirective
{
    public sealed record Spawn(
        string Name,
        string Path,
        string Prompt,
        ChatableAgentKind? Agent,
        string? Model,
        string? Effort,
        bool Isolated,
        Guid? TargetId,
        bool ComputerUse) : CtoActionDirective;

    public sealed record Send(Guid WorkerId, string Prompt) : CtoActionDirective;
    public sealed record Stop(Guid WorkerId) : CtoActionDirective;
}

public static partial class CtoActionBlockParser
{
    public static IReadOnlyList<CtoActionDirective> Parse(string? markdown)
    {
        if (string.IsNullOrWhiteSpace(markdown))
            return [];

        var directives = new List<CtoActionDirective>();
        foreach (Match match in ActionBlockRegex().Matches(markdown))
        {
            var body = match.Groups[1].Value.Trim();
            try
            {
                using var doc = JsonDocument.Parse(body);
                if (doc.RootElement.ValueKind == JsonValueKind.Object)
                    ParseObject(doc.RootElement, directives);
                else if (doc.RootElement.ValueKind == JsonValueKind.Array)
                {
                    foreach (var el in doc.RootElement.EnumerateArray())
                    {
                        if (el.ValueKind == JsonValueKind.Object)
                            ParseObject(el, directives);
                    }
                }
            }
            catch
            {
                // Ignore malformed action blocks.
            }
        }
        return directives;
    }

    private static void ParseObject(JsonElement obj, List<CtoActionDirective> directives)
    {
        var action = GetString(obj, "action")?.ToLowerInvariant();
        switch (action)
        {
            case "spawn":
            {
                var prompt = GetString(obj, "prompt")?.Trim();
                if (string.IsNullOrWhiteSpace(prompt)) return;
                var path = GetString(obj, "path")?.Trim();
                if (string.IsNullOrEmpty(path)) path = ".";
                var name = GetString(obj, "name")?.Trim();
                if (string.IsNullOrEmpty(name)) name = path == "." ? "Worker" : Path.GetFileName(path.TrimEnd('/', '\\'));
                var agent = ChatableAgentExtensions.TryParseAgent(GetString(obj, "agent"));
                var model = GetString(obj, "model")?.Trim();
                var effort = GetString(obj, "effort")?.Trim();
                var isolated = obj.TryGetProperty("isolated", out var iso) && iso.ValueKind == JsonValueKind.True;
                var computerUse = obj.TryGetProperty("computer_use", out var cu) && cu.ValueKind == JsonValueKind.True;
                Guid? targetId = Guid.TryParse(GetString(obj, "target_id"), out var tid) ? tid : null;
                directives.Add(new CtoActionDirective.Spawn(
                    name, path, prompt, agent,
                    string.IsNullOrEmpty(model) ? null : model,
                    string.IsNullOrEmpty(effort) ? null : effort,
                    isolated, targetId, computerUse));
                break;
            }
            case "send":
            {
                if (!Guid.TryParse(GetString(obj, "worker_id"), out var wid)) return;
                var prompt = GetString(obj, "prompt")?.Trim();
                if (string.IsNullOrWhiteSpace(prompt)) return;
                directives.Add(new CtoActionDirective.Send(wid, prompt));
                break;
            }
            case "stop":
            {
                if (!Guid.TryParse(GetString(obj, "worker_id"), out var wid)) return;
                directives.Add(new CtoActionDirective.Stop(wid));
                break;
            }
        }
    }

    private static string? GetString(JsonElement obj, string key) =>
        obj.TryGetProperty(key, out var val) && val.ValueKind == JsonValueKind.String ? val.GetString() : null;

    [GeneratedRegex(@"```cto-action\s*\r?\n([\s\S]*?)```", RegexOptions.IgnoreCase)]
    private static partial Regex ActionBlockRegex();
}

public static class CtoPromptBuilder
{
    public const string BriefingRequest =
        "Fais le point sur mes projets activés et dis-moi ce que je dois décider ou lancer maintenant.";

    public const string ShortReplyDirective = """
        [Réponse courte]
        Réponds toujours de façon courte, directe et synthétique (1 à 3 phrases maximum). Va droit à l’essentiel et commence par la réponse, sans pavés ni listes longues (conserve uniquement les options numérotées lorsqu’une décision utilisateur est attendue).
        """;

    public const string DetailedReplyDirective = """
        [Réponse détaillée active]
        L’utilisateur a activé le mode détaillé : aucune limite de longueur n’est imposée. Tu peux développer librement ta réponse, détailler ton raisonnement et apporter toutes les explications utiles.
        """;

    public const string WorkerDisclosureRule =
        "Ne précise pas à l’utilisateur quel agent, quel modèle ni quel niveau d’effort tu as utilisé pour lancer un worker : l’interface l’affiche déjà sur la carte du worker. Ne le mentionne que si l’utilisateur le demande explicitement.";

    public const string WorkerVerificationProofRule =
        "À chaque lancement ou reprise d’un worker, demande-lui systématiquement de terminer son rapport avec au moins une preuve cliquable : un lien testable (`http(s)://`, commit/PR, exécutable ou fichier de sortie) et/ou le chemin d’une capture d’écran locale (`.png`, `.jpg`, `.jpeg`, `.webp`).";

    public static string WrapUserPrompt(
        string userPrompt,
        Guid tabId,
        IReadOnlyList<CtoScopeTarget> targets,
        IReadOnlyList<CtoWorkerRecord> workers,
        bool includeFullInstructions,
        bool detailedReplies,
        CtoScreenAccessMode screenMode,
        CtoPeekabooStatus? peekabooStatus,
        CtoWorkerSettings workerSettings,
        ChatableAgentKind orchestrator,
        IReadOnlyDictionary<ChatableAgentKind, ChatableAgentConfigSnapshot>? snapshots = null)
    {
        var sb = new StringBuilder();
        if (includeFullInstructions)
        {
            sb.AppendLine(BuildSystemInstructions(tabId, targets, workers, detailedReplies, screenMode, peekabooStatus, workerSettings, orchestrator, snapshots));
            sb.AppendLine();
            sb.AppendLine("[Message utilisateur]");
            sb.Append(userPrompt);
            return sb.ToString();
        }

        sb.AppendLine(detailedReplies ? DetailedReplyDirective : ShortReplyDirective);
        sb.AppendLine();
        sb.AppendLine($"[Consigne] {WorkerDisclosureRule}");
        sb.AppendLine(WorkerVerificationProofRule);

        if (BuildScreenAccessDirective(screenMode, tabId, peekabooStatus) is { } screenDir)
        {
            sb.AppendLine();
            sb.AppendLine(screenDir);
        }

        if (BuildWorkerSettingsDirective(workerSettings, orchestrator, snapshots) is { } workerDir)
        {
            sb.AppendLine();
            sb.AppendLine(workerDir);
        }

        sb.AppendLine();
        sb.AppendLine(FormatTargetsSection(targets));

        if (workers.Count > 0)
        {
            sb.AppendLine();
            sb.AppendLine($"[État actuel des agents CTO (tab_id={tabId:D})]");
            sb.AppendLine(FormatWorkerRoster(workers));
        }

        sb.AppendLine();
        sb.AppendLine("[Message utilisateur]");
        sb.Append(userPrompt);
        return sb.ToString();
    }

    public static string BuildSystemInstructions(
        Guid tabId,
        IReadOnlyList<CtoScopeTarget> targets,
        IReadOnlyList<CtoWorkerRecord> workers,
        bool detailedReplies,
        CtoScreenAccessMode screenMode,
        CtoPeekabooStatus? peekabooStatus,
        CtoWorkerSettings workerSettings,
        ChatableAgentKind orchestrator,
        IReadOnlyDictionary<ChatableAgentKind, ChatableAgentConfigSnapshot>? snapshots = null)
    {
        var sb = new StringBuilder();
        sb.AppendLine("Tu es le CTO orchestrateur de Termiable (Windows / WSL / SSH).");
        sb.AppendLine(detailedReplies ? DetailedReplyDirective : ShortReplyDirective);
        sb.AppendLine();
        sb.AppendLine(WorkerDisclosureRule);
        sb.AppendLine(WorkerVerificationProofRule);
        sb.AppendLine();
        sb.AppendLine("Périmètre strict autorisé : uniquement les projets activés dans la barre latérale de CTO ci-dessous (locaux Windows, WSL ou SSH). Ne lis, ne modifies et ne lances rien en dehors de ces dossiers.");
        sb.AppendLine();
        sb.AppendLine(FormatTargetsSection(targets));
        sb.AppendLine();
        sb.AppendLine($"[Outils de pilotage des workers CTO (tab_id={tabId:D})]");
        sb.AppendLine($"- Lancer un worker : `mimpli call cto_worker_spawn '{{\"tab_id\":\"{tabId:D}\",\"target_id\":\"<UUID>\",\"name\":\"...\",\"prompt\":\"...\",\"isolated\":false}}'`");
        sb.AppendLine($"- Reprendre un worker : `mimpli call cto_worker_send '{{\"tab_id\":\"{tabId:D}\",\"worker_id\":\"<UUID>\",\"prompt\":\"...\"}}'`");
        sb.AppendLine($"- Lister / lire / arrêter : `mimpli call cto_worker_list`, `cto_worker_read`, `cto_worker_stop` avec `tab_id=\"{tabId:D}\"`.");
        sb.AppendLine("Si le CLI `mimpli` n'est pas disponible dans cet environnement, tu peux émettre un bloc ```cto-action\\n{\"action\":\"spawn\",\"target_id\":\"...\",\"name\":\"...\",\"prompt\":\"...\"}\\n```.");

        if (BuildWorkerSettingsDirective(workerSettings, orchestrator, snapshots) is { } wdir)
        {
            sb.AppendLine();
            sb.AppendLine(wdir);
        }

        if (BuildScreenAccessDirective(screenMode, tabId, peekabooStatus) is { } sdir)
        {
            sb.AppendLine();
            sb.AppendLine(sdir);
        }

        if (workers.Count > 0)
        {
            sb.AppendLine();
            sb.AppendLine("[Workers CTO existants]");
            sb.AppendLine(FormatWorkerRoster(workers));
        }

        return sb.ToString().TrimEnd();
    }

    /// <summary>Explains the worker settings to the orchestrator; <c>null</c> when CTO is left free to choose.</summary>
    public static string? BuildWorkerSettingsDirective(
        CtoWorkerSettings settings,
        ChatableAgentKind orchestrator,
        IReadOnlyDictionary<ChatableAgentKind, ChatableAgentConfigSnapshot>? snapshots = null)
    {
        if (settings.IsDynamic)
        {
            var levels = settings.ResolveProfiles(orchestrator, snapshots).Select(static profile =>
            {
                var model = profile.Model is null ? "modèle par défaut (ne passe pas `model`)" : $"`\"model\":\"{profile.Model}\"`";
                var effort = profile.Effort is null ? "sans `effort`" : $"`\"effort\":\"{profile.Effort}\"`";
                return $"- {profile.Complexity.ToTitle()} ({profile.Complexity.ToGuidance()}) : `\"agent\":\"{profile.Agent.ToWireName()}\"`, {model}, {effort}";
            });
            return $"""
                [Workers — mode dynamique actif]
                À chaque lancement de worker (`cto_worker_spawn` / `spawn`), évalue la complexité de la tâche et passe ensemble l’`agent`, le `model` et l’`effort` du niveau correspondant. En cas de doute, prends le niveau Standard.
                {string.Join('\n', levels)}
                Si l’utilisateur demande explicitement un agent, un modèle ou un effort, sa demande passe avant cette grille.
                Un worker repris (`cto_worker_send` / `send`) garde son agent et son modèle.
                Si le résultat d’un lancement contient `notice`, transmets cette information à l’utilisateur.
                """;
        }

        if (settings.Agent is not { } agent)
            return null;
        static string Named(string? value) => value is null ? "défaut de l’agent" : $"`{value}`";
        return $"""
            [Workers — réglage fixe]
            Agent : `{agent.ToWireName()}` · modèle : {Named(settings.GetModel(agent))} · effort : {Named(settings.GetEffort(agent))}.
            Termiable applique ce réglage à chaque worker : ne passe ni `agent`, ni `model`, ni `effort`. Si l’utilisateur veut autre chose, indique-lui les réglages du CTO (section « Agents workers »).
            """;
    }

    public static string? BuildScreenAccessDirective(
        CtoScreenAccessMode mode,
        Guid tabId,
        CtoPeekabooStatus? status)
    {
        if (mode == CtoScreenAccessMode.Off)
            return null;

        var toolName = OperatingSystem.IsWindows() ? "peekaboo-win" : "peekaboo";
        var modeDesc = mode == CtoScreenAccessMode.ViewOnly
            ? "lecture seule (observation : `windows list`, `screens list`, `screen capture`, `window capture`, `see`, `ui find` — toute action clavier/souris est bloquée)"
            : "contrôle complet (observation + clics/saisie/raccourcis via `peekaboo-win`)";
        var diag = status?.DiagnosticMessage(mode);
        var diagLine = string.IsNullOrWhiteSpace(diag) ? "" : $"\nDiagnostic : {diag}";

        return $$"""
            [Accès écran Windows ({{toolName}}) : {{mode.ToDisplayTitle()}}]
            Mode actif : {{modeDesc}}.
            Passe toujours par le relais Termiable : `mimpli call cto_peekaboo '{"tab_id":"{{tabId:D}}","args":["windows","list"]}'`
            Pour déléguer une action visuelle rapide, tu peux lancer un worker avec `"computer_use": true` (sans `target_id` requis).{{diagLine}}
            """;
    }

    public static string ComputerUseWorkerPrompt(
        string prompt,
        Guid tabId,
        CtoScreenAccessMode mode,
        CtoPeekabooStatus? status)
    {
        var directive = BuildScreenAccessDirective(mode, tabId, status) ?? "";
        return $"""
            Tu es un worker Computer Use rapide dans Termiable.
            {directive}
            Effectue uniquement la tâche visuelle/UI demandée, puis termine ton rapport avec le chemin local de toute capture d'écran `.png` réalisée.

            [Tâche]
            {prompt}
            """;
    }

    public static string FormatTargetsSection(IReadOnlyList<CtoScopeTarget> targets)
    {
        if (targets.Count == 0)
        {
            return """
                [Projets activés]
                Aucun projet n’est activé. Tu peux discuter, mais tu n’as accès à aucun dossier et tu ne peux lancer aucun agent. Si la demande porte sur un projet, dis simplement à l’utilisateur de l’activer dans la barre latérale de CTO.
                """;
        }

        var lines = targets.Select(t =>
        {
            var hostTag = t.IsRemote ? $"SSH:{t.MachineName ?? "distant"}" : t.IsWsl ? $"WSL:{t.Distribution}" : "Windows";
            return $"- `{t.EffectiveLabel}` (`target_id`: `{t.Id:D}`, `{hostTag}`, dossier : `{t.Directory}`)";
        });
        return "[Projets activés — seuls dossiers autorisés]\n" + string.Join('\n', lines);
    }

    public static string FormatWorkerRoster(IReadOnlyList<CtoWorkerRecord> workers) =>
        string.Join('\n', workers.Select(w =>
        {
            var wt = string.IsNullOrWhiteSpace(w.WorktreeBranch) ? "" : $" · branche `{w.WorktreeBranch}`";
            var summary = string.IsNullOrWhiteSpace(w.LastSummary) ? "" : $" — {w.LastSummary.Replace('\n', ' ').Trim()[..Math.Min(120, w.LastSummary.Trim().Length)]}";
            return $"- `{w.Name}` (`worker_id`: `{w.Id:D}`, statut: `{w.Status.ToString().ToLowerInvariant()}`, cycle: `{w.Lifecycle.ToString().ToLowerInvariant()}`, dossier: `{w.EffectiveDirectory}`{wt}){summary}";
        }));
}
