using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Shapes;
using System.Windows.Threading;
using Mimpli.Windows.Browser;
using Mimpli.Windows.Chatable;
using Mimpli.Windows.Explorer;
using Mimpli.Windows.GitDiff;
using Termiable.Core.Chatable;
using Termiable.Core.Execution;
using Termiable.Core.Workspace;

namespace Mimpli.Windows;

internal sealed partial class MainWindow
{
    private readonly Dictionary<Guid, BrowserPane> browsers = [];
    private readonly Dictionary<Guid, FileExplorerPanel> explorers = [];
    private readonly Dictionary<Guid, GitDiffPanel> gitDiffs = [];
    private readonly Dictionary<Guid, ChatablePanel> chatables = [];
    private readonly Dictionary<Guid, Button> browserLabels = [];
    private readonly Dictionary<Guid, Button> chatableLabels = [];
    private readonly Canvas parking = new() { IsHitTestVisible = false, Opacity = 0, ClipToBounds = true };
    private BrowserProfile? browserProfile;
    private const string DockFormat = "Mimpli.DockTab";
    private Point tabDragOrigin;

    private FrameworkElement BuildDock(SessionState session, DockNode node)
    {
        if (node.Split is { } split)
        {
            return BuildSplit(
                split.Vertical,
                split.Fraction,
                BuildDock(session, split.First),
                BuildDock(session, split.Second),
                ratio =>
                {
                    split.Fraction = ratio;
                    QueueSave();
                });
        }

        var group = new DockPanel { AllowDrop = true, Background = Brushes.Transparent };

        var headerBorder = new Border
        {
            BorderThickness = new Thickness(0, 0, 0, 1),
            Padding = new Thickness(4, 3, 4, 3)
        };
        headerBorder.SetResourceReference(Border.BackgroundProperty, Ui.KeySidebar);
        headerBorder.SetResourceReference(Border.BorderBrushProperty, Ui.KeyBorder);

        var header = new DockPanel();
        var add = Ui.FlatButton("+", () => { }, "Open tab");
        add.Padding = new Thickness(8, 2, 8, 2);
        add.MinHeight = 26;
        add.FontWeight = FontWeights.Bold;
        add.Click += (_, _) =>
        {
            var terminalItem = Ui.Item("Terminal", () => AddTerminalTab(session, node));
            var chatableItem = Ui.Item("Chatable", () => OpenChatable(session, node));
            var chromeItem = Ui.Item("Chrome", () => AddBrowser(session, node));
            chromeItem.IsEnabled = session.Location.Kind != HostKind.Ssh;
            var explorerItem = Ui.Item("Explorateur de fichiers", () => OpenExplorer(session, node));
            var gitDiffItem = Ui.Item("Git Diff", () => OpenGitDiff(session, node));
            Ui.Menu(add, terminalItem, chatableItem, chromeItem, explorerItem, gitDiffItem);
        };
        DockPanel.SetDock(add, Dock.Right);
        header.Children.Add(add);

        var strip = new StackPanel { Orientation = Orientation.Horizontal };
        var scroll = new ScrollViewer
        {
            Content = strip,
            HorizontalScrollBarVisibility = ScrollBarVisibility.Hidden,
            VerticalScrollBarVisibility = ScrollBarVisibility.Disabled
        };
        header.Children.Add(scroll);
        headerBorder.Child = header;

        DockPanel.SetDock(headerBorder, Dock.Top);
        group.Children.Add(headerBorder);

        foreach (var id in node.Tabs)
            strip.Children.Add(TabButton(session, node, id));

        var content = new Border
        {
            BorderThickness = new Thickness(2),
            BorderBrush = Brushes.Transparent,
            AllowDrop = true
        };
        content.SetResourceReference(Border.BackgroundProperty, Ui.KeyCanvas);
        group.Children.Add(content);

        content.DragOver += (_, e) =>
        {
            if (!UpdateDrag(session, e, out Guid _))
                return;
            content.BorderBrush = Ui.Brush(Ui.Theme.Accent);
        };
        content.DragLeave += (_, _) => content.BorderBrush = Brushes.Transparent;
        content.Drop += (_, e) =>
        {
            content.BorderBrush = Brushes.Transparent;
            if (!UpdateDrag(session, e, out var tab))
                return;
            DockLayout.Move(session, tab, node, DropZone(e.GetPosition(content), content.RenderSize), null);
            RedrawSession(session);
            QueueSave();
        };

        if (node.Selected is not Guid selected)
            return group;

        if (session.Tabs.FirstOrDefault(tab => tab.Id == selected) is { } terminalTab)
        {
            content.Child = BuildPane(session, terminalTab, terminalTab.Root);
        }
        else if (session.ChatableTabs.FirstOrDefault(tab => tab.Id == selected) is { } chatTab)
        {
            var chatPanel = Chatable(session, chatTab);
            Detach(chatPanel.View);
            content.Child = chatPanel.View;
        }
        else if (session.BrowserTabs.FirstOrDefault(tab => tab.Id == selected) is { } chromeTab)
        {
            var page = Browser(session, chromeTab);
            Detach(page.View);
            page.View.ClearValue(WidthProperty);
            page.View.ClearValue(HeightProperty);
            content.Child = page.View;
            if (page.View.IsLoaded)
            {
                _ = OpenBrowser(page);
            }
            else
            {
                RoutedEventHandler? loaded = null;
                loaded = (_, _) =>
                {
                    page.View.Loaded -= loaded;
                    _ = OpenBrowser(page);
                };
                page.View.Loaded += loaded;
            }
        }
        else if (session.Explorer.Open && session.Explorer.Id == selected)
        {
            var explorer = EnsureExplorer(session);
            Detach(explorer.View);
            content.Child = explorer.View;
        }
        else if (session.GitDiff.Open && session.GitDiff.Id == selected)
        {
            var gitDiff = EnsureGitDiff(session);
            Detach(gitDiff.View);
            content.Child = gitDiff.View;
        }

        return group;
    }

