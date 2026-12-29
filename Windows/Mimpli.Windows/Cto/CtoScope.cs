using System.Windows;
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
}
