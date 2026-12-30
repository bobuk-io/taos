using System.Diagnostics;
using System.Reflection;
using System.Runtime.InteropServices.WindowsRuntime;
using System.Text.Json;
using TaoWindows;
using Windows.Graphics.Imaging;
using Windows.Storage.Streams;

/** docs/protocol.md "Baukode" on Windows: what is drawn is read back, what is damaged or foreign is not, and whose contact it is. */
internal static class TaoBaukodeTests
{
    private const string Contact = "taos://contact-bundle/AAECAwQFBgcICQoL";
    private const string Invite = "taos://invite?server=https%3A%2F%2Fchat.example.org&code=7Gx2kQ9mPz4LwT1vRb8N";
    private const string Transfer = "taos://link-device?v=2&server=https%3A%2F%2Fchat.example.org&t=EuMsV7Bhc_H0MtdttoHwFw&s=iULP7yaRb49ELsAe3jfpLCytu13xjOusRcnZY7bpYrE&k=dqDW91VLb9HIWrX9daT-1gieoXAxRT-ghjrR3D9ybgc";
    private const uint Budget = 10_000;

    /** <paramref name="transferV1"/>: a v1 transfer link, which has no figure. */
    internal static async Task RunAsync(string transferV1)
    {
        var safety = TaoKeyPinning.Link("6WaI4jFaBDHsw4T68uK6hodViAzHyCzXFPqp3p4xE0L", "XhLBxeDqXkQvCMX6sjcJ9Y1MzX2P0XYDXrCoIQdxUom", new string('7', 60));
        RoundTrip(Contact, "contact", 9, 240, 250);
        RoundTrip(Invite, "invite", 12, 320);
        RoundTrip(Transfer, "transfer", 20, 480);
        RoundTrip(safety, "safety", 19, 400);
        RoundTrip("Форма следует за функцией", "text", 15, 320);
        Drawing();
        Damage();
        Untrusted();
        QrCodes(transferV1);
        Servers();
        await PicturesAsync();
        Timing();
    }

    private static void RoundTrip(string text, string kind, int cells, int pixels, int? mark = null)
    {
        using (var figure = JsonDocument.Parse(TaoCore.BaukodeJson(text, mark)))
        {
            var root = figure.RootElement;
            Check(root.GetProperty("ok").GetBoolean() && root.GetProperty("kind").GetString() == kind && root.GetProperty("width").GetInt32() == cells
                && root.GetProperty("height").GetInt32() == cells && root.GetProperty("cells").GetArrayLength() == cells * cells, kind + " has its usual size");
        }
        var drawn = Draw(text, pixels, mark);
        Check(drawn.Width == pixels && drawn.Height == pixels && drawn.Pixels.Length == pixels * pixels * 4, kind + " is as large as asked");
        Check(TaoCore.ReadBaukode(drawn.Pixels, pixels, pixels, Budget) == new TaoCore.BaukodeReading(kind, text, mark, cells, cells), kind + " reads as it was written");
        Check(TaoCodeReader.TryRead(Turned(drawn.Pixels, pixels), pixels, pixels, Budget) == new TaoScannedCode(text, mark), kind + " reads turned by 90 degrees");
    }

    private static void Drawing()
    {
        using var style = JsonDocument.Parse(TaoCore.BaukodeStyleJson());
        var cream = style.RootElement.GetProperty("palette")[4].EnumerateArray().Select(value => value.GetByte()).ToArray();
        var drawn = Draw(Contact, 220, 0);
        Check(drawn.Pixels[0] == cream[2] && drawn.Pixels[1] == cream[1] && drawn.Pixels[2] == cream[0] && drawn.Pixels[3] == 255, "The cream field is part of the figure, in BGRA");
        Check(TaoCore.ReadBaukode(drawn.Pixels, 220, 220, Budget)?.Mark == 0, "Mark 0 is a mark");
        Refused<InvalidOperationException>(() => TaoCore.DrawBaukode(Contact, 0), "A figure of no size");
    }