    private Button TabButton(SessionState session, DockNode node, Guid id)
    {
        var terminal = session.Tabs.FirstOrDefault(tab => tab.Id == id);
        var chatable = session.ChatableTabs.FirstOrDefault(tab => tab.Id == id);
        var chrome = session.BrowserTabs.FirstOrDefault(tab => tab.Id == id);
        var isGitDiff = session.GitDiff.Open && session.GitDiff.Id == id;

        object buttonContent;
        string tooltip;
        if (terminal is not null)
        {
            buttonContent = terminal.Name;
            tooltip = terminal.Name;
        }
        else if (chatable is not null)
        {
            buttonContent = BuildChatableTabContent(chatable);
            tooltip = $"{chatable.GetAgentKind().DisplayTitle()} · {chatable.Directory}";
        }
        else if (chrome is not null)
        {
            buttonContent = BuildBrowserTabContent(chrome);
            tooltip = chrome.Url;
        }
        else if (isGitDiff)
        {
            buttonContent = "Git Diff";
            tooltip = "Git Diff";
        }
        else
        {
            buttonContent = "File Explorer";
            tooltip = "File Explorer";
        }

        var isSelected = node.Selected == id;
        void SelectThisTab()
        {
            DockLayout.Select(session, id);
            if (terminal is not null)
                session.SelectedTab = terminal.Id;
            else if (chatable is not null)
                session.SelectedChatableTab = chatable.Id;

            RedrawSession(session);
            if (terminal is not null)
                ActivateWhenReady(Pane(session, terminal, terminal.ActivePane));
            else if (chatable is not null && chatables.TryGetValue(chatable.Id, out var cp))
                _ = Dispatcher.InvokeAsync(cp.FocusComposer, DispatcherPriority.Loaded);
            QueueSave();
        }

        // Direct close button (×) visible on active tab and on hover without shifting tab width.
        var tabRow = new DockPanel { LastChildFill = true };
        var closeBtn = new TextBlock
        {
            Text = "×",
            FontSize = 12,
            FontWeight = FontWeights.SemiBold,
            Margin = new Thickness(7, 0, 0, 0),
            VerticalAlignment = VerticalAlignment.Center,
            HorizontalAlignment = HorizontalAlignment.Center,
            Width = 14,
            TextAlignment = TextAlignment.Center,
            Opacity = isSelected ? 0.72 : 0.0,
            Cursor = Cursors.Hand,
            ToolTip = "Fermer l’onglet"
        };
        closeBtn.SetResourceReference(TextBlock.ForegroundProperty, Ui.KeyMuted);
        closeBtn.MouseEnter += (_, _) =>
        {
            closeBtn.Opacity = 1.0;
            closeBtn.SetResourceReference(TextBlock.ForegroundProperty, Ui.KeyText);
        };
        closeBtn.MouseLeave += (_, _) =>
        {
            closeBtn.Opacity = isSelected ? 0.72 : 0.0;
            closeBtn.SetResourceReference(TextBlock.ForegroundProperty, Ui.KeyMuted);
        };
        closeBtn.PreviewMouseLeftButtonDown += (_, e) =>
        {
            e.Handled = true;
            _ = CloseAnyTabAsync(session, id);
        };
        DockPanel.SetDock(closeBtn, Dock.Right);
        tabRow.Children.Add(closeBtn);

        if (buttonContent is UIElement contentEl)
        {
            tabRow.Children.Add(contentEl);
        }
        else
        {
            tabRow.Children.Add(new TextBlock
            {
                Text = buttonContent.ToString(),
                TextTrimming = TextTrimming.CharacterEllipsis,
                VerticalAlignment = VerticalAlignment.Center,
                MaxWidth = 155
            });
        }

        var button = isSelected
            ? Ui.SelectedButton(tabRow, SelectThisTab, tooltip)
            : Ui.FlatButton(tabRow, SelectThisTab, tooltip);

        button.MaxWidth = 220;
        button.MinHeight = 26;
        button.Padding = new Thickness(9, 3, 6, 3);
        button.AllowDrop = true;
        button.MouseEnter += (_, _) =>
        {
            if (!isSelected) closeBtn.Opacity = 0.72;
        };
        button.MouseLeave += (_, _) =>
        {
            if (!isSelected) closeBtn.Opacity = 0.0;
        };
        button.MouseDown += (_, e) =>
        {
            if (e.ChangedButton == MouseButton.Middle)
            {
                e.Handled = true;
                _ = CloseAnyTabAsync(session, id);
            }
        };

        button.PreviewMouseLeftButtonDown += (_, e) => tabDragOrigin = e.GetPosition(this);
        button.MouseMove += (_, e) =>
        {
            if (e.LeftButton != MouseButtonState.Pressed)
                return;
            var point = e.GetPosition(this);
            if (Math.Abs(point.X - tabDragOrigin.X) < SystemParameters.MinimumHorizontalDragDistance &&
                Math.Abs(point.Y - tabDragOrigin.Y) < SystemParameters.MinimumVerticalDragDistance)
            {
                return;
            }
            DragDrop.DoDragDrop(button, new DataObject(DockFormat, new TabDrag(session.Id, id)), DragDropEffects.Move);
        };
        button.DragOver += (_, e) => UpdateDrag(session, e, out Guid _);
        button.Drop += (_, e) =>
        {
            if (!UpdateDrag(session, e, out var moved))
                return;
            var idx = node.Tabs.IndexOf(id);
            var right = e.GetPosition(button).X >= button.ActualWidth / 2;
            int? targetIndex = idx < 0 ? null : (right ? idx + 1 : idx);
            DockLayout.Move(session, moved, node, DropEdge.Center, targetIndex);
            RedrawSession(session);
            QueueSave();
        };

        var menu = new ContextMenu();
        if (terminal is not null)
        {
            menu.Items.Add(Ui.Item("Renommer…", () =>
            {
                if (Ui.Ask(this, "Renommer l’onglet", "Nom", terminal.Name) is not { } name)
                    return;
                terminal.Name = name;
                RedrawSession(session);
                QueueSave();
            }));
        }
        else if (chatable is not null)
        {
            menu.Items.Add(Ui.Item("Renommer…", () =>
            {
                if (Ui.Ask(this, "Renommer Chatable", "Titre", chatable.GetTabTitle()) is not { } name)
                    return;
                chatable.Title = name;
                RedrawSession(session);
                RenderAgentsPanel();
                QueueSave();
            }));
        }
        menu.Items.Add(Ui.Item("Fermer", () => _ = CloseAnyTabAsync(session, id)));
        if (node.Tabs.Count > 1)
        {
            menu.Items.Add(Ui.Item("Fermer les autres", () => _ = CloseMultipleTabsAsync(session, node.Tabs.Where(t => t != id).ToArray())));
            var idxInGroup = node.Tabs.IndexOf(id);
            if (idxInGroup >= 0 && idxInGroup < node.Tabs.Count - 1)
            {
                var rightTabs = node.Tabs.Skip(idxInGroup + 1).ToArray();
                menu.Items.Add(Ui.Item("Fermer les onglets à droite", () => _ = CloseMultipleTabsAsync(session, rightTabs)));
            }
        }

        button.ContextMenu = menu;
        if (chrome is not null)
            browserLabels[chrome.Id] = button;
        if (chatable is not null)
            chatableLabels[chatable.Id] = button;
        return button;
    }

