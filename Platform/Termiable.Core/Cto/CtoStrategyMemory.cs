using System.IO;
using System.Text;
using System.Text.RegularExpressions;

namespace Termiable.Core.Cto;

/// <summary>Strategy note of one project as stored on disk.</summary>
public sealed record CtoStrategySnapshot(
    string Path, bool Exists, string? Updated, IReadOnlyDictionary<CtoStrategySection, string> Bodies)
{
    public string? Revision(CtoStrategySection section) =>
        Bodies.TryGetValue(section, out var body) ? CtoStrategyNote.Revision(body) : null;

    /// <summary>A shortened section carries no revision: CTO cannot replace text it has not seen in full.</summary>
    public IReadOnlyDictionary<string, object> Sections(CtoStrategySection? only, int maxChars) =>
        CtoStrategySections.All.Where(section => only is null || only == section).ToDictionary(
            static section => section.ToWireName(),
            section =>
            {
                if (!Bodies.TryGetValue(section, out var body))
                    return (object)new { content = "" };
                if (body.Length <= maxChars)
                    return new { content = body, revision = CtoStrategyNote.Revision(body) };
                // The latest entries are at the end of a dated section. Never cut a surrogate pair in two.
                var cut = section.IsDated() ? body.Length - maxChars : maxChars;
                if (char.IsLowSurrogate(body[cut])) cut += section.IsDated() ? 1 : -1;
                var kept = section.IsDated() ? "…" + body[cut..] : body[..cut] + "…";
                return new { content = kept, truncated = true, total_chars = body.Length };
            });
}

/// <summary>One line per existing note: enough for CTO to know what it can read, without its content.</summary>
public sealed record CtoStrategyIndex(IReadOnlyList<CtoStrategyIndex.Entry> Entries)
{
    public sealed record Entry(string Label, string? Updated, IReadOnlyList<CtoStrategySection> Sections);
}

/// <summary>
/// Strategic memory of the projects, one Obsidian note each:
/// <c>&lt;memory&gt;/Projects/&lt;project&gt;/Strategie CTO - &lt;project&gt;.md</c>.
/// The other notes of the vault are never written. Mirrors <c>Sources/ChatableModule/CTOStrategyMemory.swift</c>.
/// </summary>
public sealed partial class CtoStrategyMemory(string root, CtoStrategySync? sync = null, Func<DateTime>? now = null)
{
    private static readonly UTF8Encoding StrictUtf8 = new(encoderShouldEmitUTF8Identifier: false, throwOnInvalidBytes: true);
    private static readonly Lazy<CtoStrategyMemory> LazyShared = new(static () =>
    {
        var home = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
        return new CtoStrategyMemory(Path.Combine(home, ".work-environment", "memory"), new CtoStrategySync(CtoStrategySync.WorkSync(home)));
    });

    /// <summary>The vault shared between the work machines. Only the running apps use it: tests pass their own folder.</summary>
    public static CtoStrategyMemory Shared => LazyShared.Value;

    private readonly Lock gate = new();
    private int indexing;

    public CtoStrategySync? Sync => sync;

    /// <summary>The vault is never created here: a machine without it simply has no strategic memory.</summary>
    public bool IsAvailable => Directory.Exists(root);

    public CtoStrategySnapshot Read(CtoScopeTarget target)
    {
        lock (gate)
        {
            var location = Locate(target);
            return Contents(location.Path) is { } contents
                ? Snapshot(new CtoStrategyNote(contents.Text), location.Path)
                : Missing(location.Path);
        }
    }

    /// <summary>
    /// Existing notes of these projects, or <c>null</c> without a vault. A vault that does not answer quickly
    /// (network folder, slow disk) is skipped for this message rather than blocking it.
    /// </summary>
    public CtoStrategyIndex? Index(IReadOnlyList<CtoScopeTarget> targets, TimeSpan? timeout = null)
    {
        if (Interlocked.Exchange(ref indexing, 1) == 1)
            return null;
        var work = Task.Run(() =>
        {
            try
            {
                return IsAvailable
                    ? new CtoStrategyIndex([.. targets.Select(TryIndex).OfType<CtoStrategyIndex.Entry>()])
                    : null;
            }
            finally { Volatile.Write(ref indexing, 0); }
        });
        return work.Wait(timeout ?? TimeSpan.FromMilliseconds(400)) ? work.Result : null;
    }

