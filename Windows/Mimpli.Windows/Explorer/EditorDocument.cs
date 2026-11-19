using System.IO;
using System.Text.Json;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using System.Windows.Threading;
using Mimpli.Windows.Workspace;

namespace Mimpli.Windows.Explorer;

internal sealed class EditorDocument : IDisposable
{
    private readonly ExplorerFiles files;
    private readonly FileRevision revision;
    private readonly TextFile? original;
    private readonly string recovery;
    private readonly DispatcherTimer checkpoint;
    private readonly TextBox? editor;
    private readonly PdfPreview? pdf;
    private string lastSaved = "";
    private string fingerprint;
    private bool saving;

    internal ExecutionLocation Location { get; }
    internal FrameworkElement View { get; }
    internal TabItem Tab { get; }
    internal bool Dirty => editor is not null && editor.Text != lastSaved;
    internal bool Pinned { get; private set; }
    internal bool Secondary { get; }
    internal event Action<EditorDocument>? Changed;

    internal EditorDocument(ExecutionLocation location, FileRevision revision, ExplorerFiles files, string recovery, string pdfProfile,
        bool secondary, bool pinned)
    {
        this.files = files;
        this.revision = revision;
        this.recovery = recovery;
        Location = location;
        Secondary = secondary;
        Pinned = pinned;
        fingerprint = revision.Fingerprint;
        original = TextFile.Read(revision.Bytes);
        checkpoint = new(DispatcherPriority.Background) { Interval = TimeSpan.FromMilliseconds(300) };
        checkpoint.Tick += (_, _) => { checkpoint.Stop(); SaveRecovery(); };
        if (original is { } text)
        {
            lastSaved = Normalize(text.Text);
            editor = new TextBox
            {
                Text = lastSaved, AcceptsReturn = true, AcceptsTab = true, UndoLimit = 180,
                VerticalScrollBarVisibility = ScrollBarVisibility.Auto, HorizontalScrollBarVisibility = ScrollBarVisibility.Auto,
                FontFamily = new FontFamily("Cascadia Mono, Consolas"), FontSize = 14, BorderThickness = new Thickness(0),
                Padding = new Thickness(5), TextWrapping = TextWrapping.NoWrap
            };
            SyntaxTint.AddTo(editor);
            if (LoadRecovery() is { } recovered)
            {
                editor.Text = Normalize(recovered.Text);
                fingerprint = recovered.Fingerprint;
                Pinned = true;
            }
            View = BuildEditor();
            editor.TextChanged += (_, _) =>
            {
                Pin();
                UpdateHeader();
                if (!checkpoint.IsEnabled) checkpoint.Start();
                Changed?.Invoke(this);
            };
        }
        else if (string.Equals(Path.GetExtension(location.Directory), ".pdf", StringComparison.OrdinalIgnoreCase))
        {
            pdf = new PdfPreview(revision.Bytes, pdfProfile);
            View = pdf.View;
        }
        else View = Preview();
        Tab = new() { Content = View, ToolTip = location.Directory };
        UpdateHeader();
    }

    private FrameworkElement BuildEditor()
    {
        var text = editor!;
        var root = new DockPanel();
        var find = new TextBox { MinWidth = 160 };
        var findBar = new DockPanel { Margin = new Thickness(4), Visibility = Visibility.Collapsed };
        var next = Ui.Button("Next", () => Find(find.Text));
        DockPanel.SetDock(next, Dock.Right);
        findBar.Children.Add(next);
        var close = Ui.Button("×", () => { findBar.Visibility = Visibility.Collapsed; text.Focus(); }, "Close search");
        DockPanel.SetDock(close, Dock.Right);
        findBar.Children.Add(close);
        findBar.Children.Add(find);
        find.KeyDown += (_, e) => { if (e.Key == Key.Enter) { Find(find.Text); e.Handled = true; } };
        DockPanel.SetDock(findBar, Dock.Top);
        root.Children.Add(findBar);
        var numbers = new LineNumbers(text);
        DockPanel.SetDock(numbers, Dock.Left);
        root.Children.Add(numbers);
        root.Children.Add(text);
        text.PreviewKeyDown += (_, e) =>
        {
            if (Keyboard.Modifiers != ModifierKeys.Control || e.Key != Key.F) return;
            findBar.Visibility = Visibility.Visible;
            find.Focus();
            find.SelectAll();
            e.Handled = true;
        };
        return root;
    }

