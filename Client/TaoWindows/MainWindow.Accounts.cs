using Microsoft.UI.Dispatching;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;

namespace TaoWindows;

/**
 * docs/client.md "Several accounts" on Windows: one MainPage per account space, each with its own session, queue and errors,
 * all of them running; the window shows one. The window decides which, adds and takes away spaces, and gives a
 * notification, a link and the badge to the right one.
 */
public sealed partial class MainWindow
{
    /** In the switcher's order; never empty once OpenAccounts ran. */
    private readonly List<MainPage> _pages = [];
    /** Add Account: a space that has no account yet. */
    private MainPage? _adding;
    private MainPage _shown = null!;
    /** The registry as last read: the names people gave their accounts. */
    private TaoAccountRegistry _known = TaoAccountRegistry.Empty;
    private readonly SemaphoreSlim _linkGate = new(1, 1);

    internal bool HasSeveral => _pages.Count > 1;
    internal bool IsShown(MainPage page) => ReferenceEquals(page, _shown);

    // ---- the launch ----

    private void OpenAccounts()
    {
        var registry = TaoThisPc.Registry;
        var (_, known) = registry.Read();
        var identities = TaoThisPc.Vault.Slots();
        bool primaryRecorded;
        try { primaryRecorded = TaoAppData.Current.LocalSettings.Values["account-id"] is string; }
        catch (Exception) { primaryRecorded = true; } // Unreadable settings are never "no account": its page says so.
        var slots = TaoSpaces.AtLaunch(known, identities, primaryRecorded);
        foreach (var slot in TaoSpaces.Leftovers(TaoAppData.Current.LocalFolder.Path, known, identities, slots.ToList()))
        {
            try { TaoThisPc.Space(slot).Erase(keepingOthers: true); }
            catch (Exception) { /* Still held open: the next launch takes it. */ }
        }
        if (!slots.Contains(TaoAccountSlot.Primary))
        {
            // The primary account was deleted while others stayed: what was held open then goes now.
            try { _ = TaoAccountCleanup.Retry(TaoAppData.Current.LocalFolder.Path, TaoAppData.Current.LocalSettings.Values); }
            catch (Exception) { /* The next launch tries again. */ }
        }
        foreach (var slot in slots) _pages.Add(OpenPage(TaoThisPc.Space(slot), isNew: false));
        ReadRegistry();
        _shown = _pages.FirstOrDefault(page => page.Slot == known?.Active) ?? _pages[0];
        foreach (var page in _pages) page.SetShown(ReferenceEquals(page, _shown));
        ShowAccounts();
        TellErased();
        // A hidden page raises no event of its own that a session could start from.
        DispatcherQueue.TryEnqueue(DispatcherQueuePriority.Low, () =>
        {
            foreach (var page in _pages.ToList()) _ = page.StartOnceAsync();
        });
    }

    private MainPage OpenPage(TaoSpace space, bool isNew)
    {
        var page = new MainPage(space, isNew) { Host = this };
        PagesHost.Children.Add(page);
        return page;
    }

    private void ReadRegistry()
    {
        if (TaoThisPc.Registry.Read().Registry is { } known) _known = known;
    }

    // ---- which one is shown ----

    private void Show(MainPage page)
    {
        if (ReferenceEquals(page, _shown)) return;
        var previous = _shown;
        _shown = page;
        previous.SetShown(false);
        page.SetShown(true);
        ShowAccounts();
    }

    /** The account the person chose. A dialog of the present one stays with it, so nothing changes under it. */
    internal void Activate(MainPage page)
    {
        if (!_pages.Contains(page) || HasDialog()) return;
        if (_adding is not null && !CancelAdding()) return;
        if (ReferenceEquals(page, _shown)) return;
        Show(page);
        TaoThisPc.Registry.Update(registry => registry with { Active = page.Slot });
        ReadRegistry();
    }

    /** A dialog is over the window; a menu or a tooltip is not one. */
    private bool HasDialog() => Content?.XamlRoot is { } root
        && VisualTreeHelper.GetOpenPopupsForXamlRoot(root).Any(popup => popup.Child is ContentDialog);

    private async Task WithoutDialogAsync()
    {
        while (HasDialog()) await Task.Delay(200);
    }

