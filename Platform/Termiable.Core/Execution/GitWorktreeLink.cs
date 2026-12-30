using System.IO;

namespace Termiable.Core.Execution;

/// <summary>
/// A worktree made by Git for Windows names its repository by a Windows path, which Git cannot follow in WSL.
/// Written relative to the worktree, the same link works on both sides.
/// </summary>
public static class GitWorktreeLink
{
    private const string Prefix = "gitdir: ";

    /// <param name="directory">The worktree, or a folder inside it.</param>
    public static void MakeRelative(string directory)
    {
        for (var folder = new DirectoryInfo(directory); folder is not null; folder = folder.Parent)
        {
            var link = Path.Combine(folder.FullName, ".git");
            if (!File.Exists(link)) continue;
            var content = File.ReadAllText(link).Trim();
            if (!content.StartsWith(Prefix, StringComparison.Ordinal)) return;
            var target = content[Prefix.Length..];
            if (!Path.IsPathFullyQualified(target)) return;
            var relative = Path.GetRelativePath(folder.FullName, target);
            // On another drive, there is no relative path between the two.
            if (Path.IsPathRooted(relative)) return;
            // Git hides this file on Windows, where a hidden file can be rewritten but not created again.
            using var stream = new FileStream(link, FileMode.Truncate, FileAccess.Write);
            using var writer = new StreamWriter(stream);
            writer.Write(Prefix + relative.Replace('\\', '/') + "\n");
            return;
        }
    }
}
