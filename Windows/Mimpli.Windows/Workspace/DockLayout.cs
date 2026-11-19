namespace Mimpli.Windows.Workspace;

internal enum DropEdge { Center, Left, Right, Top, Bottom }

internal static class DockLayout
{
    internal static DockNode Ensure(SessionState session)
    {
        var ids = session.Tabs.Select(tab => tab.Id).Concat(session.BrowserTabs.Select(tab => tab.Id))
            .Concat(session.Explorer.Open ? [session.Explorer.Id] : Array.Empty<Guid>()).ToArray();
        var valid = ids.ToHashSet();
        var root = session.Dock ??= new();
        var seen = new HashSet<Guid>();
        foreach (var leaf in Leaves(root).ToArray())
        {
            leaf.Tabs.RemoveAll(id => !valid.Contains(id) || !seen.Add(id));
            if (leaf.Selected is not Guid selected || !leaf.Tabs.Contains(selected))
                leaf.Selected = leaf.Tabs.Count == 0 ? null : leaf.Tabs[0];
        }
        Compact(root);
        var first = Leaves(root).First();
        foreach (var id in ids.Where(id => !seen.Contains(id)))
            first.Tabs.Add(id);
        first.Selected ??= first.Tabs[0];
        if (session.FocusedDockTab is not Guid focus || !valid.Contains(focus))
            session.FocusedDockTab = session.ActiveTab.Id;
        Select(session, session.FocusedDockTab.Value);
        return root;
    }

    internal static IEnumerable<DockNode> Leaves(DockNode root) => root.Split is { } split
        ? Leaves(split.First).Concat(Leaves(split.Second))
        : [root];

    internal static DockNode? Find(DockNode root, Guid tab) => Leaves(root).FirstOrDefault(leaf => leaf.Tabs.Contains(tab));

    internal static void Select(SessionState session, Guid tab)
    {
        if (session.Dock is not { } root || Find(root, tab) is not { } group) return;
        group.Selected = tab;
        session.FocusedDockTab = tab;
        if (session.Tabs.Any(candidate => candidate.Id == tab)) session.SelectedTab = tab;
    }

    internal static void Insert(SessionState session, DockNode? group, Guid tab)
    {
        var root = session.Dock ??= new();
        var target = group is not null && Leaves(root).Contains(group) ? group : Leaves(root).First();
        if (!target.Tabs.Contains(tab)) target.Tabs.Add(tab);
        Select(session, tab);
    }

    internal static void Move(SessionState session, Guid id, DockNode destination, DropEdge edge, Guid? before)
    {
        if (session.Dock is not { } root || Find(root, id) is not { } source || !Leaves(root).Contains(destination)) return;
        if (source == destination && edge != DropEdge.Center && source.Tabs.Count == 1) return;
        if (source == destination && before == id) return;
        source.Tabs.Remove(id);
        if (source.Selected == id) source.Selected = source.Tabs.Count == 0 ? null : source.Tabs[0];
        if (edge == DropEdge.Center || destination.Tabs.Count == 0)
        {
            var index = before is Guid sibling ? destination.Tabs.IndexOf(sibling) : -1;
            destination.Tabs.Insert(index < 0 ? destination.Tabs.Count : index, id);
            destination.Selected = id;
        }
        else
        {
            var old = new DockNode { Tabs = destination.Tabs, Selected = destination.Selected };
            var fresh = new DockNode { Tabs = [id], Selected = id };
            var leading = edge is DropEdge.Left or DropEdge.Top;
            destination.Split = new() { First = leading ? fresh : old, Second = leading ? old : fresh,
                Vertical = edge is DropEdge.Top or DropEdge.Bottom };
            destination.Tabs = [];
            destination.Selected = null;
        }
        Compact(root);
        Select(session, id);
    }

    internal static void Close(SessionState session, Guid tab)
    {
        if (session.Dock is not { } root || Find(root, tab) is not { } leaf) return;
        var position = leaf.Tabs.IndexOf(tab);
        leaf.Tabs.RemoveAt(position);
        if (leaf.Selected == tab) leaf.Selected = leaf.Tabs.Count == 0 ? null : leaf.Tabs[Math.Min(position, leaf.Tabs.Count - 1)];
        if (session.FocusedDockTab == tab) session.FocusedDockTab = leaf.Selected;
        Compact(root);
    }

    private static bool Compact(DockNode node)
    {
        if (node.Split is not { } split) return node.Tabs.Count != 0;
        var first = Compact(split.First);
        var second = Compact(split.Second);
        if (first && second) return true;
        var replacement = first ? split.First : split.Second;
        node.Tabs = replacement.Tabs;
        node.Selected = replacement.Selected;
        node.Split = replacement.Split;
        return first || second;
    }
}
