using Termiable.Core.Chatable;
using Termiable.Core.Execution;
using Termiable.Core.Identity;
using Termiable.Core.Workspace;
using Termiable.Linux.Native;

namespace Termiable.Linux.Ui;

internal static class GtkDialogs
{
    public static Task<string?> PromptTextAsync(
        nint parentWindow,
        string title,
        string label,
        string initialText = "",
        string placeholder = "",
        string confirmLabel = "OK")
    {
        var tcs = new TaskCompletionSource<string?>(TaskCreationOptions.RunContinuationsAsynchronously);
        nint dialog = 0;
        var completed = false;

        void Complete(string? value)
        {
            if (completed) return;
            completed = true;
            if (dialog != 0)
            {
                LinuxNative.tl_gtk_window_destroy(dialog);
                dialog = 0;
            }
            tcs.TrySetResult(value);
        }

        var onClose = GtkUi.Pin<LinuxNative.BoolCb>(_ =>
        {
            Complete(null);
            return 1;
        });

        dialog = LinuxNative.tl_gtk_dialog_new(parentWindow, title, 420, 170, 1, onClose, 0);
        var root = GtkUi.Box(vertical: true, spacing: 10, cssClass: "tl-window");
        LinuxNative.tl_gtk_widget_set_margins(root, 16, 16, 16, 16);

        LinuxNative.tl_gtk_box_append(root, GtkUi.Label(label, wrap: true));
        nint entry = 0;
        entry = GtkUi.Entry(initialText, placeholder, onActivate: () => Complete(GtkUi.GetEntryText(entry)));
        LinuxNative.tl_gtk_widget_set_expand(entry, 1, 0);
        LinuxNative.tl_gtk_box_append(root, entry);

        var buttons = GtkUi.Box(vertical: false, spacing: 8);
        LinuxNative.tl_gtk_widget_set_align(buttons, 2, 3);
        LinuxNative.tl_gtk_box_append(buttons, GtkUi.Button("Annuler", () => Complete(null)));
        LinuxNative.tl_gtk_box_append(buttons, GtkUi.Button(confirmLabel, () => Complete(GtkUi.GetEntryText(entry)), cssClass: "tl-btn-primary"));
        LinuxNative.tl_gtk_box_append(root, buttons);

        LinuxNative.tl_gtk_window_set_child(dialog, root);
        LinuxNative.tl_gtk_window_present(dialog);
        LinuxNative.tl_gtk_widget_grab_focus(entry);
        return tcs.Task;
    }

    public static Task<bool> ConfirmAsync(
        nint parentWindow,
        string title,
        string message,
        string confirmLabel = "Confirmer",
        bool destructive = false)
    {
        var tcs = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
        nint dialog = 0;
        var completed = false;

        void Complete(bool accepted)
        {
            if (completed) return;
            completed = true;
            if (dialog != 0)
            {
                LinuxNative.tl_gtk_window_destroy(dialog);
                dialog = 0;
            }
            tcs.TrySetResult(accepted);
        }

        var onClose = GtkUi.Pin<LinuxNative.BoolCb>(_ =>
        {
            Complete(false);
            return 1;
        });

        dialog = LinuxNative.tl_gtk_dialog_new(parentWindow, title, 440, 175, 1, onClose, 0);
        var root = GtkUi.Box(vertical: true, spacing: 12, cssClass: "tl-window");
        LinuxNative.tl_gtk_widget_set_margins(root, 16, 16, 16, 16);

        var msgLabel = GtkUi.Label(message, wrap: true);
        LinuxNative.tl_gtk_widget_set_expand(msgLabel, 1, 1);
        LinuxNative.tl_gtk_box_append(root, msgLabel);

        var buttons = GtkUi.Box(vertical: false, spacing: 8);
        LinuxNative.tl_gtk_widget_set_align(buttons, 2, 3);
        LinuxNative.tl_gtk_box_append(buttons, GtkUi.Button("Annuler", () => Complete(false)));
        LinuxNative.tl_gtk_box_append(buttons, GtkUi.Button(confirmLabel, () => Complete(true),
            cssClass: destructive ? "tl-btn-danger" : "tl-btn-primary"));
        LinuxNative.tl_gtk_box_append(root, buttons);

        LinuxNative.tl_gtk_window_set_child(dialog, root);
        LinuxNative.tl_gtk_window_present(dialog);
        return tcs.Task;
    }

