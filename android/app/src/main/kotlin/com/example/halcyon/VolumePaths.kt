package com.example.halcyon

import android.os.Environment

// The one SAF-document-ID -> filesystem-path mapping. Used by the folder
// picker (StorageAccess) and the "Open with" resolver (OpenWithResolver).
object VolumePaths {
    private const val PRIMARY_VOLUME = "primary"
    private const val SECONDARY_VOLUME_ROOT = "/storage"

    // docId is "<volume>:<relative path>" as issued by
    // com.android.externalstorage.documents. "primary" is internal storage;
    // any other volume is an SD card / USB volume mounted at /storage/<UUID>.
    // Returns null when docId has no ':'. Does NOT check that the path exists;
    // callers do.
    fun documentIdToPath(docId: String): String? {
        val sep = docId.indexOf(':')
        if (sep < 0) return null
        val volume = docId.substring(0, sep)
        val relative = docId.substring(sep + 1)
        if (volume.isEmpty()) return null
        val root = if (volume == PRIMARY_VOLUME) {
            Environment.getExternalStorageDirectory().path
        } else {
            "$SECONDARY_VOLUME_ROOT/$volume"
        }
        return if (relative.isEmpty()) root else "$root/$relative"
    }
}
