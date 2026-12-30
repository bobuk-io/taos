package team.oranges.tao

import org.json.JSONObject

/*
 * Frozen accounts (docs/protocol.md "Frozen accounts", docs/client.md "Frozen accounts"): the server
 * admin switched an account off. This account's own freeze shows the frozen notice and stops
 * everything but the freeze check; a contact's marks it and refuses what is sent to it.
 */

/** The capability of a broker with frozen accounts. */
internal const val TAO_ACCOUNT_FREEZE = "account-freeze"

/** A message's status once the broker refused it with `403 account_frozen` for its recipient: out of the outbox, no Retry. */
internal const val TAO_STATUS_FROZEN = "frozen"

/** While the notice is up, the check runs this often (and at launch, in the foreground and on Check Again). */
internal const val TAO_FREEZE_CHECK_MS = 5 * 60_000L

/**
 * `403 {"error":"account_frozen","account_id":…}`: the account it names, or null for any other answer.
 * Final either way — never retried.
 */
internal fun taoAccountFrozen(error: Throwable?): String? =
    (error as? TaoServerException)?.takeIf { it.status == 403 && it.code == "account_frozen" }?.let { it.accountId.orEmpty() }

/**
 * Who a `403 account_frozen` is about: null for this account (the notice), else the contact it reached.
 * A refusal that names nobody is taken as this account's: its check tells within a moment.
 */
internal fun taoFrozenContact(frozenAccountId: String, ownAccountId: String): String? =
    frozenAccountId.takeIf { it.isNotEmpty() && it != ownAccountId }

/** The frozen notice (docs/client-ui.md §4.22.7): `frozen_at` when known, a check under way, and `frozen_still` after Check Again. */
internal data class TaoFrozenNotice(val frozenAt: Long? = null, val checking: Boolean = false, val stillFrozen: Boolean = false)

/** `GET /v1/accounts/me/freeze`. */
internal data class TaoFreezeState(val accountId: String, val frozen: Boolean, val frozenAt: Long?) {
    companion object {
        fun fromJson(json: JSONObject) = TaoFreezeState(
            json.optString("account_id"),
            json.optBoolean("frozen", false),
            if (json.isNull("frozen_at")) null else json.optLong("frozen_at").takeIf { it > 0 }
        )
    }
}

/** The accounts the roster says are frozen now; a mark it no longer gives goes. */
internal fun taoFrozenContacts(contacts: List<RemoteContact>): Set<String> =
    contacts.filter { it.frozen }.mapTo(LinkedHashSet()) { it.accountId }
