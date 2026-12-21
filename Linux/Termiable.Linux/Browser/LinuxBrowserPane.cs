using System.Text.Json;
using Termiable.Core.Control;
using Termiable.Core.Workspace;
using Termiable.Linux.Native;
using Termiable.Linux.Ui;

namespace Termiable.Linux.Browser;

internal sealed class LinuxBrowserPane : IDisposable
{
    public delegate LinuxBrowserPane PopupFactory(Guid? ownerPaneId, nint parentWebView, string initialUri);

    private readonly BrowserTabState model;
    private readonly LinuxBrowserProfile profile;
    private readonly PopupFactory createPopup;
    private readonly Action onChanged;
    private readonly Action onCloseTab;
    private readonly nint addressEntry;
    private readonly nint dialogBanner;
    private readonly nint dialogLabel;
    private readonly nint dialogPromptEntry;
    private readonly nint approvalBanner;
    private readonly nint approvalLabel;
    private string? pendingBlockedNavigationUri;
    private nint pendingDialogHandle;
    private int pendingDialogType;
    private bool disposed;
    private bool initialNavigationStarted;

    // Pinned native callbacks tied to this instance
    private readonly LinuxNative.WebStateCb stateCb;
    private readonly LinuxNative.WebPopupCb popupCb;
    private readonly LinuxNative.VoidCb closeCb;
    private readonly LinuxNative.WebDialogCb dialogCb;
    private readonly LinuxNative.WebNavBlockedCb navBlockedCb;

    public BrowserTabState Model => model;
    public nint RootWidget { get; }
    public nint WebView { get; private set; }
    public SemaphoreSlim Operations { get; } = new(1, 1);
    public int NavigationRevision { get; private set; }
    public bool IsLoading { get; private set; }
    public object? PendingDialog { get; private set; }
    public string? PendingBlockedOrigin { get; private set; }
    public event Action? DialogOpened;
    public event Action? LoadFinished;

