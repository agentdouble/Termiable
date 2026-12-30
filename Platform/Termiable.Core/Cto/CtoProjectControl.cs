using System.IO;
using System.Text.Json;
using Termiable.Core.Execution;
using Termiable.Core.Identity;
using Termiable.Core.Workspace;

namespace Termiable.Core.Cto;

/// <summary>
/// Shared implementation of the <c>mimpli_cto_project_*</c> RPC actions on <see cref="WorkspaceState"/>.
/// Used by both Linux and Windows control dispatchers for wire-parity with macOS.
/// </summary>
public static class CtoProjectControl
{
    public static string LocalMachineLabel => OperatingSystem.IsMacOS() ? "Ce Mac" : "Ce PC";

    public static object BuildProjectListPayload(WorkspaceState state, IReadOnlyList<string>? wslDistributions = null)
    {
        var sections = BuildProjectSectionsPayload(state, wslDistributions);
        var enabledSet = state.Cto.EnabledProjectIds.ToHashSet();
        var flatProjects = new List<object>();

        foreach (var project in state.Projects.Where(static p => !p.IsArchived))
        {
            var machine = MachineLabelFor(state, project.Location);
            var label = project.Location.Kind == HostKind.Local ? project.Name : $"{machine}:{project.Name}";
            flatProjects.Add(new
            {
                target_id = project.Id.ToString("D"),
                name = project.Name,
                label,
                path = project.Location.Directory,
                machine,
                connection_id = project.Location.ConnectionId?.ToString("D"),
                distribution = project.Location.Distribution,
                is_local = project.Location.Kind == HostKind.Local,
                is_project = true,
                enabled = enabledSet.Contains(project.Id),
                archived = false
            });
        }

        foreach (var extra in state.Cto.ExtraTargets)
        {
            var machine = MachineLabelFor(state, extra.Location);
            flatProjects.Add(new
            {
                target_id = extra.Id.ToString("D"),
                name = extra.FolderName,
                label = extra.EffectiveLabel,
                path = extra.Directory,
                machine,
                connection_id = extra.ConnectionId?.ToString("D"),
                distribution = extra.Distribution,
                is_local = extra.HostKind == HostKind.Local,
                is_project = false,
                enabled = true,
                archived = false
            });
        }

        var archived = state.Projects.Where(static p => p.IsArchived).OrderByDescending(static p => p.ArchivedAt).ToArray();
        foreach (var project in archived)
        {
            var machine = MachineLabelFor(state, project.Location);
            var label = project.Location.Kind == HostKind.Local ? project.Name : $"{machine}:{project.Name}";
            flatProjects.Add(new
            {
                target_id = project.Id.ToString("D"),
                name = project.Name,
                label,
                path = project.Location.Directory,
                machine,
                connection_id = project.Location.ConnectionId?.ToString("D"),
                distribution = project.Location.Distribution,
                is_local = project.Location.Kind == HostKind.Local,
                is_project = true,
                enabled = false,
                archived = true,
                archived_at = project.ArchivedAt?.ToUniversalTime().ToString("O")
            });
        }

        return new
        {
            tab_id = state.Cto.TabId.ToString("D"),
            projects_root = state.Preferences.ProjectsRoot,
            enabled_projects_count = CountEnabledTargets(state),
            archived_projects_count = archived.Length,
            projects = flatProjects.ToArray(),
            project_sections = sections,
            connections = state.Connections.Select(static c => new
            {
                id = c.Id.ToString("D"),
                name = c.Name,
                host = c.Host,
                projects_root = c.ProjectsRoot
            }).ToArray()
        };
    }

    public static object[] BuildProjectSectionsPayload(WorkspaceState state, IReadOnlyList<string>? wslDistributions = null)
    {
        var enabledSet = state.Cto.EnabledProjectIds.ToHashSet();
        var sections = new List<object>();

