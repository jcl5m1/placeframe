package org.outernet.placeframe.placeframe_mobile.transfer

import android.app.Activity
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.provider.DocumentsContract
import android.provider.OpenableColumns
import android.util.Log
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.IOException
import java.util.UUID
import java.util.concurrent.Executors

// The platform channel of the recording transfer: placeframe/transfer (methods) and placeframe/transfer/events.
// The screens read the queue and send the user's commands here. The token methods (auth.*) are here too, because
// the token store is the one that the upload job uses.
//
// Methods:
//   unsupported                      -> null, or the reason ("Needs Android 14")
//   queue                            -> all rows
//   enqueue {files: [{path, name?, modified_ms?}] | paths, target: {map_id | new_map, folder}, new_name, replace,
//            keep_copy, server, user} -> the row ids. The files are on the phone; the queue owns them from now on.
//   pause, resume, retry, cancel, remove, deleteCopy {id}
//   settings {allow_metered?}        -> {allow_metered}
//   refresh                          asks the server for the job states now
//   takeSignInNotice                 -> true one time after the session ended while rows wait
//   pickLocalFile                    -> {path, name, size, modified_ms} of a file that the user picked (a copy in
//                                       the app's storage), or null
//   auth.restore, auth.set, auth.token, auth.logout
// Events: {type: row, row}, {type: removed, id}, {type: sign_in_needed}, {type: job, id, ok, text},
//         {type: phase, phase: upload_done, count}
class TransferPlugin(private val activity: Activity, messenger: BinaryMessenger) : MethodChannel.MethodCallHandler, EventChannel.StreamHandler {
    private val main = Handler(Looper.getMainLooper())
    private val io = Executors.newSingleThreadExecutor()
    private val tokenIo = Executors.newSingleThreadExecutor()
    private var pick: MethodChannel.Result? = null

    init {
        Transfers.init(activity)
        MethodChannel(messenger, "placeframe/transfer").setMethodCallHandler(this)
        EventChannel(messenger, "placeframe/transfer/events").setStreamHandler(this)
    }

    override fun onListen(arguments: Any?, events: EventChannel.EventSink) {
        Transfers.sink = { events.success(it) }
    }

