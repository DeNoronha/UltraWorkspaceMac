package nl.denoronha.deckhand.vivocube

import android.app.Activity
import android.graphics.Color
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.view.View
import android.view.ViewGroup
import android.view.WindowInsets
import android.view.WindowInsetsController
import android.view.WindowManager
import android.webkit.JavascriptInterface
import android.webkit.WebResourceRequest
import android.webkit.WebView
import android.webkit.WebViewClient
import org.json.JSONArray
import org.json.JSONObject

class HomeAssistantActivity : Activity() {
    private lateinit var web: WebView
    private val handler = Handler(Looper.getMainLooper())
    private var serviceFailed = false
    private var loaded = false
    private var lastSnapshot: HomeAssistantDashboard? = null
    private var lastFailure: Boolean? = null

    private val update = object : Runnable {
        override fun run() {
            render()
            handler.postDelayed(this, 400L)
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        hideSystemBars()
        web = WebView(this).apply {
            setBackgroundColor(Color.rgb(28, 32, 41))
            isVerticalScrollBarEnabled = false
            isHorizontalScrollBarEnabled = false
            overScrollMode = View.OVER_SCROLL_NEVER
            settings.apply {
                javaScriptEnabled = true
                blockNetworkLoads = true
                allowFileAccess = false
                allowContentAccess = false
                useWideViewPort = true
                loadWithOverviewMode = true
                setSupportZoom(false)
            }
            addJavascriptInterface(Controls(), "HomeAssistant")
            webViewClient = object : WebViewClient() {
                override fun shouldOverrideUrlLoading(view: WebView, request: WebResourceRequest): Boolean = true

                override fun onPageFinished(view: WebView, url: String) {
                    loaded = true
                    lastFailure = null
                    render()
                }
            }
        }
        setContentView(web)
        val html = assets.open("home-assistant.html").bufferedReader().use { it.readText() }
        web.loadDataWithBaseURL("https://home-assistant.deckhand.invalid/", html, "text/html", "UTF-8", null)
    }

    override fun onResume() {
        super.onResume()
        startService()
        VivoCubePluginService.refreshDashboard()
        handler.post(update)
    }

    override fun onPause() {
        handler.removeCallbacks(update)
        super.onPause()
    }

    override fun onDestroy() {
        loaded = false
        web.removeJavascriptInterface("HomeAssistant")
        (web.parent as? ViewGroup)?.removeView(web)
        web.destroy()
        super.onDestroy()
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (hasFocus) hideSystemBars()
    }

    private inner class Controls {
        @JavascriptInterface
        fun toggle(entityId: String, turnOn: Boolean) = VivoCubePluginService.toggleDashboard(entityId, turnOn)

        @JavascriptInterface
        fun refresh(entityId: String) = VivoCubePluginService.refreshDashboard(entityId)

        @JavascriptInterface
        fun reconnect() = runOnUiThread {
            if (!isDestroyed) {
                startService()
                render()
            }
        }
    }

    private fun startService() {
        serviceFailed = runCatching { VivoCubePluginService.start(this) }.isFailure
    }

    private fun render() {
        if (!loaded) return
        val snapshot = VivoCubePluginService.dashboard()
        if (snapshot == lastSnapshot && serviceFailed == lastFailure) return
        lastSnapshot = snapshot
        lastFailure = serviceFailed
        val tiles = JSONArray()
        snapshot?.tiles?.forEach { tile ->
            val id = tile.target.id
            val name = tile.target.name ?: id.substringAfter('.').replace('_', ' ').replaceFirstChar { it.titlecase() }
            tiles.put(JSONObject().put("id", id).put("name", name)
                .put("state", tile.state?.name?.lowercase() ?: "connecting")
                .put("toggling", tile.toggling).put("toggleFailed", tile.toggleFailed))
        }
        val payload = JSONObject().put("tiles", tiles).put("loading", snapshot == null && !serviceFailed)
            .put("failed", snapshot == null && serviceFailed).put("configured", snapshot?.configured == true)
        web.evaluateJavascript("renderDashboard($payload)", null)
    }

    @Suppress("DEPRECATION")
    private fun hideSystemBars() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            window.setDecorFitsSystemWindows(false)
            window.insetsController?.apply {
                systemBarsBehavior = WindowInsetsController.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE
                hide(WindowInsets.Type.systemBars())
            }
        } else {
            window.decorView.systemUiVisibility = View.SYSTEM_UI_FLAG_LAYOUT_STABLE or
                View.SYSTEM_UI_FLAG_LAYOUT_FULLSCREEN or View.SYSTEM_UI_FLAG_LAYOUT_HIDE_NAVIGATION or
                View.SYSTEM_UI_FLAG_FULLSCREEN or View.SYSTEM_UI_FLAG_HIDE_NAVIGATION or
                View.SYSTEM_UI_FLAG_IMMERSIVE_STICKY
        }
    }
}
