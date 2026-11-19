using System.IO;
using System.Windows;
using System.Windows.Controls;
using Microsoft.Win32;
using Mimpli.Windows.Workspace;

namespace Mimpli.Windows;

internal sealed class LocationDialog
{
    private readonly Window dialog;
    private readonly ComboBox choices = new() { Margin = new Thickness(0, 3, 0, 9), MinHeight = 28 };
    private readonly TextBox path = new() { MinHeight = 28, MinWidth = 200 };
    private readonly TextBox name = new() { MinHeight = 28, Margin = new Thickness(0, 3, 0, 10) };
    private readonly TextBlock status = new() { TextWrapping = TextWrapping.Wrap, Margin = new Thickness(0, 6, 0, 4) };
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

    internal LocationDialog(Window owner, WorkspaceState workspace, bool create = false, bool terminal = false)
    {
        this.workspace = workspace;
        this.create = create;
        this.terminal = terminal;
        var panel = new StackPanel { Margin = new Thickness(16) };
        dialog = Ui.Dialog(owner, terminal ? "New terminal" : create ? "New project" : "Open project", panel);
        panel.Children.Add(new TextBlock { Text = "Machine" });
        panel.Children.Add(choices);
        if (create)
        {
            panel.Children.Add(new TextBlock { Text = "Name" });
            panel.Children.Add(name);
        }
        panel.Children.Add(new TextBlock { Text = create ? "Projects folder" : "Folder" });
        var row = new DockPanel { Margin = new Thickness(0, 3, 0, 4) };
        var browse = Ui.Button("Browse…", () => _ = Browse());
        DockPanel.SetDock(browse, Dock.Right);
        row.Children.Add(browse);
        row.Children.Add(path);
        panel.Children.Add(row);
        panel.Children.Add(status);
        accept = Ui.AcceptCancel(panel, dialog, () => { _ = Accept(); return false; }, create ? "Create" : "Open");
        choices.SelectionChanged += (_, _) => { if (choices.SelectedItem is Choice selected) path.Text = selected.Location.Directory; };
        choices.Items.Add(new Choice("Windows", create
            ? ExecutionLocation.Home with { Directory = workspace.Preferences.ProjectsRoot }
            : ExecutionLocation.Home));
        foreach (var connection in workspace.Connections)
            choices.Items.Add(new Choice(connection.Name, new(HostKind.Ssh, terminal ? "~" : connection.ProjectsRoot,
                ConnectionId: connection.Id)));
        choices.SelectedIndex = 0;
        dialog.Loaded += async (_, _) =>
        {
            try
            {
                foreach (var distro in await CommandRunner.WslDistributions())
                    choices.Items.Add(new Choice($"{distro} (WSL)", new(HostKind.Wsl, create ? "~/Projects" : "~", distro)));
            }
            catch (Exception) { }
        };
    }

    internal ExecutionLocation? Show() => dialog.ShowDialog() == true ? result : null;

    private ExecutionLocation Location()
    {
        var choice = (Choice)choices.SelectedItem;
        return choice.Location with { Directory = path.Text.Trim() };
    }

    private async Task Accept()
    {
        if (accepting) return;
        accepting = true;
        accept.IsEnabled = false;
        status.Text = "";
        try
        {
            var chosen = Location();
            result = create
                ? await ProjectDirectories.Create(chosen, name.Text.Trim(), workspace.Connections)
                : await ProjectDirectories.Validate(chosen, workspace.Connections);
            if (dialog.IsVisible) dialog.DialogResult = true;
        }
        catch (Exception error) { status.Text = error.GetBaseException().Message; }
        finally { accepting = false; accept.IsEnabled = true; }
    }

    private async Task Browse()
    {
        var selected = Location();
        if (selected.Kind == HostKind.Windows)
        {
            var picker = new OpenFolderDialog { InitialDirectory = Directory.Exists(selected.Directory)
                ? selected.Directory : ExecutionLocation.Home.Directory };
            if (picker.ShowDialog(dialog) == true) path.Text = picker.FolderName;
            return;
        }

        var panel = new StackPanel { Margin = new Thickness(12) };
        var folder = new TextBox { Text = selected.Directory, Margin = new Thickness(0, 0, 0, 5) };
        var list = new ListBox { Height = 260 };
        var message = new TextBlock { TextWrapping = TextWrapping.Wrap, Margin = new Thickness(0, 4, 0, 4) };
        panel.Children.Add(folder);
        var pickerWindow = Ui.Dialog(dialog, "Choose folder", panel, 540);
        async Task Reload(string destination)
        {
            try
            {
                var folders = await ProjectDirectories.Browse(selected with { Directory = destination }, workspace.Connections);
                folder.Text = folders.Path;
                list.ItemsSource = folders.Directories;
                message.Text = "";
            }
            catch (Exception error) { message.Text = error.GetBaseException().Message; }
        }
        var buttons = new StackPanel { Orientation = Orientation.Horizontal };
        buttons.Children.Add(Ui.Button("Open path", () => _ = Reload(folder.Text.Trim())));
        buttons.Children.Add(Ui.Button("Parent", () =>
        {
            var current = folder.Text.TrimEnd('/');
            var index = current.LastIndexOf('/');
            _ = Reload(index <= 0 ? "/" : current[..index]);
        }));
        panel.Children.Add(buttons);
        panel.Children.Add(list);
        panel.Children.Add(message);
        list.MouseDoubleClick += (_, _) => { if (list.SelectedItem is string child) _ = Reload(child); };
        Ui.AcceptCancel(panel, pickerWindow, () => folder.Text.Length > 0, "Choose");
        _ = Reload(selected.Directory);
        if (pickerWindow.ShowDialog() == true) path.Text = folder.Text;
    }
}
