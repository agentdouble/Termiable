using System.IO;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using System.Windows.Threading;
using Termiable.Core.Execution;
using Termiable.Core.Explorer;

namespace Mimpli.Windows.Explorer;

internal sealed class EditorDocument : IDisposable
{
    private readonly ExplorerFiles files;
    private readonly ExplorerRecovery recoveryStore;
    private readonly string recoveryKeyPath;
    private readonly TextFile? original;
    private readonly DispatcherTimer checkpoint;
    private readonly TextBox? editor;
    private readonly LineNumbers? lineNumbers;
    private readonly SyntaxTint? syntaxTint;
    private readonly PdfPreview? pdf;
    private byte[] baseBytes;
    private string lastSaved = "";
    private string fingerprint;
    private bool saving;

    internal ExecutionLocation Location { get; }
    internal FrameworkElement View { get; }
    internal TabItem Tab { get; }
    internal bool Dirty => editor is not null && !string.Equals(editor.Text, lastSaved, StringComparison.Ordinal);
    internal bool Pinned { get; private set; }
    internal bool Secondary { get; }
    internal event Action<EditorDocument>? Changed;

    internal EditorDocument(
        ExecutionLocation location,
        FileRevision revision,
        ExplorerFiles files,
        ExplorerRecovery recoveryStore,
        string pdfProfile,
        bool secondary,
        bool pinned)
    {
        this.files = files;
        this.recoveryStore = recoveryStore;
        Location = location;
        Secondary = secondary;
        Pinned = pinned;
        baseBytes = revision.Bytes;
        fingerprint = revision.Fingerprint;
        recoveryKeyPath = Secondary ? $"{location.Directory}#side" : location.Directory;
        original = TextFile.Read(revision.Bytes, location.Directory);

        checkpoint = new DispatcherTimer(DispatcherPriority.Background)
        {
            Interval = TimeSpan.FromMilliseconds(300)
        };
        checkpoint.Tick += (_, _) =>
        {
            checkpoint.Stop();
            SaveRecovery();
        };

        if (original is { } text)
        {
            lastSaved = Normalize(text.Text);
            editor = new TextBox
            {
                Text = lastSaved,
                AcceptsReturn = true,
                AcceptsTab = true,
                UndoLimit = 200,
                VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
                HorizontalScrollBarVisibility = ScrollBarVisibility.Auto,
                VerticalContentAlignment = VerticalAlignment.Top,
                FontFamily = Ui.MonoFont,
                FontSize = 13.5,
                BorderThickness = new Thickness(0),
                Padding = new Thickness(8, 6, 8, 6),
                TextWrapping = TextWrapping.NoWrap
            };
            editor.SetResourceReference(Control.BackgroundProperty, Ui.KeyCanvas);
            editor.SetResourceReference(Control.ForegroundProperty, Ui.KeyText);
            editor.SetResourceReference(System.Windows.Controls.Primitives.TextBoxBase.CaretBrushProperty, Ui.KeyAccent);
            editor.SetResourceReference(System.Windows.Controls.Primitives.TextBoxBase.SelectionBrushProperty, Ui.KeyAccent);

            syntaxTint = SyntaxTint.AddTo(editor, location.Directory);

            if (recoveryStore.Load(recoveryKeyPath) is { } draft &&
                TextFile.Read(draft.GetEditedBytes(), location.Directory) is { } recoveredText)
            {
                editor.Text = Normalize(recoveredText.Text);
                baseBytes = draft.GetOriginalBytes();
                fingerprint = draft.GetOriginalFingerprint();
                Pinned = true;
            }

            lineNumbers = new LineNumbers(editor);
            View = BuildEditor(editor, lineNumbers);
            editor.TextChanged += (_, _) =>
            {
                Pin();
                UpdateHeader();
                if (!checkpoint.IsEnabled)
                    checkpoint.Start();
                Changed?.Invoke(this);
            };
        }
        else if (string.Equals(Path.GetExtension(location.Directory), ".pdf", StringComparison.OrdinalIgnoreCase))
        {
            pdf = new PdfPreview(revision.Bytes, pdfProfile);
            View = pdf.View;
        }
        else
        {
            View = BuildBinaryOrImagePreview(revision.Bytes);
        }

        Tab = new TabItem { Content = View, ToolTip = location.Directory };
        UpdateHeader();
    }

    internal void ApplyTheme()
    {
        lineNumbers?.InvalidateVisual();
        syntaxTint?.RefreshTheme();
    }