    private static StackPanel BuildChatableTabContent(ChatableTabState chatable)
    {
        var row = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
        row.Children.Add(Ui.AgentIcon(chatable.GetAgentKind().ToWireName(), 12));
        var txt = new TextBlock
        {
            Text = chatable.GetTabTitle(),
            Margin = new Thickness(5, 0, 0, 0),
            TextTrimming = TextTrimming.CharacterEllipsis,
            MaxWidth = 160,
            VerticalAlignment = VerticalAlignment.Center
        };
        row.Children.Add(txt);
        return row;
    }

    private static object BuildBrowserTabContent(BrowserTabState chrome)
    {
        if (!chrome.NeedsApproval)
            return chrome.Title;

        var row = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
        row.Children.Add(new Ellipse
        {
            Width = 7,
            Height = 7,
            Fill = Ui.Brush(Ui.Theme.Attention),
            Margin = new Thickness(0, 0, 5, 0),
            VerticalAlignment = VerticalAlignment.Center
        });
        row.Children.Add(new TextBlock
        {
            Text = chrome.Title,
            TextTrimming = TextTrimming.CharacterEllipsis,
            MaxWidth = 165
        });
        return row;
    }

    private sealed record TabDrag(Guid Session, Guid Tab);

    private static bool UpdateDrag(SessionState session, DragEventArgs e, out Guid id)
    {
        id = default;
        if (e.Data.GetData(DockFormat) is not TabDrag data || data.Session != session.Id)
            return false;
        id = data.Tab;
        e.Effects = DragDropEffects.Move;
        e.Handled = true;
        return true;
    }

