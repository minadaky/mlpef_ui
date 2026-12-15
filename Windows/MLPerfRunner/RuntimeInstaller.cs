using System.IO.Compression;
using System.Net.Http;
using System.Security.Cryptography;
using System.Text;
using System.Text.RegularExpressions;

namespace MLPerfRunner;

public sealed record RuntimeAsset(string Url, string Sha256);
public sealed record RuntimeManifest(string Version, string CatalogRevision, string CatalogPrefix,
    Dictionary<string, RuntimeAsset> Assets)
{
    public static string Platform => "windows-" + MLPerfRunner.Platform.NativeArchitecture;

    public static RuntimeManifest Load()
    {
        using var resource = typeof(RuntimeManifest).Assembly.GetManifestResourceStream("runtime.json")
            ?? throw new InvalidDataException("The bundled runtime manifest is missing.");
        using var reader = new StreamReader(resource);
        var data = Json.Read(reader.ReadToEnd());
        var assets = data.Required<Dictionary<string, object>>("assets").ToDictionary(item => item.Key, item =>
        {
            var value = Json.Object(item.Value);
            return new RuntimeAsset(value.Text("url"), value.Text("sha256"));
        });
        var manifest = new RuntimeManifest(data.Text("version"), data.Text("catalogRevision"), data.Text("catalogPrefix"), assets);
        if (!Regex.IsMatch(manifest.Version, @"^\d+\.\d+$") ||
            !Regex.IsMatch(manifest.CatalogRevision, "^[a-f0-9]{40}$") ||
            manifest.CatalogPrefix != "data/configs/vendors_default/" ||
            !manifest.Assets.TryGetValue(Platform, out var asset) ||
            !Uri.TryCreate(asset.Url, UriKind.Absolute, out var uri) || uri.Scheme != "https" ||
            uri.Host != "github.com" || !uri.AbsolutePath.StartsWith("/mlcommons/mlperf_client/releases/download/") ||
            !Regex.IsMatch(asset.Sha256, "^[a-f0-9]{64}$"))
            throw new InvalidDataException("The bundled Windows runtime manifest is invalid.");
        return manifest;
    }
}

public sealed record InstallProgress(string Message, double? Fraction = null);

public sealed class RuntimeInstaller(RuntimeManifest manifest, string platform)
{
    private static readonly HttpClient Http = new() { Timeout = TimeSpan.FromMinutes(10) };
    private static readonly string[] WorkloadDirectories = ["llm", "agentic", "image-gen", "vlm"];

    static RuntimeInstaller() => Http.DefaultRequestHeaders.UserAgent.ParseAdd("MLPerfRunner-Windows");

