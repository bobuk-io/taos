using Windows.Devices.Enumeration;

namespace TaoWindows;

/** The media layer of calls: LiveKit's own library, Windows' microphone, speaker and cameras. */
internal sealed class TaoLiveKitMedia : ITaoCallMedia, ITaoCallDevices
{
    private readonly TaoLiveKitClient _client;
    private readonly TaoCallCameras _cameras = new();

    private TaoLiveKitMedia(TaoLiveKitClient client) => _client = client;

    /** Before the first window. Without the switch or a library that works TaoCallMedia.Current stays null: no call is offered. */
    internal static void Start()
    {
        if (!TaoCallMedia.IsSwitchedOn || TaoCallMedia.Current is not null) return;
        try
        {
            if (TaoLiveKitClient.Start(TaoLiveKitNative.Start) is { } client) TaoCallMedia.Current = new TaoLiveKitMedia(client);
        }
        catch (Exception) { /* A PC without the media parts of Windows has no calls. */ }
    }

    /** At the end of the process, after the calls were hung up. */
    internal static void Stop()
    {
        if (TaoCallMedia.Current is null) return;
        TaoCallMedia.Current = null;
        TaoLiveKitNative.Stop(TimeSpan.FromSeconds(2));
    }

    // Windows asks nobody on behalf of a program without a package: Settings has one switch for all of them.
    public bool IsMicrophoneAllowed => IsAllowed(DeviceClass.AudioCapture);
    public Task<bool> RequestMicrophoneAsync() => Task.FromResult(IsMicrophoneAllowed);
    public Task<bool> RequestCameraAsync() => Task.FromResult(IsAllowed(DeviceClass.VideoCapture));
    public bool HasCamera => _cameras.Any;

    public ITaoCallRoom CreateRoom(ITaoCallRoomListener listener) => new TaoLiveKitRoom(_client, this, listener);
    public ITaoCallCamera CreateCamera(string deviceId) => new TaoCallCapture(deviceId, CreatePicture());
    public Task<IReadOnlyList<(string Id, string Name)>> ListCamerasAsync() => TaoCallCameras.ListAsync();

    public ITaoCallSound CreateSound() => new TaoCallAudio();
    public ITaoCallPictureSink CreatePicture() => new TaoCallPicture();

    /** Only a plain no counts: what Windows does not know is found out by opening the device. */
    private static bool IsAllowed(DeviceClass devices)
    {
        try { return DeviceAccessInformation.CreateFromDeviceClass(devices).CurrentStatus is not (DeviceAccessStatus.DeniedByUser or DeviceAccessStatus.DeniedBySystem); }
        catch (Exception) { return true; }
    }
}
