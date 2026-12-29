using System.IO;
using Termiable.Core.Execution;
using Termiable.Core.Identity;

namespace Termiable.Core.Workspace;

public sealed record ProjectFolderImportResult(
    string ParentDirectory,
    IReadOnlyList<ProjectState> AddedProjects,
    int SkippedExistingCount,
    int AutoEnabledCount)
{
    public int DiscoveredCount => AddedProjects.Count + SkippedExistingCount;
}

/// <summary>
/// Scans a local parent folder and imports its direct child project folders into a <see cref="WorkspaceState"/>.
/// </summary>
public static class ProjectFolderImporter
{
    public static IReadOnlySet<string> IgnoredDirectoryNames { get; } = new HashSet<string>(StringComparer.OrdinalIgnoreCase)
    {
        "node_modules",
        "bin",
        "obj",
        "dist",
        "build",
        "__pycache__",
        "target"
    };

    public static bool ShouldIgnoreDirectoryName(string? name) =>
        string.IsNullOrWhiteSpace(name) ||
        name.StartsWith('.') ||
        IgnoredDirectoryNames.Contains(name);

    public static IReadOnlyList<string> ScanSubdirectories(string parentDirectory)
    {
        if (string.IsNullOrWhiteSpace(parentDirectory))
            throw new ArgumentException("Parent directory path is required.", nameof(parentDirectory));

        var fullParent = NormalizeLocalPath(parentDirectory);
        if (!Directory.Exists(fullParent))
            throw new DirectoryNotFoundException($"Dossier introuvable : {fullParent}");

        var options = new EnumerationOptions
        {
            IgnoreInaccessible = true,
            RecurseSubdirectories = false,
            ReturnSpecialDirectories = false,
            AttributesToSkip = FileAttributes.System
        };

        var directories = new DirectoryInfo(fullParent)
            .EnumerateDirectories("*", options)
            .Where(static dir => !ShouldIgnoreDirectoryName(dir.Name))
            .OrderBy(static dir => dir.Name, StringComparer.OrdinalIgnoreCase)
            .ThenBy(static dir => dir.Name, StringComparer.Ordinal)
            .Select(static dir => Path.TrimEndingDirectorySeparator(dir.FullName))
            .ToArray();

        return directories;
    }

    public static ProjectFolderImportResult ImportLocalSubfolders(
        WorkspaceState workspace,
        string parentDirectory,
        Guid? spaceId = null)
    {
        ArgumentNullException.ThrowIfNull(workspace);

        var fullParent = NormalizeLocalPath(parentDirectory);
        var subfolders = ScanSubdirectories(fullParent);

        var pathComparer = OperatingSystem.IsWindows()
            ? StringComparer.OrdinalIgnoreCase
            : StringComparer.Ordinal;

        var existingPaths = new HashSet<string>(pathComparer);
        foreach (var project in workspace.Projects)
        {
            if (project.Location.Kind != HostKind.Local || string.IsNullOrWhiteSpace(project.Location.Directory))
                continue;
            existingPaths.Add(TryNormalizeLocalPath(project.Location.Directory));
        }

        var added = new List<ProjectState>();
        var skipped = 0;

        foreach (var dirPath in subfolders)
        {
            var normalized = NormalizeLocalPath(dirPath);
            if (!existingPaths.Add(normalized))
            {
                skipped++;
                continue;
            }

            var location = new ExecutionLocation(HostKind.Local, normalized);
            var project = new ProjectState
            {
                Name = location.Name.Length == 0 ? normalized : location.Name,
                Location = location,
                SpaceId = spaceId
            };
            workspace.Projects.Add(project);
            added.Add(project);
        }

        var autoEnabled = 0;
        if (subfolders.Count == 1 && added.Count == 1)
        {
            if (!workspace.Cto.EnabledProjectIds.Contains(added[0].Id))
                workspace.Cto.EnabledProjectIds.Add(added[0].Id);
            autoEnabled = 1;
        }

        return new ProjectFolderImportResult(fullParent, added, skipped, autoEnabled);
    }

    public static string FormatSummary(ProjectFolderImportResult result)
    {
        ArgumentNullException.ThrowIfNull(result);

        if (result.DiscoveredCount == 0)
            return "Aucun sous-dossier de projet trouvé dans ce dossier.";

        if (result.AddedProjects.Count == 0)
        {
            return result.SkippedExistingCount == 1
                ? "Ce projet est déjà dans la liste."
                : $"Les {result.SkippedExistingCount} projets de ce dossier sont déjà dans la liste.";
        }

        if (result.AddedProjects.Count == 1 && result.AutoEnabledCount == 1)
            return $"Projet « {result.AddedProjects[0].Name} » ajouté et activé.";

        var skippedSuffix = result.SkippedExistingCount switch
        {
            0 => "",
            1 => " (1 déjà présent)",
            _ => $" ({result.SkippedExistingCount} déjà présents)"
        };

        return result.AddedProjects.Count == 1
            ? $"1 projet ajouté{skippedSuffix}. Cochez-le pour l’activer."
            : $"{result.AddedProjects.Count} projets ajoutés{skippedSuffix}. Cochez ceux à activer.";
    }

    private static string NormalizeLocalPath(string path) =>
        Path.TrimEndingDirectorySeparator(Path.GetFullPath(AppChannel.ExpandHome(path.Trim())));

    private static string TryNormalizeLocalPath(string path)
    {
        try
        {
            return NormalizeLocalPath(path);
        }
        catch
        {
            return Path.TrimEndingDirectorySeparator(path.Trim());
        }
    }
}
