using System.ComponentModel;
using System.Runtime.InteropServices;

namespace TaoWindows;

/// <summary>Native notification-area icon; no WinForms dependency or extra message pump.</summary>
internal sealed class TaoTrayIcon : IDisposable
{
    private const uint CallbackMessage = 0x8000 + 81;
    private readonly IntPtr _window;
    private readonly Action _open;
    private readonly Action _quit;
    private readonly SubclassProc _procedure;
    private readonly uint _taskbarCreated;
    private readonly uint _taskbarButtonCreated;
    private readonly TaoTaskbarBadge _badge;
    private int _unread;
    private NotifyIconData _data;
    private bool _disposed;

    internal TaoTrayIcon(IntPtr window, Action open, Action quit)
    {
        _window = window; _open = open; _quit = quit;
        _procedure = WindowProcedure;
        _taskbarCreated = RegisterWindowMessage("TaskbarCreated");
        _taskbarButtonCreated = RegisterWindowMessage("TaskbarButtonCreated");
        _badge = new TaoTaskbarBadge(window);
        _data = new NotifyIconData
        {
            Size = (uint)Marshal.SizeOf<NotifyIconData>(), Window = window, Id = 1, Flags = 1 | 2 | 4,
            Callback = CallbackMessage, Icon = LoadImage(IntPtr.Zero, Path.Combine(AppContext.BaseDirectory, "Assets", "AppIcon.ico"), 1, 32, 32, 0x10),
            Tip = TaoText.Get("tray_tip"), Info = "", InfoTitle = ""
        };
        if (_data.Icon == IntPtr.Zero) throw new Win32Exception(Marshal.GetLastWin32Error(), TaoText.Get("tray_icon_failed"));
        if (!SetWindowSubclass(window, _procedure, (UIntPtr)81, UIntPtr.Zero)) { DestroyIcon(_data.Icon); throw new Win32Exception(Marshal.GetLastWin32Error()); }
        if (!ShellNotifyIcon(0, ref _data)) { Dispose(); throw new InvalidOperationException(TaoText.Get("tray_unavailable")); }
    }

    /** The total on the taskbar button and in the tooltip (docs/client-ui.md §5.1.7); written only when the number moves. */
    internal void SetUnread(int total)
    {
        if (_disposed || total == _unread) return;
        _unread = total;
        _data.Tip = total > 0 ? TaoText.Count("tray_unread", total) : TaoText.Get("tray_tip");
        ShellNotifyIcon(1, ref _data);
        ShowBadge();
    }

    private void ShowBadge() => _badge.Show(_unread, _unread > 0 ? TaoText.Count("tray_unread", _unread) : "");

    private IntPtr WindowProcedure(IntPtr window, uint message, IntPtr wParam, IntPtr lParam, UIntPtr id, UIntPtr data)
    {
        if (!_disposed)
        {
            if (message == _taskbarCreated) ShellNotifyIcon(0, ref _data);
            // Hiding to the tray and showing again makes a new button, without the mark.
            if (message == _taskbarButtonCreated && _unread > 0) ShowBadge();
            if (message == CallbackMessage)
            {
                // No version-4 packing: the callback's lParam is the native mouse message.
                var mouse = unchecked((uint)lParam.ToInt64());
                if (mouse is 0x0202 or 0x0203) _open();
                else if (mouse == 0x0205) ShowMenu();
                return IntPtr.Zero;
            }
        }
        return DefSubclassProc(window, message, wParam, lParam);
    }

    private void ShowMenu()
    {
        var menu = CreatePopupMenu();
        if (menu == IntPtr.Zero) return;
        try
        {
            AppendMenu(menu, 0, (UIntPtr)1, TaoText.Get("tray_open"));
            AppendMenu(menu, 0, (UIntPtr)2, TaoText.Get("tray_quit"));
            GetCursorPos(out var point);
            SetForegroundWindow(_window);
            var selected = TrackPopupMenu(menu, 0x0100 | 0x0080 | 0x0002, point.X, point.Y, 0, _window, IntPtr.Zero);
            if (selected == 1) _open();
            else if (selected == 2) _quit();
            PostMessage(_window, 0, IntPtr.Zero, IntPtr.Zero);
        }
        finally { DestroyMenu(menu); }
    }

    public void Dispose()
    {
        if (_disposed) return;
        _disposed = true;
        ShellNotifyIcon(2, ref _data);
        RemoveWindowSubclass(_window, _procedure, (UIntPtr)81);
        if (_data.Icon != IntPtr.Zero) DestroyIcon(_data.Icon);
        _badge.Dispose();
    }

    [UnmanagedFunctionPointer(CallingConvention.Winapi)]
    private delegate IntPtr SubclassProc(IntPtr window, uint message, IntPtr wParam, IntPtr lParam, UIntPtr id, UIntPtr data);
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct NotifyIconData
    {
        internal uint Size; internal IntPtr Window; internal uint Id, Flags, Callback; internal IntPtr Icon;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)] internal string Tip;
        internal uint State, StateMask;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 256)] internal string Info;
        internal uint TimeoutOrVersion;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 64)] internal string InfoTitle;
        internal uint InfoFlags; internal Guid Guid; internal IntPtr BalloonIcon;
    }
    [StructLayout(LayoutKind.Sequential)] private struct Point { internal int X, Y; }
    [DllImport("shell32.dll", EntryPoint = "Shell_NotifyIconW", CharSet = CharSet.Unicode)] [return: MarshalAs(UnmanagedType.Bool)] private static extern bool ShellNotifyIcon(uint operation, ref NotifyIconData data);
    [DllImport("user32.dll", EntryPoint = "LoadImageW", CharSet = CharSet.Unicode, SetLastError = true)] private static extern IntPtr LoadImage(IntPtr instance, string name, uint type, int width, int height, uint flags);
    [DllImport("user32.dll")] private static extern bool DestroyIcon(IntPtr icon);
    [DllImport("user32.dll", EntryPoint = "RegisterWindowMessageW", CharSet = CharSet.Unicode)] private static extern uint RegisterWindowMessage(string name);
    [DllImport("comctl32.dll", SetLastError = true)] private static extern bool SetWindowSubclass(IntPtr window, SubclassProc procedure, UIntPtr id, UIntPtr data);
    [DllImport("comctl32.dll")] private static extern bool RemoveWindowSubclass(IntPtr window, SubclassProc procedure, UIntPtr id);
    [DllImport("comctl32.dll")] private static extern IntPtr DefSubclassProc(IntPtr window, uint message, IntPtr wParam, IntPtr lParam);
    [DllImport("user32.dll")] private static extern IntPtr CreatePopupMenu();
    [DllImport("user32.dll", EntryPoint = "AppendMenuW", CharSet = CharSet.Unicode)] private static extern bool AppendMenu(IntPtr menu, uint flags, UIntPtr id, string text);
    [DllImport("user32.dll")] private static extern bool DestroyMenu(IntPtr menu);
    [DllImport("user32.dll")] private static extern bool GetCursorPos(out Point point);
    [DllImport("user32.dll")] private static extern uint TrackPopupMenu(IntPtr menu, uint flags, int x, int y, int reserved, IntPtr owner, IntPtr rectangle);
    [DllImport("user32.dll")] private static extern bool SetForegroundWindow(IntPtr window);
    [DllImport("user32.dll", EntryPoint = "PostMessageW")] private static extern bool PostMessage(IntPtr window, uint message, IntPtr wParam, IntPtr lParam);
}
