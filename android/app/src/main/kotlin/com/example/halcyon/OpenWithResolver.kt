package com.example.halcyon

import android.content.ContentResolver
import android.content.ContentUris
import android.content.Context
import android.database.Cursor
import android.net.Uri
import android.provider.DocumentsContract
import android.provider.MediaStore
import android.provider.OpenableColumns
import android.util.Log
import java.io.File
import java.io.FileOutputStream
import java.io.IOException

sealed interface OpenWithTarget {
    data class RealPath(val path: String) : OpenWithTarget
    data class CachedCopy(val path: String) : OpenWithTarget
    data class Unreadable(val source: String) : OpenWithTarget
}

// Turns an ACTION_VIEW uri into something Dart can open. Order: real path
// (file://, external-storage document, MediaStore, provider _data, FileProvider
// path heuristic) -> app-private cached copy -> Unreadable. A real path is
// accepted only when the file exists and, if the provider reports a size, the
// size matches, so a heuristic cannot silently pick a different file.
object OpenWithResolver {
    private const val LOG_TAG = "Halcyon"
    private const val CACHE_SUBDIR = "open_with"
    private const val EXTERNAL_STORAGE_AUTHORITY = "com.android.externalstorage.documents"
    private const val MEDIA_DOCUMENTS_AUTHORITY = "com.android.providers.media.documents"
    private const val MEDIASTORE_AUTHORITY = MediaStore.AUTHORITY
    private const val IMAGE_DOC_PREFIX = "image:"
    private val REAL_PATH_PREFIXES = listOf("/storage/", "/sdcard/")

    fun resolve(context: Context, uri: Uri): OpenWithTarget {
        val target = resolveTarget(context, uri)
        val copyDirFiles = File(context.cacheDir, CACHE_SUBDIR).list()?.size ?: 0
        val (kind, path) = when (target) {
            is OpenWithTarget.RealPath -> "real" to target.path
            is OpenWithTarget.CachedCopy -> "copy" to target.path
            is OpenWithTarget.Unreadable -> "failed" to target.source
        }
        Log.i(LOG_TAG, "OpenWith uri=$uri kind=$kind path=$path copyDirFiles=$copyDirFiles")
        return target
    }

    private fun resolveTarget(context: Context, uri: Uri): OpenWithTarget {
        return when (uri.scheme) {
            ContentResolver.SCHEME_FILE -> {
                val path = uri.path
                if (!path.isNullOrEmpty() && File(path).isFile) {
                    OpenWithTarget.RealPath(path)
                } else {
                    OpenWithTarget.Unreadable(uri.toString())
                }
            }
            ContentResolver.SCHEME_CONTENT -> {
                val real = realPathFor(context, uri)
                if (real != null) OpenWithTarget.RealPath(real) else copyToCache(context, uri)
            }
            else -> {
                Log.w(LOG_TAG, "OpenWith: unsupported scheme, expected file or content, got ${uri.scheme} in $uri")
                OpenWithTarget.Unreadable(uri.toString())
            }
        }
    }

    private fun realPathFor(context: Context, uri: Uri): String? {
        val candidate = candidatePath(context, uri) ?: return null
        val file = File(candidate)
        if (!file.isFile) return null
        val reported = query(context, uri, OpenableColumns.SIZE) { c, i ->
            if (c.isNull(i)) null else c.getLong(i)
        }
        if (reported != null && reported != file.length()) {
            Log.w(LOG_TAG, "OpenWith: size mismatch for $candidate: provider=$reported file=${file.length()}")
            return null
        }
        return candidate
    }

    private fun candidatePath(context: Context, uri: Uri): String? {
        return when (uri.authority) {
            EXTERNAL_STORAGE_AUTHORITY ->
                VolumePaths.documentIdToPath(DocumentsContract.getDocumentId(uri))
            MEDIA_DOCUMENTS_AUTHORITY -> {
                val docId = DocumentsContract.getDocumentId(uri)
                val id = if (docId.startsWith(IMAGE_DOC_PREFIX)) {
                    docId.removePrefix(IMAGE_DOC_PREFIX).toLongOrNull()
                } else {
                    null
                }
                if (id == null) null else dataColumn(
                    context,
                    ContentUris.withAppendedId(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, id),
                )
            }
            MEDIASTORE_AUTHORITY -> dataColumn(context, uri)
            else -> dataColumn(context, uri) ?: pathAfterFirstSegment(uri)
        }
    }

    private fun dataColumn(context: Context, uri: Uri): String? =
        query(context, uri, MediaStore.MediaColumns.DATA) { c, i -> c.getString(i) }
            ?.takeIf { it.isNotEmpty() }

    // FileProvider uris look like content://<authority>/<root-name>/<real path>.
    private fun pathAfterFirstSegment(uri: Uri): String? {
        val path = uri.path ?: return null
        val rest = "/" + path.removePrefix("/").substringAfter('/', "")
        return rest.takeIf { r -> REAL_PATH_PREFIXES.any { r.startsWith(it) } }
    }

    // First row, first column of the query, or null if the provider refuses or
    // has no such column. A refusal is logged, not fatal: the caller falls
    // through to the next resolution step.
    private fun <T> query(context: Context, uri: Uri, column: String, read: (Cursor, Int) -> T?): T? {
        return try {
            context.contentResolver.query(uri, arrayOf(column), null, null, null)?.use { cursor ->
                val index = cursor.getColumnIndex(column)
                if (index >= 0 && cursor.moveToFirst()) read(cursor, index) else null
            }
        } catch (e: IllegalArgumentException) {
            Log.w(LOG_TAG, "OpenWith: provider has no column $column for $uri", e)
            null
        } catch (e: SecurityException) {
            Log.w(LOG_TAG, "OpenWith: no permission to query $column of $uri", e)
            null
        }
    }

    // No real path: stream the provider's bytes into the app cache. The folder
    // is emptied first so the "folder" Dart lists holds only this photo.
    private fun copyToCache(context: Context, uri: Uri): OpenWithTarget {
        val name = query(context, uri, OpenableColumns.DISPLAY_NAME) { c, i -> c.getString(i) }
            ?: uri.lastPathSegment
        val safeName = name?.substringAfterLast('/')?.substringAfterLast(':').orEmpty()
        if (safeName.isEmpty()) {
            Log.w(LOG_TAG, "OpenWith: no display name for $uri")
            return OpenWithTarget.Unreadable(uri.toString())
        }
        return try {
            val dir = File(context.cacheDir, CACHE_SUBDIR)
            dir.mkdirs()
            dir.listFiles()?.forEach {
                if (!it.deleteRecursively()) throw IOException("could not delete stale cache entry ${it.path}")
            }
            val target = File(dir, safeName)
            val input = context.contentResolver.openInputStream(uri)
                ?: throw IOException("provider returned no stream for $uri")
            input.use { FileOutputStream(target).use { out -> it.copyTo(out) } }
            OpenWithTarget.CachedCopy(target.absolutePath)
        } catch (e: IOException) {
            Log.w(LOG_TAG, "OpenWith: could not copy $uri into cacheDir", e)
            OpenWithTarget.Unreadable(safeName)
        } catch (e: SecurityException) {
            Log.w(LOG_TAG, "OpenWith: no read access to $uri", e)
            OpenWithTarget.Unreadable(safeName)
        }
    }
}
