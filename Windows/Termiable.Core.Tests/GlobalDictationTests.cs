using Termiable.Core.Voice;
using Termiable.Core.Workspace;
using Xunit;

namespace Termiable.Core.Tests;

public sealed class GlobalShortcutTests
{
    private const ShortcutModifiers ControlAlt = ShortcutModifiers.Control | ShortcutModifiers.Alt;

    [Theory]
    [InlineData("Ctrl+Alt+Space", ControlAlt, 0x20, "Ctrl+Alt+Espace")]
    [InlineData("ctrl + shift + k", ShortcutModifiers.Control | ShortcutModifiers.Shift, 'K', "Ctrl+Maj+K")]
    [InlineData("Win+Num3", ShortcutModifiers.Windows, 0x63, "Win+Num3")]
    [InlineData("F9", ShortcutModifiers.None, 0x78, "F9")]
    [InlineData("Alt+VKDE", ShortcutModifiers.Alt, 0xDE, "Alt+VKDE")]
    public void Parse_ReadsTheSavedForm(string text, ShortcutModifiers modifiers, int key, string label)
    {
        var shortcut = Assert.NotNull(GlobalShortcut.Parse(text));
        Assert.Equal(new GlobalShortcut(modifiers, key), shortcut);
        Assert.Equal(shortcut, GlobalShortcut.Parse(shortcut.ToString()));
        Assert.Equal(label, shortcut.Label());
    }

    [Theory]
    [InlineData(null)]
    [InlineData("")]
    [InlineData("+")]
    [InlineData("A")] // Could no longer be typed.
    [InlineData("Shift+A")]
    [InlineData("Ctrl+Escape")]
    [InlineData("Ctrl+VK1B")] // Escape cancels.
    [InlineData("Ctrl+VK11")] // Ctrl alone.
    [InlineData("Hyper+A")]
    public void Parse_RefusesWhatCannotBeAShortcut(string? text) => Assert.Null(GlobalShortcut.Parse(text));

    [Fact]
    public void EveryAllowedKeyComesBackFromItsSavedForm()
    {
        for (var key = 0; key <= 0xFF; key++)
        {
            var shortcut = new GlobalShortcut(ControlAlt, key);
            if (shortcut.IsAllowed)
                Assert.Equal(shortcut, GlobalShortcut.Parse(shortcut.ToString()));
        }
    }

    [Fact]
    public void Label_NamesLayoutKeysFromTheKeyboard() =>
        Assert.Equal("Alt+Ù", new GlobalShortcut(ShortcutModifiers.Alt, 0xDE).Label(static _ => "Ù"));
}

public sealed class GlobalDictationRulesTests
{
    [Theory]
    [InlineData(GlobalDictationMode.Toggle, DictationPhase.Idle, GlobalDictationAction.Start)]
    [InlineData(GlobalDictationMode.Toggle, DictationPhase.Starting, GlobalDictationAction.None)]
    [InlineData(GlobalDictationMode.Toggle, DictationPhase.Recording, GlobalDictationAction.Finish)]
    [InlineData(GlobalDictationMode.Toggle, DictationPhase.Transcribing, GlobalDictationAction.None)]
    [InlineData(GlobalDictationMode.Toggle, DictationPhase.Downloading, GlobalDictationAction.None)]
    [InlineData(GlobalDictationMode.Hold, DictationPhase.Idle, GlobalDictationAction.Start)]
    [InlineData(GlobalDictationMode.Hold, DictationPhase.Recording, GlobalDictationAction.None)]
    public void OnPress(GlobalDictationMode mode, DictationPhase phase, GlobalDictationAction expected) =>
        Assert.Equal(expected, GlobalDictationRules.OnPress(mode, phase));

    [Theory]
    [InlineData(GlobalDictationMode.Hold, DictationPhase.Recording, 2000, GlobalDictationAction.Finish)]
    [InlineData(GlobalDictationMode.Hold, DictationPhase.Recording, 100, GlobalDictationAction.Cancel)]
    [InlineData(GlobalDictationMode.Hold, DictationPhase.Starting, 0, GlobalDictationAction.Cancel)]
    [InlineData(GlobalDictationMode.Hold, DictationPhase.Transcribing, 2000, GlobalDictationAction.None)]
    [InlineData(GlobalDictationMode.Toggle, DictationPhase.Recording, 2000, GlobalDictationAction.None)]
    public void OnRelease(GlobalDictationMode mode, DictationPhase phase, int recorded, GlobalDictationAction expected) =>
        Assert.Equal(expected, GlobalDictationRules.OnRelease(mode, phase, TimeSpan.FromMilliseconds(recorded)));
}

public sealed class GlobalDictationPreferencesTests : IDisposable
{
    private readonly DirectoryInfo folder = Directory.CreateTempSubdirectory("termiable-dictation-");

    public void Dispose() => folder.Delete(recursive: true);

    [Fact]
    public void Preferences_SurviveARestart()
    {
        var store = new WorkspaceStore(folder.FullName);
        var saved = new WorkspaceState();
        saved.Preferences.GlobalDictation.Enabled = false;
        saved.Preferences.GlobalDictation.Mode = GlobalDictationMode.Hold;
        saved.Preferences.GlobalDictation.Gesture = new GlobalShortcut(ShortcutModifiers.Windows, 0x77);
        store.Save(saved);

        var loaded = store.Load().Preferences.GlobalDictation;
        Assert.False(loaded.Enabled);
        Assert.Equal(GlobalDictationMode.Hold, loaded.Mode);
        Assert.Equal("Win+F8", loaded.Shortcut);
    }

    [Theory]
    [InlineData("""{"preferences":{}}""")] // Saved by an earlier version.
    [InlineData("""{"preferences":{"globalDictation":{"shortcut":"n’importe quoi"}}}""")]
    public void Preferences_FallBackToTheDefaultShortcut(string document)
    {
        File.WriteAllText(Path.Combine(folder.FullName, "workspace.json"), document);
        var loaded = new WorkspaceStore(folder.FullName).Load().Preferences.GlobalDictation;
        Assert.True(loaded.Enabled);
        Assert.Equal(GlobalShortcut.Default, loaded.Gesture);
    }
}
