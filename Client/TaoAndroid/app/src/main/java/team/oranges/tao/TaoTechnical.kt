package team.oranges.tao

import org.json.JSONObject

/*
 * Technical accounts (docs/protocol.md "Technical accounts", docs/client.md "Technical accounts"):
 * the server's own machinery — the bot that carries the operator's Mini Apps, for instance. Kept
 * as a contact with its keys and subscription, its Mini Apps in the launchpad as before, but never
 * listed as somebody to talk to. The mark is the roster's on every pull: one that loses it is an
 * ordinary contact again.
 */

/**
 * The contacts a list may show as contacts: every one but the technical ones. Contacts, every picker
 * (New Chat, Forward, Share, Share Contact), the contact counts and the onboarding roster check go
 * through here; lookups by id (names, Contact Info, notifications) keep using the whole list.
 */
internal fun taoListedContacts(contacts: List<TaoContact>): List<TaoContact> = contacts.filterNot(TaoContact::technical)

/** The people and bots a contact count counts: the listed contacts but this account and We. */
internal fun taoContactCount(contacts: List<TaoContact>, ownAccountId: String?): Int =
    taoListedContacts(contacts).count { it.accountId != ownAccountId && it.kind != TaoWe.KIND }

/** Whether `contact`'s chat is in Chats: a technical one only while it holds at least one message, any other always. */
internal fun taoChatListed(contact: TaoContact, holdsMessages: Boolean): Boolean = !contact.technical || holdsMessages

/** A known contact the roster marks technical, by id: such an account is offered nowhere as a contact. */
internal fun taoTechnicalIds(contacts: List<TaoContact>): Set<String> = contacts.filter(TaoContact::technical).mapTo(HashSet()) { it.accountId }

/** A server-admin snapshot's account row (`people`, `bots`) carries `technical` (boolean) since schema 36. */
internal fun taoTechnicalRow(row: JSONObject): Boolean = row.optBoolean("technical", false)
