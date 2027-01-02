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

    public const string GoalModeDirective = """
        [Mode Goal actif]
        L’utilisateur a activé le mode Goal : cette demande exige un pilotage approfondi jusqu’à atteinte complète de tous les critères.
        1. Critères de validation : définis dès le départ des critères de validation concrets, observables et vérifiables qui intègrent explicitement ceux de l’utilisateur ainsi que les contrôles techniques pertinents (compilation, tests, non-régression, rendu ou comportement réel).
        2. Délégation approfondie aux workers : lance les workers en mode exigeant en inscrivant explicitement dans leur prompt l’objectif, la liste complète des critères de validation, la boucle de vérification complète (implémentation, tests, vérifications réelles) et les preuves attendues (commandes, sorties, liens et/ou captures).
        3. Boucle de vérification jusqu’à validation : à chaque retour d’un worker, contrôle rigoureusement chaque critère. Tant qu’un critère reste non atteint, non prouvé ou en échec, reprends le worker existant (`cto_worker_send`) ou lance la correction nécessaire sans conclure prématurément.
        4. Clôture : ne conclus que lorsque tous les critères sont atteints et prouvés (ou signale clairement un blocage réel impossible à lever sans l’utilisateur).
        """;

    public const string GoalWorkerCompletionReminder = """
        [Mode Goal actif]
        Évalue chaque critère de validation établi pour l’objectif en cours avec des preuves concrètes. Tant qu’un critère n’est pas atteint ou vérifié, reprends le worker (`cto_worker_send`) pour corriger et revérifier avant de conclure.
        """;

    public const string WorkerDisclosureRule =
        "Ne précise pas à l’utilisateur quel agent, quel modèle ni quel niveau d’effort tu as utilisé pour lancer un worker : l’interface l’affiche déjà sur la carte du worker. Ne le mentionne que si l’utilisateur le demande explicitement.";

    public const string WorkerVerificationProofRule =
        "À chaque lancement ou reprise d’un worker, demande-lui systématiquement de terminer son rapport avec au moins une preuve cliquable : un lien testable (`http(s)://`, commit/PR, exécutable ou fichier de sortie) et/ou le chemin d’une capture d’écran locale (`.png`, `.jpg`, `.jpeg`, `.webp`).";

    public const int MaxClosedWorkersInPrompt = 15;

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
        IReadOnlyDictionary<ChatableAgentKind, ChatableAgentConfigSnapshot>? snapshots = null,
        bool goalMode = false,
        CtoContextCompactionHandoff? compactionHandoff = null,
        CtoStrategyIndex? strategyIndex = null,
        bool kanbanMode = false)
    {
        var sb = new StringBuilder();
        if (includeFullInstructions)
        {
            sb.AppendLine(BuildSystemInstructions(tabId, targets, workers, detailedReplies, screenMode, peekabooStatus, workerSettings, orchestrator, snapshots, goalMode, strategyIndex, kanbanMode));
            if (compactionHandoff is not null)
            {
                sb.AppendLine();
                sb.AppendLine(CtoContextCompaction.FormatHandoffSection(compactionHandoff));
            }
            sb.AppendLine();
            sb.AppendLine("[Message utilisateur]");
            sb.Append(userPrompt);
            return sb.ToString();
        }

        sb.AppendLine(detailedReplies ? DetailedReplyDirective : ShortReplyDirective);
        sb.AppendLine();
        if (goalMode)
        {
            sb.AppendLine(GoalModeDirective);
            if (kanbanMode) sb.AppendLine(CtoKanbanPrompt.GoalNote);
            sb.AppendLine();
        }
        sb.AppendLine($"[Consigne] {(kanbanMode ? CtoKanbanPrompt.DelegationReminder : CtoExecutivePrompt.DelegationReminder)}");
        sb.AppendLine(WorkerDisclosureRule);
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
        if (strategyIndex is not null)
        {
            sb.AppendLine();
            sb.AppendLine(CtoExecutivePrompt.StrategyReminder(strategyIndex));
        }

        if (workers.Count > 0)
        {
            sb.AppendLine();
            sb.AppendLine($"[État actuel des agents CTO (tab_id={tabId:D})]");
            sb.AppendLine(FormatWorkerRoster(workers));
        }

        if (compactionHandoff is not null)
        {
            sb.AppendLine();
            sb.AppendLine(CtoContextCompaction.FormatHandoffSection(compactionHandoff));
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
        IReadOnlyDictionary<ChatableAgentKind, ChatableAgentConfigSnapshot>? snapshots = null,
        bool goalMode = false,
        CtoStrategyIndex? strategyIndex = null,
        bool kanbanMode = false)
    {
        var platformLabel = OperatingSystem.IsWindows()
            ? "Windows / WSL / SSH"
            : OperatingSystem.IsLinux() ? "Linux / SSH" : "macOS / SSH";
        var localScopeLabel = OperatingSystem.IsWindows() ? "locaux Windows, WSL ou SSH" : "locaux ou SSH";
        var sb = new StringBuilder();
        sb.AppendLine($"Tu es le CTO orchestrateur de Termiable ({platformLabel}).");
        sb.AppendLine();
        sb.AppendLine(kanbanMode ? CtoKanbanPrompt.ExecutiveRole : CtoExecutivePrompt.ExecutiveRole);
        sb.AppendLine();
        sb.AppendLine(kanbanMode ? CtoKanbanPrompt.DelegationContract : CtoExecutivePrompt.DelegationContract);
        sb.AppendLine();
        sb.AppendLine(detailedReplies ? DetailedReplyDirective : ShortReplyDirective);
        sb.AppendLine();
        if (goalMode)
        {
            sb.AppendLine(GoalModeDirective);
            if (kanbanMode) sb.AppendLine(CtoKanbanPrompt.GoalNote);
            sb.AppendLine();
        }
        sb.AppendLine(WorkerDisclosureRule);
        sb.AppendLine(WorkerVerificationProofRule);
        sb.AppendLine();
        sb.AppendLine($"Périmètre strict autorisé : uniquement les projets activés dans la barre latérale de CTO ci-dessous ({localScopeLabel}). Ne lis, ne modifies et ne lances rien en dehors de ces dossiers.");
        sb.AppendLine();
        sb.AppendLine(FormatTargetsSection(targets));
        sb.AppendLine();
        sb.AppendLine($"[Outils de pilotage des projets et workers CTO (tab_id={tabId:D})]");
        sb.AppendLine($"- Projets CTO : `mimpli call cto_project_list`, `cto_project_search`, `cto_project_create`, `cto_project_add`, `cto_project_set_enabled`, `cto_project_toggle`, `cto_project_archive`, `cto_project_remove` avec `tab_id=\"{tabId:D}\"`.");
        sb.AppendLine($"- Lancer un worker : `mimpli call cto_worker_spawn '{{\"tab_id\":\"{tabId:D}\",\"target_id\":\"<UUID>\",\"name\":\"...\",\"prompt\":\"{CtoExecutivePrompt.DelegationPromptExample}\",\"isolated\":false}}'`");
        sb.AppendLine($"- Reprendre un worker : `mimpli call cto_worker_send '{{\"tab_id\":\"{tabId:D}\",\"worker_id\":\"<UUID>\",\"prompt\":\"...\"}}'` (paramètres optionnels : `\"model\"`, `\"effort\"`, et `\"agent\"` si aucune conversation n’existe encore ; en mode dynamique, un modèle historique hors grille est réaligné automatiquement sur le niveau Standard).");
        sb.AppendLine($"- Lister / lire / arrêter : `mimpli call cto_worker_list`, `cto_worker_read`, `cto_worker_stop` avec `tab_id=\"{tabId:D}\"`.");
        sb.AppendLine("Un worker travaille en arrière-plan : n’attends pas sa fin dans une boucle, informe l’utilisateur et termine ta réponse. Termiable te réveille automatiquement avec le résultat dès qu’un worker termine.");
        sb.AppendLine("Si le CLI `mimpli` n'est pas disponible dans cet environnement, tu peux émettre un bloc ```cto-action\\n{\"action\":\"spawn\",\"target_id\":\"...\",\"name\":\"...\",\"prompt\":\"...\"}\\n```.");

        if (kanbanMode)
        {
            sb.AppendLine();
            sb.AppendLine(CtoKanbanPrompt.Instructions(tabId));
        }

        if (strategyIndex is not null)
        {
            sb.AppendLine();
            sb.AppendLine(CtoExecutivePrompt.StrategyInstructions(strategyIndex, tabId));
        }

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

    /// <summary>Hands the results of finished workers back to CTO, which reports them and goes on if needed.</summary>
    public static string BuildWorkerCompletion(
        IReadOnlyList<CtoWorkerRecord> finished,
        IReadOnlyList<CtoWorkerRecord> workers,
        Guid tabId,
        bool detailedReplies,
        CtoWorkerSettings workerSettings,
        ChatableAgentKind orchestrator,
        IReadOnlyDictionary<ChatableAgentKind, ChatableAgentConfigSnapshot>? snapshots = null,
        bool goalMode = false,
        bool hasStrategyMemory = false)
    {
        // Claude and AGY get the prompt on their command line, which Windows cuts at 32,767 characters.
        var reportLimit = Math.Min(4000, 12_000 / Math.Max(1, finished.Count));
        var running = workers.Where(static worker => worker.Status == CtoWorkerStatus.Running).ToArray();
        var sb = new StringBuilder();
        sb.AppendLine($"[Événement CTO — Fin d’exécution d’agent(s) (tab_id={tabId:D})]");
        sb.AppendLine(running.Length == 0
            ? "Aucun autre agent en cours."
            : $"{running.Length} autre(s) agent(s) encore en cours : {string.Join(", ", running.Select(static worker => $"{worker.Name} ({worker.Id:D})"))}");

        foreach (var worker in finished)
        {
            sb.AppendLine();
            sb.AppendLine($"### {worker.Name}");
            sb.AppendLine($"- worker_id: `{worker.Id:D}`");
            sb.AppendLine($"- dossier: `{worker.EffectiveDirectory}` | statut: `{worker.Status.ToString().ToLowerInvariant()}`");
            if (!string.IsNullOrWhiteSpace(worker.WorktreeBranch))
                sb.AppendLine($"- worktree Git: `{worker.WorktreeBranch}`");
            if (!string.IsNullOrWhiteSpace(worker.LastError))
                sb.AppendLine($"- erreur: {CtoText.Shorten(worker.LastError, reportLimit)}");
            if (worker.TestLinks.Count > 0)
                sb.AppendLine($"- liens de test : {string.Join(", ", worker.TestLinks.Select(static link => $"[{link.Title}]({link.Target})"))}");
            if (worker.Screenshots.Count > 0)
                sb.AppendLine($"- captures : {string.Join(", ", worker.Screenshots.Select(static shot => $"`{shot.Path}`"))}");
            var report = worker.LastSummary.Trim();
            sb.AppendLine(report.Length == 0
                ? "Résultat : (aucune sortie texte)"
                : $"Résultat :\n{CtoText.Shorten(report, reportLimit, "\n… [utilise `cto_worker_read` pour la suite]")}");
        }

        if (BuildWorkerSettingsDirective(workerSettings, orchestrator, snapshots) is { } directive)
        {
            sb.AppendLine();
            sb.AppendLine(directive);
        }
        sb.AppendLine();
        sb.AppendLine(detailedReplies ? DetailedReplyDirective : ShortReplyDirective);
        if (goalMode)
        {
            sb.AppendLine();
            sb.AppendLine(GoalWorkerCompletionReminder);
        }
        sb.AppendLine();
        sb.AppendLine(CtoExecutivePrompt.DeliveryReview);
        if (hasStrategyMemory)
            sb.AppendLine(CtoExecutivePrompt.StrategyCompletionReminder);
        sb.AppendLine();
        sb.Append(detailedReplies
            ? "Transmets un compte-rendu complet et détaillé à l’utilisateur"
            : "Transmets un compte-rendu court et direct (1 à 3 phrases maximum) à l’utilisateur");
        sb.Append(" en relayant les liens cliquables et/ou captures fournis pour tester le résultat. Ne relance un agent que si une étape suivante ou une correction automatique est nécessaire pour finir la demande en cours.");
        return sb.ToString();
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
                En mode dynamique, les reprises (`cto_worker_send` / `send`) suivent aussi la grille active (sauf si l’utilisateur demande explicitement un modèle précis) : `cto_worker_send` accepte `model` et `effort` (et `agent` si le worker repart sans conversation) pour adapter le niveau, et réaligne automatiquement tout modèle hors grille sur le niveau Standard de la grille active.
                Si le résultat d’un lancement ou d’une reprise contient `notice`, transmets cette information à l’utilisateur.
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
        var osTitle = OperatingSystem.IsWindows() ? "Windows" : OperatingSystem.IsLinux() ? "Linux" : "macOS";
        var modeDesc = mode == CtoScreenAccessMode.ViewOnly
            ? "lecture seule (observation : `windows list`, `screens list`, `screen capture`, `window capture`, `see`, `ui find` — toute action clavier/souris est bloquée)"
            : $"contrôle complet (observation + clics/saisie/raccourcis via `{toolName}`)";
        var diag = status?.DiagnosticMessage(mode);
        var diagLine = string.IsNullOrWhiteSpace(diag) ? "" : $"\nDiagnostic : {diag}";

        return $$"""
            [Accès écran {{osTitle}} ({{toolName}}) : {{mode.ToDisplayTitle()}}]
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

        var localHostTag = OperatingSystem.IsWindows() ? "Windows" : OperatingSystem.IsLinux() ? "Linux" : "Local";
        var lines = targets.Select(t =>
        {
            var hostTag = t.IsRemote ? $"SSH:{t.MachineName ?? "distant"}" : t.IsWsl ? $"WSL:{t.Distribution}" : localHostTag;
            return $"- `{t.EffectiveLabel}` (`target_id`: `{t.Id:D}`, `{hostTag}`, dossier : `{t.Directory}`)";
        });
        return "[Projets activés — seuls dossiers autorisés]\n" + string.Join('\n', lines);
    }

    /// <summary>
    /// Keeps all active and attention/error workers, and caps closed workers to the 15 most recent by <c>UpdatedAt</c>.
    /// </summary>
    public static string FormatWorkerRoster(IReadOnlyList<CtoWorkerRecord> workers)
    {
        var active = workers.Where(static w => w.Lifecycle == CtoWorkerLifecycle.Active);
        var attention = workers.Where(static w => w.Lifecycle == CtoWorkerLifecycle.Attention);
        var closedAll = workers
            .Where(static w => w.Lifecycle == CtoWorkerLifecycle.Closed)
            .OrderByDescending(static w => w.UpdatedAt)
            .ThenByDescending(static w => w.ClosedAt ?? w.UpdatedAt)
            .ToArray();
        var visibleClosed = closedAll.Take(MaxClosedWorkersInPrompt);
        var hiddenClosed = Math.Max(0, closedAll.Length - MaxClosedWorkersInPrompt);

        var lines = active.Concat(attention).Concat(visibleClosed).Select(FormatWorkerLine).ToList();
        if (hiddenClosed > 0)
        {
            var notice = hiddenClosed == 1
                ? "1 autre worker clôturé masqué (accessible via `cto_worker_list` / `cto_worker_read`)."
                : $"{hiddenClosed} autres workers clôturés masqués (accessibles via `cto_worker_list` / `cto_worker_read`).";
            lines.Add($"- {notice}");
        }
        return string.Join('\n', lines);
    }

    private static string FormatWorkerLine(CtoWorkerRecord w)
    {
        var wt = string.IsNullOrWhiteSpace(w.WorktreeBranch) ? "" : $" · branche `{w.WorktreeBranch}`";
        var summary = CtoText.Headline(w.LastSummary, 120) is { } headline ? $" — {headline}" : "";
        return $"- `{w.Name}` (`worker_id`: `{w.Id:D}`, statut: `{w.Status.ToString().ToLowerInvariant()}`, cycle: `{w.Lifecycle.ToString().ToLowerInvariant()}`, dossier: `{w.EffectiveDirectory}`{wt}){summary}";
    }
}
