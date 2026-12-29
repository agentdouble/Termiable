using System.Text;
using System.Text.RegularExpressions;

namespace Termiable.Core.Voice;

/// <summary>One stretch of recognised speech, with how sure the model is.</summary>
public readonly record struct VoiceSegment(string Text, float NoSpeechProbability = 0, float Probability = 1);

/// <summary>The words around dictation. Mirrors <c>CTOVoiceVocabulary</c> and <c>clean_transcript</c> on macOS.</summary>
public static partial class VoiceText
{
    private const int MaxPromptTerms = 45;

    private static readonly string[] BaseTerms =
    [
        "Termiable", "Chatable", "CTO", "AGY", "Antigravity", "Claude", "Codex", "MCP", "Git", "worktree",
        "commit", "push", "pull request", "rebase", "merge", "SSH", "WSL", "PowerShell", "Docker", "Python",
        "TypeScript", "React", "Swift", "API", "endpoint", "frontend", "backend", "refactor", "build", "deploy",
        "staging", "prod", "dev"
    ];

    // Phrases Whisper learnt from subtitles and produces on silence or noise.
    private static readonly string[] Phantoms =
    [
        "amara.org", "sous-titrage", "sous-titres réalisés", "sous-titres par", "merci d'avoir regardé", "abonnez-vous"
    ];

    /// <summary>Hints the spelling of names the model would otherwise write by ear.</summary>
    public static string Prompt(IEnumerable<string> names) =>
        "Vocabulaire technique : " + string.Join(", ", names
            .Concat(BaseTerms)
            .Select(static term => term.Trim())
            .Where(static term => term.Length > 0)
            .Distinct(StringComparer.OrdinalIgnoreCase)
            .Take(MaxPromptTerms)) + ".";

    public static string Clean(IEnumerable<VoiceSegment> segments, string prompt)
    {
        var kept = new List<string>();
        foreach (var segment in segments)
        {
            var text = segment.Text.Trim();
            if (text.Length == 0)
                continue;
            var lowered = text.ToLowerInvariant().Replace('’', '\'');
            if (text.Length < 90 && Phantoms.Any(phantom => lowered.Contains(phantom, StringComparison.Ordinal)))
                continue;
            if (segment is { NoSpeechProbability: > 0.8f, Probability: < 0.45f })
                continue;
            if (IsPromptEcho(text, prompt))
                continue;
            kept.Add(text);
        }
        var joined = string.Join(' ', kept);
        return IsPromptEcho(joined, prompt) ? "" : joined;
    }

    /// <summary>Whisper sometimes recites its vocabulary when it hears nothing usable.</summary>
    private static bool IsPromptEcho(string text, string prompt)
    {
        var words = Words(text);
        return words.Length >= 4 &&
               $" {string.Join(' ', Words(prompt))} ".Contains($" {string.Join(' ', words)} ", StringComparison.Ordinal);
    }

    private static string[] Words(string text) =>
        WordPattern().Matches(text.Normalize(NormalizationForm.FormKC).ToLowerInvariant())
            .Select(static match => match.Value)
            .ToArray();

    /// <summary>Puts dictated words in place of the selection, with the spaces a typist would add.</summary>
    public static (string Text, int Caret) Insert(string text, int start, int length, string dictated)
    {
        start = Math.Clamp(start, 0, text.Length);
        length = Math.Clamp(length, 0, text.Length - start);
        var before = text[..start];
        var after = text[(start + length)..];
        var words = dictated.Trim();
        if (words.Length == 0)
            return (text, start);

        if (before.Length > 0 && !char.IsWhiteSpace(before[^1]) && before[^1] is not ('(' or '«' or '"' or '\'' or '’'))
            words = " " + words;
        if (after.Length > 0 && char.IsLetterOrDigit(after[0]))
            words += " ";
        return (before + words + after, start + words.Length);
    }

    [GeneratedRegex(@"\w+")]
    private static partial Regex WordPattern();
}
