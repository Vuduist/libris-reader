package com.example.libris

import android.app.Activity
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.provider.DocumentsContract
import android.provider.DocumentsContract.Document
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileNotFoundException
import java.io.IOException
import java.util.concurrent.Executors

/**
 * Папка общей библиотеки (lib/services/shared_folder.dart). Доступ выдаёт системное окно выбора, поэтому
 * приложению не нужно разрешение на всё хранилище.
 */
class SharedFolderChannel(
    private val activity: Activity,
    messenger: BinaryMessenger,
) : MethodChannel.MethodCallHandler {
    private val prefs = activity.getSharedPreferences("shared_folder", Context.MODE_PRIVATE)
    private val resolver = activity.applicationContext.contentResolver
    private val worker = Executors.newSingleThreadExecutor()
    private val main = Handler(Looper.getMainLooper())
    private var picking: MethodChannel.Result? = null

    init {
        MethodChannel(messenger, "libris/shared_folder").setMethodCallHandler(this)
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "pick" -> pick(result)
            "current" -> inBackground(result) { root()?.let(::label) }
            "forget" -> inBackground(result) { forget() }
            "copyOut" -> inBackground(result) { copyOut(call.argument("path")!!, call.argument("file")!!) }
            "copyIn" -> inBackground(result) { copyIn(call.argument("file")!!, call.argument("path")!!) }
            "delete" -> inBackground(result) { delete(call.argument("path")!!) }
            else -> result.notImplemented()
        }
    }

    private fun inBackground(result: MethodChannel.Result, work: () -> Any?) {
        worker.execute {
            val answer = runCatching(work)
            main.post {
                answer.fold(
                    { result.success(if (it is Unit) null else it) },
                    { result.error("shared_folder", it.message ?: it.toString(), null) },
                )
            }
        }
    }

    private fun pick(result: MethodChannel.Result) {
        if (picking != null) return result.error("shared_folder", "Окно выбора уже открыто", null)
        val start = DocumentsContract.buildDocumentUri("com.android.externalstorage.documents", "primary:Documents/Libris")
        val intent =
            Intent(Intent.ACTION_OPEN_DOCUMENT_TREE)
                .putExtra(DocumentsContract.EXTRA_INITIAL_URI, start)
                .addFlags(ACCESS or Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION)
        picking = result
        try {
            @Suppress("DEPRECATION")
            activity.startActivityForResult(intent, PICK)
        } catch (e: Exception) {
            picking = null
            result.error("shared_folder", e.message ?: e.toString(), null)
        }
    }

    fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?): Boolean {
        if (requestCode != PICK) return false
        val result = picking ?: return true
        picking = null
        val tree = data?.data
        if (resultCode != Activity.RESULT_OK || tree == null) {
            result.success(null)
            return true
        }
        inBackground(result) {
            if (tree.toString() != prefs.getString(KEY, null)) forget()
            resolver.takePersistableUriPermission(tree, ACCESS)
            prefs.edit().putString(KEY, tree.toString()).apply()
            label(tree)
        }
        return true
    }

    /** null, если папку не выбирали или доступ к ней отозван. */
    private fun root(): Uri? {
        val tree = prefs.getString(KEY, null)?.let(Uri::parse) ?: return null
        return tree.takeIf { resolver.persistedUriPermissions.any { it.uri == tree && it.isReadPermission && it.isWritePermission } }
    }

    private fun forget() {
        root()?.let { resolver.releasePersistableUriPermission(it, ACCESS) }
        prefs.edit().remove(KEY).apply()
    }

    private fun label(tree: Uri) = DocumentsContract.getTreeDocumentId(tree).substringAfter(':').ifEmpty { "/" }

    /** Выбрали Documents вместо Documents/Libris: работаем в Libris внутри неё. */
    private fun prefix(tree: Uri) = if (label(tree).substringAfterLast('/') == "Libris") emptyList() else listOf("Libris")

    private fun child(tree: Uri, parent: String, name: String): String? {
        val children = DocumentsContract.buildChildDocumentsUriUsingTree(tree, parent)
        resolver.query(children, arrayOf(Document.COLUMN_DOCUMENT_ID, Document.COLUMN_DISPLAY_NAME), null, null, null)?.use {
            while (it.moveToNext()) if (it.getString(1) == name) return it.getString(0)
        }
        return null
    }

    private fun find(tree: Uri, path: String): Uri? {
        var id = DocumentsContract.getTreeDocumentId(tree)
        for (name in prefix(tree) + path.split('/')) id = child(tree, id, name) ?: return null
        return DocumentsContract.buildDocumentUriUsingTree(tree, id)
    }

    private fun findOrCreate(tree: Uri, path: String): Uri {
        val names = prefix(tree) + path.split('/')
        var id = DocumentsContract.getTreeDocumentId(tree)
        names.forEachIndexed { i, name ->
            id = child(tree, id, name) ?: run {
                val type = if (i < names.lastIndex) Document.MIME_TYPE_DIR else "application/octet-stream"
                val parent = DocumentsContract.buildDocumentUriUsingTree(tree, id)
                val made = DocumentsContract.createDocument(resolver, parent, type, name) ?: throw IOException("Не удалось создать $name")
                DocumentsContract.getDocumentId(made)
            }
        }
        return DocumentsContract.buildDocumentUriUsingTree(tree, id)
    }

    private fun connected() = root() ?: throw IOException("Нет доступа к папке, выберите её снова")

    private fun copyOut(path: String, target: String): Boolean {
        val source = find(connected(), path) ?: return false
        return try {
            val input = resolver.openInputStream(source) ?: return false
            input.use { from -> File(target).outputStream().use { from.copyTo(it) } }
            true
        } catch (e: FileNotFoundException) {
            false
        }
    }

    private fun copyIn(source: String, path: String) {
        val target = findOrCreate(connected(), path)
        // «wt»: иначе от прежнего, более длинного файла остался бы хвост
        val output = resolver.openOutputStream(target, "wt") ?: throw IOException("Не удалось записать $path")
        output.use { to -> File(source).inputStream().use { it.copyTo(to) } }
    }

    private fun delete(path: String) {
        find(connected(), path)?.let { DocumentsContract.deleteDocument(resolver, it) }
    }

    private companion object {
        const val PICK = 7401
        const val KEY = "tree"
        const val ACCESS = Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION
    }
}
