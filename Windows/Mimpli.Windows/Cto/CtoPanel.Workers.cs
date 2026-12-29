using System.IO;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media.Imaging;
using Mimpli.Windows.Markdown;
using Termiable.Core.Cto;
using Termiable.Core.Execution;

namespace Mimpli.Windows.Cto;

// The strip of open workers under the header, and the dialogs it opens.
internal sealed partial class CtoPanel
{
    private readonly Dictionary<Guid, CtoWorkerCard> workerCards = [];
    private readonly StackPanel workersRow = new()
    {
        Orientation = Orientation.Horizontal,
        VerticalAlignment = VerticalAlignment.Center,
        Margin = new Thickness(12, 0, 4, 0)
    };
    private readonly Border workersStrip = new() { Height = 74, BorderThickness = new Thickness(0, 0, 0, 1) };

    private CtoWorkerActions WorkerActions => new(
        Inspect: ShowWorkerInspectorDialog,
        Resume: PromptResumeWorker,
        Stop: worker => workerManager.StopWorker(worker.Id),
        Close: worker => workerManager.CloseWorker(worker.Id),
        Remove: worker => workerManager.RemoveWorker(worker.Id),
        OpenProof: openLink);

    private uint AccentOf(CtoWorkerRecord worker) => machineColor(new ExecutionLocation(
        worker.HostKind, worker.Directory, worker.Distribution, worker.ConnectionId));

    private void BuildWorkersStrip()
    {
        workersStrip.SetResourceReference(Border.BorderBrushProperty, Ui.KeyBorder);
        var scroll = new ScrollViewer
        {
            Content = workersRow,
            Focusable = false,
            HorizontalScrollBarVisibility = ScrollBarVisibility.Hidden,
            VerticalScrollBarVisibility = ScrollBarVisibility.Disabled
        };
        scroll.PreviewMouseWheel += (_, e) =>
        {
            scroll.ScrollToHorizontalOffset(scroll.HorizontalOffset - e.Delta);
            e.Handled = true;
        };
        workersStrip.Child = scroll;
    }

    private void RenderWorkers()
    {
        var all = workerManager.Workers;
        var open = all.Where(static worker => worker.Lifecycle != CtoWorkerLifecycle.Closed).ToArray();
        var closedCount = all.Count - open.Length;

        closedWorkersButton.Visibility = closedCount > 0 ? Visibility.Visible : Visibility.Collapsed;
        closedWorkersButton.ToolTip = $"Workers terminés ({closedCount})";
        workersStrip.Visibility = open.Length > 0 ? Visibility.Visible : Visibility.Collapsed;

        foreach (var gone in workerCards.Keys.Except(open.Select(static worker => worker.Id)).ToArray())
        {
            workersRow.Children.Remove(workerCards[gone].View);
            workerCards.Remove(gone);
        }
        for (var i = 0; i < open.Length; i++)
        {
            var worker = open[i];
            if (workerCards.TryGetValue(worker.Id, out var card))
            {
                card.Update(worker, AccentOf(worker));
            }
            else
            {
                card = new CtoWorkerCard(worker, AccentOf(worker), WorkerActions);
                card.View.Margin = new Thickness(0, 0, 8, 0);
                workerCards[worker.Id] = card;
            }
            if (workersRow.Children.IndexOf(card.View) == i)
                continue;
            workersRow.Children.Remove(card.View);
            workersRow.Children.Insert(i, card.View);
        }
    }

    private void PromptResumeWorker(CtoWorkerRecord worker)
    {
        if (Ui.Ask(owner, $"Relancer {worker.Name}", "Nouvelle consigne", "Continue et vérifie le résultat.") is not { } followUp)
            return;
        try
        {
            workerManager.SendToWorker(worker.Id, followUp);
        }
        catch (Exception ex)
        {
            MessageBox.Show(owner, ex.Message, "CTO", MessageBoxButton.OK, MessageBoxImage.Warning);
        }
    }

