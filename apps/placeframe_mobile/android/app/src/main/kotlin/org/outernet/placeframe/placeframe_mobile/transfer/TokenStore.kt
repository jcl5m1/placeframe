package org.outernet.placeframe.placeframe_mobile.transfer

import java.io.IOException
import okhttp3.FormBody
import okhttp3.OkHttpClient
import okhttp3.Request
import org.json.JSONObject

// The session ended (the refresh token is not valid, or there is none): the user must sign in again.
class SignInNeeded(message: String = "Session expired: sign in again") : Exception(message)

// Gives the access token for a request.
interface TokenSource {
    // A valid access token. Throws SignInNeeded, or IOException when the sign-in server does not answer.
    fun token(): String

    // The server answered 401 to [stale]. Gives a new access token (one refresh, also when many threads ask).
    fun refreshAfter401(stale: String): String
}

// Small key-value storage for the tokens. On the phone: EncryptedSharedPreferences. In unit tests: a map.
interface KeyValue {
    fun get(key: String): String?
    fun put(values: Map<String, String?>) // null removes the key; all keys in one write
}

class HttpReply(val code: Int, val body: String, val retryAfterS: Long? = null)

// The only place in the app that refreshes the Keycloak token. The screens (Dart, through the platform channel)
// and the background upload job use the same store, behind one lock. Two refreshes with the same refresh token at
// the same time can end the session on a server that makes each refresh token good for one use.
class TokenStore(
    private val kv: KeyValue,
    private val now: () -> Long = System::currentTimeMillis,
    private val post: (url: String, form: Map<String, String>) -> HttpReply = ::postForm,
) : TokenSource {
    private val lock = Any()
    private var access: String? = null
    private var accessExpiryMs = 0L

    val user: String get() = kv.get(K_USER) ?: ""
    val refreshExpiryMs: Long get() = kv.get(K_REFRESH_EXPIRY)?.toLongOrNull() ?: 0

    // True while a refresh token is stored and it is not too old.
    val signedIn: Boolean get() = synchronized(lock) { kv.get(K_REFRESH) != null && now() < refreshExpiryMs }

    // The tokens of a new sign-in (the sign-in itself is done by the screen).
    fun set(accessToken: String, accessExpiryMs: Long, refreshToken: String, refreshExpiryMs: Long, tokenUrl: String, clientId: String, user: String) =
        synchronized(lock) {
            access = accessToken
            this.accessExpiryMs = accessExpiryMs
            kv.put(mapOf(K_REFRESH to refreshToken, K_REFRESH_EXPIRY to refreshExpiryMs.toString(), K_TOKEN_URL to tokenUrl, K_CLIENT to clientId, K_USER to user))
        }

    // Where to refresh. The screen gives this at each start, because the server setting can change.
    fun configure(tokenUrl: String, clientId: String, user: String) = synchronized(lock) {
        kv.put(mapOf(K_TOKEN_URL to tokenUrl, K_CLIENT to clientId, K_USER to user))
    }

    // Takes the refresh token that an older version of the app kept in Flutter's preferences. Does nothing when
    // this store has a token already.
    fun importLegacy(refreshToken: String, refreshExpiryMs: Long): Boolean = synchronized(lock) {
        if (kv.get(K_REFRESH) != null) {
            false
        } else {
            kv.put(mapOf(K_REFRESH to refreshToken, K_REFRESH_EXPIRY to refreshExpiryMs.toString()))
            true
        }
    }

    // Sign-out. Gives the refresh token back, so the caller can end the session on the server.
    fun clear(): String? = synchronized(lock) {
        val rt = kv.get(K_REFRESH)
        access = null
        accessExpiryMs = 0
        kv.put(mapOf(K_REFRESH to null, K_REFRESH_EXPIRY to null))
        rt
    }

    // The access token with its expiry time, for the screen's own short cache.
    fun tokenWithExpiry(): Pair<String, Long> = synchronized(lock) { Pair(tokenLocked(), accessExpiryMs) }

    override fun token(): String = synchronized(lock) { tokenLocked() }

    override fun refreshAfter401(stale: String): String = synchronized(lock) {
        // Another thread refreshed while this one waited for the lock: use its token.
        val a = access
        if (a != null && a != stale && now() + SKEW_MS < accessExpiryMs) a else refreshLocked()
    }

    private fun tokenLocked(): String {
        val a = access
        if (a != null && now() + SKEW_MS < accessExpiryMs) return a
        return refreshLocked()
    }

    private fun refreshLocked(): String {
        val rt = kv.get(K_REFRESH)
        val url = kv.get(K_TOKEN_URL)
        if (rt == null || url.isNullOrEmpty() || now() + SKEW_MS >= refreshExpiryMs) throw SignInNeeded()
        val r = post(url, mapOf("grant_type" to "refresh_token", "refresh_token" to rt, "client_id" to (kv.get(K_CLIENT) ?: "placeframe-mobile"), "scope" to SCOPE))
        if (r.code == 400 || r.code == 401) {
            // Keycloak refused the refresh token: the session ended.
            access = null
            accessExpiryMs = 0
            kv.put(mapOf(K_REFRESH to null, K_REFRESH_EXPIRY to null))
            throw SignInNeeded()
        }
        if (r.code != 200) throw IOException("token refresh: HTTP ${r.code}")
        val j = try {
            JSONObject(r.body)
        } catch (e: Exception) {
            throw IOException("token refresh: bad answer")
        }
        val t = now()
        val a = j.optString("access_token")
        if (a.isEmpty()) throw IOException("token refresh: no access token")
        access = a
        accessExpiryMs = t + j.optLong("expires_in", 300) * 1000
        val newRt = j.optString("refresh_token")
        if (newRt.isNotEmpty()) {
            // 0 seconds: an offline token, or no limit set in Keycloak: valid until revoked. No value: 30 minutes.
            val s = if (j.has("refresh_expires_in")) j.optLong("refresh_expires_in") else 1800L
            kv.put(mapOf(K_REFRESH to newRt, K_REFRESH_EXPIRY to (t + (if (s == 0L) 365L * 86400 else s) * 1000).toString()))
        }
        return a
    }

    companion object {
        const val SKEW_MS = 30_000L

        // The OAuth scope of each refresh (the same value is Auth.scope in lib/auth.dart).
        const val SCOPE = "openid"
        private const val K_REFRESH = "refresh_token"
        private const val K_REFRESH_EXPIRY = "refresh_expiry_ms"
        private const val K_TOKEN_URL = "token_url"
        private const val K_CLIENT = "client_id"
        private const val K_USER = "user"

        private val http by lazy { OkHttpClient() }

        fun postForm(url: String, form: Map<String, String>): HttpReply {
            val body = FormBody.Builder().apply { form.forEach { (k, v) -> add(k, v) } }.build()
            http.newCall(Request.Builder().url(url).post(body).build()).execute().use { r ->
                return HttpReply(r.code, r.body?.string() ?: "")
            }
        }
    }
}
