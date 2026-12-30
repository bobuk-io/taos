package team.oranges.tao

/** The longest account id a client accepts from the wire (the Apple clients' `TaoGroups.accountIDMaxLength`). */
internal const val TAO_ACCOUNT_ID_MAX_LENGTH = 200

/**
 * Whether `value` has an account id's form — base62, 1 to 200 characters (docs/protocol.md "Identity":
 * the base62 SHA-256 of the signing key). An id from the wire (`sender_account_id`, `delegated_by`, a
 * contact card's) goes into a request path only when it has; anything else is unknown, and no request
 * is made for it.
 */
internal fun taoIsAccountId(value: String?): Boolean =
    value != null && value.length in 1..TAO_ACCOUNT_ID_MAX_LENGTH && value.all { it in '0'..'9' || it in 'A'..'Z' || it in 'a'..'z' }

/** An id that is no account id, refused before any request is made for it. */
internal class TaoInvalidAccountId(value: String) : IllegalArgumentException("Not an account id: ${taoShortAccount(value.take(64))}")

/**
 * Whether looking up a live sender failed for good — the broker does not know the account
 * (`404 account not found`), or the id is no account id. Its envelopes are then acknowledged and
 * dropped; any other failure (offline, a broker error) is retried at the next poll. A `410` names
 * this account, not the sender, and is dealt with where every request deals with it.
 */
internal fun taoSenderIsGone(error: Exception): Boolean = when (error) {
    is TaoInvalidAccountId -> true
    is TaoServerException -> error.status == 404 && error.code == "account not found"
    else -> false
}
