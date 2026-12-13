package xin.yeastar.yukipan_mobile

import android.content.ContentValues
import android.content.Intent
import android.media.MediaScannerConnection
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Environment
import android.os.Handler
import android.os.Looper
import android.provider.MediaStore
import android.provider.OpenableColumns
import android.webkit.MimeTypeMap
import androidx.core.content.FileProvider
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.util.UUID
import java.util.concurrent.Executors

class MainActivity : FlutterActivity() {
    companion object {
        private const val SHARE_CHANNEL = "yukipan/share"
        private const val DOWNLOADS_CHANNEL = "yukipan/downloads"
    }

    private val ioExecutor = Executors.newSingleThreadExecutor()
    private val mainHandler = Handler(Looper.getMainLooper())
    private var methodChannel: MethodChannel? = null
    private var pendingShared: List<Map<String, String>>? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        ioExecutor.execute { cleanupStaleSharedCache() }
        handleShareIntentAsync(intent, deliverImmediately = false)
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        methodChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, SHARE_CHANNEL).apply {
            setMethodCallHandler { call, result ->
                when (call.method) {
                    "getInitialSharedFiles" -> {
                        val items = pendingShared ?: emptyList()
                        pendingShared = null
                        result.success(items)
                    }
                    else -> result.notImplemented()
                }
            }
        }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, DOWNLOADS_CHANNEL).setMethodCallHandler { call, result ->
            when (call.method) {
                "saveToGallery" -> {
                    val srcPath = call.argument<String>("srcPath") ?: ""
                    val filename = call.argument<String>("filename") ?: "image.jpg"
                    val mime = call.argument<String>("mime") ?: guessMime(filename)
                    ioExecutor.execute {
                        try {
                            val saved = saveToPublicMediaStore(srcPath, filename, mime, toGallery = true)
                            mainHandler.post { result.success(saved) }
                        } catch (e: Exception) {
                            mainHandler.post { result.error("SAVE_GALLERY_FAILED", e.message, null) }
                        }
                    }
                }
                "saveToDownloads" -> {
                    val srcPath = call.argument<String>("srcPath") ?: ""
                    val filename = call.argument<String>("filename") ?: "file"
                    val mime = call.argument<String>("mime") ?: guessMime(filename)
                    ioExecutor.execute {
                        try {
                            val saved = saveToPublicMediaStore(srcPath, filename, mime, toGallery = false)
                            mainHandler.post { result.success(saved) }
                        } catch (e: Exception) {
                            mainHandler.post { result.error("SAVE_DOWNLOAD_FAILED", e.message, null) }
                        }
                    }
                }
                "openLocalFile" -> {
                    val path = call.argument<String>("path") ?: ""
                    val mime = call.argument<String>("mime") ?: guessMime(path)
                    try {
                        openFileWithSystemApp(path, mime)
                        result.success(true)
                    } catch (e: Exception) {
                        result.error("OPEN_FAILED", e.message, null)
                    }
                }
                else -> result.notImplemented()
            }
        }
    }

    private fun guessMime(filename: String): String {
        val ext = filename.substringAfterLast('.', "").lowercase()
        if (ext.isNotEmpty()) {
            val found = MimeTypeMap.getSingleton().getMimeTypeFromExtension(ext)
            if (!found.isNullOrEmpty()) return found
        }
        return "application/octet-stream"
    }

    private fun saveToPublicMediaStore(
        srcPath: String,
        rawName: String,
        mime: String,
        toGallery: Boolean,
    ): String {
        val srcFile = File(srcPath)
        require(srcFile.exists()) { "源文件不存在" }
        val safeName = rawName.substringAfterLast('/').substringAfterLast('\\')
            .replace("\u0000", "").trim().ifEmpty { "file_${System.currentTimeMillis()}" }

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            val collection = if (toGallery) {
                MediaStore.Images.Media.EXTERNAL_CONTENT_URI
            } else {
                MediaStore.Downloads.EXTERNAL_CONTENT_URI
            }
            val relDir = if (toGallery) {
                "${Environment.DIRECTORY_PICTURES}/YukiPan"
            } else {
                "${Environment.DIRECTORY_DOWNLOADS}/YukiPan"
            }
            val values = ContentValues().apply {
                put(MediaStore.MediaColumns.DISPLAY_NAME, safeName)
                put(MediaStore.MediaColumns.MIME_TYPE, mime)
                put(MediaStore.MediaColumns.RELATIVE_PATH, relDir)
                put(MediaStore.MediaColumns.IS_PENDING, 1)
            }
            val uri = contentResolver.insert(collection, values)
                ?: throw IllegalStateException("无法创建系统媒体存储项")
            try {
                contentResolver.openOutputStream(uri)?.use { out ->
                    FileInputStream(srcFile).use { inp -> inp.copyTo(out) }
                } ?: throw IllegalStateException("无法写入系统媒体存储")
                values.clear()
                values.put(MediaStore.MediaColumns.IS_PENDING, 0)
                contentResolver.update(uri, values, null, null)
                return "$relDir/$safeName"
            } catch (e: Exception) {
                contentResolver.delete(uri, null, null)
                throw e
            }
        } else {
            @Suppress("DEPRECATION")
            val pubDir = Environment.getExternalStoragePublicDirectory(
                if (toGallery) Environment.DIRECTORY_PICTURES else Environment.DIRECTORY_DOWNLOADS
            )
            val targetDir = File(pubDir, "YukiPan")
            if (!targetDir.exists()) targetDir.mkdirs()
            var target = File(targetDir, safeName)
            var idx = 1
            while (target.exists()) {
                val dot = safeName.lastIndexOf('.')
                val nextName = if (dot > 0) {
                    "${safeName.substring(0, dot)} ($idx)${safeName.substring(dot)}"
                } else {
                    "$safeName ($idx)"
                }
                target = File(targetDir, nextName)
                idx++
            }
            srcFile.copyTo(target, overwrite = false)
            MediaScannerConnection.scanFile(this, arrayOf(target.absolutePath), arrayOf(mime), null)
            return target.absolutePath
        }
    }

    private fun openFileWithSystemApp(path: String, mime: String) {
        val file = File(path)
        require(file.exists()) { "文件不存在" }
        val uri = FileProvider.getUriForFile(this, "$packageName.yukipan.fileprovider", file)
        val intent = Intent(Intent.ACTION_VIEW).apply {
            setDataAndType(uri, mime)
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        }
        val chooser = Intent.createChooser(intent, "打开方式").apply {
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        }
        startActivity(chooser)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        handleShareIntentAsync(intent, deliverImmediately = true)
    }

    override fun onDestroy() {
        ioExecutor.shutdown()
        super.onDestroy()
    }

    private fun handleShareIntentAsync(intent: Intent?, deliverImmediately: Boolean) {
        val uris = collectUris(intent)
        if (uris.isEmpty()) return
        ioExecutor.execute {
            val outDir = File(cacheDir, "yukipan_shared")
            if (!outDir.exists()) outDir.mkdirs()
            val copied = uris.mapNotNull { copyUriToCache(it, outDir) }
            if (copied.isEmpty()) return@execute
            mainHandler.post {
                val ch = methodChannel
                if (deliverImmediately && ch != null) {
                    ch.invokeMethod("onSharedFiles", copied)
                } else if (ch != null) {
                    ch.invokeMethod("onSharedFiles", copied)
                } else {
                    pendingShared = copied
                }
            }
        }
    }

    private fun collectUris(intent: Intent?): List<Uri> {
        if (intent == null) return emptyList()
        val uris = mutableListOf<Uri>()
        when (intent.action) {
            Intent.ACTION_SEND -> {
                getParcelableUri(intent, Intent.EXTRA_STREAM)?.let { uris.add(it) }
            }
            Intent.ACTION_SEND_MULTIPLE -> {
                uris.addAll(getParcelableUriList(intent, Intent.EXTRA_STREAM))
            }
        }
        return uris
    }

    @Suppress("DEPRECATION")
    private fun getParcelableUri(intent: Intent, key: String): Uri? {
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            intent.getParcelableExtra(key, Uri::class.java)
        } else {
            intent.getParcelableExtra(key)
        }
    }

    @Suppress("DEPRECATION")
    private fun getParcelableUriList(intent: Intent, key: String): List<Uri> {
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            intent.getParcelableArrayListExtra(key, Uri::class.java) ?: emptyList()
        } else {
            intent.getParcelableArrayListExtra<Uri>(key) ?: emptyList()
        }
    }

    private fun copyUriToCache(uri: Uri, outDir: File): Map<String, String>? {
        return try {
            var displayName = resolveDisplayName(uri)?.trim().orEmpty()
            if (displayName.isEmpty()) {
                displayName = "shared_${System.currentTimeMillis()}"
            }
            // 无扩展名时根据 MIME 补全扩展名，避免图床/访客扩展名白名单拒收
            if (!displayName.contains('.')) {
                val mime = contentResolver.getType(uri)
                val ext = mime?.let { MimeTypeMap.getSingleton().getExtensionFromMimeType(it) }
                if (!ext.isNullOrEmpty()) {
                    displayName = "$displayName.$ext"
                }
            }
            val safeName = displayName.replace("/", "_").replace("\\", "_")
            val destFile = File(outDir, "${UUID.randomUUID()}_$safeName")
            contentResolver.openInputStream(uri)?.use { input ->
                FileOutputStream(destFile).use { output ->
                    input.copyTo(output)
                }
            } ?: return null
            mapOf(
                "path" to destFile.absolutePath,
                "name" to safeName,
            )
        } catch (_: Exception) {
            null
        }
    }

    private fun resolveDisplayName(uri: Uri): String? {
        if (uri.scheme == "content") {
            contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use { cursor ->
                if (cursor.moveToFirst()) {
                    val idx = cursor.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                    if (idx >= 0) return cursor.getString(idx)
                }
            }
        }
        return uri.lastPathSegment?.substringAfterLast('/')
    }

    private fun cleanupStaleSharedCache() {
        val dir = File(cacheDir, "yukipan_shared")
        if (!dir.exists()) return
        val cutoff = System.currentTimeMillis() - 3600_000L
        dir.listFiles()?.forEach { f ->
            if (f.lastModified() < cutoff) f.delete()
        }
    }
}
