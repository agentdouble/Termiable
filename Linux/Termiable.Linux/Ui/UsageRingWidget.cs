using System.Globalization;
using Termiable.Core.Agents;
using Termiable.Core.Identity;
using Termiable.Linux.Native;

namespace Termiable.Linux.Ui;

/// <summary>
/// Custom 32×32 Cairo circular progress ring for Codex, Claude, and AGY quota remaining % in the 48px left rail.
/// Turns Solar Attention orange at &lt;= 10% remaining and shows a detailed popover menu with windows, reset times, and Refresh.
/// </summary>
internal sealed class UsageRingWidget
{
    private readonly SessionAgentKind agent;
    private readonly Func<ThemePalette> paletteProvider;
    private readonly Action<SessionAgentKind> onRefreshRequested;
    private readonly LinuxNative.DrawCb drawCb;
    private readonly LinuxNative.MouseBtnCb mouseCb;
    private readonly LinuxNative.IntCb hoverCb;

    private AgentUsageSnapshot? snapshot;
    private bool isLoading;
    private bool hovered;

    public nint Widget { get; }

    public UsageRingWidget(
        SessionAgentKind agent,
        Func<ThemePalette> paletteProvider,
        Action<SessionAgentKind> onRefreshRequested)
    {
        this.agent = agent;
        this.paletteProvider = paletteProvider;
        this.onRefreshRequested = onRefreshRequested;

        drawCb = GtkUi.Pin<LinuxNative.DrawCb>(OnDraw);
        mouseCb = GtkUi.Pin<LinuxNative.MouseBtnCb>(OnMouseButton);
        hoverCb = GtkUi.Pin<LinuxNative.IntCb>((_, h) =>
        {
            hovered = h != 0;
            LinuxNative.tl_gtk_widget_queue_draw(Widget);
        });

        Widget = LinuxNative.tl_gtk_canvas_new(drawCb, null, 0);
        LinuxNative.tl_gtk_widget_set_size_request(Widget, 34, 34);
        LinuxNative.tl_gtk_widget_set_align(Widget, 3, 3);
        LinuxNative.tl_gtk_attach_mouse(Widget, mouseCb, null, hoverCb, 0);
        UpdateTooltip();
    }

    public void SetLoading(bool loading)
    {
        isLoading = loading;
        UpdateTooltip();
        LinuxNative.tl_gtk_widget_queue_draw(Widget);
    }

    public void Update(AgentUsageSnapshot? next)
    {
        snapshot = next;
        isLoading = false;
        UpdateTooltip();
        LinuxNative.tl_gtk_widget_queue_draw(Widget);
    }

    private void UpdateTooltip()
    {
        var name = agent.ToDisplayName();
        if (isLoading && snapshot is null)
        {
            LinuxNative.tl_gtk_widget_set_tooltip(Widget, $"{name} · Refreshing usage…");
            return;
        }
        if (snapshot is null)
        {
            LinuxNative.tl_gtk_widget_set_tooltip(Widget, $"{name} · Click to check usage");
            return;
        }
        if (!snapshot.IsSuccess)
        {
            LinuxNative.tl_gtk_widget_set_tooltip(Widget, $"{name} · {snapshot.ErrorMessage ?? "Usage unavailable"}");
            return;
        }
        var now = DateTimeOffset.UtcNow;
        var pct = snapshot.CurrentRemainingPercent(now) ?? snapshot.RemainingPercent;
        LinuxNative.tl_gtk_widget_set_tooltip(Widget, $"{name} · {pct}% remaining");
    }

