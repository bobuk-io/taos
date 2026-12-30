using System.Runtime.InteropServices;

namespace TaoWindows;

/// <summary>
/// docs/client.md "Someone at the device": whether a person is at this PC to read. The active window alone is not
/// enough — it stays active behind the lock screen and on a PC nobody has touched for an hour, and the open chat
/// then marked every arrival read and sent its sender a read receipt nobody had earned.
/// </summary>
internal static class TaoUserPresence
{
    /// <summary>No input for this long and nobody is reading; the first touch after it reads the chat on screen.</summary>
    internal static readonly TimeSpan IdleLimit = TimeSpan.FromMinutes(2);

    /// <summary>How often MainWindow looks again, for the idle clock and the lock screen.</summary>
    internal static readonly TimeSpan PollInterval = TimeSpan.FromSeconds(5);

    internal static bool IsPresent => Decide(IsWorkstationLocked(), SinceLastInput());

    internal static bool Decide(bool locked, TimeSpan sinceLastInput) => !locked && sinceLastInput < IdleLimit;

    /// <summary>Time since the last keyboard or mouse input in this session; zero when Windows cannot say.</summary>
    internal static TimeSpan SinceLastInput()
    {
        var info = new LastInputInfo { Size = (uint)Marshal.SizeOf<LastInputInfo>() };
        if (!GetLastInputInfo(ref info)) return TimeSpan.Zero;
        // Both are 32-bit tick counts; unsigned subtraction survives their wrap every 49.7 days.
        return TimeSpan.FromMilliseconds(unchecked((uint)Environment.TickCount - info.Time));
    }

    /// <summary>The lock screen (and a switched-away user) owns the input desktop; ours is "Default".</summary>
    internal static bool IsWorkstationLocked()
    {
        var desktop = OpenInputDesktop(0, false, DesktopReadObjects);
        if (desktop == IntPtr.Zero) return true;
        try
        {
            var name = new char[256];
            if (!GetUserObjectInformation(desktop, UoiName, name, (uint)(name.Length * sizeof(char)), out _)) return false;
            return !string.Equals(new string(name).TrimEnd('\0'), "Default", StringComparison.OrdinalIgnoreCase);
        }
        finally
        {
            CloseDesktop(desktop);
        }
    }

    private const uint DesktopReadObjects = 0x0001;
    private const int UoiName = 2;

    [StructLayout(LayoutKind.Sequential)]
    private struct LastInputInfo
    {
        public uint Size;
        public uint Time;
    }

    [DllImport("user32.dll")] [return: MarshalAs(UnmanagedType.Bool)] private static extern bool GetLastInputInfo(ref LastInputInfo info);
    [DllImport("user32.dll", SetLastError = true)] private static extern IntPtr OpenInputDesktop(uint flags, [MarshalAs(UnmanagedType.Bool)] bool inherit, uint access);
    [DllImport("user32.dll", EntryPoint = "GetUserObjectInformationW", CharSet = CharSet.Unicode, SetLastError = true)] [return: MarshalAs(UnmanagedType.Bool)] private static extern bool GetUserObjectInformation(IntPtr handle, int index, [Out] char[] info, uint length, out uint needed);
    [DllImport("user32.dll")] [return: MarshalAs(UnmanagedType.Bool)] private static extern bool CloseDesktop(IntPtr desktop);
}
