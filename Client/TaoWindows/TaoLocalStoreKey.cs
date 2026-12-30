using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Security.Cryptography;

namespace TaoWindows;

internal enum TaoLocalStoreKeyState { Loaded, Created, Replaced }

/**
 * docs/client.md "Local store encryption", Windows: one random 32-byte store key per account space, under DPAPI for the
 * current Windows user (CryptProtectData without UI, entropy "taos-local:v1" — what ProtectedData.Protect does with
 * DataProtectionScope.CurrentUser) in LocalState\local-store.key. A DPAPI blob opens only for this user on this
 * machine and never roams, unlike a Credential Vault entry. The keys are read once per process and kept in memory.
 */
internal static class TaoLocalStoreKey
{
    internal const string FileName = "local-store.key";
    private const int UiForbidden = 0x1;
    private static readonly byte[] Entropy = "taos-local:v1"u8.ToArray();
    private static readonly object Gate = new();

    /** The store keys read in this process, one per account space, by their file. */
    private static readonly Dictionary<string, TaoLocalSeal> Loaded = new(StringComparer.OrdinalIgnoreCase);

    /** The store key of the space in <paramref name="folder"/>: loaded or made on first use, then kept. */
    internal static TaoLocalSeal ForProcess(string folder)
    {
        lock (Gate)
        {
            var path = Path.GetFullPath(Path.Combine(folder, FileName));
            if (Loaded.TryGetValue(path, out var loaded)) return loaded;
            var (seal, _) = LoadOrCreate(folder);
            Loaded[path] = seal;
            return seal;
        }
    }

    /**
     * The key in <paramref name="folder"/>, or a new one. A key file DPAPI cannot open (another Windows user or
     * machine, a password reset that lost the user's DPAPI master key, a damaged file) is replaced by a new key:
     * what was sealed with the old one cannot be read either way, and the stores rebuild ("When a key is missing").
     */
    internal static (TaoLocalSeal Seal, TaoLocalStoreKeyState State) LoadOrCreate(string folder, string fileName = FileName)
    {
        var path = Path.Combine(folder, fileName);
        for (var attempt = 0; ; attempt++)
        {
            if (File.Exists(path))
            {
                byte[]? key = null;
                // Only DPAPI's refusal replaces the key; a file the system holds busy is an error, not a lost key.
                try { key = Unprotect(File.ReadAllBytes(path)); }
                catch (CryptographicException) { }
                if (key is { Length: TaoLocalSeal.KeyLength })
                {
                    try { return (new TaoLocalSeal(key), TaoLocalStoreKeyState.Loaded); }
                    finally { CryptographicOperations.ZeroMemory(key); }
                }
                if (key is not null) CryptographicOperations.ZeroMemory(key);
                return (Write(path, replace: true), TaoLocalStoreKeyState.Replaced);
            }
            try { return (Write(path, replace: false), TaoLocalStoreKeyState.Created); }
            catch (IOException) when (attempt < 3 && File.Exists(path)) { /* Another process made it first: read that one. */ }
        }
    }

    /**
     * The key in <paramref name="folder"/> as it is, never made and never replaced: null when there is no file, a
     * <see cref="CryptographicException"/> when DPAPI refuses it.
     */
    internal static TaoLocalSeal? Open(string folder, string fileName)
    {
        var path = Path.Combine(folder, fileName);
        if (!File.Exists(path)) return null;
        var key = Unprotect(File.ReadAllBytes(path));
        try { return key.Length == TaoLocalSeal.KeyLength ? new TaoLocalSeal(key) : throw new CryptographicException("The key file is damaged."); }
        finally { CryptographicOperations.ZeroMemory(key); }
    }

    /** The key goes with everything it sealed (a wipe, or no account keys left: "When a key is missing", third row). */
    internal static void Erase(string folder, string fileName = FileName)
    {
        lock (Gate)
        {
            var path = Path.Combine(folder, fileName);
            if (fileName == FileName) TaoLocalSeal.Process = null;
            Loaded.Remove(Path.GetFullPath(path));
            if (File.Exists(path)) File.Delete(path);
        }
    }