    /** 11 cells of 40 pixels with the field; the first data row starts at (40, 40). */
    private static void Damage()
    {
        var finger = Draw(Contact, 440, 7).Pixels;
        Cover(finger, 440, left: 200, top: 40, width: 80, height: 40);
        Check(TaoCodeReader.TryRead(finger, 440, 440, Budget) == new TaoScannedCode(Contact, 7), "Two covered cells are corrected");
        Cover(finger, 440, left: 80, top: 80, width: 280, height: 240);
        Check(TaoCore.ReadBaukode(finger, 440, 440, Budget) is null, "A figure covered by half is not guessed");
    }

    private static void Untrusted()
    {
        Refused<ArgumentException>(() => TaoCodeReader.TryRead(new byte[15], 2, 2, Budget), "Pixels that do not make the picture");
        Refused<ArgumentException>(() => TaoCodeReader.TryRead([], 0, 0, Budget), "An empty picture");
        Refused<InvalidOperationException>(() => TaoCore.ReadBaukode(new byte[15], 2, 2, Budget), "The core checks them too");
        var noise = new byte[320 * 240 * 4];
        new Random(1).NextBytes(noise);
        Check(TaoCodeReader.TryRead(noise, 320, 240, Budget) is null && TaoCodeReader.TryRead(new byte[noise.Length], 320, 240, Budget) is null, "No figure is null, not an error");
        Refused<InvalidOperationException>(() => TaoCodeReader.ReadPicture(new byte[noise.Length], 320, 240), "A picture without a code says so");
        // Anybody can draw one with any text: the ordinary parser refuses it.
        foreach (var foreign in new[] { "https://example.org/", "taos://evil@contact-bundle/abc", "taos://contact-bundle/a%2Fb", "hello" })
        {
            var read = TaoCodeReader.TryRead(Draw(foreign, 400).Pixels, 400, 400, Budget);
            Check(read == new TaoScannedCode(foreign), "Read letter for letter: " + foreign);
            Refused<ArgumentException>(() => TaoLink.Parse(read!.Text), foreign);
        }
    }

    private static void QrCodes(string transferV1)
    {
        Check(TaoCore.DrawBaukode(transferV1, 320) is null && TaoCore.DrawBaukode("", 320) is null, "A v1 transfer link has no figure");
        // The fallback, and what older clients show for good.
        foreach (var text in new[] { transferV1, Contact, Invite, Transfer })
        {
            var qr = TaoQrCode.Encode(text);
            Check(TaoCodeReader.TryRead(qr.Pixels, qr.Width, qr.Height, TaoCodeReader.FrameBudgetMs) == new TaoScannedCode(text), "A QR code still reads, without a mark");
        }
    }

    /** docs/client.md "Several accounts": one account takes the code, several are asked about, none says baukode_other_server. */
    private static void Servers()
    {
        const string chat = "https://chat.example.org", other = "https://example.org";
        Check(TaoCore.BaukodeMark(chat) == 250 && TaoCore.BaukodeMark("HTTPS://Chat.Example.org:443/") == 250 && TaoCore.BaukodeMark(other) == 80, "The shared marks");
        Check(TaoCore.BaukodeMark(null) is null && TaoCore.BaukodeMark("not a server") is null, "No server, no mark");
        var link = (TaoLink.Bundle)TaoLink.Parse(Contact);
        int For(TaoLink.Bundle bundle, int? mark, params string?[] servers) => servers.Count(server => bundle.IsFor(server, mark));
        Check(For(link, 250, chat, other) == 1 && link.IsFor(chat, 250), "One account is on the server");
        Check(For(link, 250, chat, chat, other) == 2, "Two accounts are on the server");
        Check(For(link, 250, other, null) == 0 && link.OtherServerNotice == TaoText.Get("baukode_other_server"), "No account is on the server");
        Check(For(link, null, chat, other, null) == 3, "A link or a QR code has no mark: every account counts");
        var named = (TaoLink.Bundle)TaoLink.Parse(Contact + "?server=" + Uri.EscapeDataString(chat));
        Check(For(named, null, chat, other, null) == 1 && named.OtherServerNotice == TaoText.Get("link_other_server", "chat.example.org"), "A link that names its server");
    }