    private static DropEdge DropZone(Point point, Size size)
    {
        var horizontal = point.X / Math.Max(1, size.Width);
        var vertical = point.Y / Math.Max(1, size.Height);
        var margin = Math.Min(Math.Min(horizontal, 1 - horizontal), Math.Min(vertical, 1 - vertical));
        if (margin > 0.23) return DropEdge.Center;
        if (margin == horizontal) return DropEdge.Left;
        if (margin == 1 - horizontal) return DropEdge.Right;
        return margin == vertical ? DropEdge.Top : DropEdge.Bottom;
    }

    private FileExplorerPanel EnsureExplorer(SessionState session)
    {
        if (!explorers.TryGetValue(session.Id, out var explorer))
        {
            explorer = new FileExplorerPanel(this, session, state, store, QueueSave);
            explorer.View.GotKeyboardFocus += (_, _) =>
            {
                DockLayout.Select(session, session.Explorer.Id);
                QueueSave();
            };
            explorers.Add(session.Id, explorer);
        }
        return explorer;
    }

    private GitDiffPanel EnsureGitDiff(SessionState session)
    {
        if (!gitDiffs.TryGetValue(session.Id, out var diffPanel))
        {
            diffPanel = new GitDiffPanel(this, session, state, QueueSave, location =>
            {
                OpenExplorer(session, null);
                EnsureExplorer(session).OpenLink(location);
            });
            diffPanel.View.GotKeyboardFocus += (_, _) =>
            {
                DockLayout.Select(session, session.GitDiff.Id);
                QueueSave();
            };
            gitDiffs.Add(session.Id, diffPanel);
        }
        return diffPanel;
    }

    private ChatablePanel Chatable(SessionState session, ChatableTabState model)
    {
        if (chatables.TryGetValue(model.Id, out var existing))
            return existing;

        var panel = new ChatablePanel(
            owner: this,
            session: session,
            tabState: model,
            workspace: state,
            store: chatableStore,
            queueSave: QueueSave,
            stateChanged: () =>
            {
                if (chatableLabels.TryGetValue(model.Id, out var btn))
                    btn.Content = BuildChatableTabContent(model);
                RenderAgentsPanel();
            },
            resumeInTerminal: (agent, conversationId, location) =>
                ResumeChatableInTerminal(session, agent, conversationId, location),
            openLink: url => OpenTerminalLink(session, url));

        panel.View.GotKeyboardFocus += (_, _) =>
        {
            session.SelectedChatableTab = model.Id;
            DockLayout.Select(session, model.Id);
            QueueSave();
        };

        chatables[model.Id] = panel;
        return panel;
    }

