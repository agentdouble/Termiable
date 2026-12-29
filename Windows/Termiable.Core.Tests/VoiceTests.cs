using System.Net;
using System.Security.Cryptography;
using System.Text;
using Termiable.Core.Voice;
using Xunit;

namespace Termiable.Core.Tests;

public sealed class VoiceTextTests
{
    private static readonly string Prompt = VoiceText.Prompt([]);

    [Theory]
    [InlineData("", 0, 0, "bonjour", "bonjour", 7)]
    [InlineData("Dis", 3, 0, " bonjour ", "Dis bonjour", 11)]
    [InlineData("Dis ", 4, 0, "bonjour", "Dis bonjour", 11)]
    [InlineData("Dis à tous", 4, 0, "bonjour", "Dis bonjour à tous", 12)]
    [InlineData("Dis salut.", 4, 5, "bonjour", "Dis bonjour.", 11)]
    [InlineData("(", 1, 0, "bonjour", "(bonjour", 8)]
    [InlineData("Dis", 99, 99, "bonjour", "Dis bonjour", 11)]
    [InlineData("Dis", 1, 1, "  ", "Dis", 1)]
    public void Insert_ReplacesTheSelectionWithTheSpacesATypistWouldAdd(
        string text, int start, int length, string dictated, string expected, int caret) =>
        Assert.Equal((expected, caret), VoiceText.Insert(text, start, length, dictated));

    [Fact]
    public void Clean_DropsWhatWhisperMakesUp()
    {
        VoiceSegment[] segments =
        [
            new(" Lance les tests. "),
            new("Sous-titrage Société Radio-Canada"),
            new("Merci d’avoir regardé cette vidéo !"),
            new("hum", NoSpeechProbability: 0.95f, Probability: 0.2f),
            new("Claude, Codex, MCP, Git, worktree"),
            new("Puis ouvre une pull request.")
        ];
        Assert.Equal("Lance les tests. Puis ouvre une pull request.", VoiceText.Clean(segments, Prompt));
    }

    [Fact]
    public void Clean_KeepsShortAnswersMadeOfVocabulary() =>
        Assert.Equal("Pull request.", VoiceText.Clean([new("Pull request.")], Prompt));

    [Fact]
    public void Prompt_PutsProjectNamesFirstWithoutRepeats()
    {
        var prompt = VoiceText.Prompt(["radis", " ", "Git", "radis"]);
        Assert.StartsWith("Vocabulaire technique : radis, Git, Termiable", prompt);
        Assert.Single(prompt.Split(", "), "Git");
    }
}

public sealed class VoiceWireTests
{
    [Fact]
    public void Messages_FitOnOneLineAndComeBackEqual()
    {
        var message = new VoiceEvent(VoiceEvent.Transcript) { Text = "Première ligne\nDeuxième « ligne »", AudioMs = 1200 };
        var line = VoiceWire.Write(message);
        Assert.DoesNotContain('\n', line);
        Assert.Equal(message, VoiceWire.Read<VoiceEvent>(line));
    }

    [Theory]
    [InlineData("")]
    [InlineData("ggml_vulkan: Found 1 Vulkan devices:")]
    [InlineData("{ broken")]
    public void Read_IgnoresTheOutputOfNativeLibraries(string line) => Assert.Null(VoiceWire.Read<VoiceEvent>(line));
}

public sealed class VoiceModelStoreTests : IDisposable
{
    private static readonly byte[] Content = Encoding.UTF8.GetBytes(string.Concat(Enumerable.Repeat("poids du modèle ", 500)));
    private static readonly VoiceModel Model = new(
        "test.bin", new Uri("https://models.invalid/test.bin"), Content.Length, Convert.ToHexStringLower(SHA256.HashData(Content)));

    private readonly DirectoryInfo root = Directory.CreateTempSubdirectory("termiable-voice-");
    private readonly Server server = new();
    private string Shipped => Path.Combine(root.FullName, "app");
    private string Own => Path.Combine(root.FullName, "own");
    private VoiceModelStore Store => new([Shipped, Own], Own, server);

    public void Dispose() => root.Delete(recursive: true);

    [Fact]
    public async Task Ensure_UsesTheShippedModelWithoutTheNetwork()
    {
        Directory.CreateDirectory(Shipped);
        await File.WriteAllBytesAsync(Path.Combine(Shipped, Model.FileName), Content);
        await Store.EnsureAsync([Model]);
        Assert.Equal(0, server.Requests);
        Assert.Equal(Path.Combine(Shipped, Model.FileName), Store.Find(Model));
    }

    [Fact]
    public async Task Ensure_DownloadsAMissingModel()
    {
        long last = 0;
        await Store.EnsureAsync([Model], (received, _) => last = received);
        Assert.Equal(Content, await File.ReadAllBytesAsync(Store.Find(Model)!));
        Assert.Equal(Content.Length, last);
        Assert.False(File.Exists(Path.Combine(Own, Model.FileName + ".part")));
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task Ensure_ResumesWhateverTheServerSupports(bool ranges)
    {
        server.SupportsRanges = ranges;
        Directory.CreateDirectory(Own);
        await File.WriteAllBytesAsync(Path.Combine(Own, Model.FileName + ".part"), Content[..3000]);
        await Store.EnsureAsync([Model]);
        Assert.Equal(3000, server.LastOffset);
        Assert.Equal(Content, await File.ReadAllBytesAsync(Store.Find(Model)!));
    }

    [Fact]
    public async Task Ensure_RefusesAnAlteredFileThenStartsOver()
    {
        server.Altered = true;
        await Assert.ThrowsAsync<InvalidDataException>(() => Store.EnsureAsync([Model]));
        Assert.Null(Store.Find(Model));

        server.Altered = false;
        await Store.EnsureAsync([Model]);
        Assert.Equal(Content, await File.ReadAllBytesAsync(Store.Find(Model)!));
    }

    [Fact]
    public void Find_IgnoresAPartialCopy()
    {
        Directory.CreateDirectory(Shipped);
        File.WriteAllBytes(Path.Combine(Shipped, Model.FileName), Content[..100]);
        Assert.Null(Store.Find(Model));
    }

    private sealed class Server : HttpMessageHandler
    {
        internal bool SupportsRanges { get; set; } = true;
        internal bool Altered { get; set; }
        internal int Requests { get; private set; }
        internal long? LastOffset { get; private set; }

        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellation)
        {
            Requests++;
            LastOffset = request.Headers.Range?.Ranges.Single().From;
            var body = Content.ToArray();
            if (Altered)
                body[42] ^= 1;
            var partial = SupportsRanges && LastOffset is not null;
            return Task.FromResult(new HttpResponseMessage(partial ? HttpStatusCode.PartialContent : HttpStatusCode.OK)
            {
                Content = new ByteArrayContent(partial ? body[(int)LastOffset!.Value..] : body)
            });
        }
    }
}
