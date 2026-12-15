package com.itsash.linkdrop

import android.annotation.SuppressLint
import android.content.Context
import android.os.Handler
import android.os.Looper
import android.webkit.CookieManager
import android.webkit.WebResourceError
import android.webkit.WebResourceRequest
import android.webkit.WebResourceResponse
import android.webkit.WebSettings
import android.webkit.WebView
import android.webkit.WebViewClient
import org.json.JSONObject
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Serialized offscreen Android WebView that intercepts actual network media
 * requests (.m3u8, .mpd, .mp4, .webm, .m4a, .mp3, CDN video streams) plus live
 * cookies/headers and DOM video elements, then destroys the WebView cleanly.
 */
class MediaSniffer(private val appContext: Context) {
    private val mainHandler = Handler(Looper.getMainLooper())
    private val queue = ArrayDeque<SniffTask>()
    private var activeTask: SniffTask? = null

    private data class SniffTask(
        val id: String,
        val url: String,
        val userAgent: String,
        val timeoutMs: Long,
        val callback: (Map<String, Any?>) -> Unit,
        val cancelled: AtomicBoolean = AtomicBoolean(false),
        val finished: AtomicBoolean = AtomicBoolean(false),
        val mediaByUrl: ConcurrentHashMap<String, Map<String, Any?>> = ConcurrentHashMap(),
        var webView: WebView? = null,
        var pollRunnable: Runnable? = null,
        var timeoutRunnable: Runnable? = null,
        var graceRunnable: Runnable? = null,
        var jsInFlight: Boolean = false
    )

    fun sniff(
        id: String,
        url: String,
        userAgent: String,
        timeoutMs: Long,
        callback: (Map<String, Any?>) -> Unit
    ) {
        mainHandler.post {
            val task = SniffTask(id, url, userAgent, timeoutMs.coerceIn(4000L, 25000L), callback)
            queue.addLast(task)
            drainQueue()
        }
    }

    fun cancel(id: String) {
        mainHandler.post {
            val active = activeTask
            if (active != null && active.id == id) {
                active.cancelled.set(true)
                completeTask(active, html = "", title = "")
                return@post
            }
            val iterator = queue.iterator()
            while (iterator.hasNext()) {
                val queued = iterator.next()
                if (queued.id == id) {
                    queued.cancelled.set(true)
                    iterator.remove()
                    queued.callback(mapOf("cancelled" to true, "media" to emptyList<Any>(), "html" to ""))
                    break
                }
            }
        }
    }

    fun destroyAll() {
        mainHandler.post {
            activeTask?.let {
                it.cancelled.set(true)
                completeTask(it, html = "", title = "")
            }
            while (queue.isNotEmpty()) {
                val task = queue.removeFirst()
                task.cancelled.set(true)
                task.callback(mapOf("cancelled" to true, "media" to emptyList<Any>(), "html" to ""))
            }
        }
    }

    private fun drainQueue() {
        if (activeTask != null || queue.isEmpty()) return
        val task = queue.removeFirst()
        if (task.cancelled.get()) {
            drainQueue()
            return
        }
        activeTask = task
        startTask(task)
    }

    @SuppressLint("SetJavaScriptEnabled")
    private fun startTask(task: SniffTask) {
        val webView = try {
            WebView(appContext)
        } catch (_: Exception) {
            completeTask(task, html = "", title = "")
            return
        }
        task.webView = webView

        val settings = webView.settings
        settings.javaScriptEnabled = true
        settings.domStorageEnabled = true
        settings.mediaPlaybackRequiresUserGesture = false
        settings.userAgentString = task.userAgent
        settings.mixedContentMode = WebSettings.MIXED_CONTENT_COMPATIBILITY_MODE
        settings.cacheMode = WebSettings.LOAD_DEFAULT
        settings.loadsImagesAutomatically = false

        webView.webViewClient = object : WebViewClient() {
            override fun shouldInterceptRequest(
                view: WebView?,
                request: WebResourceRequest?
            ): WebResourceResponse? {
                if (task.finished.get() || request == null) return null
                val reqUrl = request.url?.toString() ?: return null
                if (isCandidateMediaUrl(reqUrl)) {
                    val headers = HashMap<String, String>()
                    request.requestHeaders?.forEach { (k, v) ->
                        if (k.equals("Referer", true) ||
                            k.equals("Origin", true) ||
                            k.equals("User-Agent", true) ||
                            k.equals("Authorization", true)
                        ) {
                            headers[k] = v
                        }
                    }
                    if (!headers.containsKey("User-Agent")) {
                        headers["User-Agent"] = task.userAgent
                    }
                    val cookie = try {
                        CookieManager.getInstance().getCookie(reqUrl)
                    } catch (_: Exception) {
                        null
                    }
                    if (!cookie.isNullOrBlank()) {
                        headers["Cookie"] = cookie
                    }

                    val kind = classifyUrl(reqUrl)
                    task.mediaByUrl.putIfAbsent(
                        reqUrl,
                        mapOf(
                            "url" to reqUrl,
                            "kind" to kind,
                            "headers" to headers
                        )
                    )
                    scheduleGraceCompletion(task)
                }
                return null
            }

            override fun onPageFinished(view: WebView?, url: String?) {
                if (task.finished.get()) return
                startPollingDom(task)
            }

            override fun onReceivedError(
                view: WebView?,
                request: WebResourceRequest?,
                error: WebResourceError?
            ) {
                if (request?.isForMainFrame == true && task.mediaByUrl.isEmpty()) {
                    completeTask(task, html = "", title = "")
                }
            }
        }

        val timeoutRunnable = Runnable {
            captureDomAndFinish(task)
        }
        task.timeoutRunnable = timeoutRunnable
        mainHandler.postDelayed(timeoutRunnable, task.timeoutMs)

        webView.loadUrl(task.url)
    }

