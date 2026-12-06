package com.example.halcyon

import android.Manifest
import android.app.Activity
import android.content.ActivityNotFoundException
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.provider.DocumentsContract
import android.provider.Settings
import android.util.Log
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File

// Storage permission + folder picker for the halcyon/storage channel.
//
// API 30+: the user grants "All files access" (MANAGE_EXTERNAL_STORAGE) on a
// system settings page, so dart:io can read raw /storage/... paths.
// API 29: the legacy READ/WRITE_EXTERNAL_STORAGE runtime grant (the manifest
// sets requestLegacyExternalStorage). The API 29 branch is untested on a
// device (known limitation).
//
// pickFolder shows ACTION_OPEN_DOCUMENT_TREE, then turns the tree URI into a
// real directory path through VolumePaths.documentIdToPath. A folder that
// cannot be mapped to an existing directory is an error, never a fallback.
//
// One request is in flight at a time. Request codes differ from
// file_selector_android's 221/222/223.
class StorageAccess(private val activity: Activity) {
    private var permissionCallback: ((Boolean) -> Unit)? = null
    private var pickResult: MethodChannel.Result? = null

    fun has(): Boolean =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            Environment.isExternalStorageManager()
        } else {
            activity.checkSelfPermission(Manifest.permission.WRITE_EXTERNAL_STORAGE) ==
                PackageManager.PERMISSION_GRANTED
        }

    fun request(onDone: (Boolean) -> Unit) {
        if (has()) {
            onDone(true)
            return
        }
        if (permissionCallback != null) {
            Log.e(LOG_TAG, "Storage permission request refused: expected no pending request, found one in flight")
            onDone(false)
            return
        }
        permissionCallback = onDone
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            requestAllFilesAccess()
        } else {
            activity.requestPermissions(
                arrayOf(
                    Manifest.permission.READ_EXTERNAL_STORAGE,
                    Manifest.permission.WRITE_EXTERNAL_STORAGE,
                ),
                REQ_LEGACY,
            )
        }
    }

    // The per-app page may have no matching activity on some vendor builds;
    // retry once with the global "All files access" list before giving up.
    private fun requestAllFilesAccess() {
        val perApp = Intent(
            Settings.ACTION_MANAGE_APP_ALL_FILES_ACCESS_PERMISSION,
            Uri.parse("package:${activity.packageName}"),
        )
        try {
            activity.startActivityForResult(perApp, REQ_ALL_FILES)
            return
        } catch (e: ActivityNotFoundException) {
            Log.w(LOG_TAG, "No activity for ACTION_MANAGE_APP_ALL_FILES_ACCESS_PERMISSION, trying the global list", e)
        }
        try {
            activity.startActivityForResult(
                Intent(Settings.ACTION_MANAGE_ALL_FILES_ACCESS_PERMISSION),
                REQ_ALL_FILES,
            )
        } catch (e: ActivityNotFoundException) {
            Log.e(LOG_TAG, "No settings activity can grant All files access (tried per-app and global pages)", e)
            finishPermission(false)
        }
    }

    private fun finishPermission(granted: Boolean) {
        val callback = permissionCallback
        permissionCallback = null
        callback?.invoke(granted)
    }

    fun register(messenger: BinaryMessenger) {
        MethodChannel(messenger, CHANNEL_NAME).setMethodCallHandler { call, result ->
            onMethodCall(call, result)
        }
    }

    private fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "hasAllFilesAccess" -> result.success(has())
            "pickFolder" -> pickFolder(result)
            else -> result.notImplemented()
        }
    }

    private fun pickFolder(result: MethodChannel.Result) {
        if (pickResult != null || permissionCallback != null) {
            result.error(
                "REQUEST_IN_PROGRESS",
                "pickFolder expected no pending storage request, found one in flight",
                null,
            )
            return
        }
        pickResult = result
        request { granted ->
            if (granted) {
                launchTreePicker()
            } else {
                failPick(
                    "ACCESS_DENIED",
                    "pickFolder expected All files access (API ${Build.VERSION.SDK_INT}), found it not granted",
                )
            }
        }
    }

    private fun launchTreePicker() {
        try {
            activity.startActivityForResult(Intent(Intent.ACTION_OPEN_DOCUMENT_TREE), REQ_FOLDER)
        } catch (e: ActivityNotFoundException) {
            Log.e(LOG_TAG, "No activity handles ACTION_OPEN_DOCUMENT_TREE", e)
            // The frozen interface has no picker-unavailable code; ACCESS_DENIED
            // is the closest one and the message names the real cause.
            failPick("ACCESS_DENIED", "pickFolder expected a system folder picker, found no activity for ACTION_OPEN_DOCUMENT_TREE")
        }
    }

    private fun failPick(code: String, message: String) {
        val result = pickResult
        pickResult = null
        result?.error(code, message, null)
    }

    fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?): Boolean {
        when (requestCode) {
            REQ_ALL_FILES -> finishPermission(has())
            REQ_FOLDER -> finishPick(resultCode, data)
            else -> return false
        }
        return true
    }

    fun onRequestPermissionsResult(requestCode: Int, grantResults: IntArray): Boolean {
        if (requestCode != REQ_LEGACY) return false
        finishPermission(grantResults.isNotEmpty() && grantResults.all { it == PackageManager.PERMISSION_GRANTED })
        return true
    }

    private fun finishPick(resultCode: Int, data: Intent?) {
        val result = pickResult
        pickResult = null
        if (result == null) return
        val treeUri = data?.data
        if (resultCode != Activity.RESULT_OK || treeUri == null) {
            result.success(null)
            return
        }
        if (treeUri.authority != EXTERNAL_STORAGE_AUTHORITY) {
            result.error(
                "UNMAPPABLE_FOLDER",
                "expected authority $EXTERNAL_STORAGE_AUTHORITY, found ${treeUri.authority} (uri $treeUri)",
                null,
            )
            return
        }
        val docId = DocumentsContract.getTreeDocumentId(treeUri)
        val path = VolumePaths.documentIdToPath(docId)
        if (path == null || !File(path).isDirectory) {
            result.error(
                "UNMAPPABLE_FOLDER",
                "expected an existing directory for document ID $docId, found ${path ?: "no volume mapping"}",
                null,
            )
            return
        }
        result.success(path)
    }

    private companion object {
        const val LOG_TAG = "Halcyon"
        const val CHANNEL_NAME = "halcyon/storage"
        const val EXTERNAL_STORAGE_AUTHORITY = "com.android.externalstorage.documents"
        const val REQ_ALL_FILES = 0x4A01
        const val REQ_LEGACY = 0x4A02
        const val REQ_FOLDER = 0x4A03
    }
}