        void AddSection(string title, HostKind hostKind, Guid? connectionId, string? distribution)
        {
            var rows = new List<object>();
            foreach (var p in state.Projects.Where(p => !p.IsArchived && MatchesMachine(p.Location, hostKind, connectionId, distribution)))
            {
                var label = hostKind == HostKind.Local ? p.Name : $"{title}:{p.Name}";
                rows.Add(new
                {
                    target_id = p.Id.ToString("D"),
                    name = p.Name,
                    label,
                    path = p.Location.Directory,
                    connection_id = connectionId?.ToString("D"),
                    connection_name = hostKind == HostKind.Ssh ? title : null,
                    distribution,
                    enabled = enabledSet.Contains(p.Id),
                    is_project = true
                });
            }
            foreach (var extra in state.Cto.ExtraTargets.Where(t => MatchesMachine(t.Location, hostKind, connectionId, distribution)))
            {
                rows.Add(new
                {
                    target_id = extra.Id.ToString("D"),
                    name = extra.FolderName,
                    label = extra.EffectiveLabel,
                    path = extra.Directory,
                    connection_id = connectionId?.ToString("D"),
                    connection_name = hostKind == HostKind.Ssh ? title : null,
                    distribution,
                    enabled = true,
                    is_project = false
                });
            }

            sections.Add(new
            {
                connection_id = connectionId?.ToString("D"),
                distribution,
                title,
                is_local = hostKind == HostKind.Local,
                is_available = true,
                rows = rows.ToArray()
            });
        }

        AddSection(LocalMachineLabel, HostKind.Local, null, null);
        if (wslDistributions is not null)
        {
            foreach (var distro in wslDistributions)
                AddSection(distro, HostKind.Wsl, null, distro);
        }
        foreach (var conn in state.Connections)
            AddSection(conn.Name, HostKind.Ssh, conn.Id, null);

        return sections.ToArray();
    }

    public static int CountEnabledTargets(WorkspaceState state)
    {
        var enabledSet = state.Cto.EnabledProjectIds.ToHashSet();
        var activeProjects = state.Projects.Count(p => !p.IsArchived && enabledSet.Contains(p.Id));
        return activeProjects + state.Cto.ExtraTargets.Count;
    }

    public static IReadOnlyList<CtoScopeTarget> BuildEnabledTargets(WorkspaceState state)
    {
        var enabledIds = state.Cto.EnabledProjectIds.ToHashSet();
        var targets = new List<CtoScopeTarget>();
        foreach (var project in state.Projects.Where(p => !p.IsArchived && enabledIds.Contains(p.Id)))
        {
            var machineName = project.Location.Kind == HostKind.Ssh
                ? state.Connections.FirstOrDefault(c => c.Id == project.Location.ConnectionId)?.Name
                : null;
            targets.Add(new CtoScopeTarget
            {
                Id = project.Id,
                Label = machineName is not null
                    ? $"{machineName}:{project.Name}"
                    : (project.Location.Kind == HostKind.Wsl ? $"{project.Location.Distribution}:{project.Name}" : project.Name),
                HostKind = project.Location.Kind,
                Directory = project.Location.Directory,
                Distribution = project.Location.Distribution,
                ConnectionId = project.Location.ConnectionId,
                MachineName = machineName,
                ProjectId = project.Id
            });
        }
        targets.AddRange(state.Cto.ExtraTargets);
        return targets;
    }

