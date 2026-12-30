using System.Runtime.InteropServices;

namespace TaoWindows;

/// <summary>
/// Tao's sound for a new message while the window is behind others: knocks of a wooden fish falling to the tonic,
/// <c>Assets\tao.wav</c> (docs/notification-sounds.md). Like the broker's push alerts it is only for
/// messages sent to notify, and a sender knocks at most once every 3 seconds, as a chat's notification does on the
/// phones (docs/client.md "Notifications").
/// </summary>
internal static class TaoNotificationSound
{
    private static readonly TimeSpan PerSender = TimeSpan.FromSeconds(3);
    private static readonly Dictionary<string, DateTime> LastSounded = new();

    /// <summary>Whether the window is the active, shown one; MainWindow keeps it current.</summary>
    internal static bool WindowActive { get; set; } = true;

    /// <summary>
    /// Whether someone is reading the window: it is the active one and a person is at the PC (TaoUserPresence: not
    /// locked, not idle for two minutes). The chat on screen is read, and its sender told so, only then.
    /// </summary>
    internal static bool WindowInFront => WindowActive && (MainWindow.IsUiCheck || TaoUserPresence.IsPresent);

    /// <summary>Plays once for a poll that brought messages from <paramref name="senders"/> to the account of <paramref name="slot"/>, unless <paramref name="inFront"/> says someone is reading them.</summary>
    internal static void Sound(string slot, IReadOnlyCollection<string> senders, Func<string, TaoNotificationSounds.Sound>? resolveSound, bool inFront)
    {
        if (inFront || senders.Count == 0 || _ringing) return; // A knock would cut the ringing off.
        var now = DateTime.UtcNow;
        var due = senders.Where(sender => !LastSounded.TryGetValue(slot + " " + sender, out var last) || now - last >= PerSender).ToList();
        if (due.Count == 0) return;
        var chosen = resolveSound?.Invoke(due[0]);
        var candidate = chosen is not null
            ? Path.Combine(AppContext.BaseDirectory, "Assets", "Sounds", chosen.FileName)
            : null;
        var path = candidate is not null && File.Exists(candidate)
            ? candidate
            : Path.Combine(AppContext.BaseDirectory, "Assets", "tao.wav");
        if (!File.Exists(path)) return;
        foreach (var sender in due) LastSounded[slot + " " + sender] = now;
        PlaySound(path, IntPtr.Zero, SndAsync | SndNoDefault | SndFilename);
    }

    private static bool _ringing;

    /** A call rings here (Tao's knocks), or there (<paramref name="ringback"/>: the harmonic the caller hears), until <see cref="StopRing"/>. */
    internal static void Ring(bool ringback)
    {
        if (_ringing) return;
        if (ringback)
        {
            _ringing = true;
            TaoRingback.Start();
            return;
        }
        var path = Path.Combine(AppContext.BaseDirectory, "Assets", "tao.wav");
        if (!File.Exists(path)) return;
        _ringing = true;
        PlaySound(path, IntPtr.Zero, SndAsync | SndNoDefault | SndFilename | SndLoop);
    }

    internal static void StopRing()
    {
        if (!_ringing) return;
        _ringing = false;
        TaoRingback.Stop();
        PlaySound(null, IntPtr.Zero, 0);
    }

    private const uint SndLoop = 0x0008;
    private const uint SndAsync = 0x0001;
    private const uint SndNoDefault = 0x0002;
    private const uint SndFilename = 0x00020000;

    [DllImport("winmm.dll", CharSet = CharSet.Unicode)]
    private static extern bool PlaySound(string? sound, IntPtr module, uint flags);
}
