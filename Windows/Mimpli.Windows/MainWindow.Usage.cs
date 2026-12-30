using System.Globalization;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Threading;
using Termiable.Core.Agents;
using Termiable.Core.Execution;

namespace Mimpli.Windows;

internal sealed partial class MainWindow
{
    private readonly AgentUsageService usageService = new();
    private readonly DispatcherTimer usageClock = new(DispatcherPriority.Background) { Interval = TimeSpan.FromMinutes(5) };
    private readonly Dictionary<string, Dictionary<SessionAgentKind, AgentUsageSnapshot>> usageCache = new(StringComparer.Ordinal);
    private readonly HashSet<string> usagePending = new(StringComparer.Ordinal);
    private readonly Dictionary<SessionAgentKind, UsageMeter> usageMeters = [];

    private const double UsageBarWidth = 28;

    /// <summary>Rail meter: the agent name over a bar that fills up as the quota is used.</summary>
    private sealed class UsageMeter
    {
        public required SessionAgentKind Agent { get; init; }
        public required Button Host { get; init; }
        public required Border Fill { get; init; }
        public AgentUsageSnapshot? Latest { get; set; }
    }

    private void BuildUsageMeters()
    {
        usageMeters.Clear();
        foreach (var agent in SessionAgentKindExtensions.UsageProviders)
        {
            var name = new TextBlock
            {
                Text = agent.ToDisplayName().Split(' ')[0],
                FontSize = 10,
                HorizontalAlignment = HorizontalAlignment.Center
            };
            name.SetResourceReference(TextBlock.ForegroundProperty, Ui.KeyMuted);

            var fill = new Border
            {
                Height = 4,
                CornerRadius = new CornerRadius(2),
                HorizontalAlignment = HorizontalAlignment.Left
            };
            var track = new Border { Height = 4, CornerRadius = new CornerRadius(2), Opacity = 0.18 };
            track.SetResourceReference(Border.BackgroundProperty, Ui.KeyText);
            var bar = new Grid { Width = UsageBarWidth, Margin = new Thickness(0, 5, 0, 0) };
            bar.Children.Add(track);
            bar.Children.Add(fill);

            var column = new StackPanel { VerticalAlignment = VerticalAlignment.Center };
            column.Children.Add(name);
            column.Children.Add(bar);

            var meter = new UsageMeter
            {
                Agent = agent,
                Fill = fill,
                Host = new Button
                {
                    Content = new Grid { Width = 47, Height = 32, Background = Brushes.Transparent, Children = { column } },
                    Template = BareTemplate,
                    Cursor = Cursors.Hand,
                    FocusVisualStyle = Ui.ShellStyle("FocusVisual")
                }
            };
            ToolTipService.SetPlacement(meter.Host, PlacementMode.Right);
            meter.Host.Click += (_, _) => ShowUsagePopup(meter);
            usageMeters[agent] = meter;
            UpdateMeter(meter, null);
        }

        usageClock.Tick += (_, _) =>
        {
            if (IsVisible && WindowState != WindowState.Minimized)
                _ = RefreshUsage();
        };
    }

    private void RefreshUsageMeters()
    {
        foreach (var meter in usageMeters.Values)
            UpdateMeter(meter, meter.Latest);
    }

    private ExecutionLocation UsageEnvironment()
    {
        if (state.ActiveConnectionId is null && !string.IsNullOrWhiteSpace(state.ActiveDistribution))
            return new ExecutionLocation(HostKind.Wsl, "~", state.ActiveDistribution);
        if (active?.Location is { Kind: HostKind.Wsl } loc)
            return loc;
        return ExecutionLocation.Home;
    }

    private static string UsageKey(ExecutionLocation location) =>
        location.Kind == HostKind.Wsl ? "WSL:" + location.Distribution : "Windows";

    private async Task RefreshUsage(bool force = false)
    {
        if (usageMeters.Count == 0 || closing)
            return;

        var location = UsageEnvironment();
        var key = UsageKey(location);
        var now = DateTimeOffset.UtcNow;

        if (!force &&
            usageCache.TryGetValue(key, out var cachedMap) &&
            cachedMap.Values.All(snap => (now - snap.UpdatedAt) < TimeSpan.FromMinutes(5)))
        {
            ApplyUsageSnapshots(cachedMap);
            return;
        }

        if (!usagePending.Add(key))
            return;

        try
        {
            var snapshots = await QueryAllWithWslFallbackAsync(location);
            var dict = snapshots.ToDictionary(static s => s.Agent);
            usageCache[key] = dict;
            if (!closing && UsageKey(UsageEnvironment()) == key)
                ApplyUsageSnapshots(dict);
        }
        finally
        {
            usagePending.Remove(key);
        }
    }

