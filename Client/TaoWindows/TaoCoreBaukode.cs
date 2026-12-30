using System.Runtime.InteropServices;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.Json.Serialization;

namespace TaoWindows;

/**
 * docs/protocol.md "Baukode": TaoS's own code of shapes and colours, drawn and read by tao-core
 * (Client/tao-core/src/ffi_baukode.rs). What was read is untrusted text, as a QR code's is.
 */
internal static partial class TaoCore
{
    private const int BaukodeBgra = 1;

    /** One figure as opaque BGRA pixels without gaps, its cream field included. */
    internal sealed record BaukodeDrawing(byte[] Pixels, int Width, int Height);

    /** <paramref name="Mark"/>: the server mark of a contact code, else null. */
    internal sealed record BaukodeReading(
        [property: JsonPropertyName("kind")] string Kind,
        [property: JsonPropertyName("text")] string Text,
        [property: JsonPropertyName("mark")] int? Mark,
        [property: JsonPropertyName("width")] int Width,
        [property: JsonPropertyName("height")] int Height);

    /**
     * The smallest square figure of <paramref name="text"/>, <paramref name="pixels"/> a side. Null when the text has none
     * (the v1 transfer link is too long): the caller shows a QR code.
     */
    internal static BaukodeDrawing? DrawBaukode(string text, int pixels, int? mark = null)
    {
        using (var figure = JsonDocument.Parse(BaukodeJson(text, mark)))
            if (!figure.RootElement.GetProperty("ok").GetBoolean()) return null;
        var status = TaoCoreBaukodeNative.Raster(BaukodeInput(text, mark), pixels, BaukodeBgra, out var bytes, out var length, out var width, out var height, out var error);
        ThrowIfError(status, error);
        try
        {
            var copy = new byte[checked((int)length)];
            Marshal.Copy(bytes, copy, 0, copy.Length);
            return new BaukodeDrawing(copy, width, height);
        }
        finally { TaoCoreBaukodeNative.FreeBytes(bytes, length); }
    }

    /** The figure cell by cell, or why the text has none. */
    internal static string BaukodeJson(string text, int? mark = null)
    {
        ThrowIfError(TaoCoreBaukodeNative.WriteJson(BaukodeInput(text, mark), out var output, out var error), error);
        return ReadAndFree(output);
    }

    /** Its colours and proportions. */
    internal static string BaukodeStyleJson()
    {
        ThrowIfError(TaoCoreBaukodeNative.StyleJson(out var output, out var error), error);
        return ReadAndFree(output);
    }

    /** The figure in a picture, at any turn; null when there is none, or none was found in <paramref name="budgetMs"/>. */
    internal static BaukodeReading? ReadBaukode(byte[] bgra, int width, int height, uint budgetMs)
    {
        var status = TaoCoreBaukodeNative.ReadJson(bgra, (nuint)bgra.Length, width, height, checked(width * 4), BaukodeBgra, budgetMs, out var output, out var error);
        ThrowIfError(status, error);
        return output == IntPtr.Zero ? null : JsonSerializer.Deserialize<BaukodeReading>(ReadAndFree(output), JsonOptions);
    }

    /** The byte a contact code carries for its account's server; null for an address that is no origin. */
    internal static int? BaukodeMark(string? serverUrl)
    {
        if (TaoServerAddress.Normalize(serverUrl) is not { } origin) return null;
        ThrowIfError(TaoCoreBaukodeNative.ServerMark(origin, out var mark, out var error), error);
        return mark;
    }

    private static string BaukodeInput(string text, int? mark)
    {
        var input = new JsonObject { ["text"] = text };
        if (mark is { } value) input["mark"] = value;
        return input.ToJsonString();
    }
}

internal static class TaoCoreBaukodeNative
{
    private const string Library = "tao_core";

    [DllImport(Library, EntryPoint = "tao_core_bytes_free", CallingConvention = CallingConvention.Cdecl)]
    internal static extern void FreeBytes(IntPtr bytes, nuint length);

    [DllImport(Library, EntryPoint = "tao_baukode_style_json", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int StyleJson(out IntPtr output, out IntPtr error);

    [DllImport(Library, EntryPoint = "tao_baukode_write_json", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int WriteJson([MarshalAs(UnmanagedType.LPUTF8Str)] string inputJson, out IntPtr output, out IntPtr error);

    [DllImport(Library, EntryPoint = "tao_baukode_raster", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int Raster(
        [MarshalAs(UnmanagedType.LPUTF8Str)] string inputJson,
        int pixels,
        int format,
        out IntPtr bytes,
        out nuint length,
        out int width,
        out int height,
        out IntPtr error);

    [DllImport(Library, EntryPoint = "tao_baukode_read_json", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int ReadJson(
        byte[] pixels,
        nuint length,
        int width,
        int height,
        int rowStride,
        int format,
        uint budgetMs,
        out IntPtr output,
        out IntPtr error);

    [DllImport(Library, EntryPoint = "tao_baukode_server_mark", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int ServerMark([MarshalAs(UnmanagedType.LPUTF8Str)] string origin, out int mark, out IntPtr error);
}
