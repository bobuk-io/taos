namespace TaoWindows;

/** The account spaces of this PC as the running client opens them (docs/client.md "Account spaces"). */
internal static class TaoThisPc
{
    private static readonly Lazy<ITaoKeyVault> SharedVault = new(() => new TaoCredentialVault());
    private static readonly Lazy<TaoAccountRegistryFile> SharedRegistry = new(() => new TaoAccountRegistryFile(TaoAppData.Current.LocalFolder.Path));

    internal static ITaoKeyVault Vault => SharedVault.Value;
    internal static TaoAccountRegistryFile Registry => SharedRegistry.Value;

    internal static TaoSpace Space(string slot) => new(slot, TaoAppData.Current.LocalFolder.Path, TaoAppData.Current.TemporaryFolder.Path,
        TaoAppData.Current.LocalSettings.Values, Vault, Registry);
}
