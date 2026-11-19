using System.IO;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using Microsoft.Web.WebView2.Core;
using Microsoft.Web.WebView2.Wpf;
using Mimpli.Windows.Workspace;

namespace Mimpli.Windows.Browser;

internal sealed class BrowserPane : IDisposable
{
    private readonly BrowserTabState model;
    private readonly Func<Task<CoreWebView2Environment>> environment;
    private readonly BrowserWindowRequested popup;
    private readonly Action changed;
    private readonly Action activated;
    private readonly TextBox address = new() { MinHeight = 29, MinWidth = 80, VerticalContentAlignment = VerticalAlignment.Center };
    private readonly TextBlock feedback = new() { Margin = new Thickness(4), TextWrapping = TextWrapping.Wrap };
    private readonly WebView2CompositionControl browser = new();
    private Task<CoreWebView2>? initialization;
    private Action? closeDialog;
    private bool disposed;
    private bool precreatedPopup;

    internal delegate Task<BrowserPane> BrowserWindowRequested(Guid? owner);
    internal DockPanel View { get; } = new() { Background = Ui.Brush(0xf8f2e7) };
    internal SemaphoreSlim Operations { get; } = new(1);
    internal CoreWebView2? Core => browser.CoreWebView2;
    internal bool Loaded => Core is not null;

    internal BrowserPane(BrowserTabState model, Func<Task<CoreWebView2Environment>> environment,
        BrowserWindowRequested popup, Action changed, Action activated)
    {
        this.model = model;
        this.environment = environment;
        this.popup = popup;
        this.changed = changed;
        this.activated = activated;
        var toolbar = new DockPanel { Margin = new Thickness(3) };
        toolbar.Children.Add(Ui.Button("←", () => { if (Core?.CanGoBack == true) Core.GoBack(); }, "Back"));
        toolbar.Children.Add(Ui.Button("→", () => { if (Core?.CanGoForward == true) Core.GoForward(); }, "Forward"));
        toolbar.Children.Add(Ui.Button("⟳", () => Core?.Reload(), "Reload"));
        toolbar.Children.Add(address);
        DockPanel.SetDock(toolbar, Dock.Top);
        View.Children.Add(toolbar);
        DockPanel.SetDock(feedback, Dock.Bottom);
        feedback.Visibility = Visibility.Collapsed;
        View.Children.Add(feedback);
        View.Children.Add(browser);
        address.Text = model.Url;
        address.KeyDown += (_, e) =>
        {
            if (e.Key != Key.Enter) return;
            _ = UserNavigate(address.Text);
            e.Handled = true;
        };
        View.PreviewKeyDown += (_, e) =>
        {
            if (e.Key == Key.L && Keyboard.Modifiers == ModifierKeys.Control)
            {
                address.Focus();
                address.SelectAll();
                e.Handled = true;
            }
        };
        View.GotKeyboardFocus += (_, _) => activated();
    }

    internal Task<CoreWebView2> Open(bool popupWindow = false)
    {
        if (disposed) throw new ObjectDisposedException(nameof(BrowserPane));
        precreatedPopup |= popupWindow;
        return initialization ??= Start();
    }

    private async Task<CoreWebView2> Start()
    {
        try
        {
            await browser.EnsureCoreWebView2Async(await environment());
            if (disposed || Core is not { } core) throw new ObjectDisposedException(nameof(BrowserPane));
            core.Settings.AreHostObjectsAllowed = false;
            core.Settings.IsWebMessageEnabled = false;
            core.Settings.AreDevToolsEnabled = false;
            core.Settings.AreBrowserAcceleratorKeysEnabled = false;
            core.Settings.IsPasswordAutosaveEnabled = false;
            core.Settings.IsGeneralAutofillEnabled = false;
            core.Settings.AreDefaultScriptDialogsEnabled = false;
            core.NavigationStarting += NavigationStarting;
            core.NavigationCompleted += (_, e) => Report(e.IsSuccess ? null :
                e.WebErrorStatus == CoreWebView2WebErrorStatus.OperationCanceled ? null : $"Navigation failed ({e.WebErrorStatus}).");
            core.SourceChanged += (_, _) =>
            {
                if (!Allowed(core.Source)) return;
                model.Url = address.Text = core.Source;
                changed();
            };
            core.DocumentTitleChanged += (_, _) =>
            {
                model.Title = string.IsNullOrWhiteSpace(core.DocumentTitle) ? "Chrome" : core.DocumentTitle;
                changed();
            };
            core.NewWindowRequested += PopupRequested;
            core.ScriptDialogOpening += ScriptDialogOpening;
            if (!precreatedPopup && Allowed(model.Url)) core.Navigate(model.Url);
            Report(null);
            return core;
        }
        catch (Exception error)
        {
            Report(error.GetBaseException().Message);
            throw;
        }
    }

