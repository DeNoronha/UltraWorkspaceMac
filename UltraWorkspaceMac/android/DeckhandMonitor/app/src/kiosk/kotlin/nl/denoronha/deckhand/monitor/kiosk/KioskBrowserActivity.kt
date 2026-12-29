package nl.denoronha.deckhand.monitor.kiosk

import android.annotation.SuppressLint
import android.app.Activity
import android.graphics.Color
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.view.Gravity
import android.view.View
import android.view.WindowManager
import android.webkit.RenderProcessGoneDetail
import android.webkit.WebChromeClient
import android.webkit.WebResourceError
import android.webkit.WebResourceRequest
import android.webkit.WebResourceResponse
import android.webkit.WebSettings
import android.webkit.WebView
import android.webkit.WebViewClient
import android.widget.Button
import android.widget.FrameLayout
import android.widget.LinearLayout
import android.widget.TextView
import android.widget.Toast
import org.json.JSONObject
import java.io.ByteArrayInputStream

class KioskBrowserActivity : Activity() {
    private val handler = Handler(Looper.getMainLooper())
    private lateinit var content: FrameLayout
    private lateinit var messagePanel: LinearLayout
    private lateinit var messageText: TextView
    private lateinit var retryButton: Button
    private var browser: WebView? = null
    @Volatile private var config: KioskConfig? = null
    private var failure = false
    private var navigation = 0L

    private val readConfig = object : Runnable {
        override fun run() {
            applyConfig(KioskStore.read(this@KioskBrowserActivity))
            val view = browser
            val url = view?.url
            if (view != null && url != null && !failure && !allows(url)) reject(view)
            handler.postDelayed(this, 1000)
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        content = FrameLayout(this).apply { setBackgroundColor(Color.rgb(20, 22, 26)) }
        messageText = TextView(this).apply {
            setTextColor(Color.WHITE)
            textSize = 19f
            gravity = Gravity.CENTER
        }
        retryButton = Button(this).apply {
            text = "Reload start page"
            isAllCaps = false
            setOnClickListener { openStartPage() }
        }
        messagePanel = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            gravity = Gravity.CENTER
            val inset = (20 * resources.displayMetrics.density).toInt()
            setPadding(inset, inset, inset, inset)
            addView(messageText)
            addView(retryButton)
        }
        content.addView(messagePanel, FrameLayout.LayoutParams(
            FrameLayout.LayoutParams.MATCH_PARENT, FrameLayout.LayoutParams.MATCH_PARENT,
        ))
        setContentView(content)
        message("Set a start URL in Deckhand → Apps → Kiosk Browser.")
    }

    override fun onResume() {
        super.onResume()
        hideSystemBars()
        browser?.onResume()
        handler.post(readConfig)
    }

    override fun onPause() {
        handler.removeCallbacks(readConfig)
        browser?.onPause()
        super.onPause()
    }

    override fun onDestroy() {
        handler.removeCallbacksAndMessages(null)
        destroyBrowser()
        super.onDestroy()
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (hasFocus) hideSystemBars()
    }

    @Deprecated("Deprecated in Java")
    override fun onBackPressed() = finish()

    @Suppress("DEPRECATION")
    private fun hideSystemBars() {
        window.decorView.systemUiVisibility = View.SYSTEM_UI_FLAG_IMMERSIVE_STICKY or
            View.SYSTEM_UI_FLAG_LAYOUT_STABLE or View.SYSTEM_UI_FLAG_LAYOUT_HIDE_NAVIGATION or
            View.SYSTEM_UI_FLAG_LAYOUT_FULLSCREEN or View.SYSTEM_UI_FLAG_HIDE_NAVIGATION or
            View.SYSTEM_UI_FLAG_FULLSCREEN
    }

    private fun applyConfig(next: KioskConfig?) {
        val previous = config
        if (next == previous) return
        config = next
        val current = browser
        when {
            next == null -> {
                destroyBrowser()
                message("Set a start URL in Deckhand → Apps → Kiosk Browser.")
            }
            previous == null || current == null || previous.url != next.url ||
                previous.restrictNavigation != next.restrictNavigation ||
                previous.allowedUrls != next.allowedUrls -> openStartPage()
            !failure && (next.css != previous.css || next.zoomPercent != previous.zoomPercent) -> applyStyle(current)
        }
    }

    private fun destroyBrowser() {
        val view = browser ?: return
        browser = null
        view.stopLoading()
        content.removeView(view)
        view.destroy()
    }

    private fun allows(url: String): Boolean = config?.let { KioskNavigation.allows(it, url) } == true

    @SuppressLint("SetJavaScriptEnabled")
    private fun openStartPage() {
        val url = config?.url ?: return
        if (!allows(url)) return
        destroyBrowser()
        failure = false
        navigation++
        val view = WebView(this).apply {
            visibility = View.INVISIBLE
            setBackgroundColor(Color.rgb(20, 22, 26))
            settings.apply {
                javaScriptEnabled = true
                domStorageEnabled = true
                allowFileAccess = false
                allowContentAccess = false
                mixedContentMode = WebSettings.MIXED_CONTENT_NEVER_ALLOW
                javaScriptCanOpenWindowsAutomatically = false
                setSupportMultipleWindows(true)
                useWideViewPort = true
                loadWithOverviewMode = true
            }
            webViewClient = NavigationClient()
            webChromeClient = WebChromeClient()
        }
        browser = view
        content.addView(view, 0, FrameLayout.LayoutParams(
            FrameLayout.LayoutParams.MATCH_PARENT, FrameLayout.LayoutParams.MATCH_PARENT,
        ))
        message("Loading…")
        view.loadUrl(url)
    }

