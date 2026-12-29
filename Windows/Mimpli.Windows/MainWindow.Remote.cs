using System.Security.Cryptography;
using Termiable.Core.Execution;
using Termiable.Core.Workspace;

namespace Mimpli.Windows;

internal sealed partial class MainWindow
{
    private readonly SemaphoreSlim catalogGate = new(1);
    private readonly Dictionary<Guid, string> publishedLayouts = [];

    private async Task PublishRemoteLayouts()
    {
        if (!await catalogGate.WaitAsync(0))
            return;
        try
        {
            foreach (var session in state.Sessions.Where(static session => session.Location.Kind == HostKind.Ssh).ToArray())
            {
                if (closing)
                    return;
                if (!state.Sessions.Contains(session) || changing.Contains(session.Id))
                    continue;
                if (state.Connections.FirstOrDefault(c => c.Id == session.Location.ConnectionId) is { } conn &&
                    SshSessions.IsWindowsHost(conn))
                    continue;
                if (!session.Tabs.SelectMany(static tab => tab.Root.Panes()).Any(pane => panes.GetValueOrDefault(pane.Id)?.Running == true))
                    continue;

                var encoded = RemoteCatalog.Encode(session);
                var hash = Convert.ToHexString(SHA256.HashData(encoded));
                if (publishedLayouts.GetValueOrDefault(session.Id) == hash)
                    continue;

                try
                {
                    await RemoteCatalog.Publish(session.Location, state.Connections, session.Id, encoded);
                    publishedLayouts[session.Id] = hash;
                }
                catch (Exception error)
                {
                    Report(error.GetBaseException().Message);
                }
            }
        }
        finally
        {
            catalogGate.Release();
        }
    }

    private async Task<bool> RemoveRemoteCatalog(SessionState session)
    {
        if (session.Location.Kind != HostKind.Ssh)
            return true;
        if (state.Connections.FirstOrDefault(c => c.Id == session.Location.ConnectionId) is { } conn &&
            SshSessions.IsWindowsHost(conn))
            return true;
        await catalogGate.WaitAsync();
        try
        {
            await RemoteCatalog.Remove(session.Location, state.Connections, session.Id);
            publishedLayouts.Remove(session.Id);
            return true;
        }
        catch (Exception error)
        {
            Report(error.GetBaseException().Message);
            return false;
        }
        finally
        {
            catalogGate.Release();
        }
    }

    private async Task DiscoverRemote(ProjectState project)
    {
        if (project.Location.Kind != HostKind.Ssh || !changing.Add(project.Id))
            return;
        if (state.Connections.FirstOrDefault(c => c.Id == project.Location.ConnectionId) is { } conn &&
            SshSessions.IsWindowsHost(conn))
        {
            changing.Remove(project.Id);
            return;
        }
        try
        {
            var found = await RemoteCatalog.Discover(project, state.Connections);
            if (closing || !state.Projects.Contains(project))
                return;

            var known = state.Sessions.Select(static session => session.Id).ToHashSet();
            var paneIds = state.Sessions
                .SelectMany(static session => session.Tabs.SelectMany(static tab => tab.Root.Panes()))
                .Select(static pane => pane.Id)
                .ToHashSet();

            foreach (var session in found)
            {
                var ids = session.Tabs.SelectMany(static tab => tab.Root.Panes()).Select(static pane => pane.Id).ToArray();
                if (!known.Add(session.Id) || ids.Any(paneIds.Contains))
                    continue;
                paneIds.UnionWith(ids);
                state.Sessions.Add(session);
            }

            RenderSidebar();
            QueueSave();
        }
        catch (Exception error)
        {
            Report(error.GetBaseException().Message);
        }
        finally
        {
            changing.Remove(project.Id);
        }
    }
}