    /** Ctrl+1…Ctrl+5. */
    private void AccountKey_Invoked(KeyboardAccelerator sender, KeyboardAcceleratorInvokedEventArgs args)
    {
        var position = sender.Key - Windows.System.VirtualKey.Number1;
        if (!HasSeveral || position < 0 || position >= _pages.Count) return;
        args.Handled = true;
        Activate(_pages[position]);
    }

    private TaoAccountSpace? EntryOf(MainPage page) => _known.Of(page.Slot);

    /** The person's own name for the account; without one, the name its server knows. */
    internal string? TitleOf(MainPage page) => EntryOf(page)?.Title;
    internal string LocalNameOf(MainPage page) => EntryOf(page)?.LocalName ?? "";

    /** Its line in a notification and over the composer, only with several accounts. */
    internal string? TitleAmongSeveral(MainPage page) => HasSeveral ? TitleOf(page) : null;

    internal void SetLocalName(MainPage page, string name)
    {
        var trimmed = name.Trim();
        if (trimmed.Length > TaoAccountSpace.LocalNameLimit) trimmed = trimmed[..TaoAccountSpace.LocalNameLimit];
        TaoThisPc.Registry.Update(registry => registry.With(page.Slot, space => space with { LocalName = trimmed.Length == 0 ? null : trimmed }));
        ReadRegistry();
        ShowAccounts();
    }

    /** The PC's appearance changed: every page takes it. */
    internal void ApplyAppearance()
    {
        foreach (var page in _pages) page.ApplyAppearance();
        _adding?.ApplyAppearance();
    }

    /** The bar over a page that covers its account, the dots, the badge and the names. */
    internal void ShowAccounts()
    {
        if (_shown is null) return;
        AddAccountBar.Visibility = _adding is not null ? Visibility.Visible : Visibility.Collapsed;
        CoveredBar.Visibility = _adding is null && HasSeveral && _shown.CoversAccount ? Visibility.Visible : Visibility.Collapsed;
        CoveredTitle.Text = TitleOf(_shown) ?? "";
        foreach (var page in _pages) page.ShowAmongAccounts(TitleAmongSeveral(page), _pages.Any(other => !ReferenceEquals(other, page) && other.UnreadTotal > 0));
        ShowUnread(_pages.Sum(page => page.UnreadTotal));
    }

    private void CoveredAccounts_Click(object sender, RoutedEventArgs args) => OpenAccountMenu((FrameworkElement)sender);

    /** "Work — host (3)" with a check mark, then Add Account…. */
    internal void OpenAccountMenu(FrameworkElement anchor)
    {
        var menu = new MenuFlyout();
        for (var index = 0; index < _pages.Count; index++)
        {
            var page = _pages[index];
            var server = EntryOf(page) is { } entry ? " — " + TaoServerAddress.Host(entry.ServerUrl) : "";
            var unread = page.UnreadTotal > 0 ? $" ({page.UnreadTotal})" : "";
            var item = new ToggleMenuFlyoutItem
            {
                Text = (TitleOf(page) ?? TaoText.Get("account_unnamed")) + server + unread, IsChecked = ReferenceEquals(page, _shown),
                KeyboardAcceleratorTextOverride = HasSeveral ? $"Ctrl+{index + 1}" : "",
            };
            item.Click += (_, _) => Activate(page);
            menu.Items.Add(item);
        }
        menu.Items.Add(new MenuFlyoutSeparator());
        var add = new MenuFlyoutItem { Text = TaoText.Get("account_add") + "…" };
        add.Click += (_, _) => AddAccountPage();
        menu.Items.Add(add);
        menu.ShowAt(anchor);
    }

    // ---- Add Account ----

    /**
     * The page the next account goes to: the shown one while it has none, else the first run in a space of its own, under
     * a bar with Cancel. Null when this PC is full (accounts_limit).
     */
    internal MainPage? AddAccountPage()
    {
        if (_adding is not null) return _adding;
        if (_shown.IsEmpty) return _shown;
        if (_pages.FirstOrDefault(page => page.IsEmpty) is { } empty) { Show(empty); return empty; }
        if (_pages.Count >= TaoAccountRegistry.Limit)
        {
            Tell(TaoText.Count("accounts_limit", _pages.Count));
            return null;
        }
        var added = OpenPage(TaoThisPc.Space(TaoAccountSlot.New()), isNew: true);
        _adding = added;
        Show(added);
        _ = added.StartOnceAsync();
        ShowAccounts();
        return added;
    }

    private void AddAccountCancel_Click(object sender, RoutedEventArgs args) => CancelAdding();