    internal ChatableTabState OpenChatable(
        SessionState session,
        DockNode? group = null,
        string? agent = null,
        string? directory = null,
        string? initialPrompt = null,
        bool splitBesideFocused = false,
        Guid? besideTabId = null)
    {
        var agentKind = ChatableAgentExtensions.ParseAgent(agent);
        var resolvedDir = string.IsNullOrWhiteSpace(directory)
            ? (panes.GetValueOrDefault(session.ActiveTab.ActivePane.Id)?.TryGetLiveDirectory() ?? session.Location.Directory)
            : directory.Trim();

        var tab = new ChatableTabState
        {
            Agent = agentKind.ToWireName(),
            Directory = resolvedDir
        };
        session.ChatableTabs.Add(tab);
        session.SelectedChatableTab = tab.Id;

        var root = DockLayout.Ensure(session);
        var anchorTabId = besideTabId ?? session.FocusedDockTab ?? session.ActiveTab.Id;
        var targetLeaf = group ?? DockLayout.FindLeaf(root, anchorTabId) ?? DockLayout.FirstLeaf(root);

        DockLayout.Add(session, tab.Id, targetLeaf, select: true);
        if (splitBesideFocused)
            DockLayout.Move(session, tab.Id, targetLeaf, DropEdge.Right, null);

        var panel = Chatable(session, tab);
        RedrawSession(session);
        RenderAgentsPanel();
        QueueSave();

        _ = Dispatcher.InvokeAsync(() =>
        {
            panel.FocusComposer();
            if (!string.IsNullOrWhiteSpace(initialPrompt))
                panel.SendExternalPrompt(initialPrompt);
        }, DispatcherPriority.Loaded);

        return tab;
    }

    private void ResumeChatableInTerminal(SessionState session, string agent, string conversationId, ExecutionLocation location)
    {
        var paneModel = new PaneState { Directory = location.Directory };
        var termTab = new TerminalTabState
        {
            Name = $"{ChatableAgentExtensions.ParseAgent(agent).DisplayTitle()} CLI",
            Root = new PaneNode { Pane = paneModel },
            SelectedPane = paneModel.Id
        };

        var root = DockLayout.Ensure(session);
        var targetGroup = DockLayout.FindLeaf(root, session.FocusedDockTab ?? session.ActiveTab.Id) ?? DockLayout.FirstLeaf(root);
        session.Tabs.Add(termTab);
        session.SelectedTab = termTab.Id;
        DockLayout.Add(session, termTab.Id, targetGroup, select: true);

        var termPane = Pane(session, termTab, paneModel);
        RedrawSession(session);
        termPane.Start();

        var cmd = ChatableAgentClient.BuildResumeTerminalCommand(agent, conversationId, location);
        _ = SendCommandWhenRunningAsync(termPane, cmd);
        QueueSave();
    }

    private static async Task SendCommandWhenRunningAsync(Mimpli.Windows.Terminal.TerminalPane pane, string command)
    {
        for (var i = 0; i < 40; i++)
        {
            if (pane.Running)
            {
                await Task.Delay(180);
                pane.Send(command + "\r");
                return;
            }
            await Task.Delay(100);
        }
    }

    internal void OpenGitDiff(SessionState session, DockNode? group = null)
    {
        session.GitDiff.Open = true;
        var root = DockLayout.Ensure(session);
        if (DockLayout.FindLeaf(root, session.GitDiff.Id) is not null)
            DockLayout.Select(session, session.GitDiff.Id);
        else
            DockLayout.Add(session, session.GitDiff.Id, group, select: true);

        RedrawSession(session);
        QueueSave();
    }

    private void ParkBrowsers(DependencyObject parent)
    {
        foreach (var page in browsers.Values)
        {
            if (!page.View.IsDescendantOf(parent))
                continue;
            Park(page);
        }
    }

    private void Park(BrowserPane page)
    {
        Detach(page.View);
        page.View.Width = 850;
        page.View.Height = 620;
        parking.Children.Add(page.View);
    }

