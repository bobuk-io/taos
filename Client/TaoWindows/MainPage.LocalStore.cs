using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace TaoWindows;

/** docs/client.md "Local store encryption": the account database under the store key, its conversion and rebuild. */
public sealed partial class MainPage
{
    /** local_store_rebuilt, shown once the sync that rebuilt the store has finished. */
    private string? _localStoreNotice;

    private string LegacyDatabasePath => Path.Combine(_space.Folder, "tao.db");

    /**
     * Opens the account's database under the store key (made on the first launch of this version). The first open
     * of a plaintext database converts it off the UI thread, and a conversion that takes more than a second says
     * local_store_migrating under the loading state. A database that does not open is rebuilt from the server.
     */
    private async Task<TaoLocalStore> OpenScopedStoreAsync(string accountId, string serverUrl, bool claimLegacy)
    {
        if (claimLegacy) TaoStoreScope.ClaimLegacy(LegacyDatabasePath, serverUrl, accountId);
        var path = TaoStoreScope.Database(LegacyDatabasePath, serverUrl, accountId);
        var folder = _space.Folder;
        var opening = Task.Run(() => TaoLocalStoreOpening.OpenAsync(path, TaoLocalStoreKey.ForProcess(folder), facts: Facts));
        FrameworkElement? migrating = null;
        if (await Task.WhenAny(opening, Task.Delay(TimeSpan.FromSeconds(1))) != opening) migrating = ShowLocalStoreMigrating();
        try
        {
            var (store, rebuilt) = await opening;
            if (rebuilt) _localStoreNotice = TaoLocalStoreText.Get("local_store_rebuilt");
            return store;
        }
        finally
        {
            if (migrating is not null && Content is Panel root) root.Children.Remove(migrating);
        }
    }

    private FrameworkElement? ShowLocalStoreMigrating()
    {
        if (Content is not Panel root) return null;
        var panel = new StackPanel
        {
            HorizontalAlignment = HorizontalAlignment.Center,
            VerticalAlignment = VerticalAlignment.Center,
            Spacing = 12,
            Children =
            {
                new ProgressRing { IsActive = true },
                new TextBlock { Text = TaoLocalStoreText.Get("local_store_migrating"), HorizontalAlignment = HorizontalAlignment.Center },
            },
        };
        root.Children.Add(panel);
        return panel;
    }

    /** The notice of a rebuilt store, once, in place of the sync's own status line. */
    private string? TakeLocalStoreNotice()
    {
        var notice = _localStoreNotice;
        _localStoreNotice = null;
        return notice;
    }

    /**
     * At launch, before the account loads: the decrypted copies of the last run go, and without account keys
     * ("When a key is missing", third row) so does everything the account kept here, with the store key — but only when
     * nothing says that an account was here whose keys do not answer ("When an identity is missing").
     */
    private TaoIdentityHandle? LoadIdentityAtLaunch()
    {
        TaoTemporaryFiles.SweepSpace(_space.TemporaryFolder);
        var lost = false;
        // A damaged entry throws TaoAccountUnreadableException before anything below runs: nothing is erased.
        var identity = TaoIdentityLaunch.Load(_identityStore.LoadIdentity, () => lost = true);
        if (identity is not null || _isNewSpace) return identity;
        var othersHere = _space.MayHaveOthers();
        if (_space.WithoutIdentity(recorded: lost) == TaoSpace.Launch.Damaged)
            throw new TaoAccountUnreadableException(new InvalidOperationException(TaoText.Get("space_damaged")));
        if (lost) _identityStore.ForgetLostIdentity();
        _space.Registry.Remove(Slot, othersHere); // The account left while this build was not here to note it.
        TaoLocalStoreOpening.EraseWithoutAccount(_space.Folder, _space.TemporaryFolder);
        return null;
    }
}
