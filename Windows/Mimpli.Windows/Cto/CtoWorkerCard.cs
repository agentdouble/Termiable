using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using Termiable.Core.Chatable;
using Termiable.Core.Cto;
using Termiable.Core.Execution;

namespace Mimpli.Windows.Cto;

/// <summary>What a worker card can ask for.</summary>
internal sealed record CtoWorkerActions(
    Action<CtoWorkerRecord> Inspect,
    Action<CtoWorkerRecord> Resume,
    Action<CtoWorkerRecord> Stop,
    Action<CtoWorkerRecord> Close,
    Action<CtoWorkerRecord> Remove,
    Action<string> OpenProof);

/// <summary>
/// One worker, tinted with the colour of its machine. The card survives updates: several arrive per
/// second while a worker runs, and none may swallow a click or a hover.
/// </summary>
internal sealed class CtoWorkerCard
{
    internal const double Width = 256;
    internal const double Height = 58;

    private readonly CtoWorkerActions actions;
    private readonly Border surface;
    private readonly Border bar;
    private readonly ContentControl sign = new() { Focusable = false, VerticalAlignment = VerticalAlignment.Top };
    private readonly TextBlock name = Line(12);
    private readonly TextBlock model = Line(11);
    private readonly TextBlock activity = Line(11);
    private readonly Button proofs;
    private readonly Button stop;
    private readonly Button resume;
    private readonly Button close;

    private CtoWorkerRecord worker;
    private uint accent;
    private ActivitySign? shownSign;

    internal Button View { get; }

    internal CtoWorkerCard(CtoWorkerRecord worker, uint accent, CtoWorkerActions actions, bool stretch = false)
    {
        this.worker = worker;
        this.accent = accent;
        this.actions = actions;

        name.FontWeight = FontWeights.SemiBold;
        model.SetResourceReference(TextBlock.ForegroundProperty, Ui.KeyMuted);

        proofs = Ui.IconButton(Icons.Image, ShowProofs, "Preuves", iconSize: 13, size: 22);
        stop = Ui.IconButton(Ui.StopIcon(8), () => actions.Stop(this.worker), "Arrêter", size: 22);
        resume = Ui.IconButton(Icons.Resume, () => actions.Resume(this.worker), "Relancer…", iconSize: 13, size: 22);
        close = Ui.IconButton(Icons.Close, () => actions.Close(this.worker), "Clôturer", iconSize: 11, size: 22);

        bar = new Border
        {
            Width = 3,
            CornerRadius = new CornerRadius(1.5),
            Margin = new Thickness(3, 9, 0, 9),
            HorizontalAlignment = HorizontalAlignment.Left
        };

        var text = new StackPanel { VerticalAlignment = VerticalAlignment.Center };
        text.Children.Add(name);
        text.Children.Add(model);
        text.Children.Add(activity);

        var buttons = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
        foreach (var button in new[] { proofs, stop, resume, close })
            buttons.Children.Add(button);

        var row = new DockPanel { Margin = new Thickness(13, 0, 5, 0) };
        sign.Margin = new Thickness(0, 7, 0, 0);
        DockPanel.SetDock(sign, Dock.Left);
        DockPanel.SetDock(buttons, Dock.Right);
        row.Children.Add(sign);
        row.Children.Add(buttons);
        row.Children.Add(text);

        var layers = new Grid();
        layers.Children.Add(bar);
        layers.Children.Add(row);
        surface = new Border
        {
            Height = Height,
            CornerRadius = new CornerRadius(9),
            BorderThickness = new Thickness(1),
            Child = layers
        };
        if (!stretch)
            surface.Width = Width;

        View = new Button
        {
            Content = surface,
            Template = new ControlTemplate(typeof(Button)) { VisualTree = new FrameworkElementFactory(typeof(ContentPresenter)) },
            Cursor = Cursors.Hand,
            FocusVisualStyle = Ui.ShellStyle("FocusVisual")
        };
        View.Click += (_, e) =>
        {
            // The icon buttons inside the card raise Click too, and it bubbles up here.
            if (e.OriginalSource == View)
                actions.Inspect(this.worker);
        };
        View.MouseEnter += (_, _) => PaintSurface();
        View.MouseLeave += (_, _) => PaintSurface();
        View.ContextMenu = new ContextMenu();
        View.ContextMenuOpening += (_, e) =>
        {
            e.Handled = true;
            ShowMenu();
        };

        Update(worker, accent);
    }