    public static async Task<object> SearchAsync(
        WorkspaceState state,
        string? query,
        string? source,
        string? parentPath,
        int limit,
        CancellationToken cancellation = default)
    {
        var cleanQuery = (query ?? "").Trim();
        var effectiveSource = string.IsNullOrWhiteSpace(source) ? "all" : source.Trim().ToLowerInvariant();
        var clampedLimit = Math.Clamp(limit, 1, 100);
        var searchLocal = effectiveSource is "local" or "all";
        var searchGitHub = effectiveSource is "github" or "all";

        IReadOnlyList<string> roots = [];
        if (searchLocal)
        {
            if (!string.IsNullOrWhiteSpace(parentPath))
            {
                var validated = await ProjectDirectories.Validate(
                    new ExecutionLocation(HostKind.Local, parentPath.Trim()),
                    state.Connections).ConfigureAwait(false);
                roots = [validated.Directory];
            }
            else
            {
                roots = CtoProjectDiscovery.DefaultLocalSearchRoots(state.Preferences.ProjectsRoot);
            }
        }

        var comparer = OperatingSystem.IsWindows() ? StringComparer.OrdinalIgnoreCase : StringComparer.Ordinal;
        var enabledSet = state.Cto.EnabledProjectIds.ToHashSet();
        var known = new Dictionary<string, (string TargetId, bool Enabled, bool Archived)>(comparer);
        foreach (var p in state.Projects.Where(static p => p.Location.Kind == HostKind.Local))
        {
            var norm = NormalizeLocalPath(p.Location.Directory);
            known[norm] = (p.Id.ToString("D"), !p.IsArchived && enabledSet.Contains(p.Id), p.IsArchived);
        }
        foreach (var extra in state.Cto.ExtraTargets.Where(static t => t.HostKind == HostKind.Local))
        {
            var norm = NormalizeLocalPath(extra.Directory);
            known.TryAdd(norm, (extra.Id.ToString("D"), true, false));
        }

        var localHits = searchLocal
            ? await Task.Run(() => CtoProjectDiscovery.SearchLocal(cleanQuery, roots, clampedLimit), cancellation).ConfigureAwait(false)
            : [];

        IReadOnlyList<CtoGitHubRepoCandidate> githubHits = [];
        bool? githubAvailable = null;
        string? githubError = null;
        if (searchGitHub)
        {
            try
            {
                githubHits = await CtoProjectDiscovery.SearchGitHubAsync(cleanQuery, clampedLimit, cancellation: cancellation).ConfigureAwait(false);
                githubAvailable = true;
            }
            catch (Exception ex)
            {
                githubAvailable = false;
                githubError = ex.GetBaseException().Message;
            }
        }

        var localPayload = localHits.Select(item =>
        {
            var norm = NormalizeLocalPath(item.Path);
            var hasKnown = known.TryGetValue(norm, out var info);
            return (object)new
            {
                source = "local",
                name = item.Name,
                path = item.Path,
                modified_at = item.ModifiedAt.ToUniversalTime().ToString("O"),
                is_git_repo = item.IsGitRepo,
                already_added = hasKnown,
                target_id = hasKnown ? info.TargetId : null,
                enabled = hasKnown && info.Enabled,
                archived = hasKnown && info.Archived
            };
        }).ToArray();

        var githubPayload = githubHits.Select(repo => (object)new
        {
            source = "github",
            name = repo.Name,
            full_name = repo.FullName,
            url = repo.Url,
            @private = repo.IsPrivate,
            description = repo.Description,
            updated_at = repo.UpdatedAt
        }).ToArray();

        return new
        {
            tab_id = state.Cto.TabId.ToString("D"),
            query = cleanQuery,
            source = effectiveSource,
            searched_roots = searchLocal ? roots : null,
            github_available = githubAvailable,
            github_error = githubError,
            local = localPayload,
            github = githubPayload,
            results = localPayload.Concat(githubPayload).ToArray()
        };
    }