    public LinuxBrowserPane(
        BrowserTabState model,
        LinuxBrowserProfile profile,
        PopupFactory createPopup,
        Action onChanged,
        Action onCloseTab,
        nint relatedParentWebView = 0)
    {
        this.model = model;
        this.profile = profile;
        this.createPopup = createPopup;
        this.onChanged = onChanged;
        this.onCloseTab = onCloseTab;

        RootWidget = GtkUi.Box(vertical: true, spacing: 0, cssClass: "tl-canvas");
        LinuxNative.tl_gtk_widget_set_expand(RootWidget, 1, 1);

        var toolbar = GtkUi.Box(vertical: false, spacing: 4, cssClass: "tl-toolbar");
        var backBtn = GtkUi.Button("←", () => { if (WebView != 0) LinuxNative.tl_web_go_back(WebView); }, "Back", "tl-btn-flat");
        var fwdBtn = GtkUi.Button("→", () => { if (WebView != 0) LinuxNative.tl_web_go_forward(WebView); }, "Forward", "tl-btn-flat");
        var reloadBtn = GtkUi.Button("⟳", () => { if (WebView != 0) LinuxNative.tl_web_reload(WebView); }, "Reload", "tl-btn-flat");
        addressEntry = GtkUi.Entry(model.Url, "https://...", onActivate: () =>
        {
            var raw = GtkUi.GetEntryText(addressEntry).Trim();
            if (!raw.Contains(':') && !raw.Contains(' ')) raw = "https://" + raw;
            if (Allowed(raw)) _ = NavigateAsync(raw);
        });
        LinuxNative.tl_gtk_widget_set_expand(addressEntry, 1, 0);

        var keyBtn = GtkUi.Button("🔑", ShowPasswordPanel, "Password for Agents", "tl-btn-flat");
        LinuxNative.tl_gtk_box_append(toolbar, backBtn);
        LinuxNative.tl_gtk_box_append(toolbar, fwdBtn);
        LinuxNative.tl_gtk_box_append(toolbar, reloadBtn);
        LinuxNative.tl_gtk_box_append(toolbar, addressEntry);
        LinuxNative.tl_gtk_box_append(toolbar, keyBtn);
        LinuxNative.tl_gtk_box_append(RootWidget, toolbar);

        // Cross-origin navigation / PFA approval banner
        approvalBanner = GtkUi.Box(vertical: false, spacing: 8, cssClass: "tl-card-attention");
        LinuxNative.tl_gtk_widget_set_margins(approvalBanner, 4, 4, 6, 6);
        approvalLabel = GtkUi.Label("", wrap: true);
        LinuxNative.tl_gtk_widget_set_expand(approvalLabel, 1, 0);
        var allowNavBtn = GtkUi.Button("Ouvrir ce site", () =>
        {
            var target = pendingBlockedNavigationUri;
            ClearNavigationLock();
            if (!string.IsNullOrEmpty(target)) _ = NavigateAsync(target);
        }, cssClass: "tl-btn-primary");
        var dismissNavBtn = GtkUi.Button("Fermer", ClearNavigationBanner);
        LinuxNative.tl_gtk_box_append(approvalBanner, approvalLabel);
        LinuxNative.tl_gtk_box_append(approvalBanner, allowNavBtn);
        LinuxNative.tl_gtk_box_append(approvalBanner, dismissNavBtn);
        LinuxNative.tl_gtk_widget_set_visible(approvalBanner, 0);
        LinuxNative.tl_gtk_box_append(RootWidget, approvalBanner);

        // Non-blocking JavaScript dialog bar (alert / confirm / prompt)
        dialogBanner = GtkUi.Box(vertical: true, spacing: 6, cssClass: "tl-card");
        LinuxNative.tl_gtk_widget_set_margins(dialogBanner, 4, 4, 6, 6);
        dialogLabel = GtkUi.Label("", wrap: true);
        dialogPromptEntry = GtkUi.Entry("");
        var dialogButtons = GtkUi.Box(vertical: false, spacing: 6);
        LinuxNative.tl_gtk_box_append(dialogButtons, GtkUi.Button("Dismiss", () => RespondDialog(false, null)));
        LinuxNative.tl_gtk_box_append(dialogButtons, GtkUi.Button("OK", () => RespondDialog(true, GtkUi.GetEntryText(dialogPromptEntry)), cssClass: "tl-btn-primary"));
        LinuxNative.tl_gtk_box_append(dialogBanner, dialogLabel);
        LinuxNative.tl_gtk_box_append(dialogBanner, dialogPromptEntry);
        LinuxNative.tl_gtk_box_append(dialogBanner, dialogButtons);
        LinuxNative.tl_gtk_widget_set_visible(dialogBanner, 0);
        LinuxNative.tl_gtk_box_append(RootWidget, dialogBanner);

        stateCb = GtkUi.Pin<LinuxNative.WebStateCb>(OnWebStateChanged);
        popupCb = GtkUi.Pin<LinuxNative.WebPopupCb>(OnPopupRequested);
        closeCb = GtkUi.Pin<LinuxNative.VoidCb>(_ => onCloseTab());
        dialogCb = GtkUi.Pin<LinuxNative.WebDialogCb>(OnScriptDialog);
        navBlockedCb = GtkUi.Pin<LinuxNative.WebNavBlockedCb>(OnNavigationBlocked);

        EnsureWebViewCreated(relatedParentWebView);
    }

