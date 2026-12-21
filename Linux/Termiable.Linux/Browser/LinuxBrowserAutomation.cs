using System.Text;
using System.Text.Json;
using Termiable.Core.Control;
using Termiable.Linux.Native;
using Termiable.Linux.Ui;

namespace Termiable.Linux.Browser;

internal static class LinuxBrowserAutomation
{
    private static readonly Lazy<string> PageScript = new(() => ToolSchemas.LoadBrowserScript("page.js"));
    private static readonly Lazy<string> CursorScript = new(() => ToolSchemas.LoadBrowserScript("cursor.js"));
    private sealed class DialogInterruptedException : Exception { }

    public static string? ExtractOrigin(string? address)
    {
        if (string.IsNullOrWhiteSpace(address) ||
            !Uri.TryCreate(address, UriKind.Absolute, out var uri) ||
            uri.Scheme is not ("http" or "https") ||
            string.IsNullOrEmpty(uri.Host))
        {
            return null;
        }

        var host = uri.Host.Contains(':') && !uri.Host.StartsWith('[') ? $"[{uri.Host}]" : uri.Host;
        var defaultPort = (uri.Scheme == "https" && uri.Port == 443) || (uri.Scheme == "http" && uri.Port == 80) || uri.IsDefaultPort;
        var portPart = defaultPort ? "" : $":{uri.Port}";
        return $"{uri.Scheme.ToLowerInvariant()}://{host.ToLowerInvariant()}{portPart}";
    }

    public static async Task<object> LoginWithBrokerAsync(
        LinuxBrowserPane pane,
        Guid ownerPaneId,
        string account,
        Action authorize,
        CancellationToken cancellation)
    {
        if (!PasswordBrokerClient.IsAvailable())
            throw new InvalidOperationException("Connecte Password for Agents avec la clé du navigateur Termiable.");

        await pane.Operations.WaitAsync(cancellation);
        try
        {
            authorize();
            await pane.EnsureOpenAsync().WaitAsync(cancellation);
            authorize();

            var loginResponse = await PasswordBrokerClient.SendAsync("login", new
            {
                owner = ownerPaneId.ToString("D"),
                tab = pane.Model.Id.ToString("D"),
                url = pane.Model.Url,
                account
            }, cancellation);

            var script = loginResponse.TryGetProperty("script", out var scEl) && scEl.ValueKind == JsonValueKind.String
                ? scEl.GetString()
                : null;
            var origin = loginResponse.TryGetProperty("origin", out var orEl) && orEl.ValueKind == JsonValueKind.String
                ? orEl.GetString()
                : null;
            var revision = loginResponse.TryGetProperty("revision", out var rvEl) && rvEl.ValueKind == JsonValueKind.String
                ? rvEl.GetString()
                : null;

            if (string.IsNullOrEmpty(script) || string.IsNullOrEmpty(origin) || string.IsNullOrEmpty(revision))
                throw new InvalidOperationException("Connexion native indisponible.");

            await PasswordBrokerClient.SendAsync("check", new
            {
                owner = ownerPaneId.ToString("D"),
                tab = pane.Model.Id.ToString("D"),
                url = pane.Model.Url,
                revision
            }, cancellation);

            await GtkUi.InvokeAsync(() => pane.LockToOrigin(origin));

            try
            {
                void Recheck()
                {
                    cancellation.ThrowIfCancellationRequested();
                    authorize();
                }

                var evalResult = await EvalJs(pane, script, "MimpliPFA", mayNavigate: true, Recheck, cancellation);
                var submitted = evalResult.ValueKind == JsonValueKind.String &&
                                string.Equals(evalResult.GetString(), "credentials_submitted", StringComparison.Ordinal);
                if (!submitted)
                    throw new InvalidOperationException("Ce formulaire nécessite une connexion manuelle dans Termiable.");

                authorize();
                await PasswordBrokerClient.SendAsync("check", new
                {
                    owner = ownerPaneId.ToString("D"),
                    tab = pane.Model.Id.ToString("D"),
                    url = pane.Model.Url,
                    revision
                }, cancellation);

                return TextResult(new
                {
                    status = "credentials_submitted",
                    note = "Formulaire envoyé. Relis la page pour vérifier la connexion."
                });
            }
            catch (InvalidOperationException ex) when (ex.Message.StartsWith("Ce formulaire", StringComparison.Ordinal))
            {
                throw;
            }
            catch
            {
                // Never forward raw JS error text when evaluating a credential script.
                throw new InvalidOperationException("Connexion non confirmée. Vérifie le site dans Termiable et réessaie.");
            }
        }
        finally
        {
            pane.Operations.Release();
        }
    }