    public static async Task<(ProjectState Project, object Payload)> CreateProjectAsync(
        WorkspaceState state,
        string name,
        string? parentPath,
        Guid? connectionId,
        bool enableInCto,
        CancellationToken cancellation = default)
    {
        var cleaned = (name ?? "").Trim();
        if (cleaned.Length == 0)
            throw new InvalidOperationException("Précise un nom de projet non vide.");
        ProjectDirectories.ValidateName(cleaned);

        ExecutionLocation baseLoc;
        if (connectionId is Guid cid)
        {
            var conn = state.Connections.FirstOrDefault(c => c.Id == cid)
                ?? throw new InvalidOperationException($"Connexion SSH introuvable : {cid:D}");
            var root = !string.IsNullOrWhiteSpace(parentPath)
                ? parentPath.Trim()
                : (string.IsNullOrWhiteSpace(conn.ProjectsRoot) ? "~/Projects" : conn.ProjectsRoot);
            baseLoc = new ExecutionLocation(HostKind.Ssh, root, ConnectionId: cid);
        }
        else
        {
            var root = !string.IsNullOrWhiteSpace(parentPath) ? parentPath.Trim() : state.Preferences.ProjectsRoot;
            baseLoc = new ExecutionLocation(HostKind.Local, root);
        }

        cancellation.ThrowIfCancellationRequested();
        var createdLoc = await ProjectDirectories.Create(baseLoc, cleaned, state.Connections).ConfigureAwait(false);
        var project = RegisterOrUnarchiveProject(state, createdLoc, cleaned, enableInCto);
        return (project, BuildProjectResponse(state, project, created: true));
    }

    public static async Task<(ProjectState Project, object Payload)> AddProjectAsync(
        WorkspaceState state,
        string? path,
        string? github,
        string? parentPath,
        Guid? connectionId,
        bool? explicitEnabled,
        CancellationToken cancellation = default)
    {
        var cleanPath = string.IsNullOrWhiteSpace(path) ? null : path.Trim();
        var cleanGitHub = string.IsNullOrWhiteSpace(github) ? null : github.Trim();
        if (cleanPath is null && cleanGitHub is null)
            throw new InvalidOperationException("Précise soit `path` (dossier local ou SSH existant), soit `github` (owner/repo ou URL GitHub).");
        if (cleanPath is not null && cleanGitHub is not null)
            throw new InvalidOperationException("Précise soit `path`, soit `github`, pas les deux en même temps.");

        ExecutionLocation validatedLoc;
        var cloned = false;
        CtoGitHubRepoSpec? spec = null;

        if (cleanGitHub is not null)
        {
            if (connectionId.HasValue)
                throw new InvalidOperationException("Le clonage GitHub via `cto_project_add` crée une copie locale (ne passe pas `connection_id`).");
            spec = CtoProjectDiscovery.ParseGitHubSpec(cleanGitHub);
            var rootRaw = !string.IsNullOrWhiteSpace(parentPath) ? parentPath.Trim() : state.Preferences.ProjectsRoot;
            var rootFull = Path.GetFullPath(AppChannel.ExpandHome(rootRaw));
            Directory.CreateDirectory(rootFull);
            var destination = Path.Combine(rootFull, spec.Repo);
            if (Directory.Exists(destination) || File.Exists(destination))
                throw new InvalidOperationException($"Le dossier « {destination} » existe déjà. Passe `path` à `cto_project_add` pour l’ajouter sans cloner.");

            await CtoProjectDiscovery.CloneGitHubAsync(spec, destination, cancellation: cancellation).ConfigureAwait(false);
            validatedLoc = await ProjectDirectories.Validate(new ExecutionLocation(HostKind.Local, destination), state.Connections).ConfigureAwait(false);
            cloned = true;
        }
        else
        {
            var loc = connectionId is Guid cid
                ? new ExecutionLocation(HostKind.Ssh, cleanPath!, ConnectionId: cid)
                : new ExecutionLocation(HostKind.Local, cleanPath!);
            if (connectionId is Guid checkCid && state.Connections.All(c => c.Id != checkCid))
                throw new InvalidOperationException($"Connexion SSH introuvable : {checkCid:D}");
            validatedLoc = await ProjectDirectories.Validate(loc, state.Connections).ConfigureAwait(false);
        }

        var alreadyExisted = FindMatchingProject(state, validatedLoc) is not null;
        var enableInCto = explicitEnabled ?? true;
        var project = RegisterOrUnarchiveProject(state, validatedLoc, validatedLoc.Name, enableInCto);
        if (explicitEnabled == false)
            state.Cto.EnabledProjectIds.Remove(project.Id);

        var payload = BuildProjectResponse(state, project, cloned: cloned, alreadyExisted: alreadyExisted, github: spec?.FullName);
        return (project, payload);
    }