    /** A space without an account leaves nothing behind; one that is just taking its account is not interrupted. */
    private bool CancelAdding()
    {
        if (_adding is not { } page) return true;
        if (page.IsConnecting || !page.IsEmpty || HasDialog()) return false;
        _adding = null;
        Show(_pages.FirstOrDefault(other => other.Slot == _known.Active) ?? _pages[0]);
        Drop(page);
        ShowAccounts();
        _ = Task.Run(() =>
        {
            try { page.Space.Erase(keepingOthers: true); }
            catch (Exception) { /* The next launch sweeps it. */ }
        });
        return true;
    }

    private void Drop(MainPage page)
    {
        page.Retire();
        PagesHost.Children.Remove(page);
    }

    /** A page saved its account, or something the registry keeps of it. */
    internal void DidRecord(MainPage page)
    {
        ReadRegistry();
        if (ReferenceEquals(page, _adding))
        {
            _adding = null;
            _pages.Add(page);
            TaoThisPc.Registry.Update(registry => registry with { Active = page.Slot });
            ReadRegistry();
        }
        ShowAccounts();
    }

    /**
     * The launch found a space without an account (it left while this build was not running): it is no account, unless it is
     * the only one, where the first run belongs. True when the page is gone.
     */
    internal bool DropEmpty(MainPage page)
    {
        if (_pages.Count < 2 || !_pages.Remove(page)) return false;
        if (ReferenceEquals(page, _shown)) Show(_pages[0]);
        Drop(page);
        ShowAccounts();
        return true;
    }

    // ---- leaving ----

    /**
     * The account of <paramref name="page"/> left and its space is erased. The next in order is shown; with none left the
     * first run, or the erased screen, is the primary space's.
     */
    internal void DidLeave(MainPage page, string notice)
    {
        ReadRegistry();
        if (!_pages.Contains(page)) return;
        if (_pages.Count == 1)
        {
            if (page.Space.IsPrimary) { ShowAccounts(); return; } // It shows the first run itself.
            var primary = OpenPage(TaoThisPc.Space(TaoAccountSlot.Primary), isNew: false);
            _pages.Add(primary);
            _ = primary.StartOnceAsync();
        }
        _pages.Remove(page);
        if (ReferenceEquals(page, _shown))
        {
            Show(_pages[0]);
            TaoThisPc.Registry.Update(registry => registry with { Active = _pages[0].Slot });
        }
        Drop(page);
        ReadRegistry();
        if (notice.Length > 0) Tell(notice);
        TaoThisPc.Registry.Update(registry => registry with { Erased = null });
        ShowAccounts();
    }

    /** space_erased for what an order erased when the client ended before it could say so. */
    private void TellErased()
    {
        if (_known.Erased is not { Count: > 0 } names) return;
        Tell(string.Join("\n", names.Select(name => TaoText.Get("space_erased", name))));
        TaoThisPc.Registry.Update(registry => registry with { Erased = null });
    }

    /** What happened to an account that is not here to say it itself. */
    internal void Tell(string notice)
    {
        AccountNotice.Message = notice;
        AccountNotice.IsOpen = true;
    }

    // ---- links ----

    private void Links_Ready() => DispatcherQueue.TryEnqueue(async () =>
    {
        await _linkGate.WaitAsync();
        try
        {
            while (TaoActivation.TryTake(out var link))
            {
                ShowFromTray();
                if (link is null) continue;
                await _shown.Opened;
                await WithoutDialogAsync(); // Preserve the current form; don't open a second ContentDialog.
                await OpenLinkAsync(link);
            }
        }
        catch (Exception error) { _shown.ReportLinkError(error.Message); }
        finally { _linkGate.Release(); }
    });

    /**
     * Every taos:// link, from outside, pasted or scanned: an invitation or a transfer is one more account, a contact link
     * goes to the account on its server, a safety code to the account it is about. <paramref name="mark"/>: the server mark
     * of a contact's Baukode (docs/protocol.md "Baukode").
     */
    internal async Task OpenLinkAsync(string value, bool scanned = false, bool fromCamera = false, int? mark = null)
    {
        var target = _shown;
        try
        {
            switch (TaoLink.Parse(value))
            {
                case TaoLink.Invite or TaoLink.LinkDevice:
                    target = AddAccountPage();
                    break;
                case TaoLink.Transfer transfer:
                    target = PageForTransfer(_shown, transfer.Value);
                    break;
                case TaoLink.Bundle bundle:
                    target = await PageForContactAsync(bundle, mark);
                    break;
                case TaoLink.Safety safety:
                    if ((Holding(safety.FirstAccount) ?? Holding(safety.SecondAccount)) is { } owner) { Activate(owner); target = _shown; }
                    break;
            }
        }
        catch (ArgumentException error) { _shown.ReportLinkError(error.Message); return; }
        if (target is not null) await target.OpenTaoLinkAsync(value, scanned, fromCamera);
    }

