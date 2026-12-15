package com.itsash.linkdrop

import android.webkit.CookieManager
import android.webkit.WebStorage

/**
 * Reads and clears the local Android WebView CookieManager session for
 * Instagram. Cookies never leave the device except in direct requests to
 * instagram.com.
 */
object InstagramSession {
    private val COOKIE_URLS = listOf(
        "https://www.instagram.com/",
        "https://instagram.com/",
        "https://i.instagram.com/"
    )

    fun parseCookies(raw: String?): Map<String, String> {
        if (raw.isNullOrBlank()) return emptyMap()
        val out = LinkedHashMap<String, String>()
        for (part in raw.split(';')) {
            val eq = part.indexOf('=')
            if (eq <= 0) continue
            val key = part.substring(0, eq).trim()
            val value = part.substring(eq + 1).trim()
            if (key.isNotEmpty() && value.isNotEmpty() && value != "\"\"") {
                out[key] = value
            }
        }
        return out
    }

    fun getCookieHeader(): String? {
        val cm = try {
            CookieManager.getInstance()
        } catch (_: Exception) {
            return null
        }
        val merged = LinkedHashMap<String, String>()
        for (url in COOKIE_URLS) {
            val raw = try {
                cm.getCookie(url)
            } catch (_: Exception) {
                null
            }
            for ((k, v) in parseCookies(raw)) {
                merged.putIfAbsent(k, v)
            }
        }
        if (merged["sessionid"].isNullOrBlank()) return null
        return merged.entries.joinToString("; ") { "${it.key}=${it.value}" }
    }

    fun getStatus(): Map<String, Any?> {
        val cookies = parseCookies(getCookieHeader())
        val signedIn = !cookies["sessionid"].isNullOrBlank()
        val userId = cookies["ds_user_id"]?.takeIf { it.isNotBlank() }
        return mapOf(
            "signedIn" to signedIn,
            "userId" to if (signedIn) userId else null
        )
    }

    fun hasSession(): Boolean = !parseCookies(getCookieHeader())["sessionid"].isNullOrBlank()

    fun clearSession(onComplete: () -> Unit) {
        val cm = try {
            CookieManager.getInstance()
        } catch (_: Exception) {
            onComplete()
            return
        }

        val names = LinkedHashSet<String>()
        for (url in COOKIE_URLS) {
            val raw = try {
                cm.getCookie(url)
            } catch (_: Exception) {
                null
            }
            names.addAll(parseCookies(raw).keys)
        }
        names.addAll(listOf("sessionid", "ds_user_id", "csrftoken", "rur", "mid", "ig_did", "shbid", "shbts"))

        for (url in COOKIE_URLS) {
            for (name in names) {
                cm.setCookie(url, "$name=; Max-Age=0; Path=/; Domain=.instagram.com; Secure")
                cm.setCookie(url, "$name=; Max-Age=0; Path=/; Secure")
                cm.setCookie(url, "$name=; Expires=Thu, 01 Jan 1970 00:00:00 GMT; Path=/; Domain=.instagram.com")
                cm.setCookie(url, "$name=; Expires=Thu, 01 Jan 1970 00:00:00 GMT; Path=/")
            }
        }
        cm.flush()

        try {
            val storage = WebStorage.getInstance()
            storage.deleteOrigin("https://www.instagram.com")
            storage.deleteOrigin("https://instagram.com")
            storage.deleteOrigin("https://i.instagram.com")
        } catch (_: Exception) {}

        if (hasSession()) {
            cm.removeAllCookies {
                cm.flush()
                onComplete()
            }
        } else {
            onComplete()
        }
    }
}
