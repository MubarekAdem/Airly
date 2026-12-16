package com.mubarek.airly

import android.content.Intent
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File
import android.net.Uri
import android.provider.DocumentsContract as Docs
import java.util.zip.ZipEntry
import java.util.zip.ZipOutputStream

class MainActivity : FlutterActivity() {
    private var pending: Pair<File, MethodChannel.Result>? = null
    override fun configureFlutterEngine(engine: FlutterEngine) {
        super.configureFlutterEngine(engine)
        MethodChannel(engine.dartExecutor.binaryMessenger, "airly/folder").setMethodCallHandler { call, result ->
            val tree = Uri.parse(call.arguments as String)
            Thread {
                val dir = File(cacheDir, "airly-" + java.util.UUID.randomUUID())
                try {
                    dir.mkdirs()
                    val root = Docs.getTreeDocumentId(tree)
                    val name = root.substringAfterLast('/').substringAfterLast(':')
                        .filter { it.isLetterOrDigit() || it in " _-" }.ifBlank { "Folder" }
                    val file = File(dir, "$name.zip")
                    ZipOutputStream(file.outputStream().buffered()).use { zip ->
                        val visited = mutableSetOf<String>()
                        fun walk(id: String, prefix: String) {
                            if (!visited.add(id)) return
                            val children = Docs.buildChildDocumentsUriUsingTree(tree, id)
                            val columns = arrayOf(Docs.Document.COLUMN_DOCUMENT_ID, Docs.Document.COLUMN_DISPLAY_NAME, Docs.Document.COLUMN_MIME_TYPE)
                            requireNotNull(contentResolver.query(children, columns, null, null, null)).use { cursor ->
                                while (cursor.moveToNext()) {
                                    val child = cursor.getString(0)
                                    val part = cursor.getString(1)
                                    if (part.startsWith(".") || '/' in part || 92.toChar() in part) continue
                                    val path = "$prefix/$part"
                                    if (cursor.getString(2) == Docs.Document.MIME_TYPE_DIR) {
                                        zip.putNextEntry(ZipEntry("$path/"))
                                        zip.closeEntry()
                                        walk(child, path)
                                    } else {
                                        zip.putNextEntry(ZipEntry(path))
                                        val uri = Docs.buildDocumentUriUsingTree(tree, child)
                                        requireNotNull(contentResolver.openInputStream(uri)).use { it.copyTo(zip) }
                                        zip.closeEntry()
                                    }
                                }
                            }
                        }
                        walk(root, name)
                    }
                    runOnUiThread { result.success(file.path) }
                } catch(e: Exception) {
                    dir.deleteRecursively()
                    runOnUiThread { result.error("folder", e.message, null) }
                }
            }.start()
        }
        MethodChannel(engine.dartExecutor.binaryMessenger, "airly/export").setMethodCallHandler { call, result ->
            val file = File(call.arguments as String)
            if (pending != null || !file.isFile) {
                result.error("export", "File unavailable", null)
            } else {
                pending = file to result
                startActivityForResult(Intent(Intent.ACTION_CREATE_DOCUMENT).apply {
                    addCategory(Intent.CATEGORY_OPENABLE)
                    type = "application/octet-stream"
                    putExtra(Intent.EXTRA_TITLE, file.name)
                }, 7241)
            }
        }
    }
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (requestCode != 7241) {
            super.onActivityResult(requestCode, resultCode, data)
            return
        }
        val (file, result) = pending ?: return
        pending = null
        val uri = data?.data
        if (uri == null || resultCode != RESULT_OK) {
            result.success(false)
            return
        }
        Thread {
            try {
                file.inputStream().use { input ->
                    requireNotNull(contentResolver.openOutputStream(uri)).use { input.copyTo(it) }
                }
                runOnUiThread { result.success(true) }
            } catch (e: Exception) {
                runOnUiThread { result.error("export", e.message, null) }
            }
        }.start()
    }
}
