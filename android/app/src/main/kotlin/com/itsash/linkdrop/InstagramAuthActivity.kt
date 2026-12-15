package com.itsash.linkdrop

import android.annotation.SuppressLint
import android.app.Activity
import android.content.res.Configuration
import android.graphics.Color
import android.graphics.Typeface
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.text.TextUtils
import android.util.TypedValue
import android.view.Gravity
import android.view.View
import android.view.ViewGroup
import android.view.WindowInsets
import android.webkit.CookieManager
import android.webkit.WebChromeClient
import android.webkit.WebResourceRequest
import android.webkit.WebSettings
import android.webkit.WebView
import android.webkit.WebViewClient
import android.widget.Button
import android.widget.LinearLayout
import android.widget.ProgressBar
import android.widget.TextView
import android.window.OnBackInvokedDispatcher

/**
 * Visible WebView activity that lets the user sign in to their own Instagram
 * account directly on instagram.com. LinkDrop never handles raw passwords;
 * authenticated cookies stay inside Android's local WebView CookieManager.
 */
class InstagramAuthActivity : Activity() {
    private val mainHandler = Handler(Looper.getMainLooper())
    private var webView: WebView? = null
    private var progressBar: ProgressBar? = null
    private var doneButton: Button? = null
    private var finishScheduled = false
    private var isCompleting = false

    private val finishRunnable = Runnable {
        if (isFinishing || isDestroyed) return@Runnable
        CookieManager.getInstance().flush()
        if (InstagramSession.hasSession()) {
            completeLogin(Activity.RESULT_OK)
        } else {
            finishScheduled = false
        }
    }