    public static object ToggleOrSetEnabled(
        WorkspaceState state,
        Guid? targetId,
        string? path,
        Guid? connectionId,
        bool? desiredEnabled,
        IReadOnlyList<string>? wslDistributions = null)
    {
        if (targetId is Guid tid)
        {
            var archivedProject = state.Projects.FirstOrDefault(p => p.Id == tid && p.IsArchived);
            if (archivedProject is not null)
            {
                if (desiredEnabled == false)
                {
                    var archivedSections = BuildProjectSectionsPayload(state, wslDistributions);
                    return new
                    {
                        tab_id = state.Cto.TabId.ToString("D"),
                        target_id = archivedProject.Id.ToString("D"),
                        name = archivedProject.Name,
                        label = ProjectLabelFor(state, archivedProject),
                        path = archivedProject.Location.Directory,
                        machine = MachineLabelFor(state, archivedProject.Location),
                        connection_id = archivedProject.Location.ConnectionId?.ToString("D"),
                        is_local = archivedProject.Location.Kind == HostKind.Local,
                        enabled = false,
                        archived = true,
                        enabled_projects_count = CountEnabledTargets(state),
                        project_sections = archivedSections
                    };
                }
                throw new InvalidOperationException($"Le projet « {archivedProject.Name} » est archivé. Restaure-le d’abord avec cto_project_archive (archived: false).");
            }

            var project = state.Projects.FirstOrDefault(p => p.Id == tid && !p.IsArchived);
            if (project is not null)
            {
                var currently = state.Cto.EnabledProjectIds.Contains(project.Id);
                var next = desiredEnabled ?? !currently;
                if (next && !currently)
                {
                    state.Cto.EnabledProjectIds.Add(project.Id);
                    ExpandMachineKey(state, project.Location);
                }
                else if (!next && currently)
                {
                    state.Cto.EnabledProjectIds.Remove(project.Id);
                }
                return BuildToggleResponse(state, project.Id, project.Name, ProjectLabelFor(state, project), project.Location, next, wslDistributions);
            }

            var extra = state.Cto.ExtraTargets.FirstOrDefault(t => t.Id == tid);
            if (extra is not null)
            {
                var next = desiredEnabled ?? false;
                if (!next)
                    state.Cto.ExtraTargets.Remove(extra);
                else
                    ExpandMachineKey(state, extra.Location);
                return BuildToggleResponse(state, extra.Id, extra.FolderName, extra.EffectiveLabel, extra.Location, next, wslDistributions);
            }
        }

        if (!string.IsNullOrWhiteSpace(path))
        {
            var loc = connectionId is Guid cid
                ? new ExecutionLocation(HostKind.Ssh, path.Trim(), ConnectionId: cid)
                : new ExecutionLocation(HostKind.Local, path.Trim());
            if (connectionId is Guid checkCid && state.Connections.All(c => c.Id != checkCid))
                throw new InvalidOperationException("Unknown SSH connection ID.");

            if (FindMatchingProject(state, loc) is { IsArchived: false } matchedProject)
                return ToggleOrSetEnabled(state, matchedProject.Id, null, null, desiredEnabled, wslDistributions);

            var existingExtra = state.Cto.ExtraTargets.FirstOrDefault(t => SameLocation(t.Location, loc));
            var next = desiredEnabled ?? (existingExtra is null);
            if (next && existingExtra is null)
            {
                var added = new CtoScopeTarget
                {
                    HostKind = loc.Kind,
                    Directory = loc.Kind == HostKind.Local ? NormalizeLocalPath(loc.Directory) : loc.Directory,
                    ConnectionId = loc.ConnectionId,
                    MachineName = loc.Kind == HostKind.Ssh ? state.Connections.FirstOrDefault(c => c.Id == loc.ConnectionId)?.Name : null
                };
                state.Cto.ExtraTargets.Add(added);
                ExpandMachineKey(state, added.Location);
                return BuildToggleResponse(state, added.Id, added.FolderName, added.EffectiveLabel, added.Location, true, wslDistributions);
            }
            if (!next && existingExtra is not null)
            {
                state.Cto.ExtraTargets.Remove(existingExtra);
                return BuildToggleResponse(state, existingExtra.Id, existingExtra.FolderName, existingExtra.EffectiveLabel, existingExtra.Location, false, wslDistributions);
            }
            if (existingExtra is not null)
                return BuildToggleResponse(state, existingExtra.Id, existingExtra.FolderName, existingExtra.EffectiveLabel, existingExtra.Location, true, wslDistributions);
        }

        throw new InvalidOperationException("Projet ou dossier CTO introuvable. Actualise l’état CTO.");
    }