    private CtoStrategyIndex.Entry? TryIndex(CtoScopeTarget target)
    {
        try
        {
            var note = Read(target);
            return note.Exists
                ? new CtoStrategyIndex.Entry(target.EffectiveLabel, note.Updated, [.. CtoStrategySections.All.Where(note.Bodies.ContainsKey)])
                : null;
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or InvalidOperationException)
        {
            return null;
        }
    }

    /// <summary>Appends an entry, or replaces a section that was read in its current state.</summary>
    public (CtoStrategySnapshot Note, bool Changed) Update(
        CtoScopeTarget target, CtoStrategySection section, string content, bool replace = false, string? revision = null)
    {
        (CtoStrategySnapshot Note, bool Changed)? result = null;
        lock (gate)
        {
            var location = Locate(target);
            var cleaned = CtoStrategyEntry.Clean(content);
            if (!replace && cleaned.Length == 0)
                throw new InvalidOperationException("Le contenu à ajouter est vide.");
            // Obsidian or a Git pull may write the note at the same moment: start again from the new text.
            for (var attempt = 0; attempt < 3 && result is null; attempt++)
                result = Apply(cleaned, replace, revision, section, location);
            if (result is null)
                throw new InvalidOperationException($"La fiche est en cours de modification ailleurs. Réessaie : {location.Path}");
        }
        if (result.Value.Changed) sync?.Schedule();
        return result.Value;
    }

    private (CtoStrategySnapshot, bool)? Apply(
        string content, bool replace, string? revision, CtoStrategySection section, Location location)
    {
        var day = (now?.Invoke() ?? DateTime.Now).ToString("yyyy-MM-dd", System.Globalization.CultureInfo.InvariantCulture);
        var original = Contents(location.Path);
        CtoStrategyNote Load() => original is { } contents
            ? new CtoStrategyNote(contents.Text)
            : CtoStrategyNote.Create(location.Project, location.GeneralNote, day);
        var before = Load();
        var note = Load();
        var oldBody = before.Body(section);
        var newBody = content;
        if (replace)
        {
            var name = section.ToWireName();
            if (oldBody.Length > 0 && revision is null)
                throw new InvalidOperationException($"La section `{name}` contient déjà du texte. Lis-la avec `cto_memory_read`, puis passe sa `revision` pour la remplacer. Rien n’a été écrit.");
            if (oldBody.Length > 0 && revision != CtoStrategyNote.Revision(oldBody))
                throw new InvalidOperationException($"La section `{name}` a changé depuis ta lecture. Relis-la avec `cto_memory_read` et réapplique ta modification. Rien n’a été écrit.");
            if (oldBody == content)
                return (original is null ? Missing(location.Path) : Snapshot(before, location.Path), false);
            note.Replace(section, content);
        }
        else
        {
            newBody = CtoStrategyEntry.Format(content, section, day);
            // The same event may be reported twice.
            if ($"\n{oldBody}\n".Contains($"\n{newBody}\n", StringComparison.Ordinal))
                return (Snapshot(before, location.Path), false);
            note.Append(newBody, section);
        }
        note.SetUpdated(day);

        // Nothing is written unless the result reads back as intended, with every other section intact.
        var written = new CtoStrategyNote(note.Text);
        var body = written.Body(section);
        var isExpected = replace
            ? body == newBody
            : body.Contains(newBody, StringComparison.Ordinal) && body.Length >= oldBody.Length + newBody.Length;
        if (!isExpected || CtoStrategySections.All.Any(other => other != section && written.Body(other) != before.Body(other)))
            throw new InvalidOperationException($"La structure de la fiche ne permet pas une modification sûre (bloc de code non fermé ?). Rien n’a été écrit : {location.Path}");

        return Store(note.Text, location.Path, original?.Data) ? (Snapshot(written, location.Path), true) : null;
    }