    private BrowserPane Browser(SessionState session, BrowserTabState model)
    {
        if (browsers.TryGetValue(model.Id, out var page))
            return page;

        browserProfile ??= new BrowserProfile(store.DirectoryPath);
        page = new BrowserPane(
            model,
            browserProfile,
            async (ownerPaneId, targetUrl, restrictedOrigin) =>
            {
                var group = DockLayout.FindLeaf(DockLayout.Ensure(session), model.Id)
                            ?? DockLayout.FirstLeaf(DockLayout.Ensure(session));
                var initialUrl = !string.IsNullOrWhiteSpace(targetUrl) && BrowserPane.Allowed(targetUrl)
                    ? targetUrl
                    : "about:blank";
                var popup = new BrowserTabState
                {
                    Url = initialUrl,
                    OwnerPaneId = ownerPaneId
                };
                session.BrowserTabs.Add(popup);

                // Keep terminal keyboard focus intact when an agent-owned tab opens a popup!
                var focusBefore = Keyboard.FocusedElement;
                DockLayout.Add(session, popup.Id, group, select: ownerPaneId is null);

                var child = Browser(session, popup);
                if (!string.IsNullOrWhiteSpace(restrictedOrigin))
                    child.PinAuthorizedOrigin(restrictedOrigin, inheritBlankLock: initialUrl == "about:blank");

                Park(child);
                await child.Open(popupWindow: string.IsNullOrWhiteSpace(targetUrl));
                RedrawSession(session);
                if (ownerPaneId is not null && focusBefore is UIElement focusedEl && focusedEl.IsVisible)
                    focusedEl.Focus();
                QueueSave();
                return child;
            },
            () =>
            {
                if (browserLabels.TryGetValue(model.Id, out var label))
                {
                    label.Content = BuildBrowserTabContent(model);
                    label.ToolTip = model.Url;
                }
                RenderAgentsPanel();
                QueueSave();
            },
            () =>
            {
                DockLayout.Select(session, model.Id);
                QueueSave();
            });

        browsers[model.Id] = page;
        return page;
    }

    private static async Task OpenBrowser(BrowserPane browser)
    {
        try
        {
            await browser.Open();
        }
        catch (Exception error)
        {
            browser.Report(error.GetBaseException().Message);
        }
    }

    private void AddBrowser(SessionState session, DockNode? group)
    {
        if (session.Location.Kind == HostKind.Ssh)
            return;
        var model = new BrowserTabState { OwnerPaneId = null };
        session.BrowserTabs.Add(model);
        DockLayout.Add(session, model.Id, group, select: true);
        RedrawSession(session);
        QueueSave();
    }

    private void OpenExplorer(SessionState session, DockNode? group)
    {
        session.Explorer.Open = true;
        var root = DockLayout.Ensure(session);
        if (DockLayout.FindLeaf(root, session.Explorer.Id) is not null)
            DockLayout.Select(session, session.Explorer.Id);
        else
            DockLayout.Add(session, session.Explorer.Id, group, select: true);
        RedrawSession(session);
        QueueSave();
    }

    private bool TabHasRunningActivity(SessionState session, Guid tabId)
    {
        if (session.Tabs.FirstOrDefault(t => t.Id == tabId) is { } termTab)
        {
            return termTab.Root.Panes().Any(p =>
            {
                var live = panes.GetValueOrDefault(p.Id);
                return live is not null && (live.AgentKind.HasValue || live.Running);
            });
        }
        if (chatables.TryGetValue(tabId, out var chat))
            return chat.GetLiveAgentInfo().State == Termiable.Core.Agents.AgentProgramState.Working;
        return false;
    }

    private async Task CloseAnyTabAsync(SessionState session, Guid tabId, bool confirm = true)
    {
        if (session.Tabs.FirstOrDefault(t => t.Id == tabId) is { } termTab)
        {
            if (session.Tabs.Count <= 1)
            {
                await RemoveSession(session, confirm: confirm);
                return;
            }
            if (confirm && TabHasRunningActivity(session, tabId))
            {
                if (!Ui.Confirm(this, Title, $"Fermer l’onglet « {termTab.Name} » ? Les processus en cours seront arrêtés.", "Fermer", destructive: true))
                    return;
            }
            await CloseTab(termTab, session);
            return;
        }

        if (confirm && TabHasRunningActivity(session, tabId))
        {
            if (!Ui.Confirm(this, Title, "Un agent est encore en cours dans cet onglet. Fermer quand même ?", "Fermer", destructive: true))
                return;
        }
        CloseDockTab(session, tabId);
    }

