package com.example.pospal_stock_app

/**
 * 出售版原生功能开关。
 *
 * 屏蔽时保留通知、语音和保活源码，后期恢复时改回 true，并同步恢复
 * AndroidManifest.xml 中带 SALE-DISABLED 标记的清单项。
 */
object SaleBuildFlags {
    const val NOTIFICATIONS_ENABLED = false
    const val KEEP_ALIVE_ENABLED = false
}