    public static void ShowInfo(nint parentWindow, string title, string message)
    {
        nint dialog = 0;
        void Close()
        {
            if (dialog != 0)
            {
                LinuxNative.tl_gtk_window_destroy(dialog);
                dialog = 0;
            }
        }

        var onClose = GtkUi.Pin<LinuxNative.BoolCb>(_ =>
        {
            Close();
            return 1;
        });

        dialog = LinuxNative.tl_gtk_dialog_new(parentWindow, title, 460, 190, 1, onClose, 0);
        var root = GtkUi.Box(vertical: true, spacing: 12, cssClass: "tl-window");
        LinuxNative.tl_gtk_widget_set_margins(root, 16, 16, 16, 16);

        var lbl = GtkUi.Label(message, selectable: true, wrap: true);
        LinuxNative.tl_gtk_widget_set_expand(lbl, 1, 1);
        LinuxNative.tl_gtk_box_append(root, GtkUi.Scrolled(lbl));

        var buttons = GtkUi.Box(vertical: false, spacing: 8);
        LinuxNative.tl_gtk_widget_set_align(buttons, 2, 3);
        LinuxNative.tl_gtk_box_append(buttons, GtkUi.Button("Fermer", Close, cssClass: "tl-btn-primary"));
        LinuxNative.tl_gtk_box_append(root, buttons);

        LinuxNative.tl_gtk_window_set_child(dialog, root);
        LinuxNative.tl_gtk_window_present(dialog);
    }