    private void NavigationStarting(object? sender, CoreWebView2NavigationStartingEventArgs e)
    {
        if (Allowed(e.Uri)) return;
        e.Cancel = true;
        Report("Enter an HTTP or HTTPS address.");
    }

    private async void PopupRequested(object? sender, CoreWebView2NewWindowRequestedEventArgs e)
    {
        e.Handled = true;
        if (!Allowed(e.Uri)) return;
        using var deferral = e.GetDeferral();
        try
        {
            var child = await popup(model.OwnerPaneId);
            e.NewWindow = await child.Open(popupWindow: true);
        }
        catch (Exception error) { Report(error.GetBaseException().Message); }
        finally { deferral.Complete(); }
    }

    private void ScriptDialogOpening(object? sender, CoreWebView2ScriptDialogOpeningEventArgs e)
    {
        closeDialog?.Invoke();
        var deferral = e.GetDeferral();
        void Cancel()
        {
            closeDialog = null;
            deferral.Complete();
            deferral.Dispose();
            Report(null);
        }
        closeDialog = Cancel;
        Dialog = (accepted, text) =>
        {
            if (closeDialog is null) return;
            if (accepted)
            {
                if (text is not null) e.ResultText = text;
                e.Accept();
            }
            Cancel();
            Dialog = null;
        };
        var bar = new StackPanel { Margin = new Thickness(9), Background = Ui.Brush(0xdce4ed) };
        bar.Children.Add(new TextBlock { Text = e.Message, TextWrapping = TextWrapping.Wrap, MaxHeight = 120 });
        var input = new TextBox { Text = e.DefaultText, Visibility = e.Kind == CoreWebView2ScriptDialogKind.Prompt
            ? Visibility.Visible : Visibility.Collapsed };
        bar.Children.Add(input);
        var actions = new StackPanel { Orientation = Orientation.Horizontal };
        actions.Children.Add(Ui.Button("Dismiss", () => Dialog?.Invoke(false, null)));
        actions.Children.Add(Ui.Button("OK", () => Dialog?.Invoke(true, input.Text)));
        bar.Children.Add(actions);
        DockPanel.SetDock(bar, Dock.Top);
        View.Children.Insert(0, bar);
        var original = Dialog;
        Dialog = (accepted, text) =>
        {
            View.Children.Remove(bar);
            original(accepted, text);
        };
    }

    internal Action<bool, string?>? Dialog { get; private set; }

    private async Task UserNavigate(string value)
    {
        var url = value.Trim();
        if (!url.Contains(':') && !url.Contains(' ')) url = "https://" + url;
        try { await Navigate(url); }
        catch (Exception error) { Report(error.GetBaseException().Message); }
    }

    internal async Task Navigate(string address)
    {
        if (!Allowed(address)) throw new InvalidOperationException("Use an HTTP or HTTPS address, or about:blank.");
        var core = await Open();
        core.Navigate(address);
    }

    internal static bool Allowed(string address)
    {
        return address == "about:blank" || address.Length <= 8192 &&
            Uri.TryCreate(address, UriKind.Absolute, out var uri) && uri.Scheme is "http" or "https" &&
            uri.Host.Length != 0 && uri.UserInfo.Length == 0;
    }

    internal void Report(string? message)
    {
        feedback.Text = message ?? "";
        feedback.Visibility = string.IsNullOrEmpty(message) ? Visibility.Collapsed : Visibility.Visible;
    }

    public void Dispose()
    {
        if (disposed) return;
        disposed = true;
        Dialog?.Invoke(false, null);
        if (closeDialog is not null) closeDialog();
        browser.Dispose();
    }
}

internal sealed class BrowserProfile(string directory)
{
    private Task<CoreWebView2Environment>? profile;

    internal async Task<CoreWebView2Environment> Environment()
    {
        try { return await (profile ??= CoreWebView2Environment.CreateAsync(userDataFolder: Path.Combine(directory, "Browser"))); }
        catch { profile = null; throw; }
    }
}
