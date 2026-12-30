using Termiable.Core.Cto;
using Termiable.Core.Execution;
using Termiable.Core.Identity;
using Termiable.Core.Workspace;
using Termiable.Linux.Native;
using Termiable.Linux.Ui;

namespace Termiable.Linux.Cto;

/// <summary>
/// CTO sidebar replacing the machine project tree while CTO is open:
/// collapsible machine groups (Ce PC + SSH), project enable/disable checkboxes,
/// per-machine '+' menu (blank project, existing folder, one-click projects folder import),
/// right-click archive/remove/forget actions, and collapsible Archived Projects section.
/// Mirrors <c>Sources/Termia/CTOSidebarView.swift</c> and <c>CtoSidebarPanel.cs</c>.
/// </summary>
internal sealed class LinuxCtoSidebar
{
    private readonly WorkspaceState workspace;
    private readonly LinuxCtoScope scope;
    private readonly Action onChanged;

    private readonly nint listBox;
    private readonly nint noticeLabel;
    private uint noticeTimerId;
    private bool archivedExpanded;

    public nint RootWidget { get; }

    public LinuxCtoSidebar(WorkspaceState workspace, LinuxCtoScope scope, Action onChanged)
    {
        this.workspace = workspace;
        this.scope = scope;
        this.onChanged = onChanged;

        RootWidget = GtkUi.Box(vertical: true, spacing: 0);
        LinuxNative.tl_gtk_widget_set_expand(RootWidget, 1, 1);

        noticeLabel = GtkUi.Label("", cssClass: "tl-muted tl-small", wrap: true);
        LinuxNative.tl_gtk_widget_set_margins(noticeLabel, 6, 2, 10, 10);
        LinuxNative.tl_gtk_widget_set_visible(noticeLabel, 0);
        LinuxNative.tl_gtk_box_append(RootWidget, noticeLabel);

        listBox = GtkUi.Box(vertical: true, spacing: 4);
        LinuxNative.tl_gtk_widget_set_margins(listBox, 8, 10, 8, 8);
        LinuxNative.tl_gtk_box_append(RootWidget, GtkUi.Scrolled(listBox, hPolicy: 1, vPolicy: 0, hexpand: true, vexpand: true));

        scope.Noticed += ShowNotice;
        Refresh();
    }

    public void ShowNotice(string message)
    {
        GtkUi.StopTimer(ref noticeTimerId);
        if (string.IsNullOrWhiteSpace(message))
        {
            LinuxNative.tl_gtk_label_set_text(noticeLabel, "");
            LinuxNative.tl_gtk_widget_set_visible(noticeLabel, 0);
            return;
        }

        LinuxNative.tl_gtk_label_set_text(noticeLabel, message);
        LinuxNative.tl_gtk_widget_set_visible(noticeLabel, 1);
        noticeTimerId = GtkUi.StartTimer(6000, () =>
        {
            LinuxNative.tl_gtk_label_set_text(noticeLabel, "");
            LinuxNative.tl_gtk_widget_set_visible(noticeLabel, 0);
            noticeTimerId = 0;
            return false;
        });
    }

    public void Refresh()
    {
        LinuxNative.tl_gtk_box_clear(listBox);

        // 1. Local Linux machine ("Ce PC")
        AddMachineSection(
            key: "local",
            title: CtoProjectControl.LocalMachineLabel,
            connectionId: null,
            accentCss: "tl-section-title");

        // 2. Configured SSH machines
        for (var i = 0; i < workspace.Connections.Count; i++)
        {
            var conn = workspace.Connections[i];
            AddMachineSection(
                key: $"ssh:{conn.Id:D}",
                title: conn.Name,
                connectionId: conn.Id,
                accentCss: $"tl-section-title tl-machine-accent-{i % WorkspaceTheme.MachineAccents.Length}");
        }

        // 3. Collapsible Archived Projects section (restore or remove directly from CTO sidebar)
        var archived = workspace.Projects
            .Where(static p => p.IsArchived)
            .OrderByDescending(static p => p.ArchivedAt)
            .ToArray();

        if (archived.Length > 0)
        {
            LinuxNative.tl_gtk_box_append(listBox, GtkUi.Divider());
            var arrow = archivedExpanded ? "▾" : "▸";
            var archHdr = GtkUi.LeftButton(
                $"{arrow} ARCHIVÉS ({archived.Length})",
                () =>
                {
                    archivedExpanded = !archivedExpanded;
                    Refresh();
                },
                tooltip: "Afficher ou masquer les projets archivés",
                cssClass: "tl-btn-flat",
                labelCss: "tl-section-title");
            LinuxNative.tl_gtk_box_append(listBox, archHdr);

            if (archivedExpanded)
            {
                foreach (var proj in archived)
                    LinuxNative.tl_gtk_box_append(listBox, BuildArchivedRow(proj));
            }
        }
    }