    /** Some of Baukode/shared/baukode_pictures, through Windows' own decoder. */
    private static async Task PicturesAsync()
    {
        using var expected = JsonDocument.Parse(Resource("expected.json"));
        var read = 0;
        foreach (var picture in expected.RootElement.EnumerateArray())
        {
            var file = picture.GetProperty("file").GetString()!;
            if (Assembly.GetExecutingAssembly().GetManifestResourceInfo("baukode/" + file) is null) continue;
            using var stream = new InMemoryRandomAccessStream();
            await stream.WriteAsync(Resource(file).AsBuffer());
            stream.Seek(0);
            var decoder = await BitmapDecoder.CreateAsync(stream);
            var data = await decoder.GetPixelDataAsync(BitmapPixelFormat.Bgra8, BitmapAlphaMode.Ignore, new BitmapTransform(),
                ExifOrientationMode.RespectExifOrientation, ColorManagementMode.DoNotColorManage);
            var found = TaoCodeReader.TryRead(data.DetachPixelData(), (int)decoder.OrientedPixelWidth, (int)decoder.OrientedPixelHeight, Budget);
            var mark = picture.GetProperty("mark");
            var wanted = picture.GetProperty("text").GetString() is { } text ? new TaoScannedCode(text, mark.ValueKind == JsonValueKind.Number ? mark.GetInt32() : null) : null;
            Check(found == wanted, file + ": " + picture.GetProperty("about").GetString());
            read++;
        }
        Check(read == 5, "The pictures are embedded");
    }

    /** What a camera frame costs when nothing is in view and when a code is. */
    private static void Timing()
    {
        const int width = 1280, height = 960;
        var frame = new byte[width * height * 4];
        for (var at = 0; at < frame.Length; at++) frame[at] = (byte)(90 + at / 4 % width / 16 + at / 4 / width / 16);
        var empty = Stopwatch.StartNew();
        Check(TaoCodeReader.TryRead(frame, width, height, TaoCodeReader.FrameBudgetMs) is null, "An empty frame");
        empty.Stop();
        var drawn = Draw(Transfer, 600);
        for (var row = 0; row < 600; row++) Array.Copy(drawn.Pixels, row * 600 * 4, frame, ((row + 180) * width + 340) * 4, 600 * 4);
        var full = Stopwatch.StartNew();
        Check(TaoCodeReader.TryRead(frame, width, height, TaoCodeReader.FrameBudgetMs)?.Text == Transfer, "A transfer reads within a frame's budget");
        Console.WriteLine($"Baukode: kinds, damage, foreign text, QR codes, servers and pictures passed; a {width} x {height} frame: {empty.ElapsedMilliseconds} ms empty, {full.ElapsedMilliseconds} ms with a transfer.");
    }

    private static TaoCore.BaukodeDrawing Draw(string text, int pixels, int? mark = null) =>
        TaoCore.DrawBaukode(text, pixels, mark) ?? throw new InvalidOperationException("Baukode: no figure of " + text);

    private static byte[] Turned(byte[] pixels, int side)
    {
        var turned = new byte[pixels.Length];
        for (var y = 0; y < side; y++)
            for (var x = 0; x < side; x++) Array.Copy(pixels, (y * side + x) * 4, turned, (x * side + side - 1 - y) * 4, 4);
        return turned;
    }

    private static void Cover(byte[] pixels, int side, int left, int top, int width, int height)
    {
        for (var row = top; row < top + height; row++) Array.Fill(pixels, (byte)110, (row * side + left) * 4, width * 4);
    }

    private static byte[] Resource(string name)
    {
        using var stream = Assembly.GetExecutingAssembly().GetManifestResourceStream("baukode/" + name)!;
        using var copy = new MemoryStream();
        stream.CopyTo(copy);
        return copy.ToArray();
    }

    private static void Refused<T>(Action action, string what) where T : Exception
    {
        try { action(); }
        catch (T) { return; }
        throw new InvalidOperationException("Baukode: accepted: " + what);
    }

    private static void Check(bool pass, string message) { if (!pass) throw new InvalidOperationException("Baukode: " + message); }
}
