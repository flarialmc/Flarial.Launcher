using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Security.Cryptography;
using System.Text.Json.Serialization;
using System.Threading;
using System.Threading.Tasks;
using Flarial.Runtime.Services;
using static System.StringComparison;

namespace Flarial.Runtime.Core;

/*
    - Flarial V3's Legacy Visuals module replaces vanilla pack files with their 1.16 and 1.18 versions.
    - The client can't ship game content, so the launcher fetches those files from pinned sources at launch.
    - The embedded manifest lists paths and hashes only; tools/legacy-visuals regenerates it.
    - manifest.json is written last, so the client treats a missing manifest as "not downloaded".
*/

public static class LegacyVisualsAssets
{
    const string ResourceName = "Flarial.Runtime.Resources.LegacyVisuals.json";
    const string MarkerName = "manifest.json";
    const int MaxConcurrency = 8;

    static readonly string s_root = Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData), "flarial", "cache", "legacy-visuals");

    public static async Task<bool> EnsureAsync(IProgress<int> progress)
    {
        try
        {
            var manifestBytes = ReadManifest();
            var manifest = JsonService.Default.Read<LegacyVisualsManifest>(new MemoryStream(manifestBytes));
            var marker = Path.Combine(s_root, MarkerName);

            if (IsComplete(marker, manifestBytes, manifest))
                return true;

            Directory.CreateDirectory(s_root);
            File.Delete(marker);

            int done = 0;
            ParallelOptions options = new() { MaxDegreeOfParallelism = MaxConcurrency };

            await Parallel.ForEachAsync(manifest.Files, options, async (file, token) =>
            {
                await EnsureFileAsync(manifest, file, token);
                progress.Report(Interlocked.Increment(ref done) * 100 / manifest.Files.Count);
            });

            await WriteAtomicAsync(marker, manifestBytes);
            return true;
        }
        catch { return false; }
    }

    static byte[] ReadManifest()
    {
        using var stream = typeof(LegacyVisualsAssets).Assembly.GetManifestResourceStream(ResourceName)
            ?? throw new InvalidOperationException();

        using MemoryStream memory = new();
        stream.CopyTo(memory);
        return memory.ToArray();
    }

    static bool IsComplete(string marker, byte[] manifestBytes, LegacyVisualsManifest manifest)
    {
        try
        {
            if (!File.ReadAllBytes(marker).AsSpan().SequenceEqual(manifestBytes))
                return false;

            return manifest.Files.All(file => new FileInfo(GetPath(file)) is { Exists: true } info && info.Length == file.Size);
        }
        catch { return false; }
    }

    static string GetPath(LegacyVisualsFile file)
    {
        var path = Path.GetFullPath(Path.Combine(s_root, file.Source, file.Path));

        if (!path.StartsWith(s_root + Path.DirectorySeparatorChar, OrdinalIgnoreCase))
            throw new InvalidDataException();

        return path;
    }

    static async Task EnsureFileAsync(LegacyVisualsManifest manifest, LegacyVisualsFile file, CancellationToken token)
    {
        var path = GetPath(file);

        if (File.Exists(path) && Matches(await File.ReadAllBytesAsync(path, token), file))
            return;

        var segments = file.Path.Split('/').Select(Uri.EscapeDataString);
        var uri = manifest.Sources[file.Source] + string.Join('/', segments);

        var bytes = await HttpService.GetBytesAsync(uri);
        if (!Matches(bytes, file)) throw new InvalidDataException();

        Directory.CreateDirectory(Path.GetDirectoryName(path)!);
        await WriteAtomicAsync(path, bytes);
    }

    static bool Matches(byte[] bytes, LegacyVisualsFile file)
    {
        if (bytes.LongLength != file.Size) return false;
        return Convert.ToHexString(SHA256.HashData(bytes)).Equals(file.Sha256, OrdinalIgnoreCase);
    }

    static async Task WriteAtomicAsync(string path, byte[] bytes)
    {
        var temporary = $"{path}.{Guid.NewGuid():N}.tmp";

        try
        {
            await File.WriteAllBytesAsync(temporary, bytes);
            File.Move(temporary, path, true);
        }
        catch { try { File.Delete(temporary); } catch { } throw; }
    }
}

sealed class LegacyVisualsManifest
{
    [JsonPropertyName("sources")]
    public required Dictionary<string, string> Sources { get; init; }

    [JsonPropertyName("files")]
    public required List<LegacyVisualsFile> Files { get; init; }
}

sealed class LegacyVisualsFile
{
    [JsonPropertyName("source")]
    public required string Source { get; init; }

    [JsonPropertyName("path")]
    public required string Path { get; init; }

    [JsonPropertyName("size")]
    public required long Size { get; init; }

    [JsonPropertyName("sha256")]
    public required string Sha256 { get; init; }
}