    private void OnDraw(nint userData, nint cr, int width, int height)
    {
        var pal = paletteProvider();
        var cx = width * 0.5;
        var cy = height * 0.5;
        var radius = Math.Min(width, height) * 0.5 - 3.5;

        if (hovered)
            LinuxNative.tl_cairo_rounded_rect(cr, 1, 1, width - 2, height - 2, 7.0, pal.Hover, 1.0, 0, 0, 0);

        // Background track ring
        LinuxNative.tl_cairo_arc_ring(cr, cx, cy, radius, 2.4, 0, Math.PI * 2.0, pal.Border, 1.0);

        var now = DateTimeOffset.UtcNow;
        var hasValue = snapshot is { IsSuccess: true };
        var remaining = hasValue ? (snapshot!.CurrentRemainingPercent(now) ?? snapshot.RemainingPercent) : 0;

        if (hasValue && remaining > 0)
        {
            var fraction = Math.Clamp(remaining / 100.0, 0.0, 1.0);
            var start = -Math.PI * 0.5;
            var end = start + Math.PI * 2.0 * fraction;
            var ringColor = remaining <= 10
                ? pal.Attention
                : agent switch
                {
                    SessionAgentKind.Codex => 0x4ADE80u,
                    SessionAgentKind.Claude => pal.Accent,
                    SessionAgentKind.Agy => 0x60A5FAu,
                    _ => pal.Accent
                };
            LinuxNative.tl_cairo_arc_ring(cr, cx, cy, radius, 2.6, start, end, ringColor, 1.0);
        }
        else if (snapshot is { NeedsSignIn: true })
        {
            LinuxNative.tl_cairo_arc_ring(cr, cx, cy, radius, 2.0, -Math.PI * 0.5, 0, pal.Muted, 0.65);
        }
        else if (hasValue && remaining <= 0)
        {
            LinuxNative.tl_cairo_arc_ring(cr, cx, cy, radius, 2.4, 0, Math.PI * 2.0, pal.Attention, 0.9);
        }

        // Centered monogram label
        var shortLabel = agent switch
        {
            SessionAgentKind.Codex => "CX",
            SessionAgentKind.Claude => "CL",
            SessionAgentKind.Agy => "AG",
            _ => "AI"
        };
        var labelColor = hasValue && remaining <= 10 ? pal.Attention : pal.Text;
        var fontSize = 7.5;
        LinuxNative.tl_pango_measure_cell("JetBrains Mono, Monospace", fontSize, out var cw, out var ch);
        var tx = cx - (cw * shortLabel.Length) * 0.5;
        var ty = cy - (ch - 2) * 0.5;
        LinuxNative.tl_pango_draw_text(cr, "JetBrains Mono, Monospace", fontSize, tx, ty, shortLabel,
            labelColor, hasValue ? 0.95 : 0.65, bold: 1, italic: 0);
    }

    private void OnMouseButton(nint userData, int button, int nPress, double x, double y, uint state, int isRelease)
    {
        if (isRelease != 0 || (button != 1 && button != 3))
            return;

        var items = new List<(string Label, Action? Handler, bool Enabled)>
        {
            ($"{agent.ToDisplayName()} Quota", null, false),
            ("---", null, false)
        };

        if (snapshot is null)
        {
            items.Add((isLoading ? "Refreshing usage…" : "No usage snapshot yet", null, false));
        }
        else if (!snapshot.IsSuccess)
        {
            items.Add((snapshot.ErrorMessage ?? "Usage unavailable", null, false));
        }
        else
        {
            foreach (var group in snapshot.Groups)
            {
                var showGroupPrefix = snapshot.Groups.Count > 1 ||
                                      !string.Equals(group.Name, agent.ToDisplayName(), StringComparison.OrdinalIgnoreCase);
                foreach (var win in group.Windows)
                {
                    var resetSuffix = win.ResetsAt is { } r
                        ? $" · resets {FormatResetTime(r)}"
                        : "";
                    var prefix = showGroupPrefix ? $"{group.Name} · " : "";
                    items.Add(($"{prefix}{win.Label}: {win.RemainingPercent}% remaining{resetSuffix}", null, false));
                }
            }
            var ageMins = Math.Max(0, (int)(DateTimeOffset.UtcNow - snapshot.UpdatedAt).TotalMinutes);
            items.Add(("---", null, false));
            items.Add((ageMins == 0 ? "Updated just now" : $"Updated {ageMins}m ago", null, false));
        }

        items.Add(("---", null, false));
        items.Add((isLoading ? "Refreshing…" : "↻ Refresh Usage", () => onRefreshRequested(agent), !isLoading));
        GtkUi.ShowMenu(Widget, items, x, y);
    }

    private static string FormatResetTime(DateTimeOffset reset)
    {
        var local = reset.ToLocalTime();
        var span = reset - DateTimeOffset.UtcNow;
        if (span <= TimeSpan.Zero)
            return "soon";
        if (span.TotalHours < 24)
            return local.ToString("HH:mm", CultureInfo.InvariantCulture);
        return local.ToString("MMM d HH:mm", CultureInfo.InvariantCulture);
    }
}