    /// <summary>
    /// Interactive folder browser supporting both Local Linux and remote SSH hosts via ProjectDirectories.Browse.
    /// </summary>
    public static Task<string?> PickFolderAsync(
        nint parentWindow,
        string title,
        ExecutionLocation initialLocation,
        IReadOnlyList<SshConnection> connections)
    {
        var tcs = new TaskCompletionSource<string?>(TaskCreationOptions.RunContinuationsAsynchronously);
        nint dialog = 0;
        var completed = false;
        var currentDir = string.IsNullOrWhiteSpace(initialLocation.Directory) ? "~" : initialLocation.Directory;
        var parentDir = currentDir;

        void Complete(string? chosen)
        {
            if (completed) return;
            completed = true;
            if (dialog != 0)
            {
                LinuxNative.tl_gtk_window_destroy(dialog);
                dialog = 0;
            }
            tcs.TrySetResult(chosen);
        }

        var onClose = GtkUi.Pin<LinuxNative.BoolCb>(_ =>
        {
            Complete(null);
            return 1;
        });

        dialog = LinuxNative.tl_gtk_dialog_new(parentWindow, title, 560, 440, 1, onClose, 0);
        var root = GtkUi.Box(vertical: true, spacing: 8, cssClass: "tl-window");
        LinuxNative.tl_gtk_widget_set_margins(root, 14, 14, 14, 14);

        var navRow = GtkUi.Box(vertical: false, spacing: 6);
        nint pathEntry = 0;
        var listBox = GtkUi.Box(vertical: true, spacing: 2);
        var statusLabel = GtkUi.Label("", cssClass: "tl-muted tl-small", ellipsize: true);

        async Task NavigateToAsync(string targetPath)
        {
            if (completed) return;
            LinuxNative.tl_gtk_label_set_text(statusLabel, "Chargement…");
            try
            {
                var (resolved, parent, folders) = await ProjectDirectories.Browse(
                    initialLocation with { Directory = targetPath },
                    connections);
                GtkUi.Dispatch(() =>
                {
                    if (completed) return;
                    currentDir = resolved;
                    parentDir = parent;
                    LinuxNative.tl_gtk_entry_set_text(pathEntry, resolved);
                    LinuxNative.tl_gtk_box_clear(listBox);
                    LinuxNative.tl_gtk_label_set_text(statusLabel, $"{folders.Length} dossier(s)");
                    foreach (var folder in folders)
                    {
                        var nextPath = (initialLocation with { Directory = resolved }).Combine(folder);
                        var btn = GtkUi.Button($"📁  {folder}", () => _ = NavigateToAsync(nextPath), cssClass: "tl-btn-flat");
                        LinuxNative.tl_gtk_widget_set_align(btn, 0, 1);
                        LinuxNative.tl_gtk_box_append(listBox, btn);
                    }
                });
            }
            catch (Exception ex)
            {
                GtkUi.Dispatch(() =>
                {
                    if (!completed)
                        LinuxNative.tl_gtk_label_set_text(statusLabel, ex.Message);
                });
            }
        }

        var upBtn = GtkUi.Button("↑ Parent", () => _ = NavigateToAsync(parentDir));
        pathEntry = GtkUi.Entry(currentDir, "/path/to/folder", onActivate: () =>
        {
            var raw = GtkUi.GetEntryText(pathEntry).Trim();
            if (raw.Length > 0) _ = NavigateToAsync(raw);
        });
        LinuxNative.tl_gtk_widget_set_expand(pathEntry, 1, 0);
        var goBtn = GtkUi.Button("Aller", () =>
        {
            var raw = GtkUi.GetEntryText(pathEntry).Trim();
            if (raw.Length > 0) _ = NavigateToAsync(raw);
        });

        LinuxNative.tl_gtk_box_append(navRow, upBtn);
        LinuxNative.tl_gtk_box_append(navRow, pathEntry);
        LinuxNative.tl_gtk_box_append(navRow, goBtn);
        LinuxNative.tl_gtk_box_append(root, navRow);
        LinuxNative.tl_gtk_box_append(root, GtkUi.Scrolled(listBox));
        LinuxNative.tl_gtk_box_append(root, statusLabel);

        var footer = GtkUi.Box(vertical: false, spacing: 8);
        LinuxNative.tl_gtk_widget_set_align(footer, 2, 3);
        LinuxNative.tl_gtk_box_append(footer, GtkUi.Button("Annuler", () => Complete(null)));
        LinuxNative.tl_gtk_box_append(footer, GtkUi.Button("Choisir ce dossier", () =>
        {
            var typed = GtkUi.GetEntryText(pathEntry).Trim();
            Complete(typed.Length > 0 ? typed : currentDir);
        }, cssClass: "tl-btn-primary"));
        LinuxNative.tl_gtk_box_append(root, footer);

        LinuxNative.tl_gtk_window_set_child(dialog, root);
        LinuxNative.tl_gtk_window_present(dialog);
        _ = NavigateToAsync(currentDir);
        return tcs.Task;
    }

    /// <summary>
    /// Local image file picker for Chatable image attachments.
    /// </summary>
    public static Task<string?> PickImageFileAsync(nint parentWindow, string? initialDirectory = null)
    {
        var tcs = new TaskCompletionSource<string?>(TaskCreationOptions.RunContinuationsAsynchronously);
        nint dialog = 0;
        var completed = false;
        var currentDir = !string.IsNullOrWhiteSpace(initialDirectory) && Directory.Exists(AppChannel.ExpandHome(initialDirectory))
            ? Path.GetFullPath(AppChannel.ExpandHome(initialDirectory))
            : Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);

        void Complete(string? path)
        {
            if (completed) return;
            completed = true;
            if (dialog != 0)
            {
                LinuxNative.tl_gtk_window_destroy(dialog);
                dialog = 0;
            }
            tcs.TrySetResult(path);
        }

        var onClose = GtkUi.Pin<LinuxNative.BoolCb>(_ =>
        {
            Complete(null);
            return 1;
        });

