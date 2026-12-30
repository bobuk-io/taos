package team.oranges.tao

import android.content.Context
import androidx.annotation.VisibleForTesting
import java.io.File
import java.util.concurrent.ConcurrentHashMap
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.cancel
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.FlowPreview
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharedFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asSharedFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.debounce
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.flatMapLatest
import kotlinx.coroutines.flow.flowOf
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.flow.onEach
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import team.oranges.tao.core.transferV2IsLink

/** Where an account is while the app runs (docs/client.md "Several accounts", "Receiving"): how often it asks its server. */
internal enum class TaoPresence(val pollMillis: Long) {
    /** The app is in front and shows this account. */
    SHOWN(1_500L),
    /** The app is in front and shows another one. */
    BEHIND(5_000L),
    /** The app is away: pushes and the worker. */
    AWAY(0L)
}

/** How an account left this device (docs/client.md "Several accounts", "One account leaves"). */
internal enum class TaoLeaving {
    /** The only one: everything TaoS kept is erased. */
    WIPED_DEVICE,
    WIPED, SIGNED_OUT, DELETED_HERE, DELETED_ELSEWHERE
}

/** What an account's repository asks of the device's other accounts. */
internal interface TaoRepositoryHost {
    /** The account's name to tell it from the others by; null while it is the only one. */
    fun nameShown(slot: String): String?
    fun nameOf(slot: String): String
    /** The account of `repository` is gone from this device: called last, as the repository is closed for it. */
    fun left(repository: TaoRepository, how: TaoLeaving, name: String)
    /** An account besides the one in `slot` is being made right now, its keys on their way to the disk. */
    fun makesAnother(slot: String): Boolean
    /** A transfer read by `repository` was for an account that is here already, or for one too many: nothing is left to do there. */
    suspend fun takesTransfer(repository: TaoRepository, accountId: String, payload: String, viaLink: Boolean): Boolean
    /** A notice for the person, whichever account is shown. */
    fun notice(text: String)
    /** The account of `repository` comes on screen, for `work` in it; it may have left meanwhile. */
    fun showAnd(repository: TaoRepository, work: suspend () -> Unit)
    /** Opens a `taos://` link in the account it is for. */
    fun openLink(link: String)
    /**
     * A contact's Baukode that `repository` read, with its server's `mark`: whether that account takes it. If not, it
     * went to another account, or the person is asked or told. Null while the list of accounts is not known.
     */
    fun takesContactCode(repository: TaoRepository, link: String, mark: UByte): Boolean?
}

/** The slots of the accounts whose server has the `mark` of a contact's Baukode. */
internal fun taoSlotsWithMark(accounts: List<TaoAccountEntry>, mark: UByte): List<String> =
    accounts.filter { taoServerMark(it.serverUrl) == mark }.map { it.slot }

/** A contact link or Baukode that may be for several of the device's accounts: `slots` to choose from, the shown one first. */
internal data class TaoAccountChoice(val link: String, val slots: List<String>)

/** The device's accounts as the app shows them. */
internal data class TaoAccountsState(
    /** The list was read, or could not be ([failure]). */
    val ready: Boolean = false,
    /** Why the list did not open now: an error with Try Again, never an empty device. */
    val failure: String? = null,
    val accounts: List<TaoAccountEntry> = emptyList(),
    /** The slot on screen: the active account's, or the one being set up. */
    val shown: String = TaoAccountScope.PRIMARY,
    /** The slot of an account being added, until it has one. */
    val adding: String? = null,
    /** Counts the accounts closed: a slot used again has a new repository. */
    val opened: Int = 0,
    val switcher: Boolean = false,
    val choice: TaoAccountChoice? = null
) {
    val several: Boolean get() = accounts.size > 1
    val full: Boolean get() = accounts.size >= TAO_MAX_ACCOUNTS
}

/**
 * The accounts of this device (docs/client.md "Several accounts"), one per process: the registry and a
 * [TaoRepository] for each account, all of them receiving; the UI looks at the one [TaoAccountsState.shown].
 */