    public static ProjectState ArchiveOrRestore(WorkspaceState state, Guid targetId, bool archived)
    {
        var project = state.Projects.FirstOrDefault(p => p.Id == targetId);
        if (project is null)
        {
            if (state.Cto.ExtraTargets.Any(t => t.Id == targetId))
                throw new InvalidOperationException("Ce dossier CTO n’est pas un projet Termiable et ne peut pas être archivé. Utilise `cto_project_remove` pour le retirer de la liste.");
            throw new InvalidOperationException($"Projet introuvable : {targetId:D}.");
        }

        project.ArchivedAt = archived ? DateTimeOffset.UtcNow : null;
        if (archived)
        {
            state.Cto.EnabledProjectIds.Remove(project.Id);
            state.Cto.ExtraTargets.RemoveAll(t => SameLocation(t.Location, project.Location));
        }
        return project;
    }

    public static object BuildProjectResponse(
        WorkspaceState state,
        ProjectState project,
        bool? created = null,
        bool? cloned = null,
        bool? alreadyExisted = null,
        string? github = null)
    {
        var dict = new Dictionary<string, object?>(StringComparer.Ordinal)
        {
            ["tab_id"] = state.Cto.TabId.ToString("D"),
            ["target_id"] = project.Id.ToString("D"),
            ["name"] = project.Name,
            ["label"] = ProjectLabelFor(state, project),
            ["path"] = project.Location.Directory,
            ["machine"] = MachineLabelFor(state, project.Location),
            ["connection_id"] = project.Location.ConnectionId?.ToString("D"),
            ["is_local"] = project.Location.Kind == HostKind.Local,
            ["is_project"] = true,
            ["enabled"] = !project.IsArchived && state.Cto.EnabledProjectIds.Contains(project.Id),
            ["archived"] = project.IsArchived,
            ["enabled_projects_count"] = CountEnabledTargets(state)
        };
        if (created.HasValue) dict["created"] = created.Value;
        if (cloned.HasValue) dict["cloned"] = cloned.Value;
        if (alreadyExisted.HasValue) dict["already_existed"] = alreadyExisted.Value;
        if (!string.IsNullOrWhiteSpace(github)) dict["github"] = github;
        return dict;
    }

    public static string MachineKeyFor(ExecutionLocation loc) => loc.Kind switch
    {
        HostKind.Ssh when loc.ConnectionId is Guid cid => $"ssh:{cid:D}",
        HostKind.Wsl when !string.IsNullOrWhiteSpace(loc.Distribution) => $"wsl:{loc.Distribution.ToLowerInvariant()}",
        _ => "local"
    };

    public static string MachineLabelFor(WorkspaceState state, ExecutionLocation loc) => loc.Kind switch
    {
        HostKind.Ssh => state.Connections.FirstOrDefault(c => c.Id == loc.ConnectionId)?.Name ?? "SSH",
        HostKind.Wsl => loc.Distribution ?? "WSL",
        _ => LocalMachineLabel
    };

