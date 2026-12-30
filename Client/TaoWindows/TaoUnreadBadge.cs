using System.Runtime.InteropServices;

namespace TaoWindows;

/** docs/client-ui.md §5.1.7: every unread message of every chat, as a number on the taskbar button and in the tray's tooltip. */
internal static class TaoUnreadBadge
{
    /** What fits the small mark on the taskbar button; nothing at zero. */
    internal static string Label(int total) => total switch { <= 0 => "", > 99 => "99+", _ => total.ToString(System.Globalization.CultureInfo.InvariantCulture) };

    /**
     * How much of each pixel a filled circle covers, 0–255: the mark's shape, top row first. Sixteen samples a pixel keep its
     * edge smooth at 16 pixels.
     */
    internal static byte[] Circle(int size)
    {
        const int samples = 4;
        var coverage = new byte[size * size];
        var radius = size / 2.0;
        for (var y = 0; y < size; y++)
        for (var x = 0; x < size; x++)
        {
            var inside = 0;
            for (var sy = 0; sy < samples; sy++)
            for (var sx = 0; sx < samples; sx++)
            {
                var dx = x + (sx + 0.5) / samples - radius;
                var dy = y + (sy + 0.5) / samples - radius;
                if (dx * dx + dy * dy <= radius * radius) inside++;
            }
            coverage[y * size + x] = (byte)(inside * 255 / (samples * samples));
        }
        return coverage;
    }
}

/** The taskbar button's overlay icon. The shell drops it whenever it makes the button again, so the owner re-applies it then. */
internal sealed class TaoTaskbarBadge : IDisposable
{
    private readonly IntPtr _window;
    private readonly ITaskbarList3? _taskbar;
    private IntPtr _icon;

    internal TaoTaskbarBadge(IntPtr window)
    {
        _window = window;
        try
        {
            var taskbar = (ITaskbarList3)new TaskbarList();
            taskbar.HrInit();
            _taskbar = taskbar;
        }
        catch (Exception) { /* No taskbar (a kiosk shell): the tray and the chat list still say it. */ }
    }

    /** <paramref name="description"/> is what a screen reader says for the mark. */
    internal void Show(int total, string description)
    {
        if (_taskbar is null) return;
        var previous = _icon;
        _icon = total > 0 ? Draw(TaoUnreadBadge.Label(total), Math.Clamp((int)(16 * GetDpiForWindow(_window) / 96), 16, 64)) : IntPtr.Zero;
        try { _taskbar.SetOverlayIcon(_window, _icon, _icon == IntPtr.Zero ? null : description); }
        catch (Exception) { /* Explorer is restarting; its TaskbarButtonCreated message brings the mark back. */ }
        if (previous != IntPtr.Zero) DestroyIcon(previous);
    }

    private static IntPtr Draw(string label, int size)
    {
        var header = new BitmapInfoHeader { Size = 40, Width = size, Height = -size, Planes = 1, BitCount = 32 };
        var screen = CreateCompatibleDC(IntPtr.Zero);
        var bitmap = CreateDIBSection(screen, ref header, 0, out var bits, IntPtr.Zero, 0);
        var mask = CreateBitmap(size, size, 1, 1, new byte[(size + 15) / 16 * 2 * size]);
        var font = CreateFont(-(label.Length > 2 ? size * 8 / 16 : size * 11 / 16), 0, 0, 0, 700, 0, 0, 0, 1, 0, 0, 4, 0, "Segoe UI");
        try
        {
            if (screen == IntPtr.Zero || bitmap == IntPtr.Zero || mask == IntPtr.Zero || bits == IntPtr.Zero) return IntPtr.Zero;
            var oldBitmap = SelectObject(screen, bitmap);
            var oldFont = SelectObject(screen, font);
            // White on black: what GDI leaves in a pixel is how much of it the digits cover. It writes no alpha of its own.
            SetTextColor(screen, 0x00FFFFFF);
            SetBkMode(screen, 1);
            var area = new Rect { Right = size, Bottom = size };
            DrawText(screen, label, label.Length, ref area, 0x1 | 0x4 | 0x20 | 0x100);
            GdiFlush();
            SelectObject(screen, oldFont);
            SelectObject(screen, oldBitmap);

            var pixels = new byte[size * size * 4];
            Marshal.Copy(bits, pixels, 0, pixels.Length);
            var circle = TaoUnreadBadge.Circle(size);
            for (var index = 0; index < circle.Length; index++)
            {
                var ink = pixels[index * 4 + 1];
                pixels[index * 4] = Mix(0x1C, ink);
                pixels[index * 4 + 1] = Mix(0x2B, ink);
                pixels[index * 4 + 2] = Mix(0xC4, ink); // #C42B1C, Windows' own attention red.
                pixels[index * 4 + 3] = circle[index];
            }
            Marshal.Copy(pixels, 0, bits, pixels.Length);
            var icon = new IconInfo { IsIcon = true, Mask = mask, Colour = bitmap };
            return CreateIconIndirect(ref icon);
        }
        finally
        {
            if (font != IntPtr.Zero) DeleteObject(font);
            if (mask != IntPtr.Zero) DeleteObject(mask);
            if (bitmap != IntPtr.Zero) DeleteObject(bitmap);
            if (screen != IntPtr.Zero) DeleteDC(screen);
        }
    }