    private fun scheduleGraceCompletion(task: SniffTask) {
        mainHandler.post {
            if (task.finished.get() || task.graceRunnable != null) return@post
            val grace = Runnable {
                captureDomAndFinish(task)
            }
            task.graceRunnable = grace
            // Wait 2.2s after first media hit so HD / audio variants also register.
            mainHandler.postDelayed(grace, 2200L)
        }
    }

    private fun startPollingDom(task: SniffTask) {
        task.pollRunnable?.let { mainHandler.removeCallbacks(it) }
        var attempts = 0
        val poll = object : Runnable {
            override fun run() {
                if (task.finished.get()) return
                val wv = task.webView ?: return
                if (!task.jsInFlight) {
                    attempts++
                    task.jsInFlight = true
                    wv.evaluateJavascript(DOM_PROBE_JS) { raw ->
                        task.jsInFlight = false
                        if (task.finished.get()) return@evaluateJavascript
                        val parsed = decodeJsJson(raw)
                        if (parsed != null) {
                            absorbDomMedia(task, parsed)
                            val hasDomMedia = task.mediaByUrl.isNotEmpty()
                            val hasEmbeddedJson = parsed.optBoolean("hasJson", false)
                            if (hasDomMedia || hasEmbeddedJson || attempts >= 10) {
                                completeTask(
                                    task,
                                    html = parsed.optString("html", ""),
                                    title = parsed.optString("title", "")
                                )
                                return@evaluateJavascript
                            }
                        } else if (attempts >= 10) {
                            completeTask(task, html = "", title = "")
                            return@evaluateJavascript
                        }
                    }
                }
                if (!task.finished.get()) {
                    mainHandler.postDelayed(this, 850L)
                }
            }
        }
        task.pollRunnable = poll
        mainHandler.postDelayed(poll, 700L)
    }

    private fun captureDomAndFinish(task: SniffTask) {
        if (task.finished.get()) return
        val wv = task.webView
        if (wv == null) {
            completeTask(task, html = "", title = "")
            return
        }
        wv.evaluateJavascript(DOM_PROBE_JS) { raw ->
            val parsed = decodeJsJson(raw)
            if (parsed != null) {
                absorbDomMedia(task, parsed)
                completeTask(
                    task,
                    html = parsed.optString("html", ""),
                    title = parsed.optString("title", "")
                )
            } else {
                completeTask(task, html = "", title = "")
            }
        }
    }

    private fun absorbDomMedia(task: SniffTask, parsed: JSONObject) {
        val urls = parsed.optJSONArray("urls") ?: return
        val pageUrl = parsed.optString("pageUrl", task.url)
        val cookie = try {
            CookieManager.getInstance().getCookie(pageUrl)
        } catch (_: Exception) {
            null
        }
        val headers = HashMap<String, String>().apply {
            put("User-Agent", task.userAgent)
            put("Referer", pageUrl)
            if (!cookie.isNullOrBlank()) put("Cookie", cookie)
        }
        for (i in 0 until urls.length()) {
            val u = urls.optString(i, "").trim()
            if (u.startsWith("http://") || u.startsWith("https://")) {
                task.mediaByUrl.putIfAbsent(
                    u,
                    mapOf("url" to u, "kind" to classifyUrl(u), "headers" to headers)
                )
            }
        }
    }