    internal void Update(CtoWorkerRecord next, uint nextAccent)
    {
        worker = next;
        accent = nextAccent;

        var running = worker.Status == CtoWorkerStatus.Running;
        var failed = worker.Status == CtoWorkerStatus.Error;

        name.Text = worker.Name;
        model.Text = worker.DisplayModelLabel;
        activity.Text = worker.Status switch
        {
            CtoWorkerStatus.Running => FirstLine(worker.LiveActivity) ?? "En cours…",
            CtoWorkerStatus.Done => FirstLine(worker.LastSummary) ?? "Terminé",
            CtoWorkerStatus.Error => FirstLine(worker.LastError) ?? "Erreur",
            _ => FirstLine(worker.LastError) ?? FirstLine(worker.LastSummary) ?? "Arrêté"
        };
        activity.SetResourceReference(TextBlock.ForegroundProperty, failed ? Ui.KeyAttention : Ui.KeyMuted);

        var nextSign = worker.Status switch
        {
            CtoWorkerStatus.Running => ActivitySign.Working,
            CtoWorkerStatus.Error => ActivitySign.Waiting,
            CtoWorkerStatus.Cancelled => ActivitySign.Paused,
            _ => ActivitySign.None
        };
        if (shownSign != nextSign)
        {
            shownSign = nextSign;
            var view = Ui.SignView(nextSign, 13);
            view.HorizontalAlignment = HorizontalAlignment.Left;
            sign.Content = view;
            sign.Width = nextSign == ActivitySign.None ? 0 : 20;
        }

        static void Show(UIElement element, bool visible) =>
            element.Visibility = visible ? Visibility.Visible : Visibility.Collapsed;
        Show(proofs, worker.TestLinks.Count + worker.Screenshots.Count > 0);
        Show(stop, running);
        Show(resume, !running);
        Show(close, worker.Lifecycle == CtoWorkerLifecycle.Attention);

        var place = worker.MachineName ?? worker.Distribution ?? "Ce PC";
        View.ToolTip = string.Join("\n", new[]
        {
            $"{place} · {worker.EffectiveDirectory}",
            worker.WorktreeBranch,
            worker.LaunchNotice
        }.Where(static line => !string.IsNullOrWhiteSpace(line)));
        AutomationProperties.SetName(View, $"{worker.Name}, {activity.Text}");
        PaintSurface();
    }

    private void PaintSurface()
    {
        var hover = View?.IsMouseOver == true;
        var night = Ui.Theme.IsNight;
        surface.Background = new SolidColorBrush(Ui.MachineTint(accent, hover ? 0.15 : 0.075, hover ? 0.12 : 0.06));
        surface.BorderBrush = worker.Status == CtoWorkerStatus.Error
            ? Ui.Brush(Ui.Theme.Attention, 0.55)
            : Ui.Brush(accent, night ? (hover ? 0.62 : 0.36) : (hover ? 0.52 : 0.30));
        bar.Background = Ui.Brush(accent, night ? 0.88 : 0.9);
    }

    private void ShowMenu()
    {
        var items = new List<object> { Ui.Item("Inspecter", () => actions.Inspect(worker)) };
        if (worker.Status == CtoWorkerStatus.Running)
        {
            items.Add(Ui.Item("Arrêter", () => actions.Stop(worker)));
        }
        else
        {
            items.Add(Ui.Item("Relancer…", () => actions.Resume(worker)));
            if (worker.Lifecycle == CtoWorkerLifecycle.Attention)
                items.Add(Ui.Item("Clôturer", () => actions.Close(worker)));
            items.Add(new Separator());
            items.Add(Ui.Item("Supprimer", () => actions.Remove(worker)));
        }
        Ui.Menu(View, [.. items]);
    }

    private void ShowProofs()
    {
        var items = new List<object>();
        foreach (var link in worker.TestLinks)
            items.Add(Ui.Item(link.Title, () => actions.OpenProof(link.Target), icon: Ui.StrokeIcon(Icons.Globe, 14)));
        if (worker.TestLinks.Count > 0 && worker.Screenshots.Count > 0)
            items.Add(new Separator());
        foreach (var shot in worker.Screenshots)
            items.Add(Ui.Item(shot.DisplayTitle, () => actions.OpenProof(shot.Path), icon: Ui.StrokeIcon(Icons.Image, 14)));
        Ui.Menu(proofs, [.. items]);
    }

    private static TextBlock Line(double size) => new()
    {
        FontFamily = Ui.SansFont,
        FontSize = size,
        LineHeight = 15.5,
        LineStackingStrategy = LineStackingStrategy.BlockLineHeight,
        TextTrimming = TextTrimming.CharacterEllipsis
    };

    /// <summary>First line that says something: Markdown headings and marks are dropped.</summary>
    internal static string? FirstLine(string? text)
    {
        if (string.IsNullOrWhiteSpace(text))
            return null;
        var lines = text.Split('\n', StringSplitOptions.TrimEntries | StringSplitOptions.RemoveEmptyEntries);
        var line = lines.FirstOrDefault(static candidate => !candidate.StartsWith('#')) ?? lines[0];
        return line.TrimStart('#', '*', '-', '>', '•', ' ').Replace("**", "");
    }
}