    private async Task<AgentUsageSnapshot> RefreshSingleAgentUsageAsync(SessionAgentKind agent)
    {
        var location = UsageEnvironment();
        var key = UsageKey(location);
        var snap = await QuerySingleWithWslFallbackAsync(agent, location);
        if (!usageCache.TryGetValue(key, out var dict))
        {
            dict = new Dictionary<SessionAgentKind, AgentUsageSnapshot>();
            usageCache[key] = dict;
        }
        dict[agent] = snap;
        if (!closing && UsageKey(UsageEnvironment()) == key && usageMeters.TryGetValue(agent, out var ring))
            UpdateMeter(ring, snap);
        return snap;
    }

    private async Task<IReadOnlyList<AgentUsageSnapshot>> QueryAllWithWslFallbackAsync(ExecutionLocation location)
    {
        var primary = await usageService.QueryAllAsync(location);
        if (location.Kind != HostKind.Local)
            return primary;

        var defaultWsl = GetKnownWslDistributions().FirstOrDefault();
        if (string.IsNullOrWhiteSpace(defaultWsl))
            return primary;

        var wslLocation = new ExecutionLocation(HostKind.Wsl, "~", defaultWsl);
        var tasks = primary.Select(async snap =>
        {
            if (snap.IsSuccess || Executable.TryFind(snap.Agent.ToSlug()) is not null)
                return snap;
            var wslSnap = await usageService.QueryAsync(snap.Agent, wslLocation);
            return wslSnap.IsSuccess ? wslSnap : snap;
        });
        return await Task.WhenAll(tasks);
    }

    private async Task<AgentUsageSnapshot> QuerySingleWithWslFallbackAsync(SessionAgentKind agent, ExecutionLocation location)
    {
        var snap = await usageService.QueryAsync(agent, location);
        if (snap.IsSuccess || location.Kind != HostKind.Local || Executable.TryFind(agent.ToSlug()) is not null)
            return snap;

        var defaultWsl = GetKnownWslDistributions().FirstOrDefault();
        if (string.IsNullOrWhiteSpace(defaultWsl))
            return snap;

        var wslSnap = await usageService.QueryAsync(agent, new ExecutionLocation(HostKind.Wsl, "~", defaultWsl));
        return wslSnap.IsSuccess ? wslSnap : snap;
    }

    private void ApplyUsageSnapshots(IReadOnlyDictionary<SessionAgentKind, AgentUsageSnapshot> map)
    {
        foreach (var (agent, ring) in usageMeters)
        {
            map.TryGetValue(agent, out var snap);
            UpdateMeter(ring, snap);
        }
    }

    private static void UpdateMeter(UsageMeter meter, AgentUsageSnapshot? snapshot)
    {
        meter.Latest = snapshot;
        var remaining = snapshot?.CurrentRemainingPercent(DateTimeOffset.UtcNow)
            ?? (snapshot?.IsSuccess == true ? snapshot.RemainingPercent : (int?)null);

        var name = meter.Agent.ToDisplayName();
        if (remaining is int left)
        {
            var used = 100 - Math.Clamp(left, 0, 100);
            meter.Fill.Width = used == 0 ? 0 : Math.Max(4, UsageBarWidth * used / 100);
            meter.Fill.Background = Ui.Brush(used >= 90 ? Ui.Theme.Attention : Ui.Theme.Text);
            meter.Host.ToolTip = $"{name} · {used} % utilisés";
        }
        else
        {
            meter.Fill.Width = 0;
            meter.Host.ToolTip = snapshot?.ErrorMessage is { Length: > 0 } reason ? $"{name} · {reason}" : name;
        }
        System.Windows.Automation.AutomationProperties.SetName(meter.Host, "Quota " + meter.Host.ToolTip);
    }