    /// <summary>False when the file is no longer the one that was read.</summary>
    private static bool Store(string text, string path, byte[]? original)
    {
        var data = StrictUtf8.GetBytes(text);
        if (original is null)
        {
            Directory.CreateDirectory(Path.GetDirectoryName(path)!);
            try
            {
                using var created = new FileStream(path, FileMode.CreateNew, FileAccess.Write);
                created.Write(data);
                return true;
            }
            catch (IOException) when (File.Exists(path)) { return false; }
        }
        var file = File.ResolveLinkTarget(path, returnFinalTarget: true)?.FullName ?? path;
        if (!File.ReadAllBytes(file).AsSpan().SequenceEqual(original))
            return false;
        // Hidden from Obsidian while it is written.
        var temporary = Path.Combine(Path.GetDirectoryName(file)!, $".{Path.GetFileName(file)}.{Guid.NewGuid():N}.tmp");
        try
        {
            File.WriteAllBytes(temporary, data);
            if (!OperatingSystem.IsWindows())
                File.SetUnixFileMode(temporary, File.GetUnixFileMode(file));
            File.Move(temporary, file, overwrite: true);
        }
        finally { File.Delete(temporary); }
        return true;
    }

    private sealed record Location(string Path, string Project, string? GeneralNote);

    private Location Locate(CtoScopeTarget target)
    {
        if (!IsAvailable)
            throw new InvalidOperationException("La mémoire Obsidian partagée est introuvable sur cette machine (~/.work-environment/memory).");
        var projects = Path.Combine(root, "Projects");
        string[] names = [NameWithoutMachine(target), target.FolderName];
        var folders = Directory.Exists(projects)
            ? new DirectoryInfo(projects).GetDirectories().Select(static folder => folder.Name)
                .Where(static name => !name.StartsWith('.')).ToArray()
            : [];
        var folder = Match(names, folders) ?? names.Select(FolderNameFor).FirstOrDefault(static name => name is not null)
            ?? throw new InvalidOperationException("Le nom de ce projet ne permet pas de créer un dossier dans la mémoire.");
        var directory = Path.Combine(projects, folder);
        return new Location(Path.Combine(directory, $"Strategie CTO - {folder}.md"), folder,
            File.Exists(Path.Combine(directory, folder + ".md")) ? $"Projects/{folder}/{folder}" : null);
    }

    private static string NameWithoutMachine(CtoScopeTarget target)
    {
        var label = target.EffectiveLabel;
        foreach (var machine in new[] { target.MachineName, target.Distribution })
            if (!string.IsNullOrWhiteSpace(machine) && label.StartsWith(machine + ":", StringComparison.Ordinal))
                return label[(machine.Length + 1)..];
        return label;
    }

    /// <summary>Reuses the project's folder even when its case or separators differ. An ambiguous match is not a match.</summary>
    internal static string? Match(IReadOnlyList<string> names, IReadOnlyList<string> folders)
    {
        static string Loose(string name) => string.Concat(CtoStrategySections.Fold(name).Where(static c => c is not (' ' or '-' or '_' or '.')));
        Func<string, string>[] keys = [static name => name, static name => name.ToLowerInvariant(), Loose];
        foreach (var key in keys)
            foreach (var name in names.Where(name => key(name).Length > 0))
                if (folders.Where(folder => key(folder) == key(name)).ToArray() is [var only])
                    return only;
        return null;
    }

    /// <summary>Name usable on every system and inside an Obsidian link.</summary>
    internal static string? FolderNameFor(string name)
    {
        var cleaned = ForbiddenRegex().Replace(name, "-").Trim(' ', '.', '-', '~');
        if (cleaned.Length > 80)
            cleaned = cleaned[..(char.IsLowSurrogate(cleaned[80]) ? 79 : 80)].TrimEnd(' ', '.');
        return cleaned.Length == 0 ? null : cleaned;
    }

    [GeneratedRegex(@"[/\\:*?""<>|#^\[\]\p{Cc}]")]
    private static partial Regex ForbiddenRegex();

    private static (byte[] Data, string Text)? Contents(string path)
    {
        if (!File.Exists(path)) return null;
        var data = File.ReadAllBytes(path);
        try { return (data, StrictUtf8.GetString(data)); }
        catch (DecoderFallbackException)
        {
            throw new InvalidOperationException($"La fiche stratégique n’est pas lisible en UTF-8 et n’a pas été modifiée : {path}");
        }
    }

    private static CtoStrategySnapshot Missing(string path) => new(path, false, null, new Dictionary<CtoStrategySection, string>());

    private static CtoStrategySnapshot Snapshot(CtoStrategyNote note, string path) => new(path, true, note.Updated,
        CtoStrategySections.All.Select(section => (section, body: note.Body(section)))
            .Where(static entry => entry.body.Length > 0).ToDictionary(static entry => entry.section, static entry => entry.body));
}
