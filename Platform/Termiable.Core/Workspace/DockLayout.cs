namespace Termiable.Core.Workspace;

public enum DropEdge { Left, Right, Top, Bottom, Center }

public static class DockLayout
{
    public static DockNode Ensure(SessionState session)
    {
        var valid = ValidTabs(session);
        session.Dock ??= new() { Tabs = [.. valid], Selected = valid[0] };
        var seen = new HashSet<Guid>();
        Clean(session.Dock, valid.ToHashSet(), seen);
        var leaf = FirstLeaf(session.Dock);
        foreach (var tab in valid.Where(id => !seen.Contains(id)))
            leaf.Tabs.Add(tab);
        EnsureSelection(session.Dock);
        if (session.FocusedDockTab is not Guid focused || !seen.Contains(focused) && !valid.Contains(focused))
            session.FocusedDockTab = FirstLeaf(session.Dock).Selected;
        return session.Dock;
    }

    public static IReadOnlyList<Guid> ValidTabs(SessionState session)
    {
        var list = new List<Guid>(session.Tabs.Count + session.ChatableTabs.Count + session.BrowserTabs.Count + 2);
        list.AddRange(session.Tabs.Select(t => t.Id));
        list.AddRange(session.ChatableTabs.Select(c => c.Id));
        list.AddRange(session.BrowserTabs.Select(b => b.Id));
        if (session.Explorer.Open) list.Add(session.Explorer.Id);
        if (session.GitDiff.Open) list.Add(session.GitDiff.Id);
        if (list.Count == 0)
        {
            var tab = new TerminalTabState();
            session.Tabs.Add(tab);
            list.Add(tab.Id);
        }
        return list;
    }

    public static IEnumerable<DockNode> Groups(DockNode node) =>
        node.Split is { } split ? Groups(split.First).Concat(Groups(split.Second)) : [node];

    public static void Add(SessionState session, Guid tab, DockNode? target = null, bool select = true)
    {
        var root = Ensure(session);
        var leaf = target is { Split: null } ? target :
            FindLeaf(root, session.FocusedDockTab ?? Guid.Empty) ?? FirstLeaf(root);
        if (!leaf.Tabs.Contains(tab)) leaf.Tabs.Add(tab);
        if (select)
        {
            leaf.Selected = tab;
            session.FocusedDockTab = tab;
        }
    }

    public static void Select(SessionState session, Guid tab)
    {
        var root = Ensure(session);
        if (FindLeaf(root, tab) is { } leaf)
        {
            leaf.Selected = tab;
            session.FocusedDockTab = tab;
        }
    }

    public static void Move(SessionState session, Guid tab, DockNode target, DropEdge edge, int? index)
    {
        var root = Ensure(session);
        if (target.Split is not null) target = FirstLeaf(target);
        var source = FindLeaf(root, tab);
        if (source is null) return;
        if (edge != DropEdge.Center && source == target && source.Tabs.Count <= 1) return;

        var currentIndex = source.Tabs.IndexOf(tab);
        source.Tabs.Remove(tab);
        if (source.Selected == tab) source.Selected = source.Tabs.LastOrDefault();

        if (edge == DropEdge.Center)
        {
            var insert = index is int i
                ? Math.Clamp(source == target && currentIndex < i ? i - 1 : i, 0, target.Tabs.Count)
                : target.Tabs.Count;
            target.Tabs.Insert(insert, tab);
            target.Selected = tab;
        }
        else
        {
            var created = new DockNode { Tabs = [tab], Selected = tab };
            var existing = new DockNode { Id = target.Id, Tabs = [.. target.Tabs], Selected = target.Selected };
            var first = edge is DropEdge.Left or DropEdge.Top;
            target.Id = Guid.NewGuid();
            target.Tabs.Clear();
            target.Selected = null;
            target.Split = new()
            {
                First = first ? created : existing,
                Second = first ? existing : created,
                Vertical = edge is DropEdge.Top or DropEdge.Bottom,
                Fraction = 0.5
            };
        }

        Compact(root);
        EnsureSelection(root);
        session.FocusedDockTab = tab;
    }

    public static void Close(SessionState session, Guid tab)
    {
        if (session.Dock is null) return;
        if (FindLeaf(session.Dock, tab) is { } leaf)
        {
            leaf.Tabs.Remove(tab);
            if (leaf.Selected == tab)
                leaf.Selected = leaf.Tabs.Count > 0 ? leaf.Tabs[^1] : null;
        }
        Compact(session.Dock);
        EnsureSelection(session.Dock);
        if (session.FocusedDockTab == tab)
            session.FocusedDockTab = FirstLeaf(session.Dock).Selected;
    }

    private static bool Clean(DockNode node, HashSet<Guid> valid, HashSet<Guid> seen)
    {
        if (node.Split is { } split)
        {
            var a = Clean(split.First, valid, seen);
            var b = Clean(split.Second, valid, seen);
            if (!a && !b) { node.Split = null; node.Tabs.Clear(); return false; }
            if (!a || !b)
            {
                var keep = a ? split.First : split.Second;
                node.Id = keep.Id;
                node.Tabs = keep.Tabs;
                node.Selected = keep.Selected;
                node.Split = keep.Split;
            }
            return true;
        }
        node.Tabs.RemoveAll(id => !valid.Contains(id) || !seen.Add(id));
        if (node.Selected is Guid s && !node.Tabs.Contains(s)) node.Selected = null;
        return node.Tabs.Count > 0;
    }

    private static void Compact(DockNode node)
    {
        if (node.Split is not { } split) return;
        Compact(split.First);
        Compact(split.Second);
        var aEmpty = split.First.Split is null && split.First.Tabs.Count == 0;
        var bEmpty = split.Second.Split is null && split.Second.Tabs.Count == 0;
        if (!aEmpty && !bEmpty) return;
        var keep = aEmpty ? split.Second : split.First;
        node.Id = keep.Id;
        node.Tabs = keep.Tabs;
        node.Selected = keep.Selected;
        node.Split = keep.Split;
    }

    private static void EnsureSelection(DockNode node)
    {
        if (node.Split is { } split)
        {
            EnsureSelection(split.First);
            EnsureSelection(split.Second);
            return;
        }
        if (node.Tabs.Count > 0 && (node.Selected is null || !node.Tabs.Contains(node.Selected.Value)))
            node.Selected = node.Tabs[0];
    }

    public static DockNode FirstLeaf(DockNode node) =>
        node.Split is { } split ? FirstLeaf(split.First) : node;

    public static DockNode? FindLeaf(DockNode node, Guid tab) =>
        node.Split is { } split
            ? FindLeaf(split.First, tab) ?? FindLeaf(split.Second, tab)
            : node.Tabs.Contains(tab) ? node : null;
}