    public static async Task<object> ActAsync(
        LinuxBrowserPane pane,
        string tool,
        JsonElement args,
        Action authorize,
        CancellationToken cancellation)
    {
        await pane.Operations.WaitAsync(cancellation);
        try
        {
            authorize();
            await pane.EnsureOpenAsync().WaitAsync(cancellation);
            authorize();

            if (tool != "browser_dialog" && pane.PendingDialog is not null)
                return PendingDialogResult(pane);

            var revision = pane.NavigationRevision;
            void Recheck()
            {
                cancellation.ThrowIfCancellationRequested();
                authorize();
                if (revision != pane.NavigationRevision)
                    throw new InvalidOperationException("The page changed. Read it again before interacting.");
            }

            switch (tool)
            {
                case "browser_dialog":
                    var accept = args.GetProperty("accept").GetBoolean();
                    await GtkUi.InvokeAsync(() => pane.RespondDialog(accept, null));
                    return TextResult(new { handled = true });

                case "browser_navigate":
                {
                    var url = args.GetProperty("url").GetString()!;
                    await pane.NavigateAsync(url).WaitAsync(cancellation);
                    authorize();
                    if (pane.PendingBlockedOrigin is { } blockedOrigin)
                    {
                        return TextResult(new
                        {
                            status = "navigation_approval_required",
                            destination_origin = blockedOrigin,
                            message = "Cross-origin navigation paused for user approval in Termiable."
                        });
                    }
                    return TextResult(new { url });
                }

                case "browser_screenshot":
                {
                    var png = await CapturePngAsync(pane, cancellation);
                    return new
                    {
                        content = new[]
                        {
                            new
                            {
                                type = "image",
                                mimeType = "image/png",
                                data = Convert.ToBase64String(png)
                            }
                        }
                    };
                }

                case "browser_key":
                {
                    var key = args.GetProperty("key").GetString()!;
                    var keyJson = JsonSerializer.Serialize(key);
                    var keyBody = $$"""
                        const k = {{keyJson}};
                        const el = document.activeElement || document.body || document.documentElement;
                        const opts = { key: k, code: k, bubbles: true, cancelable: true };
                        el.dispatchEvent(new KeyboardEvent('keydown', opts));
                        if (k === 'Enter' && el.form && typeof el.form.requestSubmit === 'function') {
                            el.form.requestSubmit();
                        } else if (k === 'Enter' && typeof el.click === 'function' && (el.tagName === 'BUTTON' || el.tagName === 'A')) {
                            el.click();
                        } else if (k === 'Backspace' && (el.tagName === 'INPUT' || el.tagName === 'TEXTAREA') && !el.readOnly && !el.disabled) {
                            el.value = String(el.value || '').slice(0, -1);
                            el.dispatchEvent(new Event('input', { bubbles: true }));
                        }
                        el.dispatchEvent(new KeyboardEvent('keyup', opts));
                        return { pressed: k };
                        """;
                    await CallAsyncJs(pane, keyBody, "Mimpli", mayNavigate: true, Recheck, cancellation);
                    return TextResult(new { pressed = key });
                }
            }

            // Ensure page.js is active inside persistent WebKitUserScript isolated world "Mimpli"
            var ensurePrefix = PageScript.Value + ";\n";

            switch (tool)
            {
                case "browser_read":
                {
                    var result = await EvalJs(pane, ensurePrefix + "__termishPage.read()", "Mimpli", mayNavigate: false, Recheck, cancellation);
                    return TextResult(result);
                }

                case "browser_fill":
                {
                    var reference = args.GetProperty("ref").GetString();
                    var value = args.GetProperty("value").GetString();
                    var fillArgs = JsonSerializer.Serialize(new[] { reference, value, null });
                    var result = await EvalJs(pane, $"__termishPage.fill(...{fillArgs})", "Mimpli", mayNavigate: false, Recheck, cancellation);
                    return TextResult(result);
                }

                case "browser_click":
                {
                    var reference = args.GetProperty("ref").GetString()!;
                    var refJson = JsonSerializer.Serialize(reference);
                    var point = await CallAsyncJs(pane, $"return await __termishPage.point({refJson}, null);", "Mimpli",
                        mayNavigate: false, Recheck, cancellation);
                    var x = point.GetProperty("x").GetDouble();
                    var y = point.GetProperty("y").GetDouble();

                    try
                    {
                        await EvalJs(pane, CursorScript.Value, "Mimpli", mayNavigate: false, Recheck, cancellation);
                        var coords = JsonSerializer.Serialize(new[] { x, y });
                        await EvalJs(pane, $"__mimpliAgentPointer.show(...{coords})", "Mimpli", mayNavigate: false, Recheck, cancellation);
                    }
                    catch
                    {
                        Recheck();
                    }

                    // Dispatch synthetic mouse + click sequence on target element in isolated world
                    var clickBody = $$"""
                        const el = __termishPage.element({{refJson}});
                        const x = {{x.ToString(System.Globalization.CultureInfo.InvariantCulture)}};
                        const y = {{y.ToString(System.Globalization.CultureInfo.InvariantCulture)}};
                        const init = { bubbles: true, cancelable: true, clientX: x, clientY: y, button: 0, buttons: 1 };
                        el.dispatchEvent(new PointerEvent('pointermove', init));
                        el.dispatchEvent(new MouseEvent('mousemove', init));
                        el.dispatchEvent(new PointerEvent('pointerdown', init));
                        el.dispatchEvent(new MouseEvent('mousedown', init));
                        if (typeof el.focus === 'function') el.focus({ preventScroll: true });
                        el.dispatchEvent(new PointerEvent('pointerup', { ...init, buttons: 0 }));
                        el.dispatchEvent(new MouseEvent('mouseup', { ...init, buttons: 0 }));
                        el.click();
                        return { clicked: {{refJson}} };
                        """;
                    await CallAsyncJs(pane, clickBody, "Mimpli", mayNavigate: true, Recheck, cancellation);
                    return TextResult(new { clicked = reference });
                }

                case "browser_scroll":
                {
                    var direction = args.GetProperty("direction").GetString()!;
                    var vector = direction switch
                    {
                        "left" => "[-600, 0]",
                        "right" => "[600, 0]",
                        "up" => "[0, -600]",
                        _ => "[0, 600]"
                    };
                    await EvalJs(pane, $"window.scrollBy(...{vector}); true;", "Mimpli", mayNavigate: false, Recheck, cancellation);
                    return TextResult(new { scrolled = direction });
                }

                default:
                    throw new InvalidOperationException($"Unknown browser operation: {tool}");
            }
        }
        catch (DialogInterruptedException)
        {
            authorize();
            return PendingDialogResult(pane);
        }
        finally
        {
            pane.Operations.Release();
        }
    }

