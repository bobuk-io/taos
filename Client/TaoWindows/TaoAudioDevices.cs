using Windows.Devices.Enumeration;
using Windows.Media.Devices;
using Windows.Media.Playback;

namespace TaoWindows;

internal sealed record TaoAudioDevice(string Id, string Name);
internal static class TaoAudioDevices
{
    internal static async Task<List<TaoAudioDevice>> ListAsync(bool capture, string selected)
    {
        var result = new List<TaoAudioDevice> { new("", TaoText.Get("audio_default")) };
        foreach (var device in await DeviceInformation.FindAllAsync(capture ? MediaDevice.GetAudioCaptureSelector() : MediaDevice.GetAudioRenderSelector()))
            result.Add(new(device.Id, device.Name));
        if (selected.Length > 0 && !result.Any(device => device.Id == selected)) result.Add(new(selected, TaoText.Get("audio_missing")));
        return result;
    }

    internal static async Task ApplySpeakerAsync(MediaPlayer? player)
    {
        if (player is null) throw new InvalidOperationException(TaoText.Get("audio_not_ready"));
        var id = TaoClientPreferences.Speaker;
        if (id.Length == 0) { player.AudioDevice = null; return; }
        try
        {
            var device = await DeviceInformation.CreateFromIdAsync(id);
            if (device is null) throw new InvalidOperationException("Device not found.");
            player.AudioDevice = device;
        }
        catch (Exception error) { throw new InvalidOperationException(TaoText.Get("audio_speaker_missing"), error); }
    }
}
