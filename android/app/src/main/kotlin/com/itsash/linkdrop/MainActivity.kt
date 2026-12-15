package com.itsash.linkdrop

import android.content.Intent
import android.os.Handler
import android.os.Looper
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.Executors

class MainActivity : FlutterActivity() {
    private val shareChannelName = "linkdrop/share_text"
    private val systemChannelName = "linkdrop/system"
    private val muxerChannelName = "linkdrop/muxer"
    private val snifferChannelName = "linkdrop/sniffer"
    private val fgChannelName = "linkdrop/foreground_service"
    private val instagramAuthChannelName = "linkdrop/instagram_auth"

    private var shareChannel: MethodChannel? = null
    private val workerExecutor = Executors.newCachedThreadPool()
    private val mainHandler = Handler(Looper.getMainLooper())
    private var mediaSniffer: MediaSniffer? = null
    private var pendingIgAuthResult: MethodChannel.Result? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val messenger = flutterEngine.dartExecutor.binaryMessenger
        val sniffer = MediaSniffer(applicationContext)
        mediaSniffer = sniffer

        shareChannel = MethodChannel(messenger, shareChannelName).apply {
            setMethodCallHandler { call, result ->
                if (call.method == "getInitialText") {
                    val text = extractSharedText(intent)
                    if (text != null) {
                        intent?.removeExtra(Intent.EXTRA_TEXT)
                        intent?.removeExtra(Intent.EXTRA_SUBJECT)
                    }
                    result.success(text)
                } else {
                    result.notImplemented()
                }
            }
        }

        MethodChannel(messenger, systemChannelName).setMethodCallHandler { call, result ->
            when (call.method) {
                "publishToDownloads" -> {
                    val sourcePath = call.argument<String>("sourcePath")
                    val fileName = call.argument<String>("fileName")
                    val mimeType = call.argument<String>("mimeType")
                    if (sourcePath.isNullOrBlank() || fileName.isNullOrBlank()) {
                        result.error("INVALID_ARGS", "sourcePath and fileName are required", null)
                        return@setMethodCallHandler
                    }
                    workerExecutor.execute {
                        try {
                            val published = StorageBridge.publishToDownloads(
                                applicationContext,
                                sourcePath,
                                fileName,
                                mimeType
                            )
                            mainHandler.post { result.success(published) }
                        } catch (e: Exception) {
                            mainHandler.post { result.error("PUBLISH_FAILED", e.message, null) }
                        }
                    }
                }
                "openFile" -> {
                    val pathOrUri = call.argument<String>("pathOrUri") ?: ""
                    val mimeType = call.argument<String>("mimeType")
                    result.success(StorageBridge.openFile(applicationContext, pathOrUri, mimeType))
                }
                "shareFile" -> {
                    val pathOrUri = call.argument<String>("pathOrUri") ?: ""
                    val mimeType = call.argument<String>("mimeType")
                    val fileName = call.argument<String>("fileName")
                    result.success(
                        StorageBridge.shareFile(applicationContext, pathOrUri, mimeType, fileName)
                    )
                }
                "deleteFile" -> {
                    val pathOrUri = call.argument<String>("pathOrUri") ?: ""
                    workerExecutor.execute {
                        val deleted = StorageBridge.deleteEntry(applicationContext, pathOrUri)
                        mainHandler.post { result.success(deleted) }
                    }
                }
                "fileExists" -> {
                    val pathOrUri = call.argument<String>("pathOrUri") ?: ""
                    workerExecutor.execute {
                        val exists = StorageBridge.exists(applicationContext, pathOrUri)
                        mainHandler.post { result.success(exists) }
                    }
                }
                "availableStorageBytes" -> {
                    workerExecutor.execute {
                        val bytes = StorageBridge.availableStorageBytes()
                        mainHandler.post { result.success(bytes) }
                    }
                }
                "isOnWifi" -> {
                    result.success(StorageBridge.isOnWifi(applicationContext))
                }
                else -> result.notImplemented()
            }
        }

        MethodChannel(messenger, muxerChannelName).setMethodCallHandler { call, result ->
            if (call.method == "mux") {
                val videoPath = call.argument<String>("videoPath")
                val audioPath = call.argument<String>("audioPath")
                val outputPath = call.argument<String>("outputPath")
                if (videoPath.isNullOrBlank() || audioPath.isNullOrBlank() || outputPath.isNullOrBlank()) {
                    result.error("INVALID_ARGS", "videoPath, audioPath and outputPath are required", null)
                    return@setMethodCallHandler
                }
                workerExecutor.execute {
                    try {
                        MediaMuxerBridge.mux(videoPath, audioPath, outputPath)
                        mainHandler.post { result.success(true) }
                    } catch (e: Exception) {
                        mainHandler.post { result.error("MUX_FAILED", e.message, null) }
                    }
                }
            } else {
                result.notImplemented()
            }
        }

