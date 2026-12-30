using System.Text.Json;

namespace TaoWindows;

/**
 * docs/protocol.md "Payload kinds a client does not know": a decrypted v1 JSON object whose kind this client does not
 * handle is acknowledged like any delivered message, never shown as text and never notified. Plaintext that is not
 * such an object is still a text message.
 */
internal static class TaoPayloadKinds
{
    private static readonly HashSet<string> Handled = new(StringComparer.Ordinal)
    {
        "tao-silence-message", "tao-silence-stream", "tao-silence-reaction", "tao-silence-edit", "tao-silence-read",
        "tao-silence-delete", "tao-silence-iam", "tao-silence-secret-request", "tao-silence-secret-response",
        "tao-silence-file-grant", TaoLocationUpdate.Kind
    };

    internal static bool IsUnknown(string plaintext)
    {
        if (!plaintext.StartsWith('{'))
        {
            return false;
        }

        try
        {
            using var document = JsonDocument.Parse(plaintext);
            var root = document.RootElement;
            return root.ValueKind == JsonValueKind.Object
                && root.TryGetProperty("version", out var version)
                && version.ValueKind == JsonValueKind.String && version.GetString() == "v1"
                && root.TryGetProperty("kind", out var kind)
                && !(kind.ValueKind == JsonValueKind.String && Handled.Contains(kind.GetString()!));
        }
        catch (JsonException)
        {
            return false;
        }
    }
}