    /** The account is here already, in any space; the registry answers for a page that is still opening. */
    private MainPage? Holding(string accountId) =>
        _pages.FirstOrDefault(page => (page.AccountId ?? EntryOf(page)?.AccountId) == accountId);

    /**
     * Where a transferred account goes: its own space when it is here already — which asks about other keys or another server —
     * else a page without an account. Null when there is no place for it, which was said.
     */
    internal MainPage? PageForTransfer(MainPage asked, string payload)
    {
        string accountId;
        try { accountId = TaoCore.ReadTransferInfo(payload, asked.Space.Facts.Clock).AccountId; }
        catch (Exception) { return asked.IsEmpty ? asked : AddAccountPage(); } // A broken or expired one: that page says so.
        if (Holding(accountId) is not { } owner) return asked.IsEmpty ? asked : AddAccountPage();
        if (owner.IsDamaged) { Tell(TaoText.Get("space_damaged")); return null; } // Nothing is accepted over it.
        Activate(owner);
        return owner;
    }

    private async Task<MainPage?> PageForContactAsync(TaoLink.Bundle bundle, int? mark)
    {
        var accounts = _pages.Where(page => page.AccountId is not null).ToList();
        var there = accounts.Where(page => bundle.IsFor(page.ServerUrl ?? EntryOf(page)?.ServerUrl, mark)).ToList();
        if (there.Count == 0 && accounts.Count > 0)
        {
            Tell(bundle.OtherServerNotice);
            return null;
        }
        var chosen = there.Count > 1 ? await ChooseAccountAsync(there) : there.FirstOrDefault() ?? _shown;
        if (chosen is not null) Activate(chosen);
        return chosen;
    }

    /** choose_account: the code is never tried on a server it may not be for. */
    private async Task<MainPage?> ChooseAccountAsync(IReadOnlyList<MainPage> pages)
    {
        MainPage? chosen = null;
        var panel = new StackPanel { Spacing = 8, MinWidth = 320 };
        var dialog = new ContentDialog { Title = TaoText.Get("choose_account"), Content = panel, CloseButtonText = TaoText.Get("common_cancel"), XamlRoot = Content.XamlRoot };
        foreach (var page in pages.OrderByDescending(page => ReferenceEquals(page, _shown)))
        {
            var button = new Button
            {
                Content = (TitleOf(page) ?? "") + (EntryOf(page) is { } entry ? " — " + TaoServerAddress.Host(entry.ServerUrl) : ""),
                HorizontalAlignment = HorizontalAlignment.Stretch, HorizontalContentAlignment = HorizontalAlignment.Left,
            };
            button.Click += (_, _) => { chosen = page; dialog.Hide(); };
            panel.Children.Add(button);
        }
        await dialog.ShowAsync();
        return chosen;
    }

    // ---- notifications ----

    /** Raised on Windows' own thread; what was done with a notification goes to the account it is about. */
    private void Notifications_Answered() => DispatcherQueue.TryEnqueue(async () =>
    {
        try
        {
            while (TaoDesktopNotifications.TryTake(out var answer))
            {
                var page = _pages.FirstOrDefault(page => page.Slot == answer.Slot);
                if (answer.CallId is { } callId && answer.Action is not null)
                {
                    AnswerCall(page, callId, answer.Action);
                    continue;
                }
                if (answer.Action is not null)
                {
                    // Reply and Mark as Read act in their account without switching; one that left does nothing.
                    if (page is not null) _ = page.AnswerToastAsync(answer);
                    continue;
                }
                ShowFromTray();
                if (page is null) continue;
                await page.Opened;
                ShowFromTray(); // A client that this very press started may have gone to the tray meanwhile.
                await WithoutDialogAsync();
                Activate(page);
                await page.AnswerToastAsync(answer);
            }
        }
        catch (Exception error) { Tell(error.Message); }
    });
}