    private fun message(text: String, retry: Boolean = false) {
        browser?.visibility = View.INVISIBLE
        messageText.text = text
        retryButton.visibility = if (retry) View.VISIBLE else View.GONE
        messagePanel.visibility = View.VISIBLE
    }

    private fun fail(view: WebView, text: String) {
        if (view !== browser || failure) return
        failure = true
        navigation++
        message(text, retry = true)
        view.stopLoading()
    }

    private fun reject(view: WebView) = fail(view, "Navigation blocked.")

    private fun applyStyle(view: WebView, done: (() -> Unit)? = null) {
        val settings = config ?: return
        val zoom = settings.zoomPercent.coerceIn(50, 200)
        val script = """
            (function(css, zoom) {
              function setStyle(id, rules) {
                let style = document.getElementById(id);
                if (!rules) {
                  if (style && style.tagName === 'STYLE') style.remove();
                  return;
                }
                if (!style || style.tagName !== 'STYLE') {
                  style = document.createElement('style');
                  style.id = id;
                  (document.head || document.documentElement).appendChild(style);
                }
                style.textContent = rules;
              }
              setStyle('deckhand-kiosk-css', css);
              const root = document.documentElement;
              const previousZoom = 'data-deckhand-kiosk-previous-zoom';
              const previousPriority = 'data-deckhand-kiosk-previous-zoom-priority';
              if (zoom !== 100) {
                if (!root.hasAttribute(previousZoom)) {
                  root.setAttribute(previousZoom, root.style.getPropertyValue('zoom'));
                  root.setAttribute(previousPriority, root.style.getPropertyPriority('zoom'));
                }
                root.style.setProperty('zoom', zoom + '%', 'important');
              } else if (root.hasAttribute(previousZoom)) {
                root.style.setProperty('zoom', root.getAttribute(previousZoom), root.getAttribute(previousPriority) || '');
                root.removeAttribute(previousZoom);
                root.removeAttribute(previousPriority);
              }
            })(${JSONObject.quote(settings.css)}, $zoom);
        """.trimIndent()
        view.evaluateJavascript(script) { done?.invoke() }
    }

    private fun reveal(view: WebView, url: String) {
        if (view !== browser || failure) return
        if (!allows(url) || !allows(view.url ?: url)) {
            reject(view)
            return
        }
        val load = navigation
        applyStyle(view) {
            if (view !== browser || failure || navigation != load) return@applyStyle
            view.postVisualStateCallback(load, object : WebView.VisualStateCallback() {
                override fun onComplete(requestId: Long) {
                    if (view === browser && !failure && navigation == requestId && allows(view.url ?: url)) {
                        view.visibility = View.VISIBLE
                        messagePanel.visibility = View.GONE
                    }
                }
            })
        }
    }

    private inner class NavigationClient : WebViewClient() {
        override fun shouldOverrideUrlLoading(view: WebView, request: WebResourceRequest): Boolean {
            if (!request.isForMainFrame) return false
            if (allows(request.url.toString())) return false
            if (view.visibility == View.VISIBLE) {
                Toast.makeText(this@KioskBrowserActivity, "Navigation blocked.", Toast.LENGTH_SHORT).show()
            } else {
                reject(view)
            }
            return true
        }

        override fun shouldInterceptRequest(view: WebView, request: WebResourceRequest): WebResourceResponse? {
            if (!request.isForMainFrame || allows(request.url.toString())) return null
            return WebResourceResponse("text/plain", "UTF-8", 403, "Blocked", emptyMap(),
                ByteArrayInputStream("Navigation blocked.".toByteArray(Charsets.UTF_8)))
        }

        override fun onPageStarted(view: WebView, url: String, favicon: android.graphics.Bitmap?) {
            if (view !== browser || failure) return
            if (!allows(url)) {
                reject(view)
                return
            }
            navigation++
            message("Loading…")
        }

        override fun doUpdateVisitedHistory(view: WebView, url: String, isReload: Boolean) {
            if (!allows(url)) reject(view)
        }

        override fun onPageCommitVisible(view: WebView, url: String) = reveal(view, url)

        override fun onPageFinished(view: WebView, url: String) = reveal(view, url)

        override fun onReceivedError(view: WebView, request: WebResourceRequest, error: WebResourceError) {
            if (!request.isForMainFrame) return
            if (allows(request.url.toString())) fail(view, "Couldn’t load the page.") else reject(view)
        }

        override fun onReceivedHttpError(view: WebView, request: WebResourceRequest, response: WebResourceResponse) {
            if (!request.isForMainFrame) return
            if (allows(request.url.toString())) {
                fail(view, "Couldn’t load the page (HTTP ${response.statusCode}).")
            } else {
                reject(view)
            }
        }

        override fun onRenderProcessGone(view: WebView, detail: RenderProcessGoneDetail): Boolean {
            if (view === browser) {
                browser = null
                content.removeView(view)
                view.destroy()
                message("The browser stopped.", retry = true)
            }
            return true
        }
    }
}