    private void EnsureWebViewCreated(nint relatedParentWebView = 0)
    {
        if (WebView != 0) return;
        var netSession = profile.EnsureNetworkSession();
        WebView = LinuxNative.tl_web_view_create(
            netSession, relatedParentWebView,
            stateCb, popupCb, closeCb, dialogCb, navBlockedCb, 0);
        LinuxNative.tl_web_add_user_script(WebView, ToolSchemas.LoadBrowserScript("page.js"), "Mimpli");
        LinuxNative.tl_web_add_user_script(WebView, ToolSchemas.LoadBrowserScript("cursor.js"), "Mimpli");
        LinuxNative.tl_gtk_widget_set_expand(WebView, 1, 1);
        LinuxNative.tl_gtk_box_append(RootWidget, WebView);
    }

    public async Task EnsureOpenAsync(bool skipInitialLoad = false)
    {
        ObjectDisposedException.ThrowIf(disposed, this);
        await profile.EnsureSessionRestoredAsync();
        await GtkUi.InvokeAsync(() =>
        {
            EnsureWebViewCreated();
            if (!initialNavigationStarted && !skipInitialLoad && Allowed(model.Url))
            {
                initialNavigationStarted = true;
                NavigationRevision++;
                IsLoading = true;
                LinuxNative.tl_web_load_uri(WebView, model.Url);
            }
        });
    }

    public async Task NavigateAsync(string address)
    {
        if (!Allowed(address))
            throw new InvalidOperationException("Use an HTTP or HTTPS address, or about:blank.");
        await EnsureOpenAsync(skipInitialLoad: true);
        var doneTcs = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        void Handler() => doneTcs.TrySetResult();
        LoadFinished += Handler;
        try
        {
            await GtkUi.InvokeAsync(() =>
            {
                initialNavigationStarted = true;
                NavigationRevision++;
                IsLoading = true;
                model.Url = address;
                LinuxNative.tl_gtk_entry_set_text(addressEntry, address);
                LinuxNative.tl_web_load_uri(WebView, address);
                onChanged();
            });
            // Wait up to 8s for initial load completion (or dialog interruption)
            var dialogTcs = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
            void OnDlg() => dialogTcs.TrySetResult();
            DialogOpened += OnDlg;
            try
            {
                await Task.WhenAny(doneTcs.Task, dialogTcs.Task, Task.Delay(8000));
            }
            finally
            {
                DialogOpened -= OnDlg;
            }
        }
        finally
        {
            LoadFinished -= Handler;
        }
    }

    public static bool Allowed(string address) =>
        address == "about:blank" ||
        (address.Length <= 8192 &&
         Uri.TryCreate(address, UriKind.Absolute, out var uri) &&
         uri.Scheme is "http" or "https" &&
         uri.Host.Length != 0 &&
         uri.UserInfo.Length == 0);

    public void LockToOrigin(string origin)
    {
        if (WebView != 0)
            LinuxNative.tl_web_set_locked_origin(WebView, origin);
    }

    public void ClearNavigationLock()
    {
        PendingBlockedOrigin = null;
        pendingBlockedNavigationUri = null;
        model.NeedsApproval = false;
        if (WebView != 0)
            LinuxNative.tl_web_set_locked_origin(WebView, null);
        LinuxNative.tl_gtk_widget_set_visible(approvalBanner, 0);
        onChanged();
    }

    private void ClearNavigationBanner()
    {
        PendingBlockedOrigin = null;
        pendingBlockedNavigationUri = null;
        model.NeedsApproval = false;
        LinuxNative.tl_gtk_widget_set_visible(approvalBanner, 0);
        onChanged();
    }

    private void OnWebStateChanged(nint userData, nint uriPtr, nint titlePtr, int canBack, int canFwd, int loading)
    {
        var uri = LinuxNative.PtrToUtf8(uriPtr);
        var title = LinuxNative.PtrToUtf8(titlePtr);
        var wasLoading = IsLoading;
        IsLoading = loading != 0;
        if (!string.IsNullOrEmpty(uri) && Allowed(uri) && model.Url != uri)
        {
            model.Url = uri;
            LinuxNative.tl_gtk_entry_set_text(addressEntry, uri);
        }
        var nextTitle = string.IsNullOrWhiteSpace(title) ? "Chrome" : title;
        if (model.Title != nextTitle)
            model.Title = nextTitle;
        onChanged();
        if (wasLoading && !IsLoading)
            LoadFinished?.Invoke();
    }

