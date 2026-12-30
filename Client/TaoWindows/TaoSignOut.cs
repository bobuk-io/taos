using System.Net.Http;

namespace TaoWindows;

/**
 * docs/client.md "Signing out" (docs/protocol.md "Signing out"): this device leaves the account. The owner confirms, the
 * list of devices says how hard the warning must be, the server forgets the device, and only then the space is erased.
 */
internal static class TaoSignOut
{
    internal const string Capability = "device-sign-out";
    /** Set before the request goes: from then on 403 device_signed_out is the answer to it. */
    internal const string FlagKey = "signing-out";

    internal enum Step
    {
        /** sign_out_text: another device keeps the account. */
        Ask,
        /** sign_out_last_device: the hard warning. */
        AskLast,
        /** The server did not answer: erase here all the same, or later. */
        Offline,
        /** The server forgot this device. */
        Finished,
        /** The refusal has a screen of its own (frozen, erased, deleted, keys left out). */
        Elsewhere,
        Failed,
    }

    /** The hard warning is due when nobody else would keep the account; a device being erased does not. */
    internal static Step First(TaoDevices devices) =>
        devices.Devices.Any(device => !device.ThisDevice && device.Wipe is null) ? Step.Ask : Step.AskLast;

    /** <paramref name="sent"/>: a sign-out of this PC went out before; without one a 403 device_signed_out is an error and erases nothing. */
    internal static Step After(Exception error, bool sent) => error switch
    {
        HttpRequestException { StatusCode: null } or TaskCanceledException or TimeoutException => Step.Offline,
        _ => TaoBrokerError.Of(error) switch
        {
            "device_signed_out" when sent => Step.Finished,
            "last_device" => Step.AskLast,
            "device_wiped" or TaoFreeze.ErrorCode or "key_rotated" => Step.Elsewhere,
            _ => error is HttpRequestException { StatusCode: System.Net.HttpStatusCode.Gone } ? Step.Elsewhere : Step.Failed,
        },
    };
}

internal sealed partial class TaoServerClient
{
    /** POST /v1/devices/{own}/sign-out. <paramref name="lastDevice"/> only after the person confirmed the hard warning. */
    internal async Task SignOutAsync(bool lastDevice, CancellationToken cancellationToken = default)
    {
        using var response = await SendAsync(HttpMethod.Post, $"/v1/devices/{Uri.EscapeDataString(_deviceId)}/sign-out",
            lastDevice ? "{\"last_device\":true}"u8.ToArray() : "{}"u8.ToArray(), cancellationToken);
        await EnsureSuccessAsync(response, cancellationToken);
    }
}
