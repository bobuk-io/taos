namespace TaoWindows;

/**
 * docs/client.md "Account spaces": what one account knows of its server and of its people's keys in this process — the
 * clock offset, the key chains, the rules its server-info turned on. An identity carries its account's
 * (<see cref="TaoIdentityHandle.Facts"/>), and what signs, seals or checks takes them from there.
 */
internal sealed class TaoServerFacts
{
    /** The primary space's, and what code without an account at hand uses. */
    internal static TaoServerFacts Shared { get; } = new();

    internal TaoServerClock Clock { get; } = new();
    internal TaoKeyChainBook KeyChains { get; } = new();

    private volatile bool _bundleRequired;
    private volatile bool _signedRequired;

    /** The broker lists `key-bundle-v2`: unsigned first keys are held (TaoKeyPinning). */
    internal bool BundleRequired { get => _bundleRequired; set => _bundleRequired = value; }

    /** The broker lists `we-signed`: We seals nothing on the broker's word alone (TaoWe). */
    internal bool SignedRequired { get => _signedRequired; set => _signedRequired = value; }
}