    private void AddMachineSection(string key, string title, Guid? connectionId, string accentCss)
    {
        var projects = workspace.Projects
            .Where(p => !p.IsArchived && MatchesMachine(p.Location, connectionId))
            .ToArray();
        var extraFolders = workspace.Cto.ExtraTargets
            .Where(t => MatchesMachine(t.Location, connectionId))
            .ToArray();

        var hasRows = projects.Length + extraFolders.Length > 0;
        var collapsedKeys = workspace.Cto.CollapsedMachineKeys;
        var collapsed = hasRows && collapsedKeys.Any(k => k.Equals(key, StringComparison.OrdinalIgnoreCase));
        var enabledCount = projects.Count(scope.IsEnabled) + extraFolders.Length;

        var headerRow = GtkUi.Box(vertical: false, spacing: 4, cssClass: "tl-sidebar-row");
        var arrow = !hasRows ? "  " : (collapsed ? "▸ " : "▾ ");
        var headerText = collapsed && enabledCount > 0
            ? $"{arrow}{title.ToUpperInvariant()} ({enabledCount})"
            : $"{arrow}{title.ToUpperInvariant()}";

        var toggleBtn = GtkUi.LeftButton(
            headerText,
            () =>
            {
                if (!hasRows) return;
                if (collapsedKeys.RemoveAll(k => k.Equals(key, StringComparison.OrdinalIgnoreCase)) == 0)
                    collapsedKeys.Add(key);
                Refresh();
                onChanged();
            },
            tooltip: hasRows ? $"Replier ou déplier {title}" : title,
            cssClass: "tl-btn-flat",
            labelCss: accentCss);
        LinuxNative.tl_gtk_widget_set_expand(toggleBtn, 1, 0);
        LinuxNative.tl_gtk_box_append(headerRow, toggleBtn);

        nint plusBtn = 0;
        plusBtn = GtkUi.Button(
            "+",
            () => ShowMachineAddMenu(plusBtn, connectionId),
            tooltip: $"Créer un projet ou ajouter un dossier sur {title}",
            cssClass: "tl-btn-flat tl-small");
        LinuxNative.tl_gtk_box_append(headerRow, plusBtn);
        LinuxNative.tl_gtk_box_append(listBox, headerRow);

        if (!collapsed)
        {
            foreach (var project in projects)
                LinuxNative.tl_gtk_box_append(listBox, BuildProjectRow(project));
            foreach (var folder in extraFolders)
                LinuxNative.tl_gtk_box_append(listBox, BuildExtraFolderRow(folder));
        }
    }

    private void ShowMachineAddMenu(nint anchor, Guid? connectionId)
    {
        var items = new List<(string Label, Action? Handler, bool Enabled)>
        {
            ("Nouveau projet vierge…", () => _ = scope.CreateBlankProjectAsync(connectionId), true),
            ("Ajouter un dossier existant…", () => _ = scope.AddExistingFolderAsync(connectionId), true)
        };
        if (connectionId is null)
            items.Add(("Importer un dossier de projets…", () => _ = scope.ImportProjectsFolderAsync(), true));

        GtkUi.ShowMenu(anchor, items);
    }

