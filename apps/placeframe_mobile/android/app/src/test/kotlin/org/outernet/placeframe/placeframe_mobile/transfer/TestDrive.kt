package org.outernet.placeframe.placeframe_mobile.transfer

import android.content.pm.ProviderInfo
import android.database.Cursor
import android.database.MatrixCursor
import android.net.Uri
import android.os.CancellationSignal
import android.os.ParcelFileDescriptor
import android.provider.DocumentsContract
import android.provider.DocumentsContract.Document
import android.provider.DocumentsProvider
import java.io.File
import java.io.FileNotFoundException
import org.robolectric.Robolectric

// A drive for the unit tests: a documents provider (the kind of provider behind Android's folder picker) on a
// folder of the test computer. It can go away, come back, refuse the app, and give files as streams with no random
// access. The document id of a file is "root" or "root/<path>".
class TestDrive : DocumentsProvider() {
    lateinit var root: File
    @Volatile var gone = false // the drive is not connected
    @Volatile var denied = false // Android does not allow the app
    @Volatile var stream = false // files open as streams with no random access
    @Volatile var cutOnce = -1L // the next file opens with only this many bytes: the drive went away in the middle
    @Volatile var onCut: (() -> Unit)? = null
    val queries = ArrayList<String>()
    val opens = ArrayList<String>()

    val tree: Uri get() = tree("root")

    fun tree(folder: String): Uri = DocumentsContract.buildTreeDocumentUri(AUTHORITY, folder)

    fun put(path: String, bytes: ByteArray, modifiedMs: Long = 1_700_000_000_000): File =
        File(root, path).apply {
            parentFile!!.mkdirs()
            writeBytes(bytes)
            setLastModified(modifiedMs)
        }

    private fun file(id: String): File = if (id == "root") root else File(root, id.removePrefix("root/"))

    private fun check() {
        if (denied) throw SecurityException("no permission")
        if (gone) throw FileNotFoundException("no drive")
    }

    private fun row(c: MatrixCursor, id: String, columns: Array<String>) {
        val f = file(id)
        c.addRow(
            columns.map {
                when (it) {
                    Document.COLUMN_DOCUMENT_ID -> id
                    Document.COLUMN_DISPLAY_NAME -> if (id == "root") "INSTA360" else f.name
                    Document.COLUMN_MIME_TYPE -> if (f.isDirectory) Document.MIME_TYPE_DIR else "application/octet-stream"
                    Document.COLUMN_SIZE -> if (f.isDirectory) null else f.length()
                    Document.COLUMN_LAST_MODIFIED -> f.lastModified()
                    else -> null
                }
            },
        )
    }

    override fun onCreate() = true

    override fun queryRoots(projection: Array<String>?): Cursor = MatrixCursor(arrayOf("root_id"))

    override fun queryDocument(documentId: String, projection: Array<String>?): Cursor {
        check()
        val columns = projection ?: arrayOf(Document.COLUMN_DOCUMENT_ID, Document.COLUMN_DISPLAY_NAME)
        return MatrixCursor(columns).also { row(it, documentId, columns) }
    }

    override fun queryChildDocuments(parentDocumentId: String, projection: Array<String>?, sortOrder: String?): Cursor {
        check()
        synchronized(queries) { queries.add(parentDocumentId) }
        val columns = projection ?: arrayOf(Document.COLUMN_DOCUMENT_ID, Document.COLUMN_DISPLAY_NAME)
        return MatrixCursor(columns).also { c -> file(parentDocumentId).listFiles()?.sortedBy { it.name }?.forEach { row(c, "$parentDocumentId/${it.name}", columns) } }
    }

    override fun isChildDocument(parentDocumentId: String, documentId: String) = documentId == parentDocumentId || documentId.startsWith("$parentDocumentId/")

    override fun openDocument(documentId: String, mode: String, signal: CancellationSignal?): ParcelFileDescriptor {
        check()
        synchronized(opens) { opens.add(documentId) }
        var f = file(documentId)
        if (!f.isFile) throw FileNotFoundException(documentId)
        if (cutOnce >= 0 && f.name.endsWith(".insv")) {
            f = File.createTempFile("cut", ".bin").apply { writeBytes(f.readBytes().copyOf(cutOnce.toInt())); deleteOnExit() }
            cutOnce = -1
            onCut?.invoke()
        }
        if (!stream) return ParcelFileDescriptor.open(f, ParcelFileDescriptor.MODE_READ_ONLY)
        val (read, write) = ParcelFileDescriptor.createPipe()
        val bytes = f.readBytes()
        Thread {
            try {
                ParcelFileDescriptor.AutoCloseOutputStream(write).use { it.write(bytes) }
            } catch (e: Exception) {
            }
        }.start()
        return read
    }

    companion object {
        const val AUTHORITY = "org.outernet.placeframe.test.drive"

        fun make(root: File): TestDrive {
            val info = ProviderInfo().apply {
                authority = AUTHORITY
                exported = true
                grantUriPermissions = true
                readPermission = android.Manifest.permission.MANAGE_DOCUMENTS
                writePermission = android.Manifest.permission.MANAGE_DOCUMENTS
            }
            return Robolectric.buildContentProvider(TestDrive::class.java).create(info).get().also { it.root = root }
        }
    }
}
