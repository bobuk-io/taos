package team.oranges.tao

/** Our own profile as this device keeps it; `avatarUnpublished` and `nameUnpublished` mark what the broker has not taken yet. */
internal data class TaoOwnProfile(val name: String?, val avatar: TaoAttachment?, val video: TaoAvatarVideo?,
                                  val nameUnpublished: Boolean = false, val avatarUnpublished: Boolean = false) {
    val isUnpublished: Boolean get() = nameUnpublished || avatarUnpublished
}

/**
 * What this device keeps after reading its own account (docs/client.md "Profile Publishing", "Several
 * devices"): the broker's name, still and video wherever they differ and nothing chosen here waits to
 * be published — another device changed them. `displayScale` makes the broker's still what is kept
 * here; one that cannot be read changes nothing. An account whose profile was never published, not
 * even its name, says nothing about its picture.
 */
internal fun taoAdoptProfile(own: TaoOwnProfile, remote: TaoRemoteProfile, displayScale: (TaoAttachment) -> TaoAttachment?): TaoOwnProfile {
    val named = if (own.nameUnpublished || remote.name == null) own else own.copy(name = remote.name)
    if (own.avatarUnpublished) return named
    val still = remote.avatar ?: return if (remote.name == null) named else named.copy(avatar = null, video = null)
    val picture = if (still.data == own.avatar?.data) own.avatar else displayScale(still) ?: return named
    // The same picture made again is still ours: its other fields are only how each client names it.
    return named.copy(avatar = if (picture.data == own.avatar?.data) own.avatar else picture, video = remote.avatarVideo)
}
