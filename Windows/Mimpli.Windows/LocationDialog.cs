using System.IO;
using System.Windows;
using System.Windows.Controls;
using Microsoft.Win32;
using Termiable.Core.Execution;
using Termiable.Core.Workspace;

namespace Mimpli.Windows;

internal sealed class LocationDialog
{
    private readonly Window dialog;
    private readonly ComboBox choices = new() { Margin = new Thickness(0, 4, 0, 10), MinHeight = 30 };
    private readonly TextBox path = new() { MinHeight = 30, MinWidth = 220 };
    private readonly TextBox name = new() { MinHeight = 30, Margin = new Thickness(0, 4, 0, 10) };
    private readonly TextBlock status = new() { TextWrapping = TextWrapping.Wrap, Margin = new Thickness(0, 6, 0, 6) };
    private readonly WorkspaceState workspace;
    private readonly bool create;
    private readonly bool terminal;
    private readonly Button accept;
    private ExecutionLocation? result;
    private bool accepting;

    private sealed record Choice(string Title, ExecutionLocation Location)
    {
        public override string ToString() => Title;
    }

    internal LocationDialog(
        Window owner,
        WorkspaceState workspace,
        bool create = false,
        bool terminal = false,
        Guid? preferredConnectionId = null,
        string? preferredDistribution = null)
    {
        this.workspace = workspace;
        this.create = create;
        this.terminal = terminal;
        status.SetResourceReference(TextBlock.ForegroundProperty, Ui.KeyAttention);

        var panel = new StackPanel { Margin = new Thickness(16) };
        dialog = Ui.Dialog(owner, terminal ? "Nouveau terminal" : create ? "Nouveau projet" : "Ouvrir un dossier", panel, width: 490);

        panel.Children.Add(Ui.Label("Machine", muted: true));
        panel.Children.Add(choices);

        if (create)
        {
            panel.Children.Add(Ui.Label("Nom du projet", muted: true));
            panel.Children.Add(name);
        }

        panel.Children.Add(Ui.Label(create ? "Dossier des projets" : "Dossier (chemin Windows, Linux ou \\\\wsl.localhost\\…)", muted: true));
        var row = new DockPanel { Margin = new Thickness(0, 4, 0, 6) };
        var browse = Ui.Button("Parcourir…", () => _ = Browse());
        browse.Margin = new Thickness(6, 0, 0, 0);
        DockPanel.SetDock(browse, Dock.Right);
        row.Children.Add(browse);
        row.Children.Add(path);
        panel.Children.Add(row);
        panel.Children.Add(status);

        accept = Ui.AcceptCancel(panel, dialog, () =>
        {
            _ = Accept();
            return false;
        }, create ? "Créer" : "Ouvrir");

        choices.SelectionChanged += (_, _) =>
        {
            if (choices.SelectedItem is not Choice selected)
                return;
            var currentText = path.Text.Trim();
            if (selected.Location.Kind == HostKind.Wsl &&
                (WslPaths.TryParseDrivePath(currentText, out _, out _) || WslPaths.TryParseWslUncPath(currentText, out _, out _)))
            {
                path.Text = WslPaths.ToWslPath(currentText);
            }
            else if (selected.Location.Kind == HostKind.Local &&
                     currentText.StartsWith("/mnt/", StringComparison.OrdinalIgnoreCase) &&
                     WslPaths.ToWindowsPath(currentText) is { } winMapped)
            {
                path.Text = winMapped;
            }
            else
            {
                path.Text = selected.Location.Directory;
            }
        };

        choices.Items.Add(new Choice(
            "Windows",
            create
                ? ExecutionLocation.Home with { Directory = workspace.Preferences.ProjectsRoot }
                : ExecutionLocation.Home));

        foreach (var connection in workspace.Connections)
        {
            var item = new Choice(
                connection.Name,
                new ExecutionLocation(HostKind.Ssh, terminal ? "~" : connection.ProjectsRoot, ConnectionId: connection.Id));
            choices.Items.Add(item);
            if (preferredConnectionId == connection.Id)
                choices.SelectedItem = item;
        }

        if (choices.SelectedIndex < 0)
            choices.SelectedIndex = 0;

        dialog.Loaded += async (_, _) =>
        {
            try
            {
                var knownWsl = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
                foreach (var d in await CommandRunner.WslDistributions())
                    knownWsl.Add(d);
                if (!string.IsNullOrWhiteSpace(preferredDistribution))
                    knownWsl.Add(preferredDistribution);

                foreach (var distro in knownWsl.OrderBy(static d => d, StringComparer.OrdinalIgnoreCase))
                {
                    var item = new Choice(
                        $"{distro} (WSL)",
                        new ExecutionLocation(HostKind.Wsl, create ? "~/Projects" : "~", distro));
                    choices.Items.Add(item);
                    if (preferredConnectionId is null &&
                        !string.IsNullOrWhiteSpace(preferredDistribution) &&
                        string.Equals(distro, preferredDistribution, StringComparison.OrdinalIgnoreCase))
                    {
                        choices.SelectedItem = item;
                    }
                }
            }
            catch
            {
                // Ignore WSL enumeration failure when WSL is not installed.
            }

            if (create)
                name.Focus();
            else
                path.Focus();
        };
    }

