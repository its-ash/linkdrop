package com.itsash.linkdrop

import android.media.MediaCodec
import android.media.MediaExtractor
import android.media.MediaFormat
import android.media.MediaMuxer
import android.os.Build
import java.io.File
import java.nio.ByteBuffer

object MediaMuxerBridge {
    private const val DEFAULT_BUFFER_SIZE = 2 * 1024 * 1024

    fun mux(videoPath: String, audioPath: String, outputPath: String) {
        val outFile = File(outputPath)
        outFile.parentFile?.mkdirs()

        val videoExtractor = MediaExtractor()
        val audioExtractor = MediaExtractor()
        var muxer: MediaMuxer? = null
        var started = false

        try {
            videoExtractor.setDataSource(videoPath)
            val videoTrackIndex = findTrack(videoExtractor, "video/")
            if (videoTrackIndex < 0) {
                throw IllegalArgumentException("No video track found in $videoPath")
            }
            videoExtractor.selectTrack(videoTrackIndex)
            val videoFormat = videoExtractor.getTrackFormat(videoTrackIndex)
            val videoMime = videoFormat.getString(MediaFormat.KEY_MIME) ?: ""

            audioExtractor.setDataSource(audioPath)
            val audioTrackIndex = findTrack(audioExtractor, "audio/")
            if (audioTrackIndex < 0) {
                throw IllegalArgumentException("No audio track found in $audioPath")
            }
            audioExtractor.selectTrack(audioTrackIndex)
            val audioFormat = audioExtractor.getTrackFormat(audioTrackIndex)
            val audioMime = audioFormat.getString(MediaFormat.KEY_MIME) ?: ""

            val isWebm = videoMime.contains("vp8") ||
                videoMime.contains("vp9") ||
                audioMime.contains("opus") ||
                audioMime.contains("vorbis")

            val outputFormat = if (isWebm) {
                MediaMuxer.OutputFormat.MUXER_OUTPUT_WEBM
            } else {
                MediaMuxer.OutputFormat.MUXER_OUTPUT_MPEG_4
            }

            muxer = MediaMuxer(outputPath, outputFormat)
            if (videoFormat.containsKey(MediaFormat.KEY_ROTATION)) {
                muxer.setOrientationHint(videoFormat.getInteger(MediaFormat.KEY_ROTATION))
            }

            val outVideoTrack = muxer.addTrack(videoFormat)
            val outAudioTrack = muxer.addTrack(audioFormat)
            muxer.start()
            started = true

            val maxInput = maxOf(
                DEFAULT_BUFFER_SIZE,
                safeMaxInputSize(videoFormat),
                safeMaxInputSize(audioFormat)
            )
            val buffer = ByteBuffer.allocate(maxInput)

            copySamples(videoExtractor, muxer, outVideoTrack, buffer)
            copySamples(audioExtractor, muxer, outAudioTrack, buffer)
        } catch (e: Exception) {
            if (outFile.exists()) outFile.delete()
            throw e
        } finally {
            try {
                videoExtractor.release()
            } catch (_: Exception) {}
            try {
                audioExtractor.release()
            } catch (_: Exception) {}
            try {
                if (started) muxer?.stop()
            } catch (_: Exception) {
                if (outFile.exists()) outFile.delete()
            }
            try {
                muxer?.release()
            } catch (_: Exception) {}
        }
    }

    private fun findTrack(extractor: MediaExtractor, prefix: String): Int {
        for (i in 0 until extractor.trackCount) {
            val mime = extractor.getTrackFormat(i).getString(MediaFormat.KEY_MIME) ?: continue
            if (mime.startsWith(prefix)) return i
        }
        return -1
    }

    private fun safeMaxInputSize(format: MediaFormat): Int {
        return if (format.containsKey(MediaFormat.KEY_MAX_INPUT_SIZE)) {
            format.getInteger(MediaFormat.KEY_MAX_INPUT_SIZE)
        } else {
            0
        }
    }

    private fun copySamples(
        extractor: MediaExtractor,
        muxer: MediaMuxer,
        outTrack: Int,
        buffer: ByteBuffer
    ) {
        val info = MediaCodec.BufferInfo()
        var lastPts = -1L
        while (true) {
            buffer.clear()
            val sampleSize = extractor.readSampleData(buffer, 0)
            if (sampleSize < 0) break

            var pts = extractor.sampleTime
            if (pts < 0) pts = if (lastPts >= 0) lastPts + 1 else 0L
            if (pts < lastPts) pts = lastPts
            lastPts = pts

            var flags = 0
            val sampleFlags = extractor.sampleFlags
            if ((sampleFlags and MediaExtractor.SAMPLE_FLAG_SYNC) != 0) {
                flags = flags or MediaCodec.BUFFER_FLAG_KEY_FRAME
            }
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O &&
                (sampleFlags and MediaExtractor.SAMPLE_FLAG_PARTIAL_FRAME) != 0
            ) {
                flags = flags or MediaCodec.BUFFER_FLAG_PARTIAL_FRAME
            }

            info.offset = 0
            info.size = sampleSize
            info.presentationTimeUs = pts
            info.flags = flags

            muxer.writeSampleData(outTrack, buffer, info)
            extractor.advance()
        }
    }
}