    public static string ProjectLabelFor(WorkspaceState state, ProjectState project)
    {
        if (project.Location.Kind == HostKind.Local) return project.Name;
        return $"{MachineLabelFor(state, project.Location)}:{project.Name}";
    }

    private static object BuildToggleResponse(
        WorkspaceState state,
        Guid targetId,
        string name,
        string label,
        ExecutionLocation location,
        bool enabled,
        IReadOnlyList<string>? wslDistributions) => new
        {
            tab_id = state.Cto.TabId.ToString("D"),
            target_id = targetId.ToString("D"),
            name,
            label,
            path = location.Directory,
            machine = MachineLabelFor(state, location),
            connection_id = location.ConnectionId?.ToString("D"),
            is_local = location.Kind == HostKind.Local,
            enabled,
            archived = false,
            enabled_projects_count = CountEnabledTargets(state),
            project_sections = BuildProjectSectionsPayload(state, wslDistributions)
        };

    private static ProjectState RegisterOrUnarchiveProject(WorkspaceState state, ExecutionLocation location, string fallbackName, bool enableInCto)
    {
        var existing = FindMatchingProject(state, location);
        if (existing is not null)
        {
            existing.ArchivedAt = null;
            if (enableInCto && !state.Cto.EnabledProjectIds.Contains(existing.Id))
                state.Cto.EnabledProjectIds.Add(existing.Id);
            if (enableInCto)
                ExpandMachineKey(state, existing.Location);
            return existing;
        }

        var proj = new ProjectState
        {
            Name = string.IsNullOrWhiteSpace(fallbackName) ? "Projet" : fallbackName,
            Location = location
        };
        state.Projects.Add(proj);
        if (enableInCto)
        {
            state.Cto.EnabledProjectIds.Add(proj.Id);
            ExpandMachineKey(state, proj.Location);
        }
        return proj;
    }

    private static void ExpandMachineKey(WorkspaceState state, ExecutionLocation loc)
    {
        var key = MachineKeyFor(loc);
        state.Cto.CollapsedMachineKeys.RemoveAll(k => k.Equals(key, StringComparison.OrdinalIgnoreCase));
    }

    public static ProjectState? FindMatchingProject(WorkspaceState state, ExecutionLocation location) =>
        state.Projects.FirstOrDefault(p => SameLocation(p.Location, location));

    public static bool SameLocation(ExecutionLocation left, ExecutionLocation right)
    {
        if (left.Kind != right.Kind || left.ConnectionId != right.ConnectionId)
            return false;
        if (!string.Equals(left.Distribution, right.Distribution, StringComparison.OrdinalIgnoreCase))
            return false;
        if (left.Kind == HostKind.Local)
        {
            var cmp = OperatingSystem.IsWindows() ? StringComparison.OrdinalIgnoreCase : StringComparison.Ordinal;
            return string.Equals(NormalizeLocalPath(left.Directory), NormalizeLocalPath(right.Directory), cmp);
        }
        var l = left.Directory.Trim().Replace('\\', '/').TrimEnd('/');
        var r = right.Directory.Trim().Replace('\\', '/').TrimEnd('/');
        return string.Equals(l, r, StringComparison.Ordinal);
    }

    private static bool MatchesMachine(ExecutionLocation loc, HostKind hostKind, Guid? connectionId, string? distribution) =>
        loc.Kind == hostKind && hostKind switch
        {
            HostKind.Ssh => loc.ConnectionId == connectionId,
            HostKind.Wsl => string.Equals(loc.Distribution, distribution, StringComparison.OrdinalIgnoreCase),
            _ => true
        };

    private static string NormalizeLocalPath(string raw)
    {
        try
        {
            return Path.TrimEndingDirectorySeparator(Path.GetFullPath(AppChannel.ExpandHome(raw.Trim())));
        }
        catch
        {
            return raw.Trim().TrimEnd('/', '\\');
        }
    }
}
