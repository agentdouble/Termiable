using System.Text.Json;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Input;
using Microsoft.Web.WebView2.Core;
using Microsoft.Web.WebView2.Wpf;
using Termiable.Core.Control;
using Termiable.Core.Workspace;

namespace Mimpli.Windows.Browser;

internal sealed class BrowserPane : IDisposable
{
    private readonly BrowserTabState model;
    private readonly BrowserProfile profile;
    private readonly BrowserWindowRequested popup;
    private readonly Action changed;
    private readonly Action activated;
    private readonly TextBox address = new() { MinHeight = 29, MinWidth = 80, VerticalContentAlignment = VerticalAlignment.Center };
    private readonly Button keyButton;
    private readonly Border approvalBanner = new()
    {
        CornerRadius = new CornerRadius(6),
        BorderThickness = new Thickness(1),
        Margin = new Thickness(6, 4, 6, 2),
        Padding = new Thickness(10, 7, 10, 7),
        Visibility = Visibility.Collapsed
    };
    private readonly TextBlock approvalLabel = new() { VerticalAlignment = VerticalAlignment.Center, TextWrapping = TextWrapping.Wrap };
    private readonly TextBlock feedback = new() { Margin = new Thickness(8, 4, 8, 4), TextWrapping = TextWrapping.Wrap };
    private readonly WebView2CompositionControl browser = new();

    private Task<CoreWebView2>? initialization;
    private string? leasedOrigin;
    private string? pendingBlockedUrl;
    private bool inheritBlankRestriction;
    private bool disposed;
    private bool precreatedPopup;

    internal delegate Task<BrowserPane> BrowserWindowRequested(Guid? owner, string? targetUrl, string? restrictedOrigin);

    internal DockPanel View { get; } = new();
    internal SemaphoreSlim Operations { get; } = new(1);
    internal CoreWebView2? Core => browser.CoreWebView2;
    internal bool Loaded => Core is not null;
    internal int NavigationRevision { get; private set; }
    internal object? PendingDialog { get; private set; }
    internal string? BlockedDestinationOrigin { get; private set; }
    internal bool IsBlockedBlankPopup => inheritBlankRestriction && (model.Url == "about:blank" || Core?.Source == "about:blank");
    internal event Action? DialogOpened;

    internal BrowserPane(
        BrowserTabState model,
        BrowserProfile profile,
        BrowserWindowRequested popup,
        Action changed,
        Action activated)
    {
        this.model = model;
        this.profile = profile;
        this.popup = popup;
        this.changed = changed;
        this.activated = activated;

        View.SetResourceReference(Panel.BackgroundProperty, Ui.KeyCanvas);
        feedback.SetResourceReference(TextBlock.ForegroundProperty, Ui.KeyAttention);

        var toolbarBorder = new Border
        {
            BorderThickness = new Thickness(0, 0, 0, 1),
            Padding = new Thickness(6, 4, 6, 4)
        };
        toolbarBorder.SetResourceReference(Border.BackgroundProperty, Ui.KeySidebar);
        toolbarBorder.SetResourceReference(Border.BorderBrushProperty, Ui.KeyBorder);

        var toolbar = new DockPanel();
        var backBtn = Ui.FlatButton("←", () => { if (Core?.CanGoBack == true) Core.GoBack(); }, "Back");
        var fwdBtn = Ui.FlatButton("→", () => { if (Core?.CanGoForward == true) Core.GoForward(); }, "Forward");
        var reloadBtn = Ui.FlatButton("⟳", () => Core?.Reload(), "Reload");
        keyButton = Ui.Button("🔑", ShowPasswordsPopup, "Password for Agents");
        DockPanel.SetDock(keyButton, Dock.Right);

        toolbar.Children.Add(backBtn);
        toolbar.Children.Add(fwdBtn);
        toolbar.Children.Add(reloadBtn);
        toolbar.Children.Add(keyButton);
        address.Margin = new Thickness(4, 0, 4, 0);
        toolbar.Children.Add(address);
        toolbarBorder.Child = toolbar;

        DockPanel.SetDock(toolbarBorder, Dock.Top);
        View.Children.Add(toolbarBorder);

        BuildApprovalBanner();
        DockPanel.SetDock(approvalBanner, Dock.Top);
        View.Children.Add(approvalBanner);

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
        View.PreviewMouseDown += (_, _) =>
        {
            if (Core is { } core)
                _ = core.ExecuteScriptAsync("globalThis.__termishManualBrowsing = true;");
        };
        View.GotKeyboardFocus += (_, _) => activated();
    }

