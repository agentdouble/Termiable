using Termiable.Core.Execution;
using Termiable.Core.Workspace;
using Termiable.Linux.Native;
using Termiable.Linux.Ui;

namespace Termiable.Linux.Views;

internal sealed class LinuxArchivedProjectsView
{
    private readonly WorkspaceState state;
    private readonly Action<ProjectState> onRestoreProject;
    private readonly Action<ProjectState> onRemoveProject;
    private readonly nint listBox;

    public nint RootWidget { get; }

    public LinuxArchivedProjectsView(
        WorkspaceState state,
        Action<ProjectState> onRestoreProject,
        Action<ProjectState> onRemoveProject)
    {
        this.state = state;
        this.onRestoreProject = onRestoreProject;
        this.onRemoveProject = onRemoveProject;

        RootWidget = GtkUi.Box(vertical: true, spacing: 0, cssClass: "tl-canvas");
        LinuxNative.tl_gtk_widget_set_expand(RootWidget, 1, 1);

        var header = GtkUi.Box(vertical: false, spacing: 8, cssClass: "tl-toolbar");
        LinuxNative.tl_gtk_box_append(header, GtkUi.Label("ARCHIVED PROJECTS", cssClass: "tl-section-title"));
        LinuxNative.tl_gtk_box_append(RootWidget, header);

        listBox = GtkUi.Box(vertical: true, spacing: 10);
        LinuxNative.tl_gtk_widget_set_margins(listBox, 16, 16, 20, 20);
        LinuxNative.tl_gtk_box_append(RootWidget, GtkUi.Scrolled(listBox));
    }

    public void Refresh()
    {
        LinuxNative.tl_gtk_box_clear(listBox);
        var archived = state.Projects
            .Where(p => p.IsArchived)
            .OrderByDescending(p => p.ArchivedAt)
            .ToArray();

        if (archived.Length == 0)
        {
            var empty = GtkUi.Box(vertical: true, spacing: 6, cssClass: "tl-card");
            LinuxNative.tl_gtk_box_append(empty, GtkUi.Label("No archived projects", cssClass: "tl-h2"));
            LinuxNative.tl_gtk_box_append(empty, GtkUi.Label(
                "Archive inactive projects from their sidebar context menu to keep your workspace focused while preserving their folders and worktrees.",
                cssClass: "tl-muted", wrap: true));
            LinuxNative.tl_gtk_box_append(listBox, empty);
            return;
        }

        foreach (var proj in archived)
        {
            var captured = proj;
            var card = GtkUi.Box(vertical: true, spacing: 6, cssClass: "tl-card");
            var top = GtkUi.Box(vertical: false, spacing: 8);

            var machineBadge = proj.Location.Kind == HostKind.Ssh
                ? state.Connections.FirstOrDefault(c => c.Id == proj.Location.ConnectionId)?.Name ?? "SSH"
                : "LOCAL";
            LinuxNative.tl_gtk_box_append(top, GtkUi.Label(proj.Name, cssClass: "tl-h2"));
            LinuxNative.tl_gtk_box_append(top, GtkUi.Label(machineBadge.ToUpperInvariant(), cssClass: "tl-pill tl-mono tl-small"));

            var sp = GtkUi.Box(false);
            LinuxNative.tl_gtk_widget_set_expand(sp, 1, 0);
            LinuxNative.tl_gtk_box_append(top, sp);

            if (proj.ArchivedAt is { } ts)
                LinuxNative.tl_gtk_box_append(top, GtkUi.Label($"Archived {ts.ToLocalTime():MMM d, yyyy}", cssClass: "tl-muted tl-small"));
            LinuxNative.tl_gtk_box_append(card, top);

            LinuxNative.tl_gtk_box_append(card, GtkUi.Label(proj.Location.Directory, cssClass: "tl-mono tl-small tl-muted", selectable: true));

            var actions = GtkUi.Box(vertical: false, spacing: 8);
            LinuxNative.tl_gtk_box_append(actions, GtkUi.Button("Restore Project", () => onRestoreProject(captured), cssClass: "tl-btn-primary"));
            if (proj.Location.Kind == HostKind.Local)
                LinuxNative.tl_gtk_box_append(actions, GtkUi.Button("Open in File Manager", () => GtkUi.OpenInFileManager(captured.Location.Directory)));
            LinuxNative.tl_gtk_box_append(actions, GtkUi.Button("Remove from Termiable…", () => onRemoveProject(captured), cssClass: "tl-btn-danger"));
            LinuxNative.tl_gtk_box_append(card, actions);

            LinuxNative.tl_gtk_box_append(listBox, card);
        }
    }
}