    @SuppressLint("SetJavaScriptEnabled")
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)

        val dark = (resources.configuration.uiMode and Configuration.UI_MODE_NIGHT_MASK) ==
            Configuration.UI_MODE_NIGHT_YES
        val bgColor = if (dark) Color.parseColor("#131314") else Color.parseColor("#FFFFFF")
        val barColor = if (dark) Color.parseColor("#1E1F20") else Color.parseColor("#F0F4F9")
        val fgColor = if (dark) Color.parseColor("#E3E3E3") else Color.parseColor("#1F1F1F")
        val subColor = if (dark) Color.parseColor("#9AA0A6") else Color.parseColor("#5F6368")
        val accentColor = if (dark) Color.parseColor("#A8C7FA") else Color.parseColor("#1A73E8")
        val dividerColor = if (dark) Color.parseColor("#333537") else Color.parseColor("#DDE3EA")

        val root = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setBackgroundColor(bgColor)
            layoutParams = ViewGroup.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.MATCH_PARENT
            )
        }

        val topBar = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setBackgroundColor(barColor)
            val padH = dp(8)
            val padV = dp(8)
            setPadding(padH, padV, padH, padV)
            layoutParams = LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.WRAP_CONTENT
            )
        }

        val closeBtn = Button(this, null, android.R.attr.borderlessButtonStyle).apply {
            text = "Close"
            isAllCaps = false
            setTextColor(fgColor)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 14f)
            minWidth = dp(48)
            minHeight = dp(48)
            setOnClickListener {
                val res = if (InstagramSession.hasSession()) Activity.RESULT_OK else Activity.RESULT_CANCELED
                completeLogin(res)
            }
        }

        val titleCol = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            gravity = Gravity.CENTER
            layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f).apply {
                marginStart = dp(4)
                marginEnd = dp(4)
            }
        }

        val titleView = TextView(this).apply {
            text = "Instagram Sign In"
            setTextColor(fgColor)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 16f)
            typeface = Typeface.DEFAULT_BOLD
            gravity = Gravity.CENTER
            maxLines = 1
            ellipsize = TextUtils.TruncateAt.END
        }

        val subtitleView = TextView(this).apply {
            text = "instagram.com · Local session only"
            setTextColor(subColor)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 11f)
            gravity = Gravity.CENTER
            maxLines = 1
            ellipsize = TextUtils.TruncateAt.END
        }

        titleCol.addView(titleView)
        titleCol.addView(subtitleView)

        val doneBtn = Button(this, null, android.R.attr.borderlessButtonStyle).apply {
            text = "Done"
            isAllCaps = false
            setTextColor(accentColor)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 14f)
            typeface = Typeface.DEFAULT_BOLD
            minWidth = dp(48)
            minHeight = dp(48)
            visibility = View.INVISIBLE
            setOnClickListener {
                CookieManager.getInstance().flush()
                completeLogin(if (InstagramSession.hasSession()) Activity.RESULT_OK else Activity.RESULT_CANCELED)
            }
        }
        doneButton = doneBtn

        topBar.addView(closeBtn)
        topBar.addView(titleCol)
        topBar.addView(doneBtn)

        val progress = ProgressBar(this, null, android.R.attr.progressBarStyleHorizontal).apply {
            max = 100
            visibility = View.GONE
            layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, dp(3))
        }
        progressBar = progress

        val divider = View(this).apply {
            setBackgroundColor(dividerColor)
            layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, dp(1))
        }

        val wv = WebView(this).apply {
            layoutParams = LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                0,
                1f
            )
        }
        webView = wv

        root.addView(topBar)
        root.addView(progress)
        root.addView(divider)
        root.addView(wv)

        root.setOnApplyWindowInsetsListener { view, insets ->
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                val bars = insets.getInsets(WindowInsets.Type.systemBars() or WindowInsets.Type.ime())
                view.setPadding(bars.left, bars.top, bars.right, bars.bottom)
            } else {
                @Suppress("DEPRECATION")
                view.setPadding(
                    insets.systemWindowInsetLeft,
                    insets.systemWindowInsetTop,
                    insets.systemWindowInsetRight,
                    insets.systemWindowInsetBottom
                )
            }
            insets
        }

        setContentView(root)

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            onBackInvokedDispatcher.registerOnBackInvokedCallback(
                OnBackInvokedDispatcher.PRIORITY_DEFAULT
            ) {
                handleBack()
            }
        }

        configureWebView(wv)
        wv.loadUrl(LOGIN_URL)
    }

    @SuppressLint("SetJavaScriptEnabled")
    private fun configureWebView(wv: WebView) {
        val cm = CookieManager.getInstance()
        cm.setAcceptCookie(true)
        cm.setAcceptThirdPartyCookies(wv, true)

        val defaultUa = try {
            WebSettings.getDefaultUserAgent(this)
        } catch (_: Exception) {
            MOBILE_FALLBACK_UA
        }
        val cleanUa = defaultUa.replace("; wv)", ")").replace("Version/4.0 ", "")

        wv.settings.apply {
            javaScriptEnabled = true
            domStorageEnabled = true
            databaseEnabled = true
            setSupportZoom(true)
            builtInZoomControls = false
            useWideViewPort = true
            loadWithOverviewMode = true
            mixedContentMode = WebSettings.MIXED_CONTENT_COMPATIBILITY_MODE
            userAgentString = cleanUa
        }

        wv.webChromeClient = object : WebChromeClient() {
            override fun onProgressChanged(view: WebView?, newProgress: Int) {
                val bar = progressBar ?: return
                if (newProgress in 1..99) {
                    bar.visibility = View.VISIBLE
                    bar.progress = newProgress
                } else {
                    bar.visibility = View.GONE
                }
            }
        }

        wv.webViewClient = object : WebViewClient() {
            override fun shouldOverrideUrlLoading(view: WebView?, request: WebResourceRequest?): Boolean {
                val uri = request?.url ?: return false
                val scheme = uri.scheme?.lowercase() ?: return true
                // Keep everything inside the WebView; block intent:// and instagram:// app handoffs.
                if (scheme != "http" && scheme != "https") {
                    return true
                }
                return !isAllowedAuthHost(uri.host)
            }

            override fun onPageFinished(view: WebView?, url: String?) {
                super.onPageFinished(view, url)
                checkSessionState(url)
            }

            override fun doUpdateVisitedHistory(view: WebView?, url: String?, isReload: Boolean) {
                super.doUpdateVisitedHistory(view, url, isReload)
                checkSessionState(url)
            }
        }
    }

    private fun isAllowedAuthHost(host: String?): Boolean {
        if (host.isNullOrBlank()) return false
        val h = host.lowercase()
        return ALLOWED_DOMAINS.any { h == it || h.endsWith(".$it") }
    }

    private fun checkSessionState(currentUrl: String?) {
        if (isCompleting) return
        val hasSession = InstagramSession.hasSession()
        if (!hasSession) return

        doneButton?.visibility = View.VISIBLE

        val uri = currentUrl?.let { Uri.parse(it) }
        val host = uri?.host?.lowercase() ?: ""
        val path = uri?.path?.lowercase() ?: ""

        val onInstagram = host == "instagram.com" || host.endsWith(".instagram.com")
        val onAuthGate = path.startsWith("/accounts/login") ||
            path.startsWith("/accounts/emailsignup") ||
            path.startsWith("/accounts/suspended") ||
            path.startsWith("/challenge") ||
            path.startsWith("/two_factor") ||
            path.startsWith("/consent")

        if (onInstagram && !onAuthGate && !finishScheduled) {
            finishScheduled = true
            CookieManager.getInstance().flush()
            mainHandler.postDelayed(finishRunnable, 450L)
        }
    }

    private fun completeLogin(resultCode: Int) {
        if (isCompleting) return
        isCompleting = true
        mainHandler.removeCallbacks(finishRunnable)
        setResult(resultCode)
        finish()
    }

    private fun handleBack() {
        val wv = webView
        if (wv != null && wv.canGoBack()) {
            wv.goBack()
        } else {
            val res = if (InstagramSession.hasSession()) Activity.RESULT_OK else Activity.RESULT_CANCELED
            completeLogin(res)
        }
    }

    @Suppress("DEPRECATION")
    @Deprecated("Deprecated in Java")
    override fun onBackPressed() {
        handleBack()
    }

    override fun onDestroy() {
        mainHandler.removeCallbacks(finishRunnable)
        val wv = webView
        webView = null
        if (wv != null) {
            try {
                wv.stopLoading()
                wv.webViewClient = WebViewClient()
                wv.webChromeClient = null
                wv.loadUrl("about:blank")
                wv.onPause()
                wv.removeAllViews()
                wv.destroy()
            } catch (_: Exception) {}
        }
        super.onDestroy()
    }

    private fun dp(value: Int): Int =
        TypedValue.applyDimension(
            TypedValue.COMPLEX_UNIT_DIP,
            value.toFloat(),
            resources.displayMetrics
        ).toInt()

    companion object {
        private const val LOGIN_URL = "https://www.instagram.com/accounts/login/"
        private const val MOBILE_FALLBACK_UA =
            "Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 " +
                "(KHTML, like Gecko) Chrome/131.0.0.0 Mobile Safari/537.36"
        private val ALLOWED_DOMAINS = listOf(
            "instagram.com",
            "facebook.com",
            "fb.com",
            "meta.com",
            "cdninstagram.com",
            "fbcdn.net"
        )
    }
}
