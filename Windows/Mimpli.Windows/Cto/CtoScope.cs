using System.IO;
using System.Windows;
using Microsoft.Win32;
using Termiable.Core.Cto;
using Termiable.Core.Execution;
using Termiable.Core.Workspace;

namespace Mimpli.Windows.Cto;

/// <summary>
/// The projects and folders the CTO may work on. The header menu and the sidebar both edit it here.
/// </summary>
internal sealed class CtoScope(Window owner, WorkspaceState workspace)
{
    internal event Action? Changed;
    internal event Action<string>? Noticed;

    internal bool IsEnabled(ProjectState project) => workspace.Cto.EnabledProjectIds.Contains(project.Id);

    internal void SetEnabled(ProjectState project, bool enabled)
    {
        var ids = workspace.Cto.EnabledProjectIds;
        if (enabled == ids.Contains(project.Id))
            return;
        if (enabled)
            ids.Add(project.Id);
        else
            ids.Remove(project.Id);
        Changed?.Invoke();
    }

    internal void Remove(CtoScopeTarget target)
    {
        if (workspace.Cto.ExtraTargets.Remove(target))
            Changed?.Invoke();
    }

    internal void AddFolder(Guid? connectionId = null, string? distribution = null)
    {
        var dialog = new LocationDialog(owner, workspace, create: false, terminal: false, connectionId, distribution);
        if (dialog.Show() is not { } location)
            return;

        var targets = workspace.Cto.ExtraTargets;
        var comparison = location.UsesWindowsPaths ? StringComparison.OrdinalIgnoreCase : StringComparison.Ordinal;
        if (targets.Any(target =>
                target.HostKind == location.Kind &&
                string.Equals(target.Distribution, location.Distribution, StringComparison.OrdinalIgnoreCase) &&
                target.ConnectionId == location.ConnectionId &&
                string.Equals(target.Directory, location.Directory, comparison)))
        {
            return;
        }

        targets.Add(new CtoScopeTarget
        {
            HostKind = location.Kind,
            Directory = location.Directory,
            Distribution = location.Distribution,
            ConnectionId = location.ConnectionId,
            MachineName = location.Kind == HostKind.Ssh
                ? workspace.Connections.FirstOrDefault(connection => connection.Id == location.ConnectionId)?.Name
                : null
        });
        Changed?.Invoke();
    }

    internal ProjectFolderImportResult? ImportProjectsFolder()
    {
        var initialDirectory = Directory.Exists(workspace.Preferences.ProjectsRoot)
            ? workspace.Preferences.ProjectsRoot
            : ExecutionLocation.Home.Directory;

        var picker = new OpenFolderDialog
        {
            Title = "Ajouter un dossier de projets",
            InitialDirectory = initialDirectory
        };
        if (picker.ShowDialog(owner) != true || string.IsNullOrWhiteSpace(picker.FolderName))
            return null;

        try
        {
            var result = ProjectFolderImporter.ImportLocalSubfolders(workspace, picker.FolderName);
            if (result.AddedProjects.Count > 0)
            {
                workspace.Cto.CollapsedMachineKeys.RemoveAll(
                    static key => key.Equals("local", StringComparison.OrdinalIgnoreCase));
                Changed?.Invoke();
            }
            Noticed?.Invoke(ProjectFolderImporter.FormatSummary(result));
            return result;
        }
        catch (Exception error)
        {
            Noticed?.Invoke(error.GetBaseException().Message);
            return null;
        }
    }
}