        MethodChannel(messenger, snifferChannelName).setMethodCallHandler { call, result ->
            when (call.method) {
                "sniff" -> {
                    val id = call.argument<String>("id") ?: System.nanoTime().toString()
                    val url = call.argument<String>("url")
                    val userAgent = call.argument<String>("userAgent") ?: DEFAULT_UA
                    val timeoutMs = (call.argument<Number>("timeoutMs")?.toLong()) ?: 15000L
                    if (url.isNullOrBlank()) {
                        result.error("INVALID_ARGS", "url is required", null)
                        return@setMethodCallHandler
                    }
                    sniffer.sniff(id, url, userAgent, timeoutMs) { payload ->
                        try {
                            result.success(payload)
                        } catch (_: Exception) {}
                    }
                }
                "cancel" -> {
                    val id = call.argument<String>("id")
                    if (!id.isNullOrBlank()) sniffer.cancel(id)
                    result.success(true)
                }
                else -> result.notImplemented()
            }
        }

        MethodChannel(messenger, fgChannelName).setMethodCallHandler { call, result ->
            when (call.method) {
                "update" -> {
                    val title = call.argument<String>("title") ?: "Downloading"
                    val subtitle = call.argument<String>("subtitle") ?: ""
                    val progress = call.argument<Int>("progress") ?: -1
                    val indeterminate = call.argument<Boolean>("indeterminate") ?: (progress < 0)
                    DownloadForegroundService.update(
                        applicationContext,
                        title,
                        subtitle,
                        progress,
                        indeterminate
                    )
                    result.success(true)
                }
                "stop" -> {
                    DownloadForegroundService.stop(applicationContext)
                    result.success(true)
                }
                else -> result.notImplemented()
            }
        }

        MethodChannel(messenger, instagramAuthChannelName).setMethodCallHandler { call, result ->
            when (call.method) {
                "openLogin" -> {
                    if (pendingIgAuthResult != null) {
                        result.error("AUTH_IN_PROGRESS", "Instagram sign-in is already open.", null)
                        return@setMethodCallHandler
                    }
                    pendingIgAuthResult = result
                    try {
                        val intent = Intent(this, InstagramAuthActivity::class.java)
                        @Suppress("DEPRECATION")
                        startActivityForResult(intent, REQ_INSTAGRAM_AUTH)
                    } catch (e: Exception) {
                        pendingIgAuthResult = null
                        result.error("AUTH_LAUNCH_FAILED", e.message, null)
                    }
                }
                "getStatus" -> {
                    result.success(InstagramSession.getStatus())
                }
                "getCookies" -> {
                    result.success(InstagramSession.getCookieHeader())
                }
                "signOut" -> {
                    InstagramSession.clearSession {
                        mainHandler.post {
                            try {
                                result.success(true)
                            } catch (_: Exception) {}
                        }
                    }
                }
                else -> result.notImplemented()
            }
        }
    }

    @Suppress("DEPRECATION")
    @Deprecated("Deprecated in Java")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (requestCode == REQ_INSTAGRAM_AUTH) {
            val pending = pendingIgAuthResult
            pendingIgAuthResult = null
            if (pending != null) {
                try {
                    pending.success(InstagramSession.getStatus())
                } catch (_: Exception) {}
            }
            return
        }
        super.onActivityResult(requestCode, resultCode, data)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        extractSharedText(intent)?.let { text ->
            shareChannel?.invokeMethod("onSharedText", text)
        }
    }

    override fun onDestroy() {
        pendingIgAuthResult?.let {
            pendingIgAuthResult = null
            try {
                it.success(mapOf("signedIn" to false, "userId" to null))
            } catch (_: Exception) {}
        }
        mediaSniffer?.destroyAll()
        mediaSniffer = null
        workerExecutor.shutdownNow()
        super.onDestroy()
    }

    private fun extractSharedText(intent: Intent?): String? {
        if (intent == null) return null
        if (intent.action == Intent.ACTION_SEND) {
            val extra = intent.getStringExtra(Intent.EXTRA_TEXT)
            if (!extra.isNullOrBlank()) return extra
            val subject = intent.getStringExtra(Intent.EXTRA_SUBJECT)
            if (!subject.isNullOrBlank() && subject.contains("http")) return subject
            val clip = intent.clipData
            if (clip != null && clip.itemCount > 0) {
                val clipText = clip.getItemAt(0)?.coerceToText(this)?.toString()
                if (!clipText.isNullOrBlank() && clipText.contains("http")) return clipText
            }
        }
        return null
    }

    companion object {
        private const val REQ_INSTAGRAM_AUTH = 4107
        private const val DEFAULT_UA =
            "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 " +
                "(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
    }
}