    private void Find(string value)
    {
        if (editor is null || value.Length == 0) return;
        var start = editor.SelectionStart + editor.SelectionLength;
        var result = editor.Text.IndexOf(value, start, StringComparison.OrdinalIgnoreCase);
        if (result < 0) result = editor.Text.IndexOf(value, StringComparison.OrdinalIgnoreCase);
        if (result >= 0)
        {
            editor.Select(result, value.Length);
            editor.ScrollToLine(editor.GetLineIndexFromCharacterIndex(result));
        }
    }

    private FrameworkElement Preview()
    {
        if (new[] { ".png", ".jpg", ".jpeg", ".bmp", ".gif", ".tif", ".tiff", ".ico" }
            .Contains(Path.GetExtension(Location.Directory), StringComparer.OrdinalIgnoreCase))
        {
            try
            {
                using var buffer = new MemoryStream(revision.Bytes);
                BitmapImage bitmap = new();
                bitmap.BeginInit();
                bitmap.CacheOption = BitmapCacheOption.OnLoad;
                bitmap.StreamSource = buffer;
                bitmap.EndInit();
                bitmap.Freeze();
                return new Image { Source = bitmap, Stretch = Stretch.Uniform };
            }
            catch (Exception error) when (error is IOException or NotSupportedException or ArgumentException) { }
        }
        return new TextBlock { Text = "Binary file", Margin = new Thickness(12) };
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
        Tab.Header = new TextBlock { Text = Location.Name + (Dirty ? " •" : ""),
            FontStyle = Pinned ? FontStyles.Normal : FontStyles.Italic };
    }

    internal async Task Save()
    {
        if (!Dirty || saving || original is null || editor is null) return;
        saving = true;
        var text = editor.Text;
        try
        {
            var result = await files.Save(Location, original.Encode(text), fingerprint);
            fingerprint = result;
            lastSaved = text;
            SaveRecovery();
            UpdateHeader();
            Changed?.Invoke(this);
        }
        finally { saving = false; }
    }

    private sealed record Recovery(string Fingerprint, string Text);

    private Recovery? LoadRecovery()
    {
        if (!File.Exists(recovery)) return null;
        try { return JsonSerializer.Deserialize<Recovery>(File.ReadAllBytes(recovery)); }
        catch (Exception error) when (error is IOException or JsonException or UnauthorizedAccessException) { return null; }
    }

    internal void SaveRecovery()
    {
        if (editor is null) return;
        try
        {
            if (!Dirty)
            {
                File.Delete(recovery);
                return;
            }
            Directory.CreateDirectory(Path.GetDirectoryName(recovery)!);
            var temporary = recovery + ".tmp";
            try
            {
                File.WriteAllBytes(temporary, JsonSerializer.SerializeToUtf8Bytes(new Recovery(fingerprint, editor.Text)));
                File.Move(temporary, recovery, true);
            }
            finally { File.Delete(temporary); }
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException)
        {
            Tab.ToolTip = error.Message;
        }
    }

    internal void ForgetRecovery()
    {
        checkpoint.Stop();
        File.Delete(recovery);
    }

    public void Dispose()
    {
        checkpoint.Stop();
        SaveRecovery();
        pdf?.Dispose();
    }

    private static string Normalize(string text) => text.Replace("\r\n", "\n").Replace('\r', '\n').Replace("\n", "\r\n");
}
