using System.Text.Json;
using System.Text.Json.Nodes;

namespace TaoWindows;

/**
 * docs/protocol.md "Signed orders" on Windows' server client: the account signs its own wipe orders and deletion
 * statements; the server admin's PC reads and signs the admin's unsigned ones; and a stopped account (an unconfirmed
 * order, a device left out of a key reissue) sends nothing — every signed request fails before it is made, but the one
 * recheck and the wipe acknowledgement.
 */
internal sealed partial class TaoServerClient
{
    /** A refusal carrying an order and its signer's key chain is bigger than an ordinary error; still small. */
    private const int OrderResponseLimit = 256 * 1024;

    private static readonly AsyncLocal<bool> Bypass = new();

    /** Asked before every signed request: true while this account stands stopped on this PC. */
    internal Func<bool>? Stopped { get; set; }

    private void ThrowIfStopped()
    {
        if (!Bypass.Value && Stopped?.Invoke() == true) throw new TaoAccountStoppedException();
    }

    /** For the scope's requests (on this async flow only), a stopped account still sends. */
    private static IDisposable AllowWhileStopped()
    {
        var previous = Bypass.Value;
        Bypass.Value = true;
        return new Restore(() => Bypass.Value = previous);
    }

    private sealed class Restore(Action action) : IDisposable
    {
        public void Dispose() => action();
    }

    private string OwnAccountId => TaoCore.ReadPublicIdentity(_identity).AccountId;

    /** {"order": …}: the wipe of another device of this account, signed by it now. */
    private byte[] SignedWipeBody(string deviceId) => System.Text.Encoding.UTF8.GetBytes(new JsonObject
    {
        ["order"] = JsonNode.Parse(TaoCore.WipeOrderJson(_identity, OwnAccountId, deviceId, TaoSignedOrders.ByAccount, Facts.Clock.NowMillis())),
    }.ToJsonString());

    /** {"statement": …}: this account's deletion, signed by it now. */
    private byte[] SignedDeletionBody() => System.Text.Encoding.UTF8.GetBytes(new JsonObject
    {
        ["statement"] = JsonNode.Parse(TaoCore.DeletionStatementJson(_identity, OwnAccountId, TaoSignedOrders.ByAccount, Facts.Clock.NowMillis())),
    }.ToJsonString());

    /**
     * The recheck of an unconfirmed order (docs/client.md "Signed orders"): one GET /v1/devices, sent although the account
     * is stopped. A 403 with an order or a 410 with a statement reach the events as from any request; true on 200 (the
     * broker lifted the refusal), false for any other refusal; a transport failure throws.
     */
    internal async Task<bool> CheckOrderAsync(CancellationToken cancellationToken = default)
    {
        using var bypass = AllowWhileStopped();
        using var response = await SendAsync(HttpMethod.Get, "/v1/devices", [], cancellationToken);
        return response.IsSuccessStatusCode;
    }

    /** GET /v1/server-admin/wipe-orders: what waits for the admin's signature (docs/protocol.md "Signed orders"). */
    internal async Task<TaoUnsignedOrders> GetUnsignedOrdersAsync(CancellationToken cancellationToken = default)
    {
        using var response = await SendAsync(HttpMethod.Get, "/v1/server-admin/wipe-orders", [], cancellationToken);
        await EnsureSuccessAsync(response, cancellationToken);
        return TaoUnsignedOrders.Parse(System.Text.Encoding.UTF8.GetString(await TaoResponseBytes.ReadAsync(response.Content, 1024 * 1024, cancellationToken)));
    }

    /** PUT …/devices/{id}/wipe/order: the admin's order, signed with this account's key at the time the broker stored. */
    internal async Task SignWipeOrderAsync(TaoUnsignedWipe wipe, CancellationToken cancellationToken = default)
    {
        var body = new JsonObject { ["order"] = JsonNode.Parse(TaoCore.WipeOrderJson(_identity, wipe.AccountId, wipe.DeviceId, TaoSignedOrders.ByAdmin, wipe.OrderedAt)) };
        using var response = await SendAsync(HttpMethod.Put,
            $"/v1/server-admin/accounts/{Uri.EscapeDataString(wipe.AccountId)}/devices/{Uri.EscapeDataString(wipe.DeviceId)}/wipe/order",
            System.Text.Encoding.UTF8.GetBytes(body.ToJsonString()), cancellationToken);
        await EnsureSuccessAsync(response, cancellationToken);
    }

    /** PUT …/accounts/{id}/statement: the admin's deletion, signed likewise. */
    internal async Task SignDeletionAsync(TaoUnsignedDeletion deletion, CancellationToken cancellationToken = default)
    {
        var body = new JsonObject { ["statement"] = JsonNode.Parse(TaoCore.DeletionStatementJson(_identity, deletion.AccountId, TaoSignedOrders.ByAdmin, deletion.DeletedAt)) };
        using var response = await SendAsync(HttpMethod.Put, $"/v1/server-admin/accounts/{Uri.EscapeDataString(deletion.AccountId)}/statement",
            System.Text.Encoding.UTF8.GetBytes(body.ToJsonString()), cancellationToken);
        await EnsureSuccessAsync(response, cancellationToken);
    }
}

/** Thrown by every request of a stopped account: nothing leaves this PC while the stop screen's question stands. */
internal sealed class TaoAccountStoppedException()
    : InvalidOperationException(TaoText.Get("orders_stopped"));