    private async Task CloseMultipleTabsAsync(SessionState session, IReadOnlyList<Guid> tabIds)
    {
        if (tabIds.Count == 0) return;
        var activeCount = tabIds.Count(id => TabHasRunningActivity(session, id));
        if (activeCount > 0)
        {
            var msg = activeCount == 1
                ? "1 onglet contient un processus ou agent actif. Fermer ces onglets ?"
                : $"{activeCount} onglets contiennent des processus ou agents actifs. Fermer ces onglets ?";
            if (!Ui.Confirm(this, Title, msg, "Fermer", destructive: true))
                return;
        }

        foreach (var id in tabIds)
        {
            if (!state.Sessions.Contains(session)) break;
            await CloseAnyTabAsync(session, id, confirm: false);
        }
    }

    private void CloseDockTab(SessionState session, Guid id, bool redraw = true)
    {
        if (session.Explorer.Id == id)
        {
            session.Explorer.Open = false;
            if (explorers.Remove(session.Id, out var exp))
                exp.Dispose();
        }
        else if (session.GitDiff.Id == id)
        {
            session.GitDiff.Open = false;
            if (gitDiffs.Remove(session.Id, out var diff))
                diff.Dispose();
        }
        else if (session.ChatableTabs.FirstOrDefault(tab => tab.Id == id) is { } chatModel)
        {
            session.ChatableTabs.Remove(chatModel);
            if (session.SelectedChatableTab == chatModel.Id)
                session.SelectedChatableTab = session.ChatableTabs.LastOrDefault()?.Id;
            if (chatables.Remove(chatModel.Id, out var chatPanel))
            {
                Detach(chatPanel.View);
                chatPanel.Dispose(detachRemoteOnly: false);
            }
            chatableLabels.Remove(chatModel.Id);
            chatableStore.DeleteTranscript(chatModel.Id, session.Location with { Directory = chatModel.Directory });
        }
        else if (session.BrowserTabs.FirstOrDefault(tab => tab.Id == id) is { } chromeModel)
        {
            session.BrowserTabs.Remove(chromeModel);
            if (browsers.Remove(chromeModel.Id, out var page))
            {
                Detach(page.View);
                _ = DisposeBrowser(page);
            }
            browserLabels.Remove(chromeModel.Id);
        }

        DockLayout.Close(session, id);
        if (redraw)
        {
            RedrawSession(session);
            RenderAgentsPanel();
            QueueSave();
        }
    }

    private void CloseOwnedBrowserTabs(SessionState session, IReadOnlySet<Guid> closedOwnerPaneIds)
    {
        if (closedOwnerPaneIds.Count == 0)
            return;

        var owned = session.BrowserTabs
            .Where(tab => tab.OwnerPaneId is Guid ownerId && closedOwnerPaneIds.Contains(ownerId))
            .Select(static tab => tab.Id)
            .ToArray();

        foreach (var tabId in owned)
            CloseDockTab(session, tabId, redraw: false);
    }

    private void DisposeSessionTabs(SessionState session, bool detachRemoteChatableOnly)
    {
        if (explorers.Remove(session.Id, out var explorer))
            explorer.Dispose();
        if (gitDiffs.Remove(session.Id, out var gitDiff))
            gitDiff.Dispose();

        foreach (var chatTab in session.ChatableTabs)
        {
            if (chatables.Remove(chatTab.Id, out var chatPanel))
            {
                Detach(chatPanel.View);
                chatPanel.Dispose(detachRemoteOnly: detachRemoteChatableOnly);
            }
            chatableLabels.Remove(chatTab.Id);
            if (!detachRemoteChatableOnly)
                chatableStore.DeleteTranscript(chatTab.Id, session.Location with { Directory = chatTab.Directory });
        }

        foreach (var tab in session.BrowserTabs)
        {
            if (browsers.Remove(tab.Id, out var page))
            {
                Detach(page.View);
                _ = DisposeBrowser(page);
            }
            browserLabels.Remove(tab.Id);
        }
    }

    private async Task DisposeBrowser(BrowserPane page)
    {
        try
        {
            if (!closing && browserProfile is not null && browsers.Count == 0 && page.Core is { } core)
                await browserProfile.FlushSession(core.CookieManager).WaitAsync(TimeSpan.FromSeconds(2));
        }
        catch
        {
            // Ignore WebView2 teardown races.
        }
        finally
        {
            page.Dispose();
        }
    }
}
