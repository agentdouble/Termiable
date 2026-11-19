using System.Windows;
using System.Windows.Controls;
using System.Windows.Threading;
using Mimpli.Windows.Workspace;

namespace Mimpli.Windows;

internal sealed partial class MainWindow
{
    private readonly DispatcherTimer usageClock = new(DispatcherPriority.Background) { Interval = TimeSpan.FromMinutes(5) };
    private readonly Dictionary<string, (AgentUsageResult Codex, AgentUsageResult Claude, DateTimeOffset Captured)> usageCache = [];
    private readonly HashSet<string> usagePending = [];
    private Button? codexUsage;
    private Button? claudeUsage;

    private FrameworkElement BuildUsage()
    {
        var row = new StackPanel { Orientation = Orientation.Horizontal };
        codexUsage = UsageButton("Codex", true);
        claudeUsage = UsageButton("Claude", false);
        row.Children.Add(codexUsage);
        row.Children.Add(claudeUsage);
        usageClock.Tick += (_, _) =>
        {
            if (IsVisible && WindowState != WindowState.Minimized && !state.Preferences.HideSidebar)
                _ = RefreshUsage();
        };
        return row;
    }

    private Button UsageButton(string label, bool codex)
    {
        var button = Ui.Button(label, () => _ = RefreshUsage(force: true), $"Refresh {label} usage");
        button.MinWidth = 98;
        button.ContextMenu = new ContextMenu();
        button.ContextMenu.Items.Add(Ui.Item("Usage details", () => ShowUsage(codex)));
        return button;
    }

    private void ShowUsage(bool codex)
    {
        var environment = UsageEnvironment();
        var cached = usageCache.GetValueOrDefault(UsageKey(environment));
        var result = codex ? cached.Codex : cached.Claude;
        var provider = codex ? "Codex" : "Claude";
        MessageBox.Show(this, DescribeUsage(result), $"{provider} · {environment.Label(state.Connections)}");
    }

    private ExecutionLocation UsageEnvironment() => active?.Location is { Kind: HostKind.Wsl } location ? location : ExecutionLocation.Home;
    private static string UsageKey(ExecutionLocation location) => location.Kind == HostKind.Wsl ? "WSL:" + location.Distribution : "Windows";

    private async Task RefreshUsage(bool force = false)
    {
        if (codexUsage is null || claudeUsage is null || closing) return;
        var location = UsageEnvironment();
        var key = UsageKey(location);
        if (usageCache.TryGetValue(key, out var known) && !force && DateTimeOffset.UtcNow - known.Captured < TimeSpan.FromMinutes(5))
        {
            ApplyUsage(known.Codex, known.Claude);
            return;
        }
        if (!usagePending.Add(key)) return;
        ApplyUsage(null, null);
        try
        {
            var codex = AgentUsage.Codex(location);
            var claude = AgentUsage.Claude(location);
            await Task.WhenAll(codex, claude);
            var result = (Codex: await codex, Claude: await claude, Captured: DateTimeOffset.UtcNow);
            usageCache[key] = result;
            if (!closing && UsageKey(UsageEnvironment()) == key) ApplyUsage(result.Codex, result.Claude);
        }
        finally { usagePending.Remove(key); }
    }

    private void ApplyUsage(AgentUsageResult? codex, AgentUsageResult? claude)
    {
        UpdateUsage(codexUsage!, "Codex", codex);
        UpdateUsage(claudeUsage!, "Claude", claude);
    }

    private static void UpdateUsage(Button button, string label, AgentUsageResult? result)
    {
        var limits = Current(result).ToArray();
        button.Content = limits.Length == 0 ? label : $"{label} {limits.Min(limit => limit.Remaining)}%";
        button.ToolTip = DescribeUsage(result);
    }

    private static IEnumerable<UsageLimit> Current(AgentUsageResult? result) =>
        result?.Limits.Where(limit => !limit.Reset.HasValue || limit.Reset > DateTimeOffset.UtcNow) ?? [];

    private static string DescribeUsage(AgentUsageResult? result)
    {
        var limits = Current(result).ToArray();
        return limits.Length == 0 ? result?.Message ?? "Usage unavailable." : string.Join("\n", limits.Select(limit =>
            $"{limit.Label} · {limit.Remaining}% remaining" + (limit.Reset is { } reset ? $" · {reset.ToLocalTime():g}" : "")));
    }
}