    private static byte Mix(int colour, int ink) => (byte)(colour + (255 - colour) * ink / 255);

    public void Dispose()
    {
        if (_icon != IntPtr.Zero) DestroyIcon(_icon);
        _icon = IntPtr.Zero;
    }

    [ComImport, Guid("56FDF344-FD6D-11d0-958A-006097C9A090"), ClassInterface(ClassInterfaceType.None)]
    private class TaskbarList;

    /** Only SetOverlayIcon is used; the methods before it hold its place in the table. */
    [ComImport, Guid("ea1afb91-9e28-4b86-90e9-9e9f8a5eefaf"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface ITaskbarList3
    {
        void HrInit();
        void AddTab(IntPtr window);
        void DeleteTab(IntPtr window);
        void ActivateTab(IntPtr window);
        void SetActiveAlt(IntPtr window);
        void MarkFullscreenWindow(IntPtr window, [MarshalAs(UnmanagedType.Bool)] bool fullscreen);
        void SetProgressValue(IntPtr window, ulong completed, ulong total);
        void SetProgressState(IntPtr window, int state);
        void RegisterTab(IntPtr tab, IntPtr window);
        void UnregisterTab(IntPtr tab);
        void SetTabOrder(IntPtr tab, IntPtr before);
        void SetTabActive(IntPtr tab, IntPtr window, uint reserved);
        void ThumbBarAddButtons(IntPtr window, uint count, IntPtr buttons);
        void ThumbBarUpdateButtons(IntPtr window, uint count, IntPtr buttons);
        void ThumbBarSetImageList(IntPtr window, IntPtr images);
        void SetOverlayIcon(IntPtr window, IntPtr icon, [MarshalAs(UnmanagedType.LPWStr)] string? description);
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct BitmapInfoHeader
    {
        internal uint Size; internal int Width, Height; internal ushort Planes, BitCount;
        internal uint Compression, ImageSize; internal int XPerMetre, YPerMetre; internal uint Used, Important;
    }
    [StructLayout(LayoutKind.Sequential)] private struct Rect { internal int Left, Top, Right, Bottom; }
    [StructLayout(LayoutKind.Sequential)] private struct IconInfo { [MarshalAs(UnmanagedType.Bool)] internal bool IsIcon; internal int X, Y; internal IntPtr Mask, Colour; }
    [DllImport("user32.dll")] private static extern uint GetDpiForWindow(IntPtr window);
    [DllImport("user32.dll")] private static extern bool DestroyIcon(IntPtr icon);
    [DllImport("user32.dll")] private static extern IntPtr CreateIconIndirect(ref IconInfo icon);
    [DllImport("user32.dll", EntryPoint = "DrawTextW", CharSet = CharSet.Unicode)] private static extern int DrawText(IntPtr context, string text, int length, ref Rect area, uint format);
    [DllImport("gdi32.dll")] private static extern IntPtr CreateCompatibleDC(IntPtr context);
    [DllImport("gdi32.dll")] private static extern bool DeleteDC(IntPtr context);
    [DllImport("gdi32.dll")] private static extern bool DeleteObject(IntPtr item);
    [DllImport("gdi32.dll")] private static extern bool GdiFlush();
    [DllImport("gdi32.dll")] private static extern IntPtr SelectObject(IntPtr context, IntPtr item);
    [DllImport("gdi32.dll")] private static extern uint SetTextColor(IntPtr context, uint colour);
    [DllImport("gdi32.dll")] private static extern int SetBkMode(IntPtr context, int mode);
    [DllImport("gdi32.dll")] private static extern IntPtr CreateBitmap(int width, int height, uint planes, uint bits, byte[] data);
    [DllImport("gdi32.dll")] private static extern IntPtr CreateDIBSection(IntPtr context, ref BitmapInfoHeader info, uint usage, out IntPtr bits, IntPtr section, uint offset);
    [DllImport("gdi32.dll", EntryPoint = "CreateFontW", CharSet = CharSet.Unicode)]
    private static extern IntPtr CreateFont(int height, int width, int escapement, int orientation, int weight, uint italic, uint underline, uint strikeout,
        uint charset, uint outPrecision, uint clipPrecision, uint quality, uint pitch, string face);
}
