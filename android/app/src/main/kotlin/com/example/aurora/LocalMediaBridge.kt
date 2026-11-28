package com.example.aurora

import android.app.Activity
import android.content.ActivityNotFoundException
import android.content.Intent
import android.net.Uri
import android.provider.OpenableColumns
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.util.UUID

/**
 * Playlist and subtitle files, over `dawnplayer/local_media` (methods) and
 * `dawnplayer/local_media/opened` (playlists opened in the app from a file
 * manager or "Open with"). The iOS side is LocalMediaBridge in
 * AppDelegate.swift; both speak the same payloads.
 *
 * Both kinds are small, so each is copied into the app's own storage at once
 * and nothing outside it is referenced later. Dawn Player does not play video
 * files from the device.
 */
class LocalMediaBridge(private val activity: Activity, messenger: BinaryMessenger) {
    private var sink: EventChannel.EventSink? = null

    /** Playlists opened before Dart started listening: the one that launched us. */
    private val pending = mutableListOf<Map<String, Any?>>()

    private var pickResult: MethodChannel.Result? = null

    init {
        releaseLegacyVideoGrants()
        MethodChannel(messenger, "dawnplayer/local_media").setMethodCallHandler { call, result ->
            when (call.method) {
                "pick" -> pick(call.argument<String>("kind") ?: "", result)
                else -> result.notImplemented()
            }
        }
        EventChannel(messenger, "dawnplayer/local_media/opened").setStreamHandler(
            object : EventChannel.StreamHandler {
                override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
                    sink = events
                    pending.forEach { events?.success(it) }
                    pending.clear()
                }

                override fun onCancel(arguments: Any?) {
                    sink = null
                }
            },
        )
    }

    /**
     * Earlier versions persisted a read grant for every video picked or opened,
     * so it could be resumed after a restart. Nothing reads those files any
     * more, so the grants are given back. Playlists and subtitles were always
     * copied and never held one, so every persisted grant is a video's.
     */
    private fun releaseLegacyVideoGrants() {
        val resolver = activity.contentResolver
        for (grant in resolver.persistedUriPermissions) {
            try {
                resolver.releasePersistableUriPermission(
                    grant.uri,
                    Intent.FLAG_GRANT_READ_URI_PERMISSION,
                )
            } catch (e: SecurityException) {
                // Already gone (the file or its provider was removed).
            }
        }
    }

    private fun pick(kind: String, result: MethodChannel.Result) {
        if (kind != "playlist" && kind != "subtitle") {
            result.error("bad_kind", "Unknown file kind: $kind", null)
            return
        }
        if (pickResult != null) {
            result.error("busy", "A picker is already open", null)
            return
        }
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            // Subtitles and playlists have no MIME type providers agree on, so
            // the picker shows everything.
            type = "*/*"
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        }
        pickResult = result
        try {
            @Suppress("DEPRECATION")
            activity.startActivityForResult(intent, REQUEST_PICK)
        } catch (e: ActivityNotFoundException) {
            // Some TV builds ship without a document picker at all.
            pickResult = null
            result.error("no_picker", "This device has no file picker", null)
        }
    }

    /** Returns true when the result was ours. */
    fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?): Boolean {
        if (requestCode != REQUEST_PICK) return false
        val result = pickResult ?: return true
        pickResult = null
        val uri = data?.data
        if (resultCode != Activity.RESULT_OK || uri == null) {
            result.success(null)
            return true
        }
        result.success(copyPayload(uri))
        return true
    }

    /** A VIEW intent: a playlist opened in Dawn Player from elsewhere. */
    fun handleIntent(intent: Intent?) {
        if (intent == null || intent.getBooleanExtra(EXTRA_HANDLED, false)) return
        if (intent.action != Intent.ACTION_VIEW) return
        val uri: Uri = intent.data ?: return
        val name = (displayName(uri) ?: uri.lastPathSegment ?: "").lowercase()
        val mime = intent.type ?: activity.contentResolver.getType(uri)
        val isPlaylist =
            name.endsWith(".m3u") || name.endsWith(".m3u8") || mime in PLAYLIST_MIMES
        if (!isPlaylist) return
        // Recreating the activity (rotation, a theme change) hands us the same
        // intent again; without this the playlist would be offered each time.
        intent.putExtra(EXTRA_HANDLED, true)
        val payload = copyPayload(uri)?.toMutableMap() ?: return
        payload["kind"] = "playlist"
        val current = sink
        if (current != null) current.success(payload) else pending.add(payload)
    }

    private fun displayName(uri: Uri): String? = query(uri, OpenableColumns.DISPLAY_NAME) {
        it.getString(0)
    }

    private fun <T> query(uri: Uri, column: String, read: (android.database.Cursor) -> T?): T? =
        try {
            activity.contentResolver.query(uri, arrayOf(column), null, null, null)?.use {
                if (it.moveToFirst()) read(it) else null
            }
        } catch (e: Exception) {
            null
        }

    /** A small file, copied into app storage so it outlives the grant. */
    private fun copyPayload(uri: Uri): Map<String, Any?>? {
        val name = displayName(uri) ?: uri.lastPathSegment ?: "file"
        val safeName = name.replace(Regex("[^\\w.\\- ]"), "_")
        val dir = File(activity.filesDir, "imports").apply { mkdirs() }
        val dest = File(dir, "${UUID.randomUUID()}-$safeName")
        return try {
            val input = activity.contentResolver.openInputStream(uri) ?: return null
            input.use { source -> dest.outputStream().use { source.copyTo(it) } }
            mapOf(
                "ref" to "path:${dest.absolutePath}",
                "name" to name,
                "size" to dest.length(),
                "path" to dest.absolutePath,
            )
        } catch (e: Exception) {
            null
        }
    }

    companion object {
        private const val REQUEST_PICK = 0xDA7
        private const val EXTRA_HANDLED = "com.dawnplayer.player.HANDLED"
        private val PLAYLIST_MIMES = setOf(
            "audio/x-mpegurl",
            "audio/mpegurl",
            "application/x-mpegurl",
            "application/vnd.apple.mpegurl",
        )
    }
}