    internal ExecutionLocation? Show() => dialog.ShowDialog() == true ? result : null;

    private ExecutionLocation SelectedLocation()
    {
        var choice = (Choice)(choices.SelectedItem ?? choices.Items[0]!);
        var rawPath = path.Text.Trim();
        if (choice.Location.Kind == HostKind.Local &&
            WslPaths.TryParseWslUncPath(rawPath, out var uncDistro, out var uncLinux))
        {
            return new ExecutionLocation(HostKind.Wsl, uncLinux, uncDistro);
        }
        if (choice.Location.Kind == HostKind.Wsl)
            return choice.Location with { Directory = WslPaths.ToWslPath(rawPath) };
        return choice.Location with { Directory = rawPath };
    }

    private async Task Accept()
    {
        if (accepting) return;
        accepting = true;
        accept.IsEnabled = false;
        status.Text = "";
        try
        {
            var chosen = SelectedLocation();
            result = create
                ? await ProjectDirectories.Create(chosen, name.Text.Trim(), workspace.Connections)
                : await ProjectDirectories.Validate(chosen, workspace.Connections);
            if (dialog.IsVisible)
                dialog.DialogResult = true;
        }
        catch (Exception error)
        {
            status.Text = error.GetBaseException().Message;
        }
        finally
        {
            accepting = false;
            accept.IsEnabled = true;
        }
    }

    private async Task Browse()
    {
        var selected = SelectedLocation();
        if (selected.Kind == HostKind.Local)
        {
            var picker = new OpenFolderDialog
            {
                InitialDirectory = Directory.Exists(selected.Directory) ? selected.Directory : ExecutionLocation.Home.Directory
            };
            if (picker.ShowDialog(dialog) == true)
                path.Text = picker.FolderName;
            return;
        }

        var panel = new StackPanel { Margin = new Thickness(14) };
        var folder = new TextBox { Text = selected.Directory, Margin = new Thickness(0, 0, 0, 6) };
        var list = new ListBox { Height = 260, Margin = new Thickness(0, 6, 0, 6) };
        var message = new TextBlock { TextWrapping = TextWrapping.Wrap, Margin = new Thickness(0, 4, 0, 6) };
        message.SetResourceReference(TextBlock.ForegroundProperty, Ui.KeyAttention);

        panel.Children.Add(folder);
        var pickerWindow = Ui.Dialog(dialog, "Choose Folder", panel, 540);

        async Task Reload(string destination)
        {
            try
            {
                var browsed = await ProjectDirectories.Browse(selected with { Directory = destination }, workspace.Connections);
                folder.Text = browsed.Path;
                list.ItemsSource = browsed.Folders;
                message.Text = "";
            }
            catch (Exception error)
            {
                message.Text = error.GetBaseException().Message;
            }
        }

        var buttons = new StackPanel { Orientation = Orientation.Horizontal };
        buttons.Children.Add(Ui.Button("Ouvrir le chemin", () => _ = Reload(folder.Text.Trim())));
        buttons.Children.Add(Ui.Button("Parent", () =>
        {
            var isWin = WindowsRemoteShell.LooksLikeWindowsPath(folder.Text);
            if (isWin)
            {
                var trimmed = folder.Text.TrimEnd('\\', '/');
                var idx = trimmed.LastIndexOfAny(['\\', '/']);
                _ = Reload(idx <= 2 ? (trimmed.Length >= 2 ? trimmed[..2] + "\\" : trimmed) : trimmed[..idx]);
            }
            else
            {
                var current = folder.Text.TrimEnd('/');
                var index = current.LastIndexOf('/');
                _ = Reload(index <= 0 ? "/" : current[..index]);
            }
        }));
        if (selected.Kind == HostKind.Wsl)
            buttons.Children.Add(Ui.Button("Disque C: (/mnt/c)", () => _ = Reload("/mnt/c")));
        panel.Children.Add(buttons);
        panel.Children.Add(list);
        panel.Children.Add(message);

        list.MouseDoubleClick += (_, _) =>
        {
            if (list.SelectedItem is string child)
            {
                if (WindowsRemoteShell.LooksLikeWindowsPath(folder.Text))
                {
                    var baseDir = folder.Text.TrimEnd('\\', '/');
                    _ = Reload(baseDir + "\\" + child);
                }
                else
                {
                    var baseDir = folder.Text == "/" ? "" : folder.Text.TrimEnd('/');
                    _ = Reload(baseDir + "/" + child);
                }
            }
        };

        Ui.AcceptCancel(panel, pickerWindow, () => folder.Text.Length > 0, "Choisir");
        _ = Reload(selected.Directory);
        if (pickerWindow.ShowDialog() == true)
            path.Text = folder.Text;
    }
}
