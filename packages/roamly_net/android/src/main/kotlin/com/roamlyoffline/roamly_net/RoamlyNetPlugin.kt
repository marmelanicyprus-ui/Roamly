package com.roamlyoffline.roamly_net

import android.app.Activity
import android.content.Context
import android.view.WindowManager
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.net.wifi.WifiManager
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/**
 * Какая сейчас сеть: платная ли (раздача с телефона, мобильная), роуминг, раздаю ли я сам.
 * Нужна, чтобы Roamly экономил трафик на раздаче с телефона, а не только в мобильной сети.
 */
class RoamlyNetPlugin : FlutterPlugin, MethodChannel.MethodCallHandler, ActivityAware {
    private lateinit var channel: MethodChannel
    private lateinit var context: Context
    private var activity: Activity? = null

    override fun onAttachedToActivity(binding: ActivityPluginBinding) { activity = binding.activity }
    override fun onDetachedFromActivityForConfigChanges() { activity = null }
    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) { activity = binding.activity }
    override fun onDetachedFromActivity() { activity = null }

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        context = binding.applicationContext
        channel = MethodChannel(binding.binaryMessenger, "roamly_net")
        channel.setMethodCallHandler(this)
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel.setMethodCallHandler(null)
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        if (call.method == "secure") {
            // Документы у гида (ТЗ 6.13): запрет скриншотов и записи экрана, пока открыт просмотр
            val on = call.argument<Boolean>("on") == true
            val w = activity?.window
            if (w != null) {
                if (on) w.addFlags(WindowManager.LayoutParams.FLAG_SECURE) else w.clearFlags(WindowManager.LayoutParams.FLAG_SECURE)
            }
            result.success(w != null)
            return
        }
        if (call.method == "country") {
            // страна по сети и по SIM (без разрешений) — для номеров экстренных служб
            try {
                val tm = context.getSystemService(Context.TELEPHONY_SERVICE) as android.telephony.TelephonyManager
                result.success(mapOf("net" to tm.networkCountryIso, "sim" to tm.simCountryIso))
            } catch (e: Exception) {
                result.success(mapOf<String, String>())
            }
            return
        }
        if (call.method != "state") {
            result.notImplemented()
            return
        }
        try {
            val cm = context.getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager
            val net = cm.activeNetwork
            val caps = if (net == null) null else cm.getNetworkCapabilities(net)
            val wifi = caps?.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) == true
            val cell = caps?.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR) == true
            val roaming = caps != null && !caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_ROAMING)
            var ssid: String? = null
            if (wifi) {
                try {
                    @Suppress("DEPRECATION")
                    val info = (context.applicationContext.getSystemService(Context.WIFI_SERVICE) as WifiManager).connectionInfo
                    ssid = info?.ssid?.trim('"')?.takeIf { it.isNotEmpty() && it != "<unknown ssid>" }
                } catch (_: Exception) {}
            }
            result.success(
                mapOf(
                    "online" to (caps?.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET) == true),
                    "wifi" to wifi,
                    "cellular" to cell,
                    // Android сам помечает раздачу с другого телефона и мобильную сеть как «лимитную»
                    "metered" to cm.isActiveNetworkMetered,
                    "roaming" to (cell && roaming),
                    "hotspot" to hotspotOn(),
                    "ssid" to ssid,
                ),
            )
        } catch (e: Exception) {
            result.error("net", e.message, null)
        }
    }

    /** Этот телефон сам раздаёт интернет (скрытый метод Android — может не сработать на некоторых телефонах). */
    private fun hotspotOn(): Boolean = try {
        val wm = context.applicationContext.getSystemService(Context.WIFI_SERVICE) as WifiManager
        val m = wm.javaClass.getDeclaredMethod("isWifiApEnabled")
        m.isAccessible = true
        m.invoke(wm) as Boolean
    } catch (_: Exception) {
        false
    }
}