    private void BuildApprovalBanner()
    {
        approvalBanner.SetResourceReference(Border.BackgroundProperty, Ui.KeyCard);
        approvalBanner.SetResourceReference(Border.BorderBrushProperty, Ui.KeyAttention);
        approvalLabel.SetResourceReference(TextBlock.ForegroundProperty, Ui.KeyText);

        var row = new DockPanel();
        var buttons = new StackPanel { Orientation = Orientation.Horizontal, Margin = new Thickness(8, 0, 0, 0) };
        var allowBtn = Ui.PrimaryButton("Ouvrir ce site", ApproveCrossOriginNavigation);
        var dismissBtn = Ui.Button("Ignorer", ClearBlockedNavigation);
        buttons.Children.Add(allowBtn);
        buttons.Children.Add(dismissBtn);
        DockPanel.SetDock(buttons, Dock.Right);
        row.Children.Add(buttons);
        row.Children.Add(approvalLabel);
        approvalBanner.Child = row;
    }

    internal void PinAuthorizedOrigin(string origin, bool inheritBlankLock)
    {
        leasedOrigin = origin;
        inheritBlankRestriction = inheritBlankLock;
    }

    private void ApproveCrossOriginNavigation()
    {
        var destination = pendingBlockedUrl;
        leasedOrigin = null;
        inheritBlankRestriction = false;
        ClearBlockedNavigation();
        if (!string.IsNullOrEmpty(destination) && Allowed(destination))
            _ = Navigate(destination);
    }

    private void ClearBlockedNavigation()
    {
        pendingBlockedUrl = null;
        BlockedDestinationOrigin = null;
        approvalBanner.Visibility = Visibility.Collapsed;
        if (model.NeedsApproval)
        {
            model.NeedsApproval = false;
            changed();
        }
    }