        dialog = LinuxNative.tl_gtk_dialog_new(parentWindow, "Joindre une image", 560, 440, 1, onClose, 0);
        var root = GtkUi.Box(vertical: true, spacing: 8, cssClass: "tl-window");
        LinuxNative.tl_gtk_widget_set_margins(root, 14, 14, 14, 14);

        var navRow = GtkUi.Box(vertical: false, spacing: 6);
        nint pathEntry = 0;
        var listBox = GtkUi.Box(vertical: true, spacing: 2);
        var statusLabel = GtkUi.Label("", cssClass: "tl-muted tl-small");

        void Populate(string dir)
        {
            try
            {
                var expanded = Path.GetFullPath(AppChannel.ExpandHome(dir));
                if (File.Exists(expanded) && ChatableImageAttachment.IsSupportedExtension(expanded))
                {
                    Complete(expanded);
                    return;
                }
                var info = new DirectoryInfo(expanded);
                if (!info.Exists)
                {
                    LinuxNative.tl_gtk_label_set_text(statusLabel, $"Introuvable : {expanded}");
                    return;
                }
                currentDir = info.FullName;
                LinuxNative.tl_gtk_entry_set_text(pathEntry, currentDir);
                LinuxNative.tl_gtk_box_clear(listBox);

                var dirs = info.EnumerateDirectories()
                    .Where(d => !d.Name.StartsWith('.'))
                    .OrderBy(d => d.Name, StringComparer.OrdinalIgnoreCase)
                    .ToArray();
                var images = info.EnumerateFiles()
                    .Where(f => ChatableImageAttachment.IsSupportedExtension(f.Extension))
                    .OrderByDescending(f => f.LastWriteTimeUtc)
                    .ToArray();

                LinuxNative.tl_gtk_label_set_text(statusLabel, $"{images.Length} image(s) · {dirs.Length} dossier(s)");
                foreach (var sub in dirs)
                {
                    var target = sub.FullName;
                    LinuxNative.tl_gtk_box_append(listBox, GtkUi.Button($"📁  {sub.Name}", () => Populate(target), cssClass: "tl-btn-flat"));
                }
                foreach (var img in images)
                {
                    var target = img.FullName;
                    LinuxNative.tl_gtk_box_append(listBox, GtkUi.Button($"🖼  {img.Name}", () => Complete(target), cssClass: "tl-btn-flat"));
                }
            }
            catch (Exception ex)
            {
                LinuxNative.tl_gtk_label_set_text(statusLabel, ex.Message);
            }
        }

        var upBtn = GtkUi.Button("↑ Parent", () =>
        {
            var parent = Directory.GetParent(currentDir)?.FullName;
            if (!string.IsNullOrEmpty(parent)) Populate(parent);
        });
        pathEntry = GtkUi.Entry(currentDir, "/path/to/image.png", onActivate: () => Populate(GtkUi.GetEntryText(pathEntry)));
        LinuxNative.tl_gtk_widget_set_expand(pathEntry, 1, 0);
        LinuxNative.tl_gtk_box_append(navRow, upBtn);
        LinuxNative.tl_gtk_box_append(navRow, pathEntry);
        LinuxNative.tl_gtk_box_append(navRow, GtkUi.Button("Ouvrir", () => Populate(GtkUi.GetEntryText(pathEntry))));

        LinuxNative.tl_gtk_box_append(root, navRow);
        LinuxNative.tl_gtk_box_append(root, GtkUi.Scrolled(listBox));
        LinuxNative.tl_gtk_box_append(root, statusLabel);

        var footer = GtkUi.Box(vertical: false, spacing: 8);
        LinuxNative.tl_gtk_widget_set_align(footer, 2, 3);
        LinuxNative.tl_gtk_box_append(footer, GtkUi.Button("Annuler", () => Complete(null)));
        LinuxNative.tl_gtk_box_append(root, footer);

        LinuxNative.tl_gtk_window_set_child(dialog, root);
        LinuxNative.tl_gtk_window_present(dialog);
        Populate(currentDir);
        return tcs.Task;
    }
}
