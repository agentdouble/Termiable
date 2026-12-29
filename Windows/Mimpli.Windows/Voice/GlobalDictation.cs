using System.Diagnostics;
using System.Windows.Threading;
using Termiable.Core.Voice;

namespace Mimpli.Windows.Voice;

/// <summary>
/// Speaks to CTO from any application: a shortcut known to Windows, a strip that never takes the focus,
/// and a message that leaves as soon as it is transcribed.
/// </summary>
internal sealed class GlobalDictation : IDisposable
{
    internal const int ShortcutId = 1;
    internal const int EscapeId = 2;
    private const int HeldEscapeId = 3;

    private readonly DictationClient dictation;
    private readonly Func<string> prompt;
    private readonly Func<string, bool> send;
    private readonly Action<string> keep;
    private readonly HotkeyWindow hotkeys = new();
    private readonly DictationOverlay overlay = new();
    private readonly DispatcherTimer holdWatch = new(DispatcherPriority.Input) { Interval = TimeSpan.FromMilliseconds(25) };
    private readonly Stopwatch recorded = new();
    private GlobalShortcut shortcut;
    private GlobalDictationMode mode;
    private bool finishedByUser;

    internal HotkeyWindow Hotkeys => hotkeys;
    internal DictationOverlay Overlay => overlay;
    internal DictationPhase Phase => dictation.Phase;

    /// <summary>The shortcut is wanted, but Windows or another application owns it.</summary>
    internal bool IsTaken { get; private set; }

    /// <param name="prompt">Names the model should spell right.</param>
    /// <param name="send">Hands the words to CTO. False when they wait for the end of its current answer.</param>
    /// <param name="keep">Leaves the words in the composer, for the user to read first.</param>
    internal GlobalDictation(DictationClient dictation, Func<string> prompt, Func<string, bool> send, Action<string> keep)
    {
        this.dictation = dictation;
        this.prompt = prompt;
        this.send = send;
        this.keep = keep;
        dictation.PhaseChanged += FollowPhase;
        dictation.LevelChanged += overlay.ShowLevel;
        dictation.DownloadProgressed += overlay.ShowDownload;
        dictation.Noticed += overlay.ShowNote;
        dictation.Transcribed += Deliver;
        holdWatch.Tick += (_, _) => WatchRelease();
    }

    internal void Apply(GlobalDictationPreferences preferences)
    {
        Suspend();
        shortcut = preferences.Gesture;
        mode = preferences.Mode;
        IsTaken = preferences.Enabled && !hotkeys.Register(ShortcutId, shortcut, Pressed);
        if (preferences.Enabled && !IsTaken)
            dictation.Prepare();
    }

    /// <summary>Gives the shortcut back to Windows, for instance while the user chooses another one.</summary>
    internal void Suspend()
    {
        dictation.Cancel();
        hotkeys.Unregister(ShortcutId);
    }

    private void Deliver(string words)
    {
        if (finishedByUser)
        {
            overlay.ShowSent(words, waiting: !send(words));
            return;
        }
        // Unplugged, or forgotten until the time limit: nobody asked to send this.
        keep(words);
        overlay.ShowNote("L’enregistrement s’est arrêté. Le texte est dans le CTO.");
    }

    private void Pressed()
    {
        Do(GlobalDictationRules.OnPress(mode, dictation.Phase));
        if (mode == GlobalDictationMode.Hold && dictation.Phase != DictationPhase.Idle)
            holdWatch.Start();
    }

    private void WatchRelease()
    {
        if (HotkeyWindow.IsHeld(shortcut))
            return;
        holdWatch.Stop();
        Do(GlobalDictationRules.OnRelease(mode, dictation.Phase, recorded.Elapsed));
    }

    private void Do(GlobalDictationAction action)
    {
        switch (action)
        {
            case GlobalDictationAction.Start:
                finishedByUser = false;
                dictation.Start(prompt());
                break;
            case GlobalDictationAction.Finish:
                finishedByUser = true;
                dictation.Finish();
                break;
            case GlobalDictationAction.Cancel:
                dictation.Cancel();
                break;
        }
    }

    private void FollowPhase()
    {
        if (dictation.Phase == DictationPhase.Recording)
            recorded.Restart();
        if (dictation.Phase == DictationPhase.Idle)
        {
            holdWatch.Stop();
            hotkeys.Unregister(EscapeId);
            hotkeys.Unregister(HeldEscapeId);
            overlay.Dismiss();
            return;
        }
        // Escape belongs to Termiable only while it listens. It may be typed with the shortcut still held.
        hotkeys.Register(EscapeId, new GlobalShortcut(ShortcutModifiers.None, GlobalShortcut.Escape), dictation.Cancel);
        if (mode == GlobalDictationMode.Hold)
            hotkeys.Register(HeldEscapeId, new GlobalShortcut(shortcut.Modifiers, GlobalShortcut.Escape), dictation.Cancel);
        overlay.ShowPhase(dictation.Phase);
    }

    public void Dispose()
    {
        holdWatch.Stop();
        dictation.Dispose();
        hotkeys.Dispose();
        overlay.Close();
    }
}