    private void ShowPasswordsPopup()
    {
        var panel = new StackPanel { Width = 320, Margin = new Thickness(12) };
        panel.Children.Add(Ui.Label("Password for Agents", size: 13.5, bold: true));

        var originText = TryGetOrigin(model.Url) ?? "Aucun site HTTP/HTTPS actif";
        var originLabel = Ui.Label(originText, size: 11.5, muted: true, mono: true);
        originLabel.Margin = new Thickness(0, 2, 0, 10);
        panel.Children.Add(originLabel);

        var statusBlock = Ui.Label("Vérification du compagnon…", size: 12, muted: true);
        statusBlock.TextWrapping = TextWrapping.Wrap;
        statusBlock.Margin = new Thickness(0, 0, 0, 10);
        panel.Children.Add(statusBlock);

        var accountsList = new StackPanel { Margin = new Thickness(0, 0, 0, 8) };
        panel.Children.Add(accountsList);

        var popupWindow = new Popup
        {
            PlacementTarget = keyButton,
            Placement = PlacementMode.Bottom,
            StaysOpen = false,
            AllowsTransparency = true
        };

        var actions = new StackPanel { Orientation = Orientation.Horizontal };
        var connectBtn = Ui.PrimaryButton("Connecter Password for Agents", async () =>
        {
            statusBlock.Text = "Connexion au coffre…";
            try
            {
                await PasswordBrokerClient.SendAsync("connect");
                await RefreshBrokerStateAsync();
            }
            catch (Exception ex)
            {
                statusBlock.Text = ex.GetBaseException().Message;
            }
        });
        var refreshBtn = Ui.Button("Actualiser", () => _ = RefreshBrokerStateAsync());
        actions.Children.Add(connectBtn);
        actions.Children.Add(refreshBtn);
        panel.Children.Add(actions);

        var frame = Ui.Card(panel, padding: new Thickness(2), margin: new Thickness(0));
        popupWindow.Child = frame;
        popupWindow.IsOpen = true;
        _ = RefreshBrokerStateAsync();

        async Task RefreshBrokerStateAsync()
        {
            accountsList.Children.Clear();
            if (!PasswordBrokerClient.IsAvailable())
            {
                statusBlock.Text = "Compagnon Password for Agents non détecté. Ouvrez et jumelez Password for Agents pour utiliser les comptes autorisés.";
                return;
            }

            try
            {
                var stateResp = await PasswordBrokerClient.SendAsync("state", new { url = model.Url, origin = TryGetOrigin(model.Url) });
                statusBlock.Text = "Connecté · Protocole mimpli-v1";
                if (stateResp.TryGetProperty("accounts", out var accounts) && accounts.ValueKind == JsonValueKind.Array)
                {
                    foreach (var acc in accounts.EnumerateArray())
                    {
                        var label = acc.TryGetProperty("label", out var lEl) && lEl.ValueKind == JsonValueKind.String
                            ? lEl.GetString()!
                            : (acc.TryGetProperty("username", out var uEl) && uEl.ValueKind == JsonValueKind.String
                                ? uEl.GetString()!
                                : "Compte autorisé");
                        var accOrigin = acc.TryGetProperty("origin", out var oEl) && oEl.ValueKind == JsonValueKind.String
                            ? oEl.GetString()
                            : null;
                        var row = new StackPanel { Margin = new Thickness(0, 3, 0, 3) };
                        row.Children.Add(Ui.Label(label, size: 12, bold: true));
                        if (!string.IsNullOrEmpty(accOrigin))
                            row.Children.Add(Ui.Label(accOrigin, size: 11, muted: true, mono: true));
                        accountsList.Children.Add(Ui.Card(row, padding: new Thickness(8, 5, 8, 5), margin: new Thickness(0, 0, 0, 4)));
                    }
                }
                if (accountsList.Children.Count == 0)
                    accountsList.Children.Add(Ui.Label("Aucun compte autorisé pour les agents.", size: 11.5, muted: true));
            }
            catch (Exception ex)
            {
                statusBlock.Text = ex.GetBaseException().Message;
            }
        }
    }

    internal Task<CoreWebView2> Open(bool popupWindow = false)
    {
        if (disposed) throw new ObjectDisposedException(nameof(BrowserPane));
        precreatedPopup |= popupWindow;
        if (initialization?.IsFaulted == true) initialization = null;
        return initialization ??= Start();
    }

