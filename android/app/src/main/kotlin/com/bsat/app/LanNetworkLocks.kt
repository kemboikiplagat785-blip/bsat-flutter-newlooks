package com.bsat.app

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.net.ConnectivityManager
import android.net.LinkProperties
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.net.wifi.WifiManager
import android.os.Handler
import android.os.Looper
import android.util.Log
import java.net.Inet4Address
import androidx.core.content.ContextCompat
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel

/**
 * Wi-Fi and multicast locks for LAN forwarding, held while the LAN listener
 * runs with a pairing.
 *
 * - The Wi-Fi lock keeps the radio out of power-save so incoming LAN
 *   connections are not delayed or dropped with the screen off.
 * - The multicast lock lets discovery announcements (UDP broadcast) through
 *   the Wi-Fi packet filter, which many phones apply with the screen off.
 *
 * Both are non-reference-counted, so repeated acquire/release calls are safe.
 *
 * Also on this channel:
 * - `setAutoStart`: whether this phone has a LAN pairing, saved so the main
 *   engine starts without the screen after a restart (see [MainEngine]).
 * - `networkChanged` (to Dart): a Wi-Fi, wired or hotspot network came, went
 *   or changed its addresses, so the listener rebinds and this phone
 *   announces itself at once instead of at the next 30-second refresh.
 */
object LanNetworkLocks {
    const val CHANNEL = "com.bsat.app/lan_network"
    private const val TAG = "bsat:lan"
    private const val LOG_TAG = "BsatLanNetwork"
    private const val PREFS = "bsat_lan"
    private const val KEY_AUTO_START = "auto_start"

    /** Hidden in the SDK, sent by every Android version with a hotspot. */
    private const val WIFI_AP_STATE_CHANGED = "android.net.wifi.WIFI_AP_STATE_CHANGED"

    /** Several callbacks arrive for one change: Dart hears it once. */
    private const val CHANGE_DEBOUNCE_MS = 1500L

    private var wifiLock: WifiManager.WifiLock? = null
    private var multicastLock: WifiManager.MulticastLock? = null
    private var channel: MethodChannel? = null
    private var monitoring = false
    private val mainHandler = Handler(Looper.getMainLooper())
    private val notifyChange = Runnable { channel?.invokeMethod("networkChanged", null) }

    /** Each watched network's IPv4 addresses, as last reported. */
    private val ipv4ByNetwork = HashMap<Network, Set<String>>()

    fun register(messenger: BinaryMessenger, context: Context) {
        val appContext = context.applicationContext
        channel = MethodChannel(messenger, CHANNEL).also {
            it.setMethodCallHandler { call, result ->
                try {
                    when (call.method) {
                        "acquire" -> {
                            acquire(appContext)
                            result.success(null)
                        }
                        "release" -> {
                            release()
                            result.success(null)
                        }
                        "setAutoStart" -> {
                            setAutoStart(appContext, call.arguments == true)
                            result.success(null)
                        }
                        else -> result.notImplemented()
                    }
                } catch (e: Exception) {
                    result.error("lan_locks", e.message, null)
                }
            }
        }
        startMonitoring(appContext)
    }

    fun autoStartWanted(context: Context): Boolean =
        context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            .getBoolean(KEY_AUTO_START, false)

    private fun setAutoStart(context: Context, wanted: Boolean) {
        context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            .edit().putBoolean(KEY_AUTO_START, wanted).apply()
    }

    private fun onNetworkChange() {
        mainHandler.removeCallbacks(notifyChange)
        mainHandler.postDelayed(notifyChange, CHANGE_DEBOUNCE_MS)
    }

    /** Watches Wi-Fi, wired and hotspot networks for the process's life. */
    @Synchronized
    private fun startMonitoring(context: Context) {
        if (monitoring) return
        monitoring = true
        try {
            val connectivity =
                context.getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager
            val request = NetworkRequest.Builder()
                .addTransportType(NetworkCapabilities.TRANSPORT_WIFI)
                .addTransportType(NetworkCapabilities.TRANSPORT_ETHERNET)
                // A router or hotspot without internet still carries LAN.
                .removeCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
                .build()
            connectivity.registerNetworkCallback(request, object : ConnectivityManager.NetworkCallback() {
                override fun onAvailable(network: Network) = onNetworkChange()
                override fun onLost(network: Network) {
                    synchronized(ipv4ByNetwork) { ipv4ByNetwork.remove(network) }
                    onNetworkChange()
                }
                // Many routers change a network's link properties every few
                // seconds (IPv6 addresses and their lifetimes, DNS, routes).
                // The listener binds IPv4 addresses only: only their change
                // is worth a rebind.
                override fun onLinkPropertiesChanged(network: Network, linkProperties: LinkProperties) {
                    val ipv4 = linkProperties.linkAddresses
                        .mapNotNull { it.address as? Inet4Address }
                        .map { it.hostAddress ?: "" }
                        .toSet()
                    val changed = synchronized(ipv4ByNetwork) {
                        ipv4ByNetwork.put(network, ipv4) != ipv4
                    }
                    if (changed) onNetworkChange()
                }
            })
        } catch (e: Exception) {
            Log.e(LOG_TAG, "Network callback unavailable: ${e.javaClass.simpleName}")
        }
        try {
            // This phone's own hotspot is not a network it joins: watch it apart.
            ContextCompat.registerReceiver(
                context,
                object : BroadcastReceiver() {
                    override fun onReceive(context: Context?, intent: Intent?) = onNetworkChange()
                },
                IntentFilter(WIFI_AP_STATE_CHANGED),
                ContextCompat.RECEIVER_NOT_EXPORTED,
            )
        } catch (e: Exception) {
            Log.e(LOG_TAG, "Hotspot receiver unavailable: ${e.javaClass.simpleName}")
        }
    }

    @Synchronized
    @Suppress("DEPRECATION")
    private fun acquire(context: Context) {
        val wifi = context.getSystemService(Context.WIFI_SERVICE) as? WifiManager ?: return
        val lock = wifiLock ?: wifi.createWifiLock(WifiManager.WIFI_MODE_FULL_HIGH_PERF, TAG)
            .also {
                it.setReferenceCounted(false)
                wifiLock = it
            }
        if (!lock.isHeld) lock.acquire()

        val multicast = multicastLock ?: wifi.createMulticastLock(TAG).also {
            it.setReferenceCounted(false)
            multicastLock = it
        }
        if (!multicast.isHeld) multicast.acquire()
    }

    @Synchronized
    fun release() {
        wifiLock?.let { if (it.isHeld) it.release() }
        multicastLock?.let { if (it.isHeld) it.release() }
    }
}