    override fun onCancel(arguments: Any?) {
        Transfers.sink = null
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        val context: Context = activity.applicationContext
        val db = Transfers.db
        // The answer goes back on the main thread. Work with files or the network runs on [io].
        fun background(executor: java.util.concurrent.Executor = io, work: () -> Any?) = executor.execute {
            try {
                // A command with no answer gives Unit, which the channel cannot send: null instead.
                val v = work().takeUnless { it is Unit }
                main.post { result.success(v) }
            } catch (e: Refused) {
                main.post { result.error(e.code, e.message, null) }
            } catch (e: SignInNeeded) {
                main.post { result.error("sign_in", e.message, null) }
            } catch (e: IOException) {
                main.post { result.error("network", e.message, null) }
            } catch (e: Exception) {
                Log.e(Transfers.TAG, call.method, e)
                main.post { result.error("transfer", e.message, null) }
            }
        }
        val id = (call.argument<Number>("id"))?.toLong() ?: 0
        when (call.method) {
            "unsupported" -> result.success(if (UploadScheduler.supported()) null else NEEDS_14)
            "queue" -> background { db.all().map { it.toMap() } }
            "enqueue" -> background { enqueue(context, call) }
            "pause" -> background {
                db.move(id, St.ACTIVE, St.PAUSED)
                UploadJobService.wake()
            }
            "resume" -> background {
                val r = db.get(id)
                if (r != null) db.move(id, listOf(St.PAUSED), if (r.localPath != null && r.copiedBytes >= r.size) St.COPIED else St.SELECTED)
                UploadScheduler.ensure(context)
            }
            "retry" -> background {
                val r = db.get(id)
                if (r?.errorCode == Err.SIGN_IN && !Transfers.tokens.signedIn) throw Refused("sign_in", Uploader.SIGN_IN_TEXT)
                db.move(id, listOf(St.FAILED, St.UPLOAD_WAITING), St.COPIED) { error(null, null); retries(0); nextTryMs(0) }
                UploadScheduler.ensure(context)
            }
            "cancel" -> background {
                val r = db.get(id)
                if (r != null && db.move(id, St.ACTIVE, St.CANCELLED) { localPath(null) }) r.localPath?.let { File(it).delete() }
                UploadJobService.wake()
            }
            "remove" -> background {
                val r = db.get(id)
                if (r != null && db.remove(id)) r.localPath?.let { File(it).delete() }
            }
            "deleteCopy" -> background {
                val r = db.get(id)
                // Only when the upload does not need the copy any more.
                if (r?.localPath != null && r.state in listOf(St.PROCESSING, St.DONE, St.JOB_FAILED, St.FAILED) &&
                    db.update(id, r.state) { localPath(null) }
                ) {
                    File(r.localPath).delete()
                }
            }
            "settings" -> background {
                val v = call.argument<Boolean>("allow_metered")
                if (v != null && v != Transfers.allowMetered) {
                    Transfers.allowMetered = v
                    // The job gets the new network rule. A running upload stops and continues under the new rule.
                    UploadScheduler.ensure(context, restart = true)
                }
                mapOf("allow_metered" to Transfers.allowMetered)
            }
            "refresh" -> background {
                Transfers.pollJobs()
                null
            }
            "takeSignInNotice" -> result.success(Transfers.takeSignInNotice())
            "pickLocalFile" -> {
                if (pick != null) return result.error("busy", "The file picker is open already.", null)
                pick = result
                activity.startActivityForResult(Intent(Intent.ACTION_OPEN_DOCUMENT).addCategory(Intent.CATEGORY_OPENABLE).setType("*/*"), PICK_REQUEST)
            }
            "auth.restore" -> background(tokenIo) {
                val user = call.argument<String>("user") ?: ""
                Transfers.mapperUrl = call.argument<String>("mapper_url") ?: ""
                importLegacyToken(context)
                Transfers.tokens.configure(call.argument<String>("token_url") ?: "", call.argument<String>("client_id") ?: "", user.ifEmpty { Transfers.tokens.user })
                // The app is open: the right moment to schedule the job when recordings wait.
                UploadScheduler.ensure(context)
                JobPoll.ensure(context)
                mapOf("signed_in" to Transfers.tokens.signedIn, "refresh_expiry_ms" to Transfers.tokens.refreshExpiryMs)
            }
            "auth.set" -> background(tokenIo) {
                val user = call.argument<String>("user") ?: ""
                Transfers.mapperUrl = call.argument<String>("mapper_url") ?: ""
                Transfers.tokens.set(
                    call.argument<String>("access_token")!!, call.argument<Number>("access_expiry_ms")!!.toLong(),
                    call.argument<String>("refresh_token")!!, call.argument<Number>("refresh_expiry_ms")!!.toLong(),
                    call.argument<String>("token_url") ?: "", call.argument<String>("client_id") ?: "", user,
                )
                Transfers.signedIn(user)
                null
            }
            "auth.token" -> background(tokenIo) {
                val (token, expiry) = Transfers.tokens.tokenWithExpiry()
                mapOf("access_token" to token, "expiry_ms" to expiry, "refresh_expiry_ms" to Transfers.tokens.refreshExpiryMs)
            }
            "auth.logout" -> background(tokenIo) {
                val user = Transfers.tokens.user
                val refresh = Transfers.tokens.clear()
                // The user's recordings stop until the next sign-in. The copies stay on the phone.
                Uploader.waitForSignIn(db, null, user)
                UploadJobService.wake()
                refresh
            }
            else -> result.notImplemented()
        }
    }

    private class Refused(val code: String, message: String) : Exception(message)