    private void ShowClosedWorkersDialog()
    {
        var closed = workerManager.Workers
            .Where(static worker => worker.Lifecycle == CtoWorkerLifecycle.Closed)
            .Reverse()
            .ToArray();
        var panel = new StackPanel { Margin = new Thickness(16) };
        var dialog = Ui.Dialog(owner, "Workers terminés", panel, width: 520);

        var stack = new StackPanel();
        // Acting on a worker from the list replaces the list by what the action shows.
        var actions = WorkerActions;
        actions = actions with
        {
            Inspect = worker => { dialog.Close(); ShowWorkerInspectorDialog(worker); },
            Resume = worker => { dialog.Close(); PromptResumeWorker(worker); },
            Remove = worker => { dialog.Close(); workerManager.RemoveWorker(worker.Id); }
        };
        foreach (var worker in closed)
        {
            var card = new CtoWorkerCard(worker, AccentOf(worker), actions, stretch: true);
            card.View.Margin = new Thickness(0, 0, 0, 8);
            stack.Children.Add(card.View);
        }
        panel.Children.Add(new ScrollViewer
        {
            MaxHeight = 420,
            VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
            Content = stack
        });

        var footer = new StackPanel
        {
            Orientation = Orientation.Horizontal,
            HorizontalAlignment = HorizontalAlignment.Right,
            Margin = new Thickness(0, 10, 0, 0)
        };
        footer.Children.Add(Ui.DangerButton("Tout supprimer", () =>
        {
            workerManager.RemoveClosedWorkers();
            dialog.Close();
        }));
        footer.Children.Add(Ui.Button("Fermer", dialog.Close));
        panel.Children.Add(footer);
        dialog.ShowDialog();
    }

    private void ShowWorkerInspectorDialog(CtoWorkerRecord worker)
    {
        var panel = new DockPanel { Margin = new Thickness(14) };
        var dialog = Ui.Dialog(owner, $"{worker.Name} · {worker.DisplayModelLabel}", panel, width: 720);
        dialog.Height = 560;

        var meta = Ui.Label($"{worker.EffectiveDirectory}{(worker.WorktreeBranch is { Length: > 0 } b ? $" · branche {b}" : "")}", size: 11.5, muted: true, mono: true);
        meta.Margin = new Thickness(0, 0, 0, 8);
        DockPanel.SetDock(meta, Dock.Top);
        panel.Children.Add(meta);

        var footer = new StackPanel { Orientation = Orientation.Horizontal, HorizontalAlignment = HorizontalAlignment.Right, Margin = new Thickness(0, 10, 0, 0) };
        if (worker.Status != CtoWorkerStatus.Running)
            footer.Children.Add(Ui.PrimaryButton("Relancer…", () => { dialog.Close(); PromptResumeWorker(worker); }));
        footer.Children.Add(Ui.Button("Fermer", () => dialog.Close()));
        DockPanel.SetDock(footer, Dock.Bottom);
        panel.Children.Add(footer);

        var scroll = new ScrollViewer { VerticalScrollBarVisibility = ScrollBarVisibility.Auto };
        var body = new StackPanel();
        foreach (var turn in worker.Turns)
        {
            body.Children.Add(UserBubble(turn.Prompt));

            if (!string.IsNullOrWhiteSpace(turn.Response))
                body.Children.Add(new MarkdownView(turn.Response, openLink) { Margin = new Thickness(0, 0, 0, 14) });
            if (!string.IsNullOrWhiteSpace(turn.Error))
            {
                var err = Ui.Label(turn.Error, size: 12);
                err.TextWrapping = TextWrapping.Wrap;
                err.SetResourceReference(TextBlock.ForegroundProperty, Ui.KeyAttention);
                body.Children.Add(err);
            }
        }

        if (worker.Screenshots.Count > 0)
        {
            body.Children.Add(Ui.Label("Captures d’écran", size: 11.5, bold: true));
            var shotsWrap = new WrapPanel { Margin = new Thickness(0, 6, 0, 8) };
            foreach (var shot in worker.Screenshots)
            {
                if (!File.Exists(shot.Path)) continue;
                try
                {
                    var bmp = new BitmapImage();
                    bmp.BeginInit();
                    bmp.CacheOption = BitmapCacheOption.OnLoad;
                    bmp.DecodePixelWidth = 220;
                    bmp.UriSource = new Uri(shot.Path, UriKind.Absolute);
                    bmp.EndInit();
                    var img = new Image { Source = bmp, MaxWidth = 220, MaxHeight = 140, Cursor = Cursors.Hand, ToolTip = shot.Path };
                    var shotPath = shot.Path;
                    img.MouseLeftButtonUp += (_, _) => openLink(shotPath);
                    var frame = new Border { BorderThickness = new Thickness(1), CornerRadius = new CornerRadius(6), Margin = new Thickness(0, 0, 8, 8), Child = img };
                    frame.SetResourceReference(Border.BorderBrushProperty, Ui.KeyBorder);
                    shotsWrap.Children.Add(frame);
                }
                catch { }
            }
            body.Children.Add(shotsWrap);
        }

        scroll.Content = body;
        panel.Children.Add(scroll);
        dialog.ShowDialog();
    }
}
