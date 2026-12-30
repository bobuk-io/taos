namespace TaoWindows;

internal static class TaoResponseBytes
{
    internal const int SmallResponseLimit = 64 * 1024;
    internal static async Task<byte[]> ReadAsync(HttpContent content, int limit, CancellationToken cancellationToken)
    {
        await using var stream = await content.ReadAsStreamAsync(cancellationToken);
        var bytes = new byte[checked(limit + 1)];
        var count = 0;
        while (count < bytes.Length)
        {
            var read = await stream.ReadAsync(bytes.AsMemory(count), cancellationToken);
            if (read == 0) break;
            count += read;
        }
        if (count > limit) throw new InvalidDataException($"Tao response exceeds {limit} bytes.");
        return bytes[..count];
    }
}
