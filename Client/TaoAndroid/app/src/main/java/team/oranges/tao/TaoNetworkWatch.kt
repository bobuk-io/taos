package team.oranges.tao

import android.content.Context
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.util.Log

/**
 * Says when the way to the server may have come back: a network there was not, another one, or the same
 * one with the internet behind it at last. `available` and `capabilities` answer whether to try now. A
 * network Android never validates (a server on a local network) counts from the moment it appears.
 */
internal class TaoNetworkReturn<N : Any> {
    private var network: N? = null
    private var validated = false

    @Synchronized fun available(network: N): Boolean {
        if (network == this.network) return false
        this.network = network
        validated = false
        return true
    }

    @Synchronized fun capabilities(network: N, validated: Boolean): Boolean {
        val news = network != this.network || (validated && !this.validated)
        this.network = network
        this.validated = validated
        return news
    }

    @Synchronized fun lost(network: N) {
        if (network != this.network) return
        this.network = null
        validated = false
    }
}

/** The process's one watch of the default network (docs/client.md "Inbox And Outgoing Messages"). */
internal object TaoNetworkWatch {
    fun start(context: Context, returned: () -> Unit) {
        val state = TaoNetworkReturn<Network>()
        try {
            context.getSystemService(ConnectivityManager::class.java).registerDefaultNetworkCallback(object : ConnectivityManager.NetworkCallback() {
                override fun onAvailable(network: Network) { if (state.available(network)) returned() }
                override fun onCapabilitiesChanged(network: Network, capabilities: NetworkCapabilities) {
                    if (state.capabilities(network, capabilities.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED))) returned()
                }
                override fun onLost(network: Network) = state.lost(network)
            })
        } catch (error: RuntimeException) {
            // Without it the loop still retries on its own.
            Log.w("TaoNetworkWatch", "Cannot watch the network", error)
        }
    }
}