    private fun completeTask(task: SniffTask, html: String, title: String) {
        if (!task.finished.compareAndSet(false, true)) return

        task.pollRunnable?.let { mainHandler.removeCallbacks(it) }
        task.timeoutRunnable?.let { mainHandler.removeCallbacks(it) }
        task.graceRunnable?.let { mainHandler.removeCallbacks(it) }

        val wv = task.webView
        task.webView = null
        if (wv != null) {
            try {
                wv.stopLoading()
                wv.webViewClient = WebViewClient()
                wv.loadUrl("about:blank")
                wv.onPause()
                wv.clearHistory()
                wv.removeAllViews()
                wv.destroy()
            } catch (_: Exception) {}
        }

        if (activeTask == task) {
            activeTask = null
        }

        val payload = mapOf(
            "cancelled" to task.cancelled.get(),
            "title" to title,
            "html" to html,
            "media" to task.mediaByUrl.values.toList()
        )
        task.callback(payload)
        drainQueue()
    }

    private fun decodeJsJson(raw: String?): JSONObject? {
        if (raw.isNullOrBlank() || raw == "null") return null
        return try {
            // evaluateJavascript returns a JSON-encoded string literal.
            val unquoted = JSONObject("{\"v\":$raw}").optString("v", "")
            if (unquoted.startsWith("{")) JSONObject(unquoted) else null
        } catch (_: Exception) {
            null
        }
    }

    private fun isCandidateMediaUrl(url: String): Boolean {
        val lower = url.lowercase()
        if (!lower.startsWith("http://") && !lower.startsWith("https://")) return false
        if (lower.contains(".js") || lower.contains(".css") || lower.contains(".svg") ||
            lower.contains(".woff") || lower.contains(".png") || lower.contains(".ico") ||
            lower.contains("doubleclick") || lower.contains("googlesyndication") ||
            lower.contains("analytics") || lower.contains("pixel.")
        ) {
            return false
        }
        val pathOnly = lower.substringBefore('?').substringBefore('#')
        if (MEDIA_EXTS.any { pathOnly.endsWith(it) }) return true
        if (lower.contains(".m3u8") || lower.contains(".mpd") ||
            lower.contains("/videoplayback?") ||
            (lower.contains("fbcdn.net") && (lower.contains(".mp4") || lower.contains("mime_type=video"))) ||
            (lower.contains("cdninstagram.com") && lower.contains(".mp4")) ||
            (lower.contains("video.twimg.com") && (lower.contains(".mp4") || lower.contains(".m3u8"))) ||
            (lower.contains("tiktokcdn") && (lower.contains("/video/") || lower.contains("mime_type=video"))) ||
            (lower.contains("vimeocdn") && (lower.contains(".mp4") || lower.contains(".m3u8")))
        ) {
            return true
        }
        return false
    }

    private fun classifyUrl(url: String): String {
        val lower = url.lowercase()
        val path = lower.substringBefore('?').substringBefore('#')
        return when {
            path.endsWith(".m3u8") || lower.contains(".m3u8") -> "hls"
            path.endsWith(".mpd") || lower.contains(".mpd") -> "dash"
            path.endsWith(".mp3") || path.endsWith(".m4a") || path.endsWith(".aac") ||
                path.endsWith(".ogg") || path.endsWith(".wav") || path.endsWith(".flac") -> "audio"
            else -> "video"
        }
    }

    companion object {
        private val MEDIA_EXTS = listOf(
            ".mp4", ".m4v", ".webm", ".mov", ".mkv",
            ".m3u8", ".mpd",
            ".mp3", ".m4a", ".aac", ".ogg", ".wav", ".flac"
        )

        private const val DOM_PROBE_JS = """
(function() {
  try {
    var urls = [];
    function add(u) {
      if (u && typeof u === 'string' && u.indexOf('http') === 0 && urls.indexOf(u) === -1) {
        urls.push(u);
      }
    }
    document.querySelectorAll('video, video source, audio, audio source').forEach(function(el) {
      add(el.currentSrc || el.src || el.getAttribute('src'));
    });
    if (window.performance && performance.getEntriesByType) {
      performance.getEntriesByType('resource').forEach(function(e) {
        var n = e.name || '';
        if (/\.(mp4|m4v|webm|m3u8|mpd|mp3|m4a)(\?|$)/i.test(n)) add(n);
      });
    }
    var html = document.documentElement ? document.documentElement.outerHTML : '';
    if (html.length > 2500000) html = html.substring(0, 2500000);
    var hasJson = html.indexOf('"video_versions"') !== -1 ||
      html.indexOf('"reels_media"') !== -1 ||
      html.indexOf('"browser_native_hd_url"') !== -1 ||
      html.indexOf('"playable_url"') !== -1 ||
      html.indexOf('__UNIVERSAL_DATA_FOR_REHYDRATION__') !== -1;
    return JSON.stringify({
      title: document.title || '',
      pageUrl: location.href || '',
      urls: urls,
      hasJson: hasJson,
      html: html
    });
  } catch (e) {
    return JSON.stringify({ title: '', pageUrl: '', urls: [], hasJson: false, html: '' });
  }
})();
"""
    }
}