    private static async Task<JsonElement> EvalJs(
        LinuxBrowserPane pane,
        string script,
        string? worldName,
        bool mayNavigate,
        Action recheck,
        CancellationToken cancellation)
    {
        return await RunWebJs(pane, isAsyncBody: false, script, worldName, mayNavigate, recheck, cancellation);
    }

    private static async Task<JsonElement> CallAsyncJs(
        LinuxBrowserPane pane,
        string body,
        string? worldName,
        bool mayNavigate,
        Action recheck,
        CancellationToken cancellation)
    {
        return await RunWebJs(pane, isAsyncBody: true, body, worldName, mayNavigate, recheck, cancellation);
    }

    private static async Task<JsonElement> RunWebJs(
        LinuxBrowserPane pane,
        bool isAsyncBody,
        string code,
        string? worldName,
        bool mayNavigate,
        Action recheck,
        CancellationToken cancellation)
    {
        recheck();
        if (pane.PendingDialog is not null)
            throw new DialogInterruptedException();

        var jsTcs = new TaskCompletionSource<string>(TaskCreationOptions.RunContinuationsAsynchronously);
        var dlgTcs = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        void OnDialog() => dlgTcs.TrySetResult();
        pane.DialogOpened += OnDialog;

        var cb = CreateJsResultCallback(jsTcs);

        try
        {
            await GtkUi.InvokeAsync(() =>
            {
                if (isAsyncBody)
                    LinuxNative.tl_web_call_async_js(pane.WebView, code, worldName, cb, 0);
                else
                    LinuxNative.tl_web_eval_js(pane.WebView, code, worldName, cb, 0);
            });

            var finished = await Task.WhenAny(jsTcs.Task, dlgTcs.Task).WaitAsync(cancellation);
            if (finished == dlgTcs.Task)
            {
                _ = jsTcs.Task.ContinueWith(t => _ = t.Exception, TaskScheduler.Default);
                throw new DialogInterruptedException();
            }

            var rawJson = await jsTcs.Task;
            if (!mayNavigate) recheck();
            return JsonSerializer.Deserialize<JsonElement>(rawJson);
        }
        finally
        {
            pane.DialogOpened -= OnDialog;
        }
    }

