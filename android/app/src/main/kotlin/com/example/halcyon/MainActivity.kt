package com.example.halcyon

import android.content.Intent
import android.os.Bundle
import android.util.Log
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors

// "Open with Halcyon" delivery, mirrors macOS AppDelegate.swift's push-only
// pattern: native pushes a call on halcyon/open_with, Dart's channel buffer
// holds it if OpenWithChannel.listen() hasn't registered yet (cold start).
// pendingCall covers the one gap buffers can't: an intent arriving before the
// FlutterEngine/channel exists at all.
//
// ACTION_VIEW first asks StorageAccess for "All files access", then
// OpenWithResolver maps the intent uri to a target, pushed as:
//   openFile(path)      real filesystem path: Dart loads the photo's folder
//   openFileCopy(path)  no real path: single cached copy, Dart shows a hint
//   openFileFailed(src) the provider would not stream the image: Dart shows
//                       a failure message
// StorageAccess also owns the halcyon/storage channel (folder picker, access
// query); MainActivity only registers it and forwards activity results.
class MainActivity : FlutterActivity() {
    private val openWithChannelName = "halcyon/open_with"
    private lateinit var storageAccess: StorageAccess
    private var openWithChannel: MethodChannel? = null
    private var pendingCall: Pair<String, String>? = null
    // Resolving may stream a large file from a slow provider: never on the main thread.
    private val resolveExecutor: ExecutorService = Executors.newSingleThreadExecutor()

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        storageAccess.register(flutterEngine.dartExecutor.binaryMessenger)
        val channel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, openWithChannelName)
        openWithChannel = channel
        pendingCall?.let { (method, argument) ->
            pendingCall = null
            channel.invokeMethod(method, argument)
        }
    }

    // storageAccess must exist before super.onCreate: FlutterActivity calls
    // configureFlutterEngine from there.
    override fun onCreate(savedInstanceState: Bundle?) {
        storageAccess = StorageAccess(this)
        super.onCreate(savedInstanceState)
        handleIntent(intent)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        handleIntent(intent)
    }

    @Deprecated("Forwarded to StorageAccess first, then to Flutter plugins")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (storageAccess.onActivityResult(requestCode, resultCode, data)) return
        @Suppress("DEPRECATION")
        super.onActivityResult(requestCode, resultCode, data)
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ) {
        if (storageAccess.onRequestPermissionsResult(requestCode, grantResults)) return
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
    }

    private fun handleIntent(intent: Intent?) {
        if (intent == null || intent.action != Intent.ACTION_VIEW) return
        val uri = intent.data ?: return
        // Ask for access first so the resolver's existence check can see the file.
        storageAccess.request { _ ->
            resolveExecutor.execute {
                // The one boundary where third-party provider code runs: any failure
                // is logged with the uri and reported to Dart, never a crash.
                val result: Pair<String, String> = try {
                    when (val target = OpenWithResolver.resolve(this, uri)) {
                        is OpenWithTarget.RealPath -> "openFile" to target.path
                        is OpenWithTarget.CachedCopy -> "openFileCopy" to target.path
                        is OpenWithTarget.Unreadable -> "openFileFailed" to target.source
                    }
                } catch (e: Exception) {
                    Log.e("Halcyon", "OpenWith: resolver failed for $uri", e)
                    "openFileFailed" to uri.toString()
                }
                runOnUiThread { push(result.first, result.second) }
            }
        }
    }

    override fun onDestroy() {
        resolveExecutor.shutdown()
        super.onDestroy()
    }

    private fun push(method: String, argument: String) {
        val channel = openWithChannel
        if (channel != null) {
            channel.invokeMethod(method, argument)
        } else {
            pendingCall = method to argument
        }
    }
}
