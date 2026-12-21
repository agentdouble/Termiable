using System.IO;
using System.Windows;
using System.Windows.Controls;
using Microsoft.Web.WebView2.Core;
using Microsoft.Web.WebView2.Wpf;

namespace Mimpli.Windows.Explorer;

internal sealed class PdfPreview : IDisposable
{
    private readonly WebView2CompositionControl browser = new();
    private readonly byte[] pdf;
    private readonly string profile;
    private readonly string address = $"https://preview.mimpli.invalid/{Guid.NewGuid():N}/document.pdf";
    private bool started;
    private bool disposed;
    internal Border View { get; } = new();

    internal PdfPreview(byte[] pdf, string profile)
    {
        this.pdf = pdf;
        this.profile = profile;
        View.SetResourceReference(Border.BackgroundProperty, Ui.KeyCanvas);
        View.Child = browser;
        View.Loaded += (_, _) => _ = Initialize();
    }

    private async Task Initialize()
    {
        if (started || disposed) return;
        started = true;
        try
        {
            var environment = await CoreWebView2Environment.CreateAsync(userDataFolder: profile);
            if (disposed) return;
            await browser.EnsureCoreWebView2Async(environment);
            if (disposed) return;
            var core = browser.CoreWebView2;
            core.Settings.AreHostObjectsAllowed = false;
            core.Settings.IsWebMessageEnabled = false;
            core.Settings.AreDevToolsEnabled = false;
            core.Settings.AreDefaultScriptDialogsEnabled = false;
            core.NavigationStarting += (_, e) =>
            {
                if (e.Uri != address && e.Uri != "about:blank")
                    e.Cancel = true;
            };
            core.NewWindowRequested += (_, e) => e.Handled = true;
            core.AddWebResourceRequestedFilter("*", CoreWebView2WebResourceContext.All, CoreWebView2WebResourceRequestSourceKinds.All);
            core.WebResourceRequested += (_, e) =>
            {
                e.Response = e.Request.Uri == address
                    ? environment.CreateWebResourceResponse(new MemoryStream(pdf, writable: false), 200, "OK",
                        "Content-Type: application/pdf\r\nCache-Control: no-store")
                    : environment.CreateWebResourceResponse(Stream.Null, 403, "Forbidden", "");
            };
            core.Navigate(address);
        }
        catch (Exception error)
        {
            if (!disposed)
            {
                var label = Ui.Label(error.GetBaseException().Message, muted: true);
                label.Margin = new Thickness(14);
                label.TextWrapping = TextWrapping.Wrap;
                View.Child = label;
            }
        }
    }

    public void Dispose()
    {
        disposed = true;
        browser.Dispose();
    }
}