    private async Task<CoreWebView2> Start()
    {
        try
        {
            await browser.EnsureCoreWebView2Async(await profile.Environment());
            if (disposed || Core is not { } core)
                throw new ObjectDisposedException(nameof(BrowserPane));

            core.Settings.AreHostObjectsAllowed = false;
            core.Settings.IsWebMessageEnabled = false;
            core.Settings.AreDevToolsEnabled = false;
            core.Settings.AreBrowserAcceleratorKeysEnabled = false;
            core.Settings.IsPasswordAutosaveEnabled = false;
            core.Settings.IsGeneralAutofillEnabled = false;
            core.Settings.AreDefaultScriptDialogsEnabled = false;

            await core.AddScriptToExecuteOnDocumentCreatedAsync(BrowserAutomation.PopupsScript);
            try
            {
                await core.CallDevToolsProtocolMethodAsync("Runtime.addBinding", "{\"name\":\"__termishOpen\"}");
                var receiver = core.GetDevToolsProtocolEventReceiver("Runtime.bindingCalled");
                receiver.DevToolsProtocolEventReceived += OnBindingCalled;
            }
            catch
            {
                // Binding fallback remains NewWindowRequested.
            }

            core.NavigationStarting += NavigationStarting;
            core.NavigationCompleted += (_, e) => Report(e.IsSuccess ? null :
                e.WebErrorStatus == CoreWebView2WebErrorStatus.OperationCanceled ? null : $"Navigation failed ({e.WebErrorStatus}).");
            core.SourceChanged += (_, _) =>
            {
                if (!Allowed(core.Source)) return;
                model.Url = address.Text = core.Source;
                if (inheritBlankRestriction && leasedOrigin is not null && TryGetOrigin(core.Source) == leasedOrigin)
                    inheritBlankRestriction = false;
                changed();
            };
            core.DocumentTitleChanged += (_, _) =>
            {
                model.Title = string.IsNullOrWhiteSpace(core.DocumentTitle) ? "Chrome" : core.DocumentTitle;
                changed();
            };
            core.NewWindowRequested += PopupRequested;
            core.ScriptDialogOpening += ScriptDialogOpening;

            await profile.RestoreSession(core.CookieManager);
            if (!precreatedPopup && Allowed(model.Url))
                core.Navigate(model.Url);

            Report(null);
            return core;
        }
        catch (Exception error)
        {
            Report(error.GetBaseException().Message);
            throw;
        }
    }

    private void OnBindingCalled(object? sender, CoreWebView2DevToolsProtocolEventReceivedEventArgs e)
    {
        if (disposed) return;
        try
        {
            using var doc = JsonDocument.Parse(e.ParameterObjectAsJson);
            var root = doc.RootElement;
            if (!root.TryGetProperty("name", out var nameEl) || nameEl.GetString() != "__termishOpen")
                return;
            if (!root.TryGetProperty("payload", out var payloadEl) || payloadEl.ValueKind != JsonValueKind.String)
                return;

            using var payloadDoc = JsonDocument.Parse(payloadEl.GetString()!);
            if (!payloadDoc.RootElement.TryGetProperty("url", out var urlEl) || urlEl.ValueKind != JsonValueKind.String)
                return;

            var targetUrl = urlEl.GetString()!;
            if (!Allowed(targetUrl))
                return;

            if (leasedOrigin is not null && targetUrl != "about:blank" && TryGetOrigin(targetUrl) != leasedOrigin)
            {
                BlockOffOriginRedirect(targetUrl);
                return;
            }

            _ = popup(model.OwnerPaneId, targetUrl, leasedOrigin);
        }
        catch
        {
            // Ignore malformed binding payload.
        }
    }

    private void NavigationStarting(object? sender, CoreWebView2NavigationStartingEventArgs e)
    {
        if (!Allowed(e.Uri))
        {
            e.Cancel = true;
            Report("Enter an HTTP or HTTPS address.");
            return;
        }

        if (leasedOrigin is not null && e.Uri != "about:blank")
        {
            var destOrigin = TryGetOrigin(e.Uri);
            if (destOrigin is not null && !string.Equals(destOrigin, leasedOrigin, StringComparison.OrdinalIgnoreCase))
            {
                e.Cancel = true;
                BlockOffOriginRedirect(e.Uri);
                return;
            }
        }

        NavigationRevision++;
    }

    private void BlockOffOriginRedirect(string destinationUrl)
    {
        var destOrigin = TryGetOrigin(destinationUrl) ?? destinationUrl;
        pendingBlockedUrl = destinationUrl;
        BlockedDestinationOrigin = destOrigin;
        approvalLabel.Text = $"Redirection hors origine bloquée vers {destOrigin}. Autoriser pour libérer la session Password for Agents sur cet onglet.";
        approvalBanner.Visibility = Visibility.Visible;
        if (!model.NeedsApproval)
        {
            model.NeedsApproval = true;
            changed();
        }
    }

