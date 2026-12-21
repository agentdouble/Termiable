using System.Globalization;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Shapes;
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
    private readonly Dictionary<SessionAgentKind, UsageRingItem> usageRings = [];

    private sealed class UsageRingItem
    {
        public required SessionAgentKind Agent { get; init; }
        public required Border ButtonHost { get; init; }
        public required Ellipse TrackCircle { get; init; }
        public required Path ProgressArc { get; init; }
        public required Grid IconSlot { get; init; }
        public AgentUsageSnapshot? Latest { get; set; }
    }

    private void BuildUsageRings()
    {
        usageRings.Clear();
        foreach (var agent in SessionAgentKindExtensions.All)
        {
            var captured = agent;
            var host = new Border
            {
                Width = 36,
                Height = 36,
                CornerRadius = new CornerRadius(8),
                Background = Brushes.Transparent,
                Margin = new Thickness(0, 2, 0, 2),
                Cursor = Cursors.Hand,
                HorizontalAlignment = HorizontalAlignment.Center
            };
            host.MouseEnter += (_, _) => host.SetResourceReference(Border.BackgroundProperty, Ui.KeyHover);
            host.MouseLeave += (_, _) => host.Background = Brushes.Transparent;

            var canvas = new Grid { Width = 32, Height = 32, HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center };
            var track = new Ellipse
            {
                Width = 28,
                Height = 28,
                StrokeThickness = 2.4,
                HorizontalAlignment = HorizontalAlignment.Center,
                VerticalAlignment = VerticalAlignment.Center
            };
            track.SetResourceReference(Shape.StrokeProperty, Ui.KeyBorder);

            var arc = new Path
            {
                Width = 32,
                Height = 32,
                StrokeThickness = 2.4,
                StrokeStartLineCap = PenLineCap.Round,
                StrokeEndLineCap = PenLineCap.Round,
                HorizontalAlignment = HorizontalAlignment.Center,
                VerticalAlignment = VerticalAlignment.Center
            };

            var iconSlot = new Grid
            {
                Width = 14,
                Height = 14,
                HorizontalAlignment = HorizontalAlignment.Center,
                VerticalAlignment = VerticalAlignment.Center
            };
            iconSlot.Children.Add(Ui.AgentIcon(captured, 13.5));

            canvas.Children.Add(track);
            canvas.Children.Add(arc);
            canvas.Children.Add(iconSlot);
            host.Child = canvas;

            var ringItem = new UsageRingItem
            {
                Agent = captured,
                ButtonHost = host,
                TrackCircle = track,
                ProgressArc = arc,
                IconSlot = iconSlot
            };
            usageRings[captured] = ringItem;

            host.MouseLeftButtonUp += (_, e) =>
            {
                ShowUsagePopup(ringItem);
                e.Handled = true;
            };

            UpdateRingVisual(ringItem, null);
        }

        usageClock.Tick += (_, _) =>
        {
            if (IsVisible && WindowState != WindowState.Minimized)
                _ = RefreshUsage();
        };
    }

    private void RefreshUsageRingVisuals()
    {
        foreach (var ring in usageRings.Values)
        {
            ring.IconSlot.Children.Clear();
            ring.IconSlot.Children.Add(Ui.AgentIcon(ring.Agent, 13.5));
            UpdateRingVisual(ring, ring.Latest);
        }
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
        if (usageRings.Count == 0 || closing)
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
        if (!closing && UsageKey(UsageEnvironment()) == key && usageRings.TryGetValue(agent, out var ring))
            UpdateRingVisual(ring, snap);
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
        foreach (var (agent, ring) in usageRings)
        {
            map.TryGetValue(agent, out var snap);
            UpdateRingVisual(ring, snap);
        }
    }

    private static void UpdateRingVisual(UsageRingItem ring, AgentUsageSnapshot? snapshot)
    {
        ring.Latest = snapshot;
        var now = DateTimeOffset.UtcNow;
        var remaining = snapshot?.CurrentRemainingPercent(now)
            ?? (snapshot?.IsSuccess == true ? snapshot.RemainingPercent : (int?)null);

        if (remaining is int pct)
        {
            var clamped = Math.Clamp(pct, 0, 100);
            var lowQuota = clamped <= 10;
            ring.ProgressArc.Stroke = Ui.Brush(lowQuota ? Ui.Theme.Attention : Ui.Theme.Accent);
            ring.ProgressArc.Data = BuildCircularArcGeometry(16, 16, 12.8, clamped / 100.0);
            ring.ButtonHost.ToolTip = $"{ring.Agent.ToDisplayName()} · {clamped}% remaining";
        }
        else
        {
            ring.ProgressArc.Data = null;
            var reason = snapshot?.ErrorMessage ?? "Click to check usage";
            ring.ButtonHost.ToolTip = $"{ring.Agent.ToDisplayName()} · {reason}";
        }
    }

    private static Geometry? BuildCircularArcGeometry(double cx, double cy, double radius, double fraction)
    {
        if (fraction <= 0.002)
            return null;

        if (fraction >= 0.998)
            return new EllipseGeometry(new Point(cx, cy), radius, radius);

        var startAngleRad = -Math.PI / 2.0;
        var sweepAngleRad = fraction * 2.0 * Math.PI;
        var endAngleRad = startAngleRad + sweepAngleRad;

        var startPt = new Point(cx + radius * Math.Cos(startAngleRad), cy + radius * Math.Sin(startAngleRad));
        var endPt = new Point(cx + radius * Math.Cos(endAngleRad), cy + radius * Math.Sin(endAngleRad));

        var figure = new PathFigure
        {
            StartPoint = startPt,
            IsClosed = false,
            IsFilled = false
        };
        figure.Segments.Add(new ArcSegment(
            point: endPt,
            size: new Size(radius, radius),
            rotationAngle: 0,
            isLargeArc: fraction > 0.5,
            sweepDirection: SweepDirection.Clockwise,
            isStroked: true));

        var geo = new PathGeometry();
        geo.Figures.Add(figure);
        geo.Freeze();
        return geo;
    }

    private void ShowUsagePopup(UsageRingItem ring)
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
            PlacementTarget = ring.ButtonHost,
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
            var refreshBtn = Ui.FlatButton(loading ? "…" : "⟳ Refresh", async () =>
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
                popupContentHost.Children.Add(Ui.Label(loading ? "Reading quota…" : "Quota not loaded yet.", size: 12, muted: true));
                return;
            }

            if (!snap.IsSuccess)
            {
                var err = Ui.Label(snap.ErrorMessage ?? "Usage unavailable.", size: 12.5);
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
                        Text = string.Create(CultureInfo.InvariantCulture, $"{win.RemainingPercent}% left"),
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
                        Background = Ui.Brush(win.RemainingPercent <= 10 ? Ui.Theme.Attention : Ui.Theme.Accent)
                    };
                    Grid.SetColumn(barFill, 0);
                    barGrid.Children.Add(barFill);
                    barTrack.Child = barGrid;
                    winBlock.Children.Add(barTrack);

                    if (win.ResetsAt is { } resetAt)
                    {
                        var resetText = $"Resets {resetAt.ToLocalTime():ddd HH:mm}";
                        winBlock.Children.Add(Ui.Label(resetText, size: 11, muted: true, mono: true));
                    }

                    popupContentHost.Children.Add(winBlock);
                }
            }

            var updatedFooter = Ui.Label($"Updated {snap.UpdatedAt.ToLocalTime():HH:mm}", size: 10.5, muted: true, mono: true);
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
