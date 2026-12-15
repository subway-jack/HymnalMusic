using System;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Net.Http;
using System.Security.Cryptography;
using System.Text;
using System.Threading;
using System.Threading.Tasks;

// Same public songbook client protocol and recording identities as Mobile/iOS/MediaSource.swift.
internal class Media
{
    private static readonly HttpClient Client = new HttpClient(new HttpClientHandler { AllowAutoRedirect = false });
    private readonly DirectoryInfo folder;

    internal Media(string path)
    {
        folder = Directory.CreateDirectory(path);
        foreach (var partial in folder.EnumerateFiles("*.part"))
            TryDelete(partial);
    }

    private static string Digest(string value)
    {
        using (var md5 = MD5.Create())
            return BitConverter.ToString(md5.ComputeHash(Encoding.UTF8.GetBytes(value))).Replace("-", "").ToLowerInvariant();
    }

    private static HttpRequestMessage Request(int id, bool score)
    {
        var now = DateTimeOffset.Now;
        var epoch = new DateTimeOffset(new DateTime(2010, 1, 1, 0, 0, 0, DateTimeKind.Local));
        string stamp = (now.ToUnixTimeSeconds() - epoch.ToUnixTimeSeconds()).ToString(CultureInfo.InvariantCulture);
        string millis = now.ToUnixTimeMilliseconds().ToString(CultureInfo.InvariantCulture);
        string code = Digest(stamp + id).Substring(12, 4);
        string kind = score ? "image" : "music";
        string url = "https://22.400400.icu:9003/api/download/" + kind;
        var request = new HttpRequestMessage(HttpMethod.Get, url + "?id=" + id + "&timestamp=" + stamp + "&code=" + code);
        request.Headers.Add("appid", "hymn");
        request.Headers.Add("timestamp", millis);
        request.Headers.Add("token", Digest("hymnshigeben" + millis));
        return request;
    }

    private static async Task Download(int id, bool score, Stream output, CancellationToken cancel)
    {
        int limit = score ? 10000000 : 60000000;
        using (var timeout = CancellationTokenSource.CreateLinkedTokenSource(cancel))
        using (var request = Request(id, score))
        {
            timeout.CancelAfter(TimeSpan.FromSeconds(60));
            using (var response = await Client.SendAsync(request, HttpCompletionOption.ResponseHeadersRead, timeout.Token))
            {
                var expected = response.Content.Headers.ContentLength;
                if ((int)response.StatusCode != 200 || expected > limit)
                    throw new HttpRequestException();
                using (var input = await response.Content.ReadAsStreamAsync())
                using (timeout.Token.Register(input.Dispose))
                {
                    var buffer = new byte[65536];
                    int count;
                    while ((count = await input.ReadAsync(buffer, 0, buffer.Length, timeout.Token)) > 0)
                    {
                        if (output.Length + count > limit) throw new InvalidDataException();
                        await output.WriteAsync(buffer, 0, count, timeout.Token);
                    }
                }
                if (output.Length < (score ? 8 : 1024) || (expected.HasValue && output.Length != expected))
                    throw new InvalidDataException();
            }
        }
        output.Position = 0;
        int a = output.ReadByte(), b = output.ReadByte(), c = output.ReadByte();
        bool valid = score
            ? (a == 0x89 && b == 'P' && c == 'N' && output.ReadByte() == 'G') || (a == 255 && b == 216 && c == 255)
            : (a == 'I' && b == 'D' && c == '3') || (a == 255 && (b & 224) == 224);
        if (!valid) throw new InvalidDataException();
    }

    internal async Task<string> Fetch(int id, bool score, CancellationToken cancel, bool refresh = false)
    {
        if (id <= 0 || id == int.MaxValue) throw new InvalidDataException();
        if (score)
        {
            using (var image = new MemoryStream())
            {
                await Download(id, true, image, cancel);
                return Convert.ToBase64String(image.GetBuffer(), 0, (int)image.Length);
            }
        }

        string name = id.ToString(CultureInfo.InvariantCulture) + ".mp3";
        string target = Path.Combine(folder.FullName, name);
        if (!refresh && File.Exists(target))
        {
            File.SetLastWriteTimeUtc(target, DateTime.UtcNow);
            return name;
        }
        string partial = Path.Combine(folder.FullName, Guid.NewGuid() + ".part");
        try
        {
            for (int attempt = 0; ; attempt++)
            {
                try
                {
                    using (var file = File.Create(partial))
                        await Download(id, false, file, cancel);
                    break;
                }
                catch (Exception e) when (attempt == 0 && !cancel.IsCancellationRequested &&
                    (e is HttpRequestException || e is IOException || e is OperationCanceledException))
                {
                    await Task.Delay(900, cancel);
                }
            }
            cancel.ThrowIfCancellationRequested();
            if (refresh && File.Exists(target)) File.Replace(partial, target, null);
            else File.Move(partial, target);
        }
        finally { TryDelete(new FileInfo(partial)); }
        long remaining = 100000000 - new FileInfo(target).Length;
        foreach (var file in folder.GetFiles("*.mp3").Where(f => f.Name != name).OrderByDescending(f => f.LastWriteTimeUtc))
        {
            if (file.Length <= remaining) remaining -= file.Length;
            else TryDelete(file);
        }
        return name;
    }

    private static void TryDelete(FileInfo file)
    {
        try { file.Delete(); }
        catch (IOException) { }
        catch (UnauthorizedAccessException) { }
    }
}
