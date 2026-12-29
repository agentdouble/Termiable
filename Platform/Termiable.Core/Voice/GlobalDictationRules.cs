using System.Text.Json.Serialization;

namespace Termiable.Core.Voice;

public enum DictationPhase { Idle, Starting, Recording, Transcribing, Downloading }

public enum GlobalDictationMode
{
    /// <summary>One press starts, the next one sends.</summary>
    Toggle,
    /// <summary>Speaks while the shortcut is held, sends when it is released.</summary>
    Hold
}

/// <summary>Dictation to CTO from any application, as saved with the other preferences.</summary>
public sealed class GlobalDictationPreferences
{
    public bool Enabled { get; set; } = true;
    public string Shortcut { get; set; } = GlobalShortcut.Default.ToString();
    public GlobalDictationMode Mode { get; set; }

    [JsonIgnore]
    public GlobalShortcut Gesture
    {
        get => GlobalShortcut.Parse(Shortcut) ?? GlobalShortcut.Default;
        set => Shortcut = value.ToString();
    }
}

public enum GlobalDictationAction { None, Start, Finish, Cancel }

/// <summary>What the shortcut does, depending on where the dictation stands.</summary>
public static class GlobalDictationRules
{
    /// <summary>Shorter than any word: the shortcut was brushed, not held.</summary>
    public static readonly TimeSpan ShortestSpeech = TimeSpan.FromMilliseconds(300);

    public static GlobalDictationAction OnPress(GlobalDictationMode mode, DictationPhase phase) => (mode, phase) switch
    {
        (_, DictationPhase.Idle) => GlobalDictationAction.Start,
        (GlobalDictationMode.Toggle, DictationPhase.Recording) => GlobalDictationAction.Finish,
        _ => GlobalDictationAction.None
    };

    public static GlobalDictationAction OnRelease(GlobalDictationMode mode, DictationPhase phase, TimeSpan recorded) => (mode, phase) switch
    {
        (GlobalDictationMode.Hold, DictationPhase.Starting) => GlobalDictationAction.Cancel,
        (GlobalDictationMode.Hold, DictationPhase.Recording) =>
            recorded < ShortestSpeech ? GlobalDictationAction.Cancel : GlobalDictationAction.Finish,
        _ => GlobalDictationAction.None
    };
}