    private static async Task<byte[]> CapturePngAsync(LinuxBrowserPane pane, CancellationToken cancellation)
    {
        var tcs = new TaskCompletionSource<byte[]>(TaskCreationOptions.RunContinuationsAsynchronously);
        var cb = CreatePngSnapshotCallback(tcs);

        await GtkUi.InvokeAsync(() => LinuxNative.tl_web_screenshot_png(pane.WebView, cb, 0));
        return await tcs.Task.WaitAsync(cancellation);
    }

    private static unsafe LinuxNative.BytesCb CreateJsResultCallback(TaskCompletionSource<string> jsTcs) =>
        GtkUi.Pin<LinuxNative.BytesCb>((_, bytes, len, errPtr) =>
        {
            if (errPtr != 0)
            {
                jsTcs.TrySetException(new InvalidOperationException(LinuxNative.PtrToUtf8(errPtr)));
                return;
            }
            var json = len > 0 ? Encoding.UTF8.GetString(bytes, len) : "null";
            jsTcs.TrySetResult(json);
        });

    private static unsafe LinuxNative.BytesCb CreatePngSnapshotCallback(TaskCompletionSource<byte[]> tcs) =>
        GtkUi.Pin<LinuxNative.BytesCb>((_, bytes, len, errPtr) =>
        {
            if (errPtr != 0 || bytes == null || len <= 0)
            {
                tcs.TrySetException(new InvalidOperationException(
                    errPtr != 0 ? LinuxNative.PtrToUtf8(errPtr) : "Empty WebKit PNG snapshot"));
                return;
            }
            tcs.TrySetResult(new ReadOnlySpan<byte>(bytes, len).ToArray());
        });

    private static object PendingDialogResult(LinuxBrowserPane pane) =>
        TextResult(new
        {
            dialog = pane.PendingDialog,
            next = "Use browser_dialog to accept or dismiss this dialog."
        });

    public static object TextResult(object value) => new
    {
        content = new[]
        {
            new
            {
                type = "text",
                text = JsonSerializer.Serialize(value, ControlWire.Json)
            }
        }
    };
}