    /** Written, then read back and compared before anything is sealed with it (docs/client.md "Migration", step 1). */
    private static TaoLocalSeal Write(string path, bool replace)
    {
        var key = RandomNumberGenerator.GetBytes(TaoLocalSeal.KeyLength);
        try
        {
            Directory.CreateDirectory(Path.GetDirectoryName(path)!);
            var temporary = path + "." + Guid.NewGuid().ToString("N") + ".tmp";
            try
            {
                using (var stream = new FileStream(temporary, FileMode.CreateNew, FileAccess.Write, FileShare.None))
                {
                    stream.Write(Protect(key));
                    stream.Flush(flushToDisk: true);
                }
                File.Move(temporary, path, overwrite: replace);
            }
            finally { if (File.Exists(temporary)) File.Delete(temporary); }
            var stored = Unprotect(File.ReadAllBytes(path));
            try
            {
                if (!CryptographicOperations.FixedTimeEquals(stored, key)) throw new CryptographicException("The store key did not read back.");
            }
            finally { CryptographicOperations.ZeroMemory(stored); }
            return new TaoLocalSeal(key);
        }
        finally { CryptographicOperations.ZeroMemory(key); }
    }

    internal static byte[] Protect(byte[] plaintext) => Transform(plaintext, protect: true);
    internal static byte[] Unprotect(byte[] protectedBytes) => Transform(protectedBytes, protect: false);

    private static byte[] Transform(byte[] input, bool protect)
    {
        var inputBlob = Blob(input);
        var entropyBlob = Blob(Entropy);
        var output = default(DataBlob);
        try
        {
            var done = protect
                ? CryptProtectData(ref inputBlob, null, ref entropyBlob, IntPtr.Zero, IntPtr.Zero, UiForbidden, out output)
                : CryptUnprotectData(ref inputBlob, IntPtr.Zero, ref entropyBlob, IntPtr.Zero, IntPtr.Zero, UiForbidden, out output);
            if (!done) throw new CryptographicException("DPAPI refused the local store key.", new Win32Exception(Marshal.GetLastWin32Error()));
            var result = new byte[output.Size];
            Marshal.Copy(output.Data, result, 0, output.Size);
            return result;
        }
        finally
        {
            Free(inputBlob);
            Free(entropyBlob);
            if (output.Data != IntPtr.Zero)
            {
                ZeroUnmanaged(output);
                LocalFree(output.Data);
            }
        }
    }

    private static DataBlob Blob(byte[] bytes)
    {
        var data = Marshal.AllocHGlobal(Math.Max(1, bytes.Length));
        Marshal.Copy(bytes, 0, data, bytes.Length);
        return new DataBlob { Size = bytes.Length, Data = data };
    }

    private static void Free(DataBlob blob)
    {
        ZeroUnmanaged(blob);
        Marshal.FreeHGlobal(blob.Data);
    }

    private static void ZeroUnmanaged(DataBlob blob)
    {
        for (var index = 0; index < blob.Size; index++) Marshal.WriteByte(blob.Data, index, 0);
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct DataBlob
    {
        public int Size;
        public IntPtr Data;
    }

    [DllImport("crypt32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    private static extern bool CryptProtectData(ref DataBlob dataIn, string? description, ref DataBlob entropy,
        IntPtr reserved, IntPtr prompt, int flags, out DataBlob dataOut);

    [DllImport("crypt32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    private static extern bool CryptUnprotectData(ref DataBlob dataIn, IntPtr description, ref DataBlob entropy,
        IntPtr reserved, IntPtr prompt, int flags, out DataBlob dataOut);

    [DllImport("kernel32.dll")]
    private static extern IntPtr LocalFree(IntPtr memory);
}