    private nint BuildProjectRow(ProjectState project)
    {
        var captured = project;
        var enabled = scope.IsEnabled(project);
        var row = GtkUi.Box(vertical: false, spacing: 4, cssClass: "tl-sidebar-row");
        LinuxNative.tl_gtk_widget_set_margins(row, 0, 0, 12, 0);

        var check = GtkUi.Check(project.Name, enabled, isChecked => scope.SetEnabled(captured, isChecked));
        LinuxNative.tl_gtk_widget_set_expand(check, 1, 0);
        LinuxNative.tl_gtk_widget_set_tooltip(check, $"{CtoProjectControl.MachineLabelFor(workspace, project.Location)} · {project.Location.Directory}");
        LinuxNative.tl_gtk_box_append(row, check);

        nint menuBtn = 0;
        menuBtn = GtkUi.Button("⋯", () => ShowProjectMenu(menuBtn, captured), "Actions du projet", "tl-btn-flat tl-small");
        LinuxNative.tl_gtk_box_append(row, menuBtn);

        GtkUi.AttachRightClick(row, (x, y) => ShowProjectMenu(row, captured, x, y));
        return row;
    }

    private void ShowProjectMenu(nint anchor, ProjectState project, double x = -1, double y = -1)
    {
        var enabled = scope.IsEnabled(project);
        var items = new List<(string Label, Action? Handler, bool Enabled)>
        {
            (enabled ? "Désactiver dans CTO" : "Activer dans CTO", () => scope.SetEnabled(project, !enabled), true),
            ("---", null, false),
            ("Archiver le projet", () => scope.SetArchiveProject(project, archived: true), true),
            ("Retirer de Termiable…", () => _ = scope.RemoveProjectAsync(project), true)
        };
        if (project.Location.Kind == HostKind.Local)
        {
            items.Insert(1, ("Ouvrir dans le gestionnaire de fichiers", () => GtkUi.OpenInFileManager(project.Location.Directory), true));
        }
        GtkUi.ShowMenu(anchor, items, x, y);
    }

    private nint BuildExtraFolderRow(CtoScopeTarget folder)
    {
        var captured = folder;
        var row = GtkUi.Box(vertical: false, spacing: 4, cssClass: "tl-sidebar-row");
        LinuxNative.tl_gtk_widget_set_margins(row, 0, 0, 12, 0);
        LinuxNative.tl_gtk_widget_set_tooltip(row, folder.DisplaySubtitle);

        var lbl = GtkUi.Label($"📁 {folder.FolderName}", ellipsize: true);
        LinuxNative.tl_gtk_widget_set_expand(lbl, 1, 0);
        LinuxNative.tl_gtk_box_append(row, lbl);

        var removeBtn = GtkUi.Button("×", () => scope.RemoveExtraTarget(captured), "Oublier ce dossier", "tl-btn-flat tl-small");
        LinuxNative.tl_gtk_box_append(row, removeBtn);
        return row;
    }

    private nint BuildArchivedRow(ProjectState project)
    {
        var captured = project;
        var row = GtkUi.Box(vertical: false, spacing: 4, cssClass: "tl-sidebar-row");
        LinuxNative.tl_gtk_widget_set_margins(row, 0, 0, 10, 0);
        LinuxNative.tl_gtk_widget_set_tooltip(row, $"{CtoProjectControl.MachineLabelFor(workspace, project.Location)} · {project.Location.Directory}");

        var lbl = GtkUi.Label(project.Name, cssClass: "tl-muted tl-small", ellipsize: true);
        LinuxNative.tl_gtk_widget_set_expand(lbl, 1, 0);
        LinuxNative.tl_gtk_box_append(row, lbl);

        LinuxNative.tl_gtk_box_append(row, GtkUi.Button("↺", () => scope.SetArchiveProject(captured, archived: false), "Restaurer le projet", "tl-btn-flat tl-small"));
        LinuxNative.tl_gtk_box_append(row, GtkUi.Button("×", () => _ = scope.RemoveProjectAsync(captured), "Retirer de Termiable…", "tl-btn-flat tl-small"));
        return row;
    }

    private static bool MatchesMachine(ExecutionLocation loc, Guid? connectionId) =>
        connectionId.HasValue
            ? loc.Kind == HostKind.Ssh && loc.ConnectionId == connectionId
            : loc.Kind == HostKind.Local;
}
