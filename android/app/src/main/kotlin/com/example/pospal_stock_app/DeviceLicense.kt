package com.example.pospal_stock_app

import android.content.Context
import android.provider.Settings
import java.security.MessageDigest

object DeviceLicense {
    private const val PREFS = "sale_device_license"
    private const val FALLBACK_ID = "fallback_device_id"

    fun machineCode(context: Context): String {
        val androidId = Settings.Secure.getString(
            context.contentResolver,
            Settings.Secure.ANDROID_ID,
        ).orEmpty()
        val stableDeviceId = if (androidId.isNotBlank()) {
            "android:$androidId"
        } else {
            val prefs = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            prefs.getString(FALLBACK_ID, null) ?: java.util.UUID.randomUUID().toString().also {
                prefs.edit().putString(FALLBACK_ID, it).apply()
            }
        }
        val raw = listOf(
            "POSPAL_SELL_LICENSE_V1",
            context.packageName,
            stableDeviceId,
        ).joinToString("|")
        val digest = MessageDigest.getInstance("SHA-256")
            .digest(raw.toByteArray(Charsets.UTF_8))
            .joinToString("") { "%02X".format(it) }
            .take(20)
        return digest.chunked(4).joinToString("-")
    }
}