    private nint OnPopupRequested(nint userData, nint uriPtr)
    {
        var uri = LinuxNative.PtrToUtf8(uriPtr);
        if (!Allowed(uri)) return 0;
        var child = createPopup(model.OwnerPaneId, WebView, uri);
        return child.WebView;
    }

    private void OnScriptDialog(nint userData, nint dialogHandle, int dialogType, nint msgPtr, nint defPtr)
    {
        if (pendingDialogHandle != 0)
            RespondDialog(false, null);

        var msg = LinuxNative.PtrToUtf8(msgPtr);
        var def = LinuxNative.PtrToUtf8(defPtr);
        pendingDialogHandle = dialogHandle;
        pendingDialogType = dialogType;
        var kindName = dialogType switch
        {
            1 => "Confirm",
            2 => "Prompt",
            3 => "BeforeUnload",
            _ => "Alert"
        };
        PendingDialog = new { kind = kindName, message = msg };
        LinuxNative.tl_gtk_label_set_text(dialogLabel, msg);
        LinuxNative.tl_gtk_entry_set_text(dialogPromptEntry, def);
        LinuxNative.tl_gtk_widget_set_visible(dialogPromptEntry, dialogType == 2 ? 1 : 0);
        LinuxNative.tl_gtk_widget_set_visible(dialogBanner, 1);
        DialogOpened?.Invoke();
    }

    private void OnNavigationBlocked(nint userData, nint originPtr, nint uriPtr)
    {
        PendingBlockedOrigin = LinuxNative.PtrToUtf8(originPtr);
        pendingBlockedNavigationUri = LinuxNative.PtrToUtf8(uriPtr);
        model.NeedsApproval = true;
        LinuxNative.tl_gtk_label_set_text(approvalLabel,
            $"Redirection bloquée vers {PendingBlockedOrigin}. Autorisez l’ouverture si cette destination est attendue.");
        LinuxNative.tl_gtk_widget_set_visible(approvalBanner, 1);
        onChanged();
    }

    public void RespondDialog(bool accept, string? promptText)
    {
        if (pendingDialogHandle == 0)
            throw new InvalidOperationException("There is no pending dialog.");
        var handle = pendingDialogHandle;
        pendingDialogHandle = 0;
        PendingDialog = null;
        LinuxNative.tl_gtk_widget_set_visible(dialogBanner, 0);
        LinuxNative.tl_web_dialog_respond(handle, accept ? 1 : 0, promptText ?? "");
    }

    private void ShowPasswordPanel()
    {
        if (!PasswordBrokerClient.IsAvailable())
        {
            LinuxNative.tl_gtk_label_set_text(approvalLabel,
                "Password for Agents n’est pas actif. Ouvrez le compagnon Password for Agents pour gérer les comptes autorisés.");
            LinuxNative.tl_gtk_widget_set_visible(approvalBanner, 1);
            return;
        }
        _ = Task.Run(async () =>
        {
            try
            {
                await PasswordBrokerClient.SendAsync("ui", new { url = model.Url });
            }
            catch (Exception ex)
            {
                GtkUi.Dispatch(() =>
                {
                    LinuxNative.tl_gtk_label_set_text(approvalLabel, ex.Message);
                    LinuxNative.tl_gtk_widget_set_visible(approvalBanner, 1);
                });
            }
        });
    }

    public void FocusAddressBar() => LinuxNative.tl_gtk_widget_grab_focus(addressEntry);

    public void Dispose()
    {
        if (disposed) return;
        disposed = true;
        if (pendingDialogHandle != 0)
        {
            try { RespondDialog(false, null); } catch { }
        }
        WebView = 0;
    }
}