    private async void PopupRequested(object? sender, CoreWebView2NewWindowRequestedEventArgs e)
    {
        e.Handled = true;
        if (!Allowed(e.Uri)) return;
        if (leasedOrigin is not null && e.Uri != "about:blank" && TryGetOrigin(e.Uri) != leasedOrigin)
        {
            BlockOffOriginRedirect(e.Uri);
            return;
        }

        using var deferral = e.GetDeferral();
        try
        {
            var child = await popup(model.OwnerPaneId, null, leasedOrigin);
            e.NewWindow = await child.Open(popupWindow: true);
        }
        catch (Exception error)
        {
            Report(error.GetBaseException().Message);
        }
        finally
        {
            deferral.Complete();
        }
    }

    private void ScriptDialogOpening(object? sender, CoreWebView2ScriptDialogOpeningEventArgs e)
    {
        Dialog?.Invoke(false, null);
        var deferral = e.GetDeferral();
        var bar = new StackPanel { Margin = new Thickness(6) };
        bar.Children.Add(new TextBlock { Text = e.Message, TextWrapping = TextWrapping.Wrap, MaxHeight = 120, Margin = new Thickness(0, 0, 0, 6) });
        var input = new TextBox
        {
            Text = e.DefaultText,
            Margin = new Thickness(0, 0, 0, 6),
            Visibility = e.Kind == CoreWebView2ScriptDialogKind.Prompt ? Visibility.Visible : Visibility.Collapsed
        };
        bar.Children.Add(input);
        var actions = new StackPanel { Orientation = Orientation.Horizontal };
        actions.Children.Add(Ui.Button("Dismiss", () => Dialog?.Invoke(false, null)));
        actions.Children.Add(Ui.PrimaryButton("OK", () => Dialog?.Invoke(true, input.Text)));
        bar.Children.Add(actions);

        var card = Ui.Card(bar, padding: new Thickness(10, 8, 10, 8), margin: new Thickness(6, 4, 6, 2));
        DockPanel.SetDock(card, Dock.Top);
        View.Children.Insert(1, card);

        Dialog = (accepted, text) =>
        {
            if (accepted)
            {
                if (text is not null) e.ResultText = text;
                e.Accept();
            }
            Dialog = null;
            PendingDialog = null;
            View.Children.Remove(card);
            deferral.Complete();
            deferral.Dispose();
        };
        PendingDialog = new { kind = e.Kind.ToString(), message = e.Message };
        DialogOpened?.Invoke();
    }

    internal Action<bool, string?>? Dialog { get; private set; }

    private async Task UserNavigate(string value)
    {
        var url = value.Trim();
        if (!url.Contains(':') && !url.Contains(' '))
            url = "https://" + url;
        // User-typed address bar navigation releases any prior agent origin pin.
        leasedOrigin = null;
        inheritBlankRestriction = false;
        ClearBlockedNavigation();
        try
        {
            await Navigate(url);
        }
        catch (Exception error)
        {
            Report(error.GetBaseException().Message);
        }
    }

    internal async Task Navigate(string destination)
    {
        if (!Allowed(destination))
            throw new InvalidOperationException("Use an HTTP or HTTPS address, or about:blank.");
        var core = await Open();
        core.Navigate(destination);
    }

    internal static bool Allowed(string address) =>
        address == "about:blank" ||
        (address.Length <= 8192 &&
         Uri.TryCreate(address, UriKind.Absolute, out var uri) &&
         uri.Scheme is "http" or "https" &&
         uri.Host.Length != 0 &&
         uri.UserInfo.Length == 0);

    internal static string? TryGetOrigin(string? rawUrl)
    {
        if (string.IsNullOrWhiteSpace(rawUrl) || !Uri.TryCreate(rawUrl, UriKind.Absolute, out var uri))
            return null;
        if (uri.Scheme is not ("http" or "https") || string.IsNullOrEmpty(uri.Host))
            return null;
        return uri.IsDefaultPort
            ? $"{uri.Scheme.ToLowerInvariant()}://{uri.Host.ToLowerInvariant()}"
            : $"{uri.Scheme.ToLowerInvariant()}://{uri.Host.ToLowerInvariant()}:{uri.Port}";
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
        browser.Dispose();
    }
}