    public async Task InstallAsync(string destination, IProgress<InstallProgress> progress, CancellationToken token)
    {
        var parent = Path.GetDirectoryName(destination)!;
        Directory.CreateDirectory(parent);
        using var installLock = new FileStream(Path.Combine(parent, $".{platform}-install.lock"), FileMode.OpenOrCreate,
            FileAccess.ReadWrite, FileShare.None);
        if (Directory.Exists(destination))
            throw new IOException("The runtime folder already exists. Reload it, or move it aside before retrying.");
        var stage = Path.Combine(parent, $"mlperf-setup-{Guid.NewGuid():N}");
        var runtime = Path.Combine(stage, "runtime");
        Directory.CreateDirectory(runtime);
        try
        {
            var asset = manifest.Assets[platform];
            var archive = Path.Combine(stage, "release.zip");
            progress.Report(new("Downloading the official MLPerf Client..."));
            using (var response = await Http.GetAsync(asset.Url, HttpCompletionOption.ResponseHeadersRead, token))
            {
                response.EnsureSuccessStatusCode();
                using var source = await response.Content.ReadAsStreamAsync();
                using var target = File.Create(archive);
                var buffer = new byte[128 * 1024];
                var total = response.Content.Headers.ContentLength;
                long downloaded = 0;
                int previousPercent = -1;
                for (int count; (count = await source.ReadAsync(buffer, 0, buffer.Length, token)) > 0;)
                {
                    await target.WriteAsync(buffer, 0, count, token);
                    downloaded += count;
                    if (total is > 0 && (int)(100 * downloaded / total.Value) != previousPercent)
                    {
                        previousPercent = (int)(100 * downloaded / total.Value);
                        progress.Report(new("Downloading the official MLPerf Client...", (double)downloaded / total.Value));
                    }
                }
            }
            progress.Report(new("Verifying release SHA-256..."));
            using (var stream = File.OpenRead(archive))
            using (var hash = SHA256.Create())
            {
                token.ThrowIfCancellationRequested();
                var digest = Hex(hash.ComputeHash(stream));
                if (!digest.Equals(asset.Sha256, StringComparison.OrdinalIgnoreCase))
                    throw new InvalidDataException("Release archive SHA-256 does not match the pinned digest.");
            }
            progress.Report(new("Unpacking the verified client..."));
            using (var zip = ZipFile.OpenRead(archive))
            {
                foreach (var entry in zip.Entries)
                {
                    token.ThrowIfCancellationRequested();
                    var target = SafePath(runtime, entry.FullName.TrimEnd('/'));
                    if (entry.FullName.EndsWith("/", StringComparison.Ordinal)) Directory.CreateDirectory(target);
                    else
                    {
                        Directory.CreateDirectory(Path.GetDirectoryName(target)!);
                        using var input = entry.Open();
                        using var output = new FileStream(target, FileMode.CreateNew, FileAccess.Write, FileShare.None, 81920, useAsync: true);
                        await input.CopyToAsync(output, 81920, token);
                    }
                }
            }
            if (!File.Exists(Path.Combine(runtime, "mlperf-windows.exe")))
                throw new InvalidDataException("The verified archive does not contain mlperf-windows.exe.");
            var packaged = WorkloadDirectories.Select(name => Path.Combine(runtime, name)).Where(Directory.Exists)
                .SelectMany(directory => Directory.EnumerateFiles(directory, "*.json", SearchOption.AllDirectories))
                .Select(file => MLPerfRunner.Platform.RelativePath(runtime, file))
                .OrderBy(file => file, StringComparer.Ordinal).ToArray();
            if (packaged.Length == 0) throw new InvalidDataException("No runnable configurations in the release.");

            var catalog = Path.Combine(runtime, "catalog");
            progress.Report(new("Fetching the pinned configuration catalog..."));
            var treeUrl = $"https://api.github.com/repos/mlcommons/mlperf_client/git/trees/{manifest.CatalogRevision}?recursive=1";
            var tree = Json.Read(Encoding.UTF8.GetString(await Download(treeUrl, token)));
            if (tree.Required<bool>("truncated"))
                throw new InvalidDataException("GitHub returned an incomplete source tree.");
            var blobs = tree.Required<object[]>("tree").Select(Json.Object)
                .Where(entry => entry.Text("type") == "blob")
                .Select(entry => (Path: entry.Text("path"), Sha: entry.Text("sha")))
                .Where(entry => entry.Path.StartsWith(manifest.CatalogPrefix, StringComparison.Ordinal) &&
                    entry.Path.EndsWith(".json", StringComparison.Ordinal)).ToArray();
            if (blobs.Length == 0) throw new InvalidDataException("No configurations in the pinned catalog.");
            int done = 0;
            using (var concurrency = new SemaphoreSlim(8))
                await Task.WhenAll(blobs.Select(async blob =>
                {
                    await concurrency.WaitAsync(token);
                    try
                    {
                        string relative = blob.Path.Substring(manifest.CatalogPrefix.Length);
                        string target = SafePath(catalog, relative);
                        string url = $"https://raw.githubusercontent.com/mlcommons/mlperf_client/{manifest.CatalogRevision}/{blob.Path}";
                        byte[] content = await Download(url, token);
                        using var hash = IncrementalHash.CreateHash(HashAlgorithmName.SHA1);
                        hash.AppendData(Encoding.ASCII.GetBytes(FormattableString.Invariant($"blob {content.Length}\0")));
                        hash.AppendData(content);
                        if (!Hex(hash.GetHashAndReset()).Equals(blob.Sha, StringComparison.OrdinalIgnoreCase))
                            throw new InvalidDataException($"Catalog integrity check failed for {relative}.");
                        Directory.CreateDirectory(Path.GetDirectoryName(target)!);
                        File.WriteAllBytes(target, content);
                        lock (blobs)
                        {
                            ++done;
                            progress.Report(new($"Verifying configuration catalog: {done}/{blobs.Length}", (double)done / blobs.Length));
                        }
                    }
                    finally { concurrency.Release(); }
                }));
            foreach (var relative in packaged)
            {
                token.ThrowIfCancellationRequested();
                string target = SafePath(catalog, relative);
                Directory.CreateDirectory(Path.GetDirectoryName(target)!);
                File.Copy(SafePath(runtime, relative), target, overwrite: true);
            }
            var installation = new { version = manifest.Version, platform, catalogRevision = manifest.CatalogRevision,
                asset = asset.Url, sha256 = asset.Sha256, packagedConfigs = packaged };
            File.WriteAllText(Path.Combine(runtime, "installation.json"), Json.Write(installation));
            progress.Report(new("Validating installed configurations..."));
            _ = Config.Load(runtime, platform, manifest);
            token.ThrowIfCancellationRequested();
            Directory.Move(runtime, destination);
        }
        finally { Directory.Delete(stage, recursive: true); }
    }

    private static string Hex(byte[] data) => BitConverter.ToString(data).Replace("-", "");

    private static async Task<byte[]> Download(string url, CancellationToken token)
    {
        using var response = await Http.GetAsync(url, token);
        response.EnsureSuccessStatusCode();
        return await response.Content.ReadAsByteArrayAsync();
    }

    private static string SafePath(string root, string relative)
    {
        if (relative.Split('/').Any(part => part.Length == 0 || part is "." or ".." ||
                part.IndexOfAny(Path.GetInvalidFileNameChars()) >= 0 || part.TrimEnd('.', ' ') != part))
            throw new InvalidDataException($"Unsafe runtime path: {relative}");
        return Path.Combine(root, relative);
    }
}
