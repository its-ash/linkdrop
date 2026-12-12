package com.itsash.linkdrop

import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.media.MediaScannerConnection
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.os.StatFs
import android.provider.MediaStore
import androidx.core.content.FileProvider
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream

object StorageBridge {
    private const val COPY_BUFFER_SIZE = 256 * 1024

    fun publishToDownloads(
        context: Context,
        sourcePath: String,
        fileName: String,
        mimeType: String?
    ): Map<String, String> {
        val src = File(sourcePath)
        if (!src.exists()) throw IllegalStateException("Source file does not exist: $sourcePath")

        val safeMime = mimeType?.takeIf { it.isNotBlank() } ?: "application/octet-stream"

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            val resolver = context.contentResolver
            val values = ContentValues().apply {
                put(MediaStore.Downloads.DISPLAY_NAME, fileName)
                put(MediaStore.Downloads.MIME_TYPE, safeMime)
                put(
                    MediaStore.Downloads.RELATIVE_PATH,
                    "${Environment.DIRECTORY_DOWNLOADS}/LinkDrop"
                )
                put(MediaStore.Downloads.IS_PENDING, 1)
            }

            val uri = resolver.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, values)
                ?: throw IllegalStateException("Could not create MediaStore entry for $fileName")

            try {
                resolver.openOutputStream(uri)?.use { out ->
                    FileInputStream(src).use { input ->
                        val buf = ByteArray(COPY_BUFFER_SIZE)
                        while (true) {
                            val read = input.read(buf)
                            if (read <= 0) break
                            out.write(buf, 0, read)
                        }
                        out.flush()
                    }
                } ?: throw IllegalStateException("Failed to open output stream for $uri")

                val doneValues = ContentValues().apply {
                    put(MediaStore.Downloads.IS_PENDING, 0)
                }
                resolver.update(uri, doneValues, null, null)

                var actualName = fileName
                resolver.query(
                    uri,
                    arrayOf(MediaStore.Downloads.DISPLAY_NAME),
                    null,
                    null,
                    null
                )?.use { cursor ->
                    if (cursor.moveToFirst()) {
                        actualName = cursor.getString(0) ?: fileName
                    }
                }

                src.delete()
                val displayPath =
                    "${Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_DOWNLOADS)}/LinkDrop/$actualName"
                return mapOf(
                    "contentUri" to uri.toString(),
                    "displayPath" to displayPath,
                    "fileName" to actualName
                )
            } catch (e: Exception) {
                try {
                    resolver.delete(uri, null, null)
                } catch (_: Exception) {}
                throw e
            }
        }

        val downloadsDir = File(
            Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_DOWNLOADS),
            "LinkDrop"
        )
        if (!downloadsDir.exists()) downloadsDir.mkdirs()

        val dest = uniqueFile(downloadsDir, fileName)
        if (!src.renameTo(dest)) {
            FileInputStream(src).use { input ->
                FileOutputStream(dest).use { out ->
                    val buf = ByteArray(COPY_BUFFER_SIZE)
                    while (true) {
                        val read = input.read(buf)
                        if (read <= 0) break
                        out.write(buf, 0, read)
                    }
                    out.flush()
                }
            }
            src.delete()
        }

        MediaScannerConnection.scanFile(
            context,
            arrayOf(dest.absolutePath),
            arrayOf(safeMime),
            null
        )

        return mapOf(
            "contentUri" to "",
            "displayPath" to dest.absolutePath,
            "fileName" to dest.name
        )
    }

    fun openFile(context: Context, pathOrUri: String, mimeType: String?): Boolean {
        val uri = resolveUri(context, pathOrUri) ?: return false
        val safeMime = mimeType?.takeIf { it.isNotBlank() } ?: "*/*"
        val intent = Intent(Intent.ACTION_VIEW).apply {
            setDataAndType(uri, safeMime)
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_ACTIVITY_NEW_TASK)
        }
        return try {
            context.startActivity(intent)
            true
        } catch (_: Exception) {
            try {
                val fallback = Intent(Intent.ACTION_VIEW).apply {
                    setDataAndType(uri, "*/*")
                    addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_ACTIVITY_NEW_TASK)
                }
                context.startActivity(fallback)
                true
            } catch (_: Exception) {
                false
            }
        }
    }

    fun shareFile(context: Context, pathOrUri: String, mimeType: String?, fileName: String?): Boolean {
        val uri = resolveUri(context, pathOrUri) ?: return false
        val safeMime = mimeType?.takeIf { it.isNotBlank() } ?: "*/*"
        val sendIntent = Intent(Intent.ACTION_SEND).apply {
            type = safeMime
            putExtra(Intent.EXTRA_STREAM, uri)
            if (!fileName.isNullOrBlank()) {
                putExtra(Intent.EXTRA_SUBJECT, fileName)
            }
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        }
        val chooser = Intent.createChooser(sendIntent, fileName ?: "Share file").apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        }
        return try {
            context.startActivity(chooser)
            true
        } catch (_: Exception) {
            false
        }
    }

    fun deleteEntry(context: Context, pathOrUri: String): Boolean {
        if (pathOrUri.startsWith("content://")) {
            return try {
                context.contentResolver.delete(Uri.parse(pathOrUri), null, null) > 0
            } catch (_: Exception) {
                false
            }
        }
        return try {
            val f = File(pathOrUri)
            !f.exists() || f.delete()
        } catch (_: Exception) {
            false
        }
    }

    fun exists(context: Context, pathOrUri: String): Boolean {
        if (pathOrUri.isBlank()) return false
        if (pathOrUri.startsWith("content://")) {
            return try {
                context.contentResolver.openAssetFileDescriptor(Uri.parse(pathOrUri), "r")?.use {
                    true
                } ?: false
            } catch (_: Exception) {
                false
            }
        }
        return File(pathOrUri).exists()
    }

    fun availableStorageBytes(): Long {
        return try {
            val stat = StatFs(Environment.getDataDirectory().path)
            stat.availableBytes
        } catch (_: Exception) {
            -1L
        }
    }

    fun isOnWifi(context: Context): Boolean {
        return try {
            val cm = context.getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager
            val network = cm.activeNetwork ?: return false
            val caps = cm.getNetworkCapabilities(network) ?: return false
            caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) ||
                caps.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET)
        } catch (_: Exception) {
            true
        }
    }

    private fun resolveUri(context: Context, pathOrUri: String): Uri? {
        if (pathOrUri.isBlank()) return null
        if (pathOrUri.startsWith("content://")) {
            return Uri.parse(pathOrUri)
        }
        val file = File(pathOrUri)
        if (!file.exists()) return null
        return try {
            FileProvider.getUriForFile(context, "${context.packageName}.fileprovider", file)
        } catch (_: Exception) {
            Uri.fromFile(file)
        }
    }

    private fun uniqueFile(dir: File, fileName: String): File {
        var candidate = File(dir, fileName)
        if (!candidate.exists()) return candidate
        val dot = fileName.lastIndexOf('.')
        val base = if (dot > 0) fileName.substring(0, dot) else fileName
        val ext = if (dot > 0) fileName.substring(dot) else ""
        var counter = 1
        while (candidate.exists()) {
            candidate = File(dir, "$base ($counter)$ext")
            counter++
        }
        return candidate
    }
}
