using System.Net;
using System.Net.Http.Headers;
using System.Security.Cryptography;

namespace Termiable.Core.Voice;

/// <summary>
/// Finds the dictation models. They ship in <c>models/</c> next to the application; a missing one is
/// downloaded to the user's own folder, which survives updates and never needs administrator rights.
/// </summary>
public sealed class VoiceModelStore(IReadOnlyList<string> folders, string downloadFolder, HttpMessageHandler? handler = null)
{
    public static VoiceModelStore Default { get; } = CreateDefault();

    private static VoiceModelStore CreateDefault()
    {
        var own = Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "Termiable", "models");
        return new VoiceModelStore([Path.Combine(AppContext.BaseDirectory, "models"), own], own);
    }

    /// <summary>The model on disk, or null. A file of another size is a partial copy, not the model.</summary>
    public string? Find(VoiceModel model) =>
        folders
            .Select(folder => Path.Combine(folder, model.FileName))
            .FirstOrDefault(path => new FileInfo(path) is { Exists: true } file && file.Length == model.Size);

    public bool IsComplete(IReadOnlyList<VoiceModel> models) => models.All(model => Find(model) is not null);

    /// <summary>Downloads what is missing. <paramref name="progress"/> covers the whole set, in bytes.</summary>
    public async Task EnsureAsync(
        IReadOnlyList<VoiceModel> models,
        Action<long, long>? progress = null,
        CancellationToken cancellation = default)
    {
        var missing = models.Where(model => Find(model) is null).ToArray();
        if (missing.Length == 0)
            return;

        Directory.CreateDirectory(downloadFolder);
        using var http = handler is null
            ? new HttpClient()
            : new HttpClient(handler, disposeHandler: false);
        // The weights are large: only the wait for each answer is bounded, below.
        http.Timeout = Timeout.InfiniteTimeSpan;

        var total = missing.Sum(static model => model.Size);
        long finished = 0;
        foreach (var model in missing)
        {
            var before = finished;
            await DownloadAsync(http, model, received => progress?.Invoke(before + received, total), cancellation);
            finished += model.Size;
        }
    }

    private async Task DownloadAsync(HttpClient http, VoiceModel model, Action<long> progress, CancellationToken cancellation)
    {
        var target = Path.Combine(downloadFolder, model.FileName);
        var partial = target + ".part";

        // Exclusive: two windows must not write the same file.
        await using (var file = new FileStream(partial, FileMode.OpenOrCreate, FileAccess.ReadWrite, FileShare.None))
        {
            if (file.Length > model.Size)
                file.SetLength(0);

            if (file.Length < model.Size)
            {
                using var request = new HttpRequestMessage(HttpMethod.Get, model.Source);
                if (file.Length > 0)
                    request.Headers.Range = new RangeHeaderValue(file.Length, null);

                using var patience = CancellationTokenSource.CreateLinkedTokenSource(cancellation);
                patience.CancelAfter(TimeSpan.FromSeconds(60));
                using var response = await http.SendAsync(request, HttpCompletionOption.ResponseHeadersRead, patience.Token);
                response.EnsureSuccessStatusCode();
                if (response.StatusCode != HttpStatusCode.PartialContent)
                    file.SetLength(0);
                file.Seek(0, SeekOrigin.End);

                await using var body = await response.Content.ReadAsStreamAsync(cancellation);
                var buffer = new byte[1 << 17];
                while (true)
                {
                    patience.CancelAfter(TimeSpan.FromSeconds(60));
                    var read = await body.ReadAsync(buffer, patience.Token);
                    if (read == 0)
                        break;
                    if (file.Length + read > model.Size)
                        throw new InvalidDataException($"Le fichier {model.FileName} reçu n’a pas la taille attendue.");
                    await file.WriteAsync(buffer.AsMemory(0, read), cancellation);
                    progress(file.Length);
                }
            }

            if (file.Length != model.Size)
                throw new IOException($"Le téléchargement de {model.FileName} s’est interrompu. Il reprendra où il s’est arrêté.");

            file.Seek(0, SeekOrigin.Begin);
            var hash = Convert.ToHexStringLower(await SHA256.HashDataAsync(file, cancellation));
            if (hash != model.Sha256)
            {
                file.SetLength(0);
                throw new InvalidDataException($"Le fichier {model.FileName} reçu est altéré. Il sera téléchargé à nouveau.");
            }
        }
        File.Move(partial, target, overwrite: true);
    }
}