    private void ShowUsagePopup(UsageMeter ring)
    {
        var popupContentHost = new StackPanel { Width = 304, Margin = new Thickness(12) };
        var cardBorder = new Border
        {
            CornerRadius = new CornerRadius(8),
            BorderThickness = new Thickness(1),
            Child = popupContentHost
        };
        cardBorder.SetResourceReference(Border.BackgroundProperty, Ui.KeyCard);
        cardBorder.SetResourceReference(Border.BorderBrushProperty, Ui.KeyBorder);

        var popup = new Popup
        {
            PlacementTarget = ring.Host,
            Placement = PlacementMode.Right,
            HorizontalOffset = 8,
            VerticalOffset = -12,
            StaysOpen = false,
            AllowsTransparency = true,
            PopupAnimation = PopupAnimation.Fade,
            Child = cardBorder
        };

        void Populate(AgentUsageSnapshot? snap, bool loading)
        {
            popupContentHost.Children.Clear();

            var header = new DockPanel { Margin = new Thickness(0, 0, 0, 10) };
            var refreshBtn = Ui.FlatButton(loading ? "…" : "Actualiser", async () =>
            {
                Populate(ring.Latest, loading: true);
                var updated = await RefreshSingleAgentUsageAsync(ring.Agent);
                Populate(updated, loading: false);
            });
            refreshBtn.IsEnabled = !loading;
            refreshBtn.Padding = new Thickness(7, 3, 7, 3);
            refreshBtn.MinHeight = 24;
            DockPanel.SetDock(refreshBtn, Dock.Right);
            header.Children.Add(refreshBtn);

            var titleRow = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
            titleRow.Children.Add(Ui.AgentIcon(ring.Agent, 15));
            var titleLbl = Ui.Label(ring.Agent.ToDisplayName(), size: 13.5, bold: true);
            titleLbl.Margin = new Thickness(7, 0, 6, 0);
            titleRow.Children.Add(titleLbl);
            var envLbl = Ui.Label(UsageEnvironment().Label(state.Connections), size: 11, muted: true, mono: true);
            titleRow.Children.Add(envLbl);
            header.Children.Add(titleRow);
            popupContentHost.Children.Add(header);

            if (snap is null)
            {
                popupContentHost.Children.Add(Ui.Label(loading ? "Lecture du quota…" : "Le quota n’a pas encore été lu.", size: 12, muted: true));
                return;
            }

            if (!snap.IsSuccess)
            {
                var err = Ui.Label(snap.ErrorMessage ?? "Le quota est indisponible.", size: 12.5);
                err.TextWrapping = TextWrapping.Wrap;
                err.SetResourceReference(TextBlock.ForegroundProperty, snap.NeedsSignIn ? Ui.KeyAccent : Ui.KeyMuted);
                popupContentHost.Children.Add(err);
                return;
            }

            foreach (var group in snap.Groups)
            {
                if (snap.Groups.Count > 1 || !string.Equals(group.Name, ring.Agent.ToDisplayName(), StringComparison.OrdinalIgnoreCase))
                {
                    var groupHeader = Ui.Label(group.Name.ToUpperInvariant(), size: 10.5, muted: true, bold: true, mono: true);
                    groupHeader.Margin = new Thickness(0, 6, 0, 4);
                    popupContentHost.Children.Add(groupHeader);
                }

                foreach (var win in group.Windows)
                {
                    var winBlock = new StackPanel { Margin = new Thickness(0, 0, 0, 8) };
                    var line = new DockPanel();
                    var pctColor = win.RemainingPercent <= 10 ? Ui.Theme.Attention : Ui.Theme.Text;
                    var pctLbl = new TextBlock
                    {
                        Text = string.Create(CultureInfo.InvariantCulture, $"{win.RemainingPercent} % restants"),
                        FontFamily = Ui.MonoFont,
                        FontSize = 12,
                        FontWeight = FontWeights.SemiBold,
                        Foreground = Ui.Brush(pctColor)
                    };
                    DockPanel.SetDock(pctLbl, Dock.Right);
                    line.Children.Add(pctLbl);
                    line.Children.Add(Ui.Label(win.Label, size: 12.5));
                    winBlock.Children.Add(line);

                    var barTrack = new Border
                    {
                        Height = 5,
                        CornerRadius = new CornerRadius(2.5),
                        Margin = new Thickness(0, 4, 0, 3),
                        ClipToBounds = true
                    };
                    barTrack.SetResourceReference(Border.BackgroundProperty, Ui.KeySelected);

                    var barGrid = new Grid();
                    barGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(Math.Max(0.01, win.RemainingPercent), GridUnitType.Star) });
                    barGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(Math.Max(0.01, 100 - win.RemainingPercent), GridUnitType.Star) });
                    var barFill = new Border
                    {
                        CornerRadius = new CornerRadius(2.5),
                        Background = Ui.Brush(win.RemainingPercent <= 10 ? Ui.Theme.Attention : Ui.Theme.Text)
                    };
                    Grid.SetColumn(barFill, 0);
                    barGrid.Children.Add(barFill);
                    barTrack.Child = barGrid;
                    winBlock.Children.Add(barTrack);

                    if (win.ResetsAt is { } resetAt)
                    {
                        var resetText = $"Réinitialisation {resetAt.ToLocalTime():ddd HH:mm}";
                        winBlock.Children.Add(Ui.Label(resetText, size: 11, muted: true, mono: true));
                    }

                    popupContentHost.Children.Add(winBlock);
                }
            }

            var updatedFooter = Ui.Label($"Lu à {snap.UpdatedAt.ToLocalTime():HH:mm}", size: 10.5, muted: true, mono: true);
            updatedFooter.Margin = new Thickness(0, 4, 0, 0);
            popupContentHost.Children.Add(updatedFooter);
        }

        Populate(ring.Latest, loading: ring.Latest is null);
        popup.IsOpen = true;

        if (ring.Latest is null)
        {
            _ = Task.Run(async () =>
            {
                var snap = await RefreshSingleAgentUsageAsync(ring.Agent);
                _ = Dispatcher.InvokeAsync(() =>
                {
                    if (popup.IsOpen)
                        Populate(snap, loading: false);
                });
            });
        }
    }
}