internal class TaoAccountsHost(
    context: Context,
    private val registry: TaoAccountRegistry = TaoAccountRegistry.of(context),
    /** The process's calls, which every account here takes part in; none in the tests of the accounts alone. */
    private val calls: TaoCallCenter? = null,
    private val open: (TaoAccountScope, TaoAccountRegistry) -> TaoRepository = { space, list -> TaoRepository(space, list) }
) : TaoRepositoryHost {
    private val app = context.applicationContext
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private val repositories = ConcurrentHashMap<String, TaoRepository>()
    /** Loading, adding and leaving never interleave. */
    private val gate = Mutex()
    @Volatile private var inFront = false

    private val mutableState = MutableStateFlow(TaoAccountsState())
    val state: StateFlow<TaoAccountsState> = mutableState.asStateFlow()
    private val mutableNotices = MutableSharedFlow<String>(extraBufferCapacity = 8)
    /** One-off notices for the person, whichever account is shown. */
    val notices: SharedFlow<String> = mutableNotices.asSharedFlow()

    /** The device owner's check of the activity in front, for every account. */
    @Volatile var ownerCheck: TaoOwnerCheck = TaoOwnerCheck.DENY
        set(value) { field = value; repositories.values.forEach { it.ownerCheck = value } }

    init {
        // An account opened, moved, or left: its repository wrote the list.
        scope.launch { registry.list.collect { list -> if (list != null && mutableState.value.ready) adopt(list) } }
    }

    /** The repository of the account in `slot`, made on first use. */
    fun repository(slot: String): TaoRepository = checkNotNull(repositories.computeIfAbsent(slot) {
        open(TaoAccountScope.of(app, it), registry).also { made -> made.host = this; made.ownerCheck = ownerCheck; calls?.attach(made) }
    })

    val shown: TaoRepository get() = repository(state.value.shown)

    /** Whether the device holds an account, for the app lock; null until that is known. A list or keys that do not open are one. */
    @OptIn(ExperimentalCoroutinesApi::class)
    val hasAccount: Flow<Boolean?> = state.flatMapLatest { accounts ->
        repository(accounts.shown).state.map { shown ->
            when {
                accounts.failure != null || accounts.accounts.isNotEmpty() -> true
                !accounts.ready || !shown.ready -> null
                else -> taoHasAccount(shown)
            }
        }
    }.distinctUntilChanged()

    // MARK: The list

    /** Reads the list and opens every account, each by itself. False when the list does not open now; the next call tries again. */
    suspend fun load(): Boolean {
        if (state.value.run { ready && failure == null }) return true
        return gate.withLock {
            if (state.value.run { ready && failure == null }) return@withLock true
            try {
                val list = withContext(Dispatchers.IO) {
                    // An erasure the process died in goes on before anything of that account opens.
                    registry.read().spaces.filter { it.erasing }.forEach { entry ->
                        taoEraseSpace(TaoAccountScope.of(app, entry.slot))
                        registry.update { it.without(entry.slot) }
                    }
                    registry.read().also(::sweepUnfinished)
                }
                adopt(list)
                mutableState.update { it.copy(ready = true, failure = null) }
                list.spaces.map { it.slot }.ifEmpty { listOf(TaoAccountScope.PRIMARY) }.forEach { slot -> scope.launch { repository(slot).initialize() } }
                present()
                true
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: Exception) {
                mutableState.update { it.copy(ready = true, failure = error.message ?: error.javaClass.simpleName) }
                false
            }
        }
    }

    /** A slot begun for an account that was never made, by a process that ended: it holds a device id and nothing else. */
    private fun sweepUnfinished(list: TaoAccountList) {
        val prefix = "${TaoIdentityStore.PREFERENCES}."
        val begun = File(app.applicationInfo.dataDir, "shared_prefs").list().orEmpty().map { it.removeSuffix(".xml") }
            .filter { it.startsWith(prefix) }.map { it.removePrefix(prefix) }.filter(TaoAccountScope::isSlot)
        for (slot in begun) {
            val space = TaoAccountScope.of(app, slot)
            if (list[slot] == null && !TaoIdentityStore(space).hasIdentity() && !space.database("", "").exists()) taoEraseSpace(space)
        }
    }

    private fun adopt(list: TaoAccountList) {
        val accounts = list.spaces.filterNot { it.erasing }.sortedBy { it.order }
        var arrived: String? = null
        mutableState.update { state ->
            arrived = state.adding?.takeIf { slot -> accounts.any { it.slot == slot } }
            val adding = state.adding.takeIf { arrived == null }
            val active = arrived ?: list.active.takeIf { slot -> accounts.any { it.slot == slot } } ?: accounts.firstOrNull()?.slot ?: TaoAccountScope.PRIMARY
            state.copy(accounts = accounts, adding = adding, shown = adding ?: active)
        }
        // The account being set up has arrived: it is the one the next start shows.
        arrived?.let { slot -> scope.launch { edit { it.copy(active = slot) } } }
        TaoAppLock.accounts(accounts.mapTo(HashSet()) { it.slot })
        present()
    }

    private suspend fun edit(change: (TaoAccountList) -> TaoAccountList) = withContext(Dispatchers.IO) {
        try { registry.update(change) } catch (error: Exception) { say(error.message ?: error.javaClass.simpleName) }
    }

    // MARK: Which one is shown

    fun setForeground(value: Boolean) {
        inFront = value
        present()
        shareLook.update { it + 1 }
    }

    private fun present() {
        val shown = state.value.shown
        for ((slot, repository) in repositories) repository.setPresence(when {
            !inFront -> TaoPresence.AWAY
            slot == shown -> TaoPresence.SHOWN
            else -> TaoPresence.BEHIND
        })
    }

    /** The phone's network came back: every account tries now. */
    fun networkReturned() = repositories.values.forEach { it.networkReturned() }

    fun openSwitcher(open: Boolean) = mutableState.update { it.copy(switcher = open) }

    /** Shows the account in `slot`; one being set up and not made yet is dropped. Null when there is none in it. */
    suspend fun show(slot: String): TaoRepository? {
        load()
        if (state.value.accounts.none { it.slot == slot }) return null
        if (state.value.adding != null) cancelAdding()
        val before = shown
        if (before.space.slot != slot) {
            // What is on the way to a chat goes along: it was the person's, not the account's.
            before.handOverShare()?.let(repository(slot)::takeOverShare)
            // Pictures fetched for one account are not another's to have (docs/client.md "Inline images").
            TaoInlineImages.forgetRemote()
            mutableState.update { it.copy(shown = slot) }
            present()
            edit { it.copy(active = slot) }
        }
        mutableState.update { it.copy(switcher = false, choice = null) }
        return repository(slot)
    }

    // MARK: Adding one

    /** Begins an account beside the others: the first run's pages, with Cancel. Null at the limit, which is said. */
    suspend fun add(): TaoRepository? {
        load()
        return gate.withLock {
            val now = state.value
            if (now.accounts.isEmpty() || now.adding != null) return@withLock shown
            if (now.full) {
                say(app.resources.getQuantityString(R.plurals.accounts_limit, now.accounts.size, now.accounts.size))
                return@withLock null
            }
            val slot = TaoAccountScope.newSlot()
            val made = repository(slot)
            mutableState.update { it.copy(adding = slot, shown = slot, switcher = false) }
            present()
            made.initialize()
            made
        }
    }

    /** Cancel on those pages: what was begun is erased. Too late once the account is being made. */
    suspend fun cancelAdding() = gate.withLock {
        val slot = state.value.adding ?: return@withLock
        val begun = repository(slot)
        if (begun.state.value.run { busy || accountId != null }) return@withLock
        calls?.detach(begun)
        begun.shut()
        repositories.remove(slot)
        mutableState.update { state -> state.copy(adding = null, shown = active(state), opened = state.opened + 1) }
        present()
        withContext(Dispatchers.IO) { taoEraseSpace(begun.space) }
        Unit
    }

    private fun active(state: TaoAccountsState): String {
        val active = registry.list.value?.active
        return state.accounts.firstOrNull { it.slot == active }?.slot ?: state.accounts.firstOrNull()?.slot ?: TaoAccountScope.PRIMARY
    }

    override suspend fun takesTransfer(repository: TaoRepository, accountId: String, payload: String, viaLink: Boolean): Boolean {
        val here = state.value.accounts
        val own = here.firstOrNull { it.accountId == accountId }
        if (own != null) {
            if (own.slot == repository.space.slot) return false
            // Its keys or its address may be new: its own repository reads the code again, and asks as it always did.
            scope.launch { show(own.slot)?.checkTransfer(payload, viaLink) }
            return true
        }
        // A new account for a repository that has one: only the limit keeps it from a slot of its own.
        if (here.none { it.slot == repository.space.slot } || repository.state.value.onboarding != null) return false
        val added = add() ?: return true
        added.checkTransfer(payload, viaLink)
        return true
    }

    // MARK: Names and order

    override fun nameOf(slot: String): String {
        val entry = state.value.accounts.firstOrNull { it.slot == slot }
        return entry?.name ?: repositories[slot]?.state?.value?.ownName?.takeIf(String::isNotBlank)
            ?: entry?.accountId?.takeIf(String::isNotEmpty)?.let { TaoIdentityStore(TaoAccountScope.of(app, slot)).profileName(it) ?: taoShortAccount(it) }
            ?: entry?.serverUrl?.let(TaoServerAddress::displayHost).orEmpty()
    }

    override fun nameShown(slot: String): String? = if (state.value.several) nameOf(slot) else null

    /** The person's own name for the account, on this device only; an empty one gives the account's own back. */
    suspend fun rename(slot: String, name: String) { edit { list -> list.edit(slot) { it.copy(name = name.trim().ifEmpty { null }) } } }

    /** One place up or down among the accounts. */
    suspend fun move(slot: String, down: Boolean) { edit { it.moved(slot, down) } }

    // MARK: Leaving

    override fun makesAnother(slot: String): Boolean =
        state.value.adding?.takeIf { it != slot }?.let(repositories::get)?.state?.value?.run { busy || accountId != null } == true

    override fun left(repository: TaoRepository, how: TaoLeaving, name: String) {
        scope.launch {
            gate.withLock {
                val slot = repository.space.slot
                calls?.detach(repository)
                if (how == TaoLeaving.WIPED_DEVICE) {
                    // With what was begun beside it: nothing of that is made yet, and nothing of it is written after the wipe.
                    val others = repositories.values.filter { it !== repository }
                    repository.shut()
                    others.forEach { calls?.detach(it); it.shutDown() }
                    repositories.clear()
                    withContext(Dispatchers.IO) { others.filterNot { it.space.isPrimary }.forEach { taoEraseSpace(it.space) } }
                } else {
                    repository.shut()
                    repositories.remove(slot, repository)
                    // The primary space keeps the archives of accounts replaced in it before spaces (docs/client.md "Deleting the account").
                    if (!repository.space.isPrimary) withContext(Dispatchers.IO) { taoEraseSpace(repository.space) }
                }
                val list = try { withContext(Dispatchers.IO) { registry.read() } } catch (_: Exception) { null }
                mutableState.update {
                    it.copy(accounts = it.accounts.filter { entry -> how != TaoLeaving.WIPED_DEVICE && entry.slot != slot },
                        // An account being set up beside this one stays on screen, where its person is in the middle of it.
                        adding = it.adding.takeUnless { adding -> how == TaoLeaving.WIPED_DEVICE || adding == slot },
                        opened = it.opened + 1, switcher = false, choice = null)
                }
                if (list != null) adopt(list) else mutableState.update { it.copy(shown = it.adding ?: active(it)) }
                if (state.value.accounts.isEmpty()) {
                    TaoAppLock.noAccount()
                    val next = shown
                    next.initialize()
                    if (how == TaoLeaving.DELETED_HERE || how == TaoLeaving.DELETED_ELSEWHERE)
                        next.sayGone(if (how == TaoLeaving.DELETED_HERE) TaoAccountGone.DELETED_HERE else TaoAccountGone.DELETED_ELSEWHERE)
                } else say(app.getString(if (how == TaoLeaving.WIPED || how == TaoLeaving.SIGNED_OUT) R.string.space_erased else R.string.space_deleted, name))
                present()
            }
        }
    }

    /** Remove on an account whose keys are not here at all: what is left of its space goes. */
    suspend fun removeDamaged(slot: String) {
        val repository = repository(slot)
        if (!repository.state.value.accountDamaged || TaoIdentityStore(repository.space).hasIdentity()) return
        if (!ownerCheck.confirm(TaoOwnerAction.SIGN_OUT)) return
        val name = nameOf(slot)
        withContext(Dispatchers.IO) { taoEraseSpace(repository.space) }
        edit { it.without(slot) }
        left(repository, TaoLeaving.WIPED, name)
    }

    // MARK: Links (docs/client.md "Several accounts", "Links")

    override fun showAnd(repository: TaoRepository, work: suspend () -> Unit) {
        scope.launch { if (show(repository.space.slot) === repository) work() }
    }

    override fun openLink(link: String) { scope.launch { handleLink(link) } }

    /** An invitation or a transfer adds an account; a contact link is for the account of its server, or the one the person picks. */
    suspend fun handleLink(link: String) {
        load()
        val value = link.trim()
        val accounts = state.value.accounts
        if (accounts.isEmpty()) { shown.initialize(); shown.handleLink(value); return }
        if (TaoInviteLink.parseLink(value) != null || transferV2IsLink(value) || value.startsWith("taos://transfer-account", ignoreCase = true)) {
            // At the limit a transfer may still be for an account that is here.
            val target = if (state.value.full && TaoInviteLink.parseLink(value) == null) shown else add() ?: return
            target.handleLink(value)
            return
        }
        val server = taoContactLinkServer(value)
        val fit = accounts.filter { server == null || TaoServerAddress.same(it.serverUrl, server) }
        when (fit.size) {
            0 -> say(app.getString(R.string.link_other_server, TaoServerAddress.displayHost(server.orEmpty())))
            1 -> openLink(value, fit.single().slot)
            else -> choose(value, fit.map { it.slot })
        }
    }

    override fun takesContactCode(repository: TaoRepository, link: String, mark: UByte): Boolean? {
        val accounts = state.value.accounts
        if (accounts.isEmpty()) return null
        val fit = taoSlotsWithMark(accounts, mark)
        when (fit.size) {
            0 -> say(app.getString(R.string.baukode_other_server))
            1 -> if (fit.single() == repository.space.slot) return true else scope.launch { openLink(link, fit.single()) }
            else -> choose(link, fit)
        }
        return false
    }

    private fun choose(link: String, slots: List<String>) =
        mutableState.update { it.copy(choice = TaoAccountChoice(link, slots.sortedByDescending { slot -> slot == it.shown })) }

    /** The answer to [TaoAccountsState.choice], or the only account it could be. */
    suspend fun openLink(link: String, slot: String) {
        val repository = show(slot) ?: return
        repository.initialize()
        repository.handleLink(link)
    }

    fun dismissChoice() = mutableState.update { it.copy(choice = null) }

    // MARK: Sharing (docs/client.md "Sharing into TaoS" and "Chats in the share sheet")

    private val books = ConcurrentHashMap<String, TaoShareTargetBook>()
    private fun book(slot: String) = books.getOrPut(slot) { TaoShareTargetBook(TaoAccountScope.of(app, slot)) }
    /** The app came to the front or left it, or the lock became due. */
    private val shareLook = MutableStateFlow(0)
    private var shareExpiry: Job? = null
    private var shareKeeper: Job? = null

    /**
     * Another app's share: copied out now, for the chat behind `targetId` in that chat's own account, or for the shown
     * account's Send to. Returns what opens the chat, for after the unlock.
     */
    suspend fun receiveShare(shared: TaoShareIntent, targetId: String?): (suspend (TaoAccountsHost) -> Unit)? {
        load()
        cancelAdding()
        val target = targetId?.let { shareTarget(it) }
        val into = target?.let { repository(it.first) } ?: shown
        // One share waits at a time, on the whole device: an older one must not follow the switch to another account.
        repositories.values.forEach { if (it !== into) it.cancelShare() }
        into.initialize()
        if (!into.receiveShare(shared, target?.second) || target == null) return null
        val share = into.state.value.incomingShare?.id
        return { host -> host.openShare(target.first, target.second, share) }
    }

    /** The launcher's use of a target: its chat, in its account. One that is no target any more only brings TaoS up. */
    suspend fun openTarget(id: String) {
        load()
        val (slot, chatId) = shareTarget(id) ?: return
        show(slot)?.let { it.initialize(); it.openFromNotification(chatId, TaoMessageRef(null, null)) }
    }

    private suspend fun openShare(slot: String, chatId: String, share: Long?) {
        // Another one came before the unlock, and asks for its own chat.
        if (state.value.accounts.none { it.slot == slot } || repository(slot).state.value.incomingShare.let { it == null || it.id != share }) return
        val repository = show(slot) ?: return
        repository.initialize()
        // A process just started reads its chats first.
        val there = withTimeoutOrNull(SHARE_CHAT_WAIT_MS) { repository.state.first { it.shareContact(chatId) != null } } != null
        if (there) repository.shareTo(chatId) else repository.askShareTarget()
    }

    /** The slot and chat `id` stands for; null for one that is no target any more. */
    private suspend fun shareTarget(id: String): Pair<String, String>? = withContext(Dispatchers.IO) {
        state.value.accounts.firstNotNullOfOrNull { entry -> book(entry.slot).list(entry.accountId).firstOrNull { it.id == id }?.let { entry.slot to it.chatId } }
    }

    /** Keeps the share sheet's chats true to every account, the lock and the switch, for as long as the process lives. */
    @OptIn(ExperimentalCoroutinesApi::class, FlowPreview::class)
    fun keepShareTargets() {
        if (!TaoShareTargets.supported) return
        shareKeeper = scope.launch {
            TaoShareTargets.expire(app)
            val accounts = state.flatMapLatest { now ->
                if (now.accounts.isEmpty()) flowOf(emptyList())
                else combine(now.accounts.map { entry -> repository(entry.slot).state.onEach { noteWritten(entry, it) } }) { it.toList() }
            }
            val lock = combine(TaoAppLock.locked, TaoAppLock.adminExempt, TaoAppLock.lockAnyway, TaoAppLock.minIntervalSeconds) { _, _, _, _ -> }
            combine(accounts, lock, TaoShareTargets.switches, shareLook) { _, _, _, _ -> }.debounce(SHARE_SETTLE_MS).collect { showShareTargets() }
        }
    }

    /** What the account wrote is noted at once: the next message may be the other side's. A chat that is gone or blocked loses its id. */
    private fun noteWritten(entry: TaoAccountEntry, state: TaoAppState) {
        if (state.accountId != entry.accountId || state.chats.isEmpty()) return
        val here = state.chats.mapTo(HashSet()) { it.contact.accountId }
        val book = book(entry.slot)
        try { book.save(entry.accountId, taoShareTargets(book.list(entry.accountId), state.writtenChats(), gone = { it !in here || it in state.blocked })) }
        catch (_: Exception) { } // The space is being erased, or the disk is full: suggestions only.
    }

    private fun showShareTargets() {
        val now = state.value
        shareExpiry?.cancel()
        val open = TaoAppLock.openFor(app, inFront)
        if (!TaoShareTargets.wanted(app).value || open <= 0L) {
            TaoShareTargets.forget(app)
            return
        }
        // An account that is still opening says nothing about its chats.
        if (!now.ready || now.failure != null || now.accounts.any { repositories[it.slot]?.state?.value?.ready != true }) return
        val targets = now.accounts.flatMap { entry ->
            // Never made here: an account that is leaving would get a new repository in its erased space.
            val account = repositories[entry.slot]?.state?.value ?: return@flatMap emptyList()
            if (account.accountId != entry.accountId) emptyList()
            else book(entry.slot).list(entry.accountId).mapNotNull { target ->
                val contact = account.shareContact(target.chatId) ?: return@mapNotNull null
                val name = contact.displayName.ifBlank { taoShortAccount(contact.accountId) }
                TaoShownShareTarget(target.id, target.at, contact, nameShown(entry.slot)?.let { "$name · $it" } ?: name)
            }
        }.sortedByDescending { it.at }.take(TaoShareTargets.SHOWN)
        TaoShareTargets.show(app, targets)
        if (open != Long.MAX_VALUE && targets.isNotEmpty()) {
            // Whichever is there then: this process, or the system's job.
            shareExpiry = scope.launch { delay(open); shareLook.update { it + 1 } }
            TaoShareTargets.expireIn(app, open)
        }
    }

    // MARK: Away (docs/client.md "Several accounts", "Receiving" and "Whose push it is")

    private suspend fun everyone(): List<TaoRepository> {
        if (!load()) return emptyList()
        return state.value.accounts.map { repository(it.slot) }.ifEmpty { listOf(shown) }
    }

    /** Every account's inbox at once: one server that does not answer keeps no other account waiting. */
    private suspend fun sync(repositories: List<TaoRepository>): Boolean = coroutineScope {
        repositories.map { async { it.syncInBackground() } }.awaitAll().all { it }
    }

    suspend fun syncInBackground(): Boolean {
        // A screen lock set since the last look, which nothing tells of.
        TaoShareTargets.expire(app)
        return everyone().let { all -> all.isNotEmpty() && sync(all) }
    }

    suspend fun performNotificationActions(): Boolean {
        val all = everyone()
        return all.isNotEmpty() && coroutineScope { all.map { async { it.performNotificationActions() } }.awaitAll().all { it } }
    }

    /**
     * Whose a push may be: the account its tag names, and none for a tag nobody here has — an account that left.
     * Without a tag, those whose broker was given none.
     */
    internal suspend fun receivers(tag: String?): List<TaoRepository> {
        val all = everyone()
        if (tag != null) return all.filter { repository -> state.value.accounts.any { it.slot == repository.space.slot && it.pushTag == tag } }
        return all.filter { it.pushUntagged }.ifEmpty { all }
    }

    /** True when it is dealt with: false asks for another check of the inboxes. */
    suspend fun messagePush(push: TaoPushMessage, tag: String?, budgetMs: Long): Boolean {
        val receivers = withTimeoutOrNull(budgetMs) { receivers(tag) } ?: return false
        // The sender's sound, for a sender the roster has none for yet (docs/protocol.md "Notification sounds").
        receivers.forEach { it.space.notifications.notePushSound(push) }
        if (receivers.isEmpty()) return state.value.failure == null
        if (withTimeoutOrNull(budgetMs) { sync(receivers) } == true) return true
        val own = receivers.singleOrNull() ?: receivers.firstOrNull { it.knows(push.senderAccountId) }
        if (own != null) own.showUnfetched(push)
        // Nobody can say whose it is: that something came, and no more.
        else if (!push.muted) TaoNotifier(TaoAccountScope.primary(app)).showNeutral()
        return false
    }

    suspend fun systemPush(push: TaoSystemPush, tag: String?, budgetMs: Long) {
        val receivers = withTimeoutOrNull(budgetMs) { receivers(tag) }
        val own = receivers?.singleOrNull()
        if (receivers?.isEmpty() == true && state.value.failure == null) return
        if (own != null && withTimeoutOrNull(budgetMs) { own.systemPush(push); true } == true) return
        // Its number is one server's: with several accounts it could be, only that something came is said.
        val space = own?.space ?: TaoAccountScope.primary(app)
        TaoNotifier(space, TaoNotifier.Account(name = { own?.let { nameShown(it.space.slot) } })).showSystem(app.getString(R.string.push_title), app.getString(R.string.push_system))
    }

    /** A wipe names this device in one account; the others are not asked and stay. */
    suspend fun wipeFromPush(push: TaoWipePush, tag: String?): Boolean =
        receivers(tag).filter { it.isFor(push) }.map { it.wipeFromPush(push) }.any { it }

    override fun notice(text: String) = say(text)
    private fun say(text: String) { mutableNotices.tryEmit(text) }

    /** A process has one host and keeps it. A test that makes its own takes the share sheet from the app's, or the two undo each other's targets. */
    @VisibleForTesting
    fun leaveShareTargets() { shareKeeper?.cancel(); shareExpiry?.cancel() }

    /** Ends a test's own host, which would go on answering for the accounts of the next test. */
    @VisibleForTesting
    fun stop() {
        scope.cancel()
        repositories.values.forEach { calls?.detach(it); it.shut() }
    }

    private companion object {
        const val SHARE_CHAT_WAIT_MS = 5_000L
        /** One start or one sync changes the accounts many times. */
        const val SHARE_SETTLE_MS = 1_000L
    }
}