    private FrameworkElement BuildEditor(TextBox text, LineNumbers numbers)
    {
        var root = new DockPanel();
        root.SetResourceReference(Panel.BackgroundProperty, Ui.KeyCanvas);

        var find = new TextBox { MinWidth = 180, Margin = new Thickness(0, 0, 6, 0) };
        var findBorder = new Border
        {
            BorderThickness = new Thickness(0, 0, 0, 1),
            Padding = new Thickness(8, 5, 8, 5),
            Visibility = Visibility.Collapsed
        };
        findBorder.SetResourceReference(Border.BackgroundProperty, Ui.KeySidebar);
        findBorder.SetResourceReference(Border.BorderBrushProperty, Ui.KeyBorder);

        var findBar = new DockPanel();
        var close = Ui.FlatButton("✕", () =>
        {
            findBorder.Visibility = Visibility.Collapsed;
            text.Focus();
        }, "Close search");
        DockPanel.SetDock(close, Dock.Right);
        findBar.Children.Add(close);

        var next = Ui.Button("Next", () => Find(find.Text, backwards: false));
        DockPanel.SetDock(next, Dock.Right);
        findBar.Children.Add(next);

        var prev = Ui.Button("Prev", () => Find(find.Text, backwards: true));
        DockPanel.SetDock(prev, Dock.Right);
        findBar.Children.Add(prev);

        findBar.Children.Add(find);
        findBorder.Child = findBar;

        find.KeyDown += (_, e) =>
        {
            if (e.Key == Key.Enter)
            {
                Find(find.Text, backwards: Keyboard.Modifiers.HasFlag(ModifierKeys.Shift));
                e.Handled = true;
            }
            else if (e.Key == Key.Escape)
            {
                findBorder.Visibility = Visibility.Collapsed;
                text.Focus();
                e.Handled = true;
            }
        };

        DockPanel.SetDock(findBorder, Dock.Top);
        root.Children.Add(findBorder);
        DockPanel.SetDock(numbers, Dock.Left);
        root.Children.Add(numbers);
        root.Children.Add(text);

        text.PreviewKeyDown += (_, e) =>
        {
            if (Keyboard.Modifiers == ModifierKeys.Control && e.Key == Key.F)
            {
                findBorder.Visibility = Visibility.Visible;
                if (text.SelectionLength > 0 && text.SelectionLength < 120 && !text.SelectedText.Contains('\n'))
                    find.Text = text.SelectedText;
                find.Focus();
                find.SelectAll();
                e.Handled = true;
            }
        };
        return root;
    }

    private void Find(string value, bool backwards)
    {
        if (editor is null || string.IsNullOrEmpty(value))
            return;

        int result;
        if (backwards)
        {
            var start = Math.Max(0, editor.SelectionStart - 1);
            result = start > 0 ? editor.Text.LastIndexOf(value, start, StringComparison.OrdinalIgnoreCase) : -1;
            if (result < 0)
                result = editor.Text.LastIndexOf(value, StringComparison.OrdinalIgnoreCase);
        }
        else
        {
            var start = Math.Min(editor.Text.Length, editor.SelectionStart + editor.SelectionLength);
            result = editor.Text.IndexOf(value, start, StringComparison.OrdinalIgnoreCase);
            if (result < 0)
                result = editor.Text.IndexOf(value, StringComparison.OrdinalIgnoreCase);
        }

        if (result >= 0)
        {
            editor.Focus();
            editor.Select(result, value.Length);
            editor.ScrollToLine(editor.GetLineIndexFromCharacterIndex(result));
        }
    }

    private FrameworkElement BuildBinaryOrImagePreview(byte[] rawBytes)
    {
        var ext = Path.GetExtension(Location.Directory);
        if (new[] { ".png", ".jpg", ".jpeg", ".bmp", ".gif", ".tif", ".tiff", ".ico", ".webp" }
            .Contains(ext, StringComparer.OrdinalIgnoreCase))
        {
            try
            {
                using var buffer = new MemoryStream(rawBytes);
                var bitmap = new BitmapImage();
                bitmap.BeginInit();
                bitmap.CacheOption = BitmapCacheOption.OnLoad;
                bitmap.StreamSource = buffer;
                bitmap.EndInit();
                bitmap.Freeze();
                var container = new Border { Padding = new Thickness(16) };
                container.SetResourceReference(Border.BackgroundProperty, Ui.KeyCanvas);
                container.Child = new Image { Source = bitmap, Stretch = Stretch.Uniform };
                return container;
            }
            catch (Exception error) when (error is IOException or NotSupportedException or ArgumentException)
            {
            }
        }

        var box = new Border { Padding = new Thickness(20) };
        box.SetResourceReference(Border.BackgroundProperty, Ui.KeyCanvas);
        box.Child = Ui.Label($"Binary file ({rawBytes.Length:N0} bytes)", muted: true);
        return box;
    }

    internal void Pin()
    {
        if (Pinned) return;
        Pinned = true;
        UpdateHeader();
        Changed?.Invoke(this);
    }

    private void UpdateHeader()
    {
        var label = new TextBlock
        {
            Text = Location.Name + (Dirty ? " •" : ""),
            FontStyle = Pinned ? FontStyles.Normal : FontStyles.Italic
        };
        Tab.Header = label;
    }

    internal async Task Save()
    {
        if (!Dirty || saving || original is null || editor is null)
            return;

        saving = true;
        var text = editor.Text;
        try
        {
            var encoded = original.Encode(text);
            var nextFingerprint = await files.Save(Location, encoded, fingerprint);
            baseBytes = encoded;
            fingerprint = nextFingerprint;
            lastSaved = text;
            recoveryStore.Remove(recoveryKeyPath);
            UpdateHeader();
            Changed?.Invoke(this);
        }
        finally
        {
            saving = false;
        }
    }

    internal void SaveRecovery()
    {
        if (editor is null || original is null)
            return;
        try
        {
            if (!Dirty)
            {
                recoveryStore.Remove(recoveryKeyPath);
                return;
            }
            var editedBytes = original.Encode(editor.Text);
            recoveryStore.Save(recoveryKeyPath, baseBytes, editedBytes);
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException)
        {
            Tab.ToolTip = error.Message;
        }
    }

    internal void ForgetRecovery()
    {
        checkpoint.Stop();
        recoveryStore.Remove(recoveryKeyPath);
    }

    public void Dispose()
    {
        checkpoint.Stop();
        SaveRecovery();
        pdf?.Dispose();
    }

    private static string Normalize(string text) =>
        text.Replace("\r\n", "\n", StringComparison.Ordinal)
            .Replace('\r', '\n')
            .Replace("\n", "\r\n", StringComparison.Ordinal);
}
