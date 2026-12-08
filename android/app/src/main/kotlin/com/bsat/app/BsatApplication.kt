package com.bsat.app

import android.app.Application

/**
 * Starts the main engine (and with it LAN forwarding) whenever BSAT's process
 * starts without its screen. See [MainEngine].
 */
class BsatApplication : Application() {
    override fun onCreate() {
        super.onCreate()
        MainEngine.scheduleHeadlessStart(this)
    }
}
