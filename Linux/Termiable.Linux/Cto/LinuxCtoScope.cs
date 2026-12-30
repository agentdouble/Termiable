using Termiable.Core.Cto;
using Termiable.Core.Execution;
using Termiable.Core.Workspace;
using Termiable.Linux.Ui;

namespace Termiable.Linux.Cto;

/// <summary>
/// Manages the projects and extra folders authorized in CTO scope on Linux (local + SSH),
/// including quick blank project creation, existing folder attachment, one-click parent folder import,
/// archiving/restoring, and non-destructive removal.
/// </summary>
internal sealed class LinuxCtoScope(MainWindow mainWindow)
{
    public event Action? Changed;
    public event Action<string>? Noticed;

    public WorkspaceState Workspace => mainWindow.State;

    public bool IsEnabled(ProjectState project) =>
        !project.IsArchived && Workspace.Cto.EnabledProjectIds.Contains(project.Id);

    public void SetEnabled(ProjectState project, bool enabled)
    {
        if (project.IsArchived && enabled)
            return;
        var ids = Workspace.Cto.EnabledProjectIds;
        if (enabled == ids.Contains(project.Id))
            return;
        if (enabled)
            ids.Add(project.Id);
        else
            ids.Remove(project.Id);
        NotifyChanged();
    }

    public void Toggle(ProjectState project) => SetEnabled(project, !IsEnabled(project));

    public void RemoveExtraTarget(CtoScopeTarget target)
    {
        if (Workspace.Cto.ExtraTargets.Remove(target))
            NotifyChanged();
    }

    public async Task CreateBlankProjectAsync(Guid? connectionId = null)
    {
        var machineName = connectionId is Guid cid
            ? Workspace.Connections.FirstOrDefault(c => c.Id == cid)?.Name ?? "SSH"
            : CtoProjectControl.LocalMachineLabel;

        var name = await GtkDialogs.PromptTextAsync(
            mainWindow.WindowHandle,
            "Nouveau projet vierge",
            $"Nom du dossier à créer sur {machineName} :",
            placeholder: "mon-projet",
            confirmLabel: "Créer et activer");
        if (string.IsNullOrWhiteSpace(name))
            return;

        try
        {
            var (project, _) = await CtoProjectControl.CreateProjectAsync(
                Workspace, name.Trim(), parentPath: null, connectionId: connectionId, enableInCto: true);
            GtkUi.Dispatch(() =>
            {
                NotifyChanged();
                Noticed?.Invoke($"Projet « {project.Name} » créé et activé.");
            });
        }
        catch (Exception ex)
        {
            GtkDialogs.ShowInfo(mainWindow.WindowHandle, "Création de projet impossible", ex.GetBaseException().Message);
        }
    }

    public async Task AddExistingFolderAsync(Guid? connectionId = null)
    {
        ExecutionLocation startLoc;
        string title;
        if (connectionId is Guid cid && Workspace.Connections.FirstOrDefault(c => c.Id == cid) is { } conn)
        {
            var root = string.IsNullOrWhiteSpace(conn.ProjectsRoot) ? "~" : conn.ProjectsRoot;
            startLoc = new ExecutionLocation(HostKind.Ssh, root, ConnectionId: cid);
            title = $"Ajouter un dossier ({conn.Name})";
        }
        else
        {
            startLoc = new ExecutionLocation(HostKind.Local, Workspace.Preferences.ProjectsRoot);
            title = "Ajouter un dossier existant";
        }

        var chosen = await GtkDialogs.PickFolderAsync(
            mainWindow.WindowHandle,
            title,
            startLoc,
            Workspace.Connections);
        if (string.IsNullOrWhiteSpace(chosen))
            return;

        try
        {
            var (project, _) = await CtoProjectControl.AddProjectAsync(
                Workspace, path: chosen, github: null, parentPath: null, connectionId: connectionId, explicitEnabled: true);
            GtkUi.Dispatch(() =>
            {
                NotifyChanged();
                Noticed?.Invoke($"Projet « {project.Name} » activé pour CTO.");
            });
        }
        catch (Exception ex)
        {
            GtkDialogs.ShowInfo(mainWindow.WindowHandle, "Ajout de dossier impossible", ex.GetBaseException().Message);
        }
    }

    public async Task ImportProjectsFolderAsync()
    {
        var initialDir = Directory.Exists(Workspace.Preferences.ProjectsRoot)
            ? Workspace.Preferences.ProjectsRoot
            : ExecutionLocation.Home.Directory;

        var chosen = await GtkDialogs.PickFolderAsync(
            mainWindow.WindowHandle,
            "Importer un dossier de projets",
            new ExecutionLocation(HostKind.Local, initialDir),
            Workspace.Connections);
        if (string.IsNullOrWhiteSpace(chosen))
            return;

        try
        {
            var result = ProjectFolderImporter.ImportLocalSubfolders(Workspace, chosen);
            if (result.AddedProjects.Count > 0)
            {
                Workspace.Cto.CollapsedMachineKeys.RemoveAll(
                    static key => key.Equals("local", StringComparison.OrdinalIgnoreCase));
                NotifyChanged();
            }
            Noticed?.Invoke(ProjectFolderImporter.FormatSummary(result));
        }
        catch (Exception ex)
        {
            Noticed?.Invoke(ex.GetBaseException().Message);
        }
    }

    public void SetArchiveProject(ProjectState project, bool archived)
    {
        CtoProjectControl.ArchiveOrRestore(Workspace, project.Id, archived);
        mainWindow.OnProjectArchiveChangedFromCto(project, archived);
        NotifyChanged();
    }

    public async Task RemoveProjectAsync(ProjectState project)
    {
        var ok = await GtkDialogs.ConfirmAsync(
            mainWindow.WindowHandle,
            "Retirer le projet de Termiable",
            $"Retirer « {project.Name} » de Termiable et de CTO ?\n\nLes fichiers sur disque ({project.Location.Directory}) ne sont pas supprimés.",
            confirmLabel: "Retirer",
            destructive: true);
        if (!ok)
            return;

        try
        {
            Workspace.Cto.EnabledProjectIds.Remove(project.Id);
            await mainWindow.RemoveItemAsync("project", project.Id);
            GtkUi.Dispatch(NotifyChanged);
        }
        catch (Exception ex)
        {
            GtkDialogs.ShowInfo(mainWindow.WindowHandle, "Retrait impossible", ex.GetBaseException().Message);
        }
    }

    public void NotifyChanged() => Changed?.Invoke();
}
