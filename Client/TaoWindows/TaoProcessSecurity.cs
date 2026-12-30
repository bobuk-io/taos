using System.ComponentModel;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;

namespace TaoWindows;

internal static class TaoProcessSecurity
{
    internal static bool IsElevated
    {
        get
        {
            if (!OpenProcessToken(GetCurrentProcess(), 0x0008, out var token)) throw new Win32Exception(Marshal.GetLastWin32Error());
            using (token)
            {
                if (!GetTokenInformation(token, 20, out var elevated, sizeof(int), out _)) throw new Win32Exception(Marshal.GetLastWin32Error());
                return elevated != 0;
            }
        }
    }

    [DllImport("kernel32.dll")] private static extern IntPtr GetCurrentProcess();
    [DllImport("advapi32.dll", SetLastError = true)] private static extern bool OpenProcessToken(IntPtr process, uint access, out SafeAccessTokenHandle token);
    [DllImport("advapi32.dll", SetLastError = true)] private static extern bool GetTokenInformation(SafeAccessTokenHandle token, int kind, out int value, int length, out int returnedLength);
}