    private fun enqueue(context: Context, call: MethodCall): List<Long> {
        if (!UploadScheduler.supported()) throw Refused("needs_android_14", NEEDS_14)
        val server = call.argument<String>("server")?.trimEnd('/') ?: ""
        val user = call.argument<String>("user") ?: ""
        if (server.isEmpty() || user.isEmpty()) throw Refused("no_account", "Sign in first.")
        val target = call.argument<Map<String, Any?>>("target") ?: emptyMap()
        val mapId = target["map_id"] as? String
        val batch = UUID.randomUUID().toString().replace("-", "").take(12)
        val files = call.argument<List<Map<String, Any?>>>("files")
            ?: call.argument<List<String>>("paths")?.map { mapOf("path" to it) } ?: emptyList()
        val rows = files.map { f ->
            val file = File(f["path"] as String)
            if (!file.isFile) throw Refused("no_file", "The file is not on the phone: ${file.name}")
            val name = (f["name"] as? String) ?: file.name
            if (!name.lowercase().endsWith(".insv")) throw Refused("not_insv", "Not an Insta360 recording: $name. The file name must end with .insv.")
            Row(
                batch = batch, source = (call.argument<String>("source") ?: "local"), name = name, size = file.length(),
                modifiedMs = (f["modified_ms"] as? Number)?.toLong() ?: file.lastModified(), localPath = file.path,
                copiedBytes = file.length(), server = server, user = user,
                target = Target(
                    mapId = mapId, newMap = mapId == null, group = if (mapId == null) batch else null,
                    folder = target["folder"] as? String ?: "", newName = call.argument<String>("new_name") ?: "",
                    replace = call.argument<Boolean>("replace") ?: false,
                ),
                keepCopy = call.argument<Boolean>("keep_copy") ?: false, state = St.COPIED,
            )
        }
        val ids = rows.map { r ->
            val id = Transfers.db.insert(r)
            // The recording was in the queue already: the new copy is not needed.
            if (Transfers.db.get(id)?.localPath != r.localPath && r.localPath!!.startsWith(Transfers.importsDir().path)) File(r.localPath).delete()
            id
        }
        UploadScheduler.ensure(context)
        return ids
    }

    // The refresh token that an older app version kept in Flutter's preferences moves to the token store one
    // time. After that only the token store refreshes.
    private fun importLegacyToken(context: Context) {
        val flutter = context.getSharedPreferences("FlutterSharedPreferences", Context.MODE_PRIVATE)
        val token = flutter.getString("flutter.pf_refresh_token", null) ?: return
        val expiry = (flutter.all["flutter.pf_refresh_expiry"] as? Number)?.toLong() ?: 0
        Transfers.tokens.importLegacy(token, expiry)
        flutter.edit().remove("flutter.pf_refresh_token").remove("flutter.pf_refresh_expiry").commit()
    }

    // The answer of Android's file picker. True: the result was for this plugin.
    fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?): Boolean {
        if (requestCode != PICK_REQUEST) return false
        val result = pick ?: return true
        pick = null
        val uri = data?.data
        if (resultCode != Activity.RESULT_OK || uri == null) {
            result.success(null)
            return true
        }
        io.execute {
            try {
                val v = copyIn(uri)
                main.post { result.success(v) }
            } catch (e: Refused) {
                main.post { result.error(e.code, e.message, null) }
            } catch (e: Exception) {
                main.post { result.error("copy", "The file could not be copied: ${e.message}", null) }
            }
        }
        return true
    }

    // Copies the picked file into the app's private storage, as the copy from a camera does.
    private fun copyIn(uri: Uri): Map<String, Any?> {
        val cr = activity.contentResolver
        var name = "recording.insv"
        var modified = System.currentTimeMillis()
        cr.query(uri, null, null, null, null)?.use { c ->
            if (c.moveToFirst()) {
                c.getColumnIndex(OpenableColumns.DISPLAY_NAME).takeIf { it >= 0 }?.let { name = c.getString(it) ?: name }
                c.getColumnIndex(DocumentsContract.Document.COLUMN_LAST_MODIFIED).takeIf { it >= 0 && !c.isNull(it) }?.let { modified = c.getLong(it) }
            }
        }
        name = File(name).name
        if (!name.lowercase().endsWith(".insv")) throw Refused("not_insv", "Not an Insta360 recording: $name. Pick a file that ends with .insv.")
        val out = File(Transfers.importsDir(), "${System.currentTimeMillis()}_$name")
        try {
            (cr.openInputStream(uri) ?: throw IOException("cannot open the file")).use { i -> out.outputStream().use { o -> i.copyTo(o, 1 shl 20) } }
        } catch (e: Exception) {
            out.delete()
            throw e
        }
        return mapOf("path" to out.path, "name" to name, "size" to out.length(), "modified_ms" to modified)
    }

    companion object {
        const val PICK_REQUEST = 5120
        const val NEEDS_14 = "Needs Android 14"
    }
}
