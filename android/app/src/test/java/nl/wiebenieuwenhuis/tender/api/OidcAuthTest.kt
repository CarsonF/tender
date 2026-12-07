package nl.wiebenieuwenhuis.tender.api

import com.sun.net.httpserver.HttpServer
import kotlinx.coroutines.runBlocking
import okhttp3.HttpUrl.Companion.toHttpUrl
import okhttp3.OkHttpClient
import okhttp3.Request
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.net.InetSocketAddress
import java.util.concurrent.Callable
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong
import java.util.concurrent.atomic.AtomicReference

class OidcAuthTest {

    // MARK: RFC 9728 Protected Resource Metadata parsing

    @Test fun parsesFullProtectedResourceMetadata() {
        val json = """
            {
              "resource": "https://frigate.full.family",
              "authorization_servers": ["https://auth.full.family/application/o/frigate/"],
              "scopes_supported": ["openid", "profile", "email"],
              "client_id": "tender-custom"
            }
        """.trimIndent()
        val meta = OidcDiscovery.parseProtectedResourceMetadata(json)
        assertNotNull(meta)
        assertEquals("https://auth.full.family/application/o/frigate/", meta!!.issuer)
        assertEquals(listOf("openid", "profile", "email"), meta.scopes)
        assertEquals("tender-custom", meta.clientId)
    }

    @Test fun defaultsClientIdAndScopesWhenAbsentOrBlank() {
        val json = """
            {
              "authorization_servers": ["https://auth.example.com"],
              "client_id": "   "
            }
        """.trimIndent()
        val meta = OidcDiscovery.parseProtectedResourceMetadata(json)
        assertNotNull(meta)
        assertEquals("https://auth.example.com", meta!!.issuer)
        assertEquals("tender", meta.clientId)
        assertEquals(listOf("openid", "profile", "email", "offline_access"), meta.scopes)
    }

    @Test fun ensuresOpenIdScopeIsIncluded() {
        val json = """
            {
              "authorization_servers": ["https://auth.example.com"],
              "scopes_supported": ["profile", "email", "profile"]
            }
        """.trimIndent()
        val meta = OidcDiscovery.parseProtectedResourceMetadata(json)
        assertNotNull(meta)
        assertEquals(listOf("openid", "profile", "email"), meta!!.scopes)
    }

    @Test fun rejectsInvalidProtectedResourceMetadata() {
        assertNull(OidcDiscovery.parseProtectedResourceMetadata("""{"authorization_servers": []}"""))
        assertNull(OidcDiscovery.parseProtectedResourceMetadata("""{"authorization_servers": ["not-a-url"]}"""))
        assertNull(OidcDiscovery.parseProtectedResourceMetadata("<html><body>Login</body></html>"))
    }

    @Test fun constructsWellKnownUrlsCorrectly() {
        val server = "https://frigate.full.family/sub/path".toHttpUrl()
        assertEquals(
            "https://frigate.full.family/.well-known/oauth-protected-resource",
            OidcDiscovery.defaultResourceMetadataUrl(server).toString(),
        )
        assertEquals(
            "https://auth.full.family/application/o/frigate/.well-known/openid-configuration",
            OidcDiscovery.openIdConfigurationUrl("https://auth.full.family/application/o/frigate/").toString(),
        )
        assertEquals(
            "https://auth.full.family/realms/home/.well-known/openid-configuration",
            OidcDiscovery.openIdConfigurationUrl("https://auth.full.family/realms/home").toString(),
        )
    }

    // MARK: WWW-Authenticate resource_metadata header parsing

    @Test fun parsesWwwAuthenticateBearerResourceMetadata() {
        val base = "https://frigate.full.family/api/version".toHttpUrl()

        assertEquals(
            "https://frigate.full.family/.well-known/oauth-protected-resource",
            OidcDiscovery.parseResourceMetadataUrl(
                listOf("""Bearer realm="frigate", resource_metadata="https://frigate.full.family/.well-known/oauth-protected-resource""""),
                base,
            ).toString(),
        )

        // Case-insensitive scheme and param name, commas inside quoted realm.
        assertEquals(
            "https://frigate.full.family/meta.json",
            OidcDiscovery.parseResourceMetadataUrl(
                listOf("""bearer realm="home, cameras", RESOURCE_METADATA="https://frigate.full.family/meta.json", scope="openid""""),
                base,
            ).toString(),
        )

        // Multiple challenges in one header.
        assertEquals(
            "https://frigate.full.family/custom",
            OidcDiscovery.parseResourceMetadataUrl(
                listOf("""Basic realm="proxy", Bearer resource_metadata="https://frigate.full.family/custom""""),
                base,
            ).toString(),
        )

        // Relative URL and unquoted token value.
        assertEquals(
            "https://frigate.full.family/.well-known/oauth-protected-resource",
            OidcDiscovery.parseResourceMetadataUrl(
                listOf("Bearer resource_metadata=/.well-known/oauth-protected-resource"),
                base,
            ).toString(),
        )

        // Non-Bearer scheme must be ignored, including quoted lookalikes.
        assertNull(
            OidcDiscovery.parseResourceMetadataUrl(
                listOf("""Basic realm="Bearer resource_metadata=https://evil.example/meta", resource_metadata="https://evil.example/meta""""),
                base,
            ),
        )
    }

    // MARK: PKCE S256 & callback parsing

    @Test fun pkceS256MatchesRfc7636AppendixB() {
        // RFC 7636 Appendix B official test vector.
        val verifier = "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"
        val expectedChallenge = "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM"
        assertEquals(expectedChallenge, OidcDiscovery.pkceChallengeS256(verifier))
    }

    @Test fun generatedPkceAndAuthUrlAreValid() {
        val a = OidcDiscovery.generatePkce()
        val b = OidcDiscovery.generatePkce()
        assertTrue(a.codeVerifier.length >= 43)
        assertFalse(a.codeVerifier.contains('='))
        assertFalse(a.codeChallenge.contains('='))
        assertFalse(a.state.contains('='))
        assertEquals("S256", a.method)
        assertEquals(OidcDiscovery.pkceChallengeS256(a.codeVerifier), a.codeChallenge)
        assertNotEquals(a.codeVerifier, b.codeVerifier)
        assertNotEquals(a.state, b.state)

        val cfg = OidcConfig(
            issuer = "https://auth.full.family/application/o/frigate/",
            authorizationEndpoint = "https://auth.full.family/application/o/authorize/",
            tokenEndpoint = "https://auth.full.family/application/o/token/",
            clientId = "tender",
            scopes = listOf("profile", "email"),
        )
        val url = OidcDiscovery.buildAuthorizationUrl(cfg, a)
        assertEquals("code", url.queryParameter("response_type"))
        assertEquals("tender", url.queryParameter("client_id"))
        assertEquals("frigate://oauth/callback", url.queryParameter("redirect_uri"))
        assertEquals("openid profile email", url.queryParameter("scope"))
        assertEquals(a.state, url.queryParameter("state"))
        assertEquals(a.codeChallenge, url.queryParameter("code_challenge"))
        assertEquals("S256", url.queryParameter("code_challenge_method"))
    }

    @Test fun callbackValidationChecksStateAndErrors() {
        assertEquals(
            "abc123",
            OidcBrowser.parseCallbackParams(mapOf("code" to "abc123", "state" to "st1"), expectedState = "st1"),
        )
        assertThrows(OidcException.StateMismatch::class.java) {
            OidcBrowser.parseCallbackParams(mapOf("code" to "abc123", "state" to "wrong"), expectedState = "st1")
        }
        assertThrows(OidcException.MissingCode::class.java) {
            OidcBrowser.parseCallbackParams(mapOf("state" to "st1"), expectedState = "st1")
        }
        assertThrows(OidcException.Cancelled::class.java) {
            OidcBrowser.parseCallbackParams(mapOf("error" to "access_denied", "state" to "st1"), expectedState = "st1")
        }
        assertThrows(OidcException.AuthorizationFailed::class.java) {
            OidcBrowser.parseCallbackParams(
                mapOf("error" to "invalid_scope", "error_description" to "Bad scope"),
                expectedState = "st1",
            )
        }
    }

    // MARK: RFC 9728 live probe (401, 3xx outpost redirect, HTML, no redirect follow on metadata)

    @Test fun probesDiscoverOidcAcross401RedirectAndHtml() = runBlocking {
        val server = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)
        val base = "http://127.0.0.1:${server.address.port}"
        var mode = "401"
        var metadataRedirects = false

        server.createContext("/api/version") { ex ->
            when (mode) {
                "401" -> {
                    ex.responseHeaders.add("WWW-Authenticate", """Bearer resource_metadata="$base/custom-meta"""")
                    ex.sendResponseHeaders(401, -1)
                }
                "302" -> {
                    ex.responseHeaders.add("Location", "$base/outpost.goauthentik.io/start?rd=/api/version")
                    ex.sendResponseHeaders(302, -1)
                }
                "html" -> {
                    val bytes = "<!doctype html><html><body>Sign in</body></html>".toByteArray()
                    ex.responseHeaders.add("Content-Type", "text/html; charset=utf-8")
                    ex.sendResponseHeaders(200, bytes.size.toLong())
                    ex.responseBody.use { it.write(bytes) }
                }
            }
            ex.close()
        }
        server.createContext("/custom-meta") { ex ->
            val bytes = """{"authorization_servers":["$base/idp/"],"client_id":"hinted-client"}""".toByteArray()
            ex.responseHeaders.add("Content-Type", "application/json")
            ex.sendResponseHeaders(200, bytes.size.toLong())
            ex.responseBody.use { it.write(bytes) }
        }
        server.createContext("/.well-known/oauth-protected-resource") { ex ->
            if (metadataRedirects) {
                ex.responseHeaders.add("Location", "$base/login-html")
                ex.sendResponseHeaders(302, -1)
                ex.close()
            } else {
                val bytes = """{"authorization_servers":["$base/idp/"],"scopes_supported":["profile","offline_access"]}""".toByteArray()
                ex.responseHeaders.add("Content-Type", "application/json")
                ex.sendResponseHeaders(200, bytes.size.toLong())
                ex.responseBody.use { it.write(bytes) }
            }
        }
        server.createContext("/idp/.well-known/openid-configuration") { ex ->
            val bytes = """
                {
                  "issuer": "$base/idp/",
                  "authorization_endpoint": "$base/idp/authorize",
                  "token_endpoint": "$base/idp/token",
                  "end_session_endpoint": "$base/idp/logout"
                }
            """.trimIndent().toByteArray()
            ex.responseHeaders.add("Content-Type", "application/json")
            ex.sendResponseHeaders(200, bytes.size.toLong())
            ex.responseBody.use { it.write(bytes) }
        }
        server.start()
        try {
            val http = OkHttpClient()

            // 401 with WWW-Authenticate resource_metadata hint
            mode = "401"
            val r401 = OidcDiscovery.probe(base.toHttpUrl(), http) as OidcProbeResult.OidcRequired
            assertEquals("hinted-client", r401.config.clientId)
            assertEquals("$base/idp/authorize", r401.config.authorizationEndpoint)
            assertEquals("$base/idp/token", r401.config.tokenEndpoint)

            // 302 redirect to Authentik outpost
            mode = "302"
            val r302 = OidcDiscovery.probe(base.toHttpUrl(), http) as OidcProbeResult.OidcRequired
            assertEquals("tender", r302.config.clientId)
            assertEquals(listOf("openid", "profile", "offline_access"), r302.config.scopes)

            // 200 HTML login page
            mode = "html"
            val rHtml = OidcDiscovery.probe(base.toHttpUrl(), http) as OidcProbeResult.OidcRequired
            assertEquals("$base/idp/token", rHtml.config.tokenEndpoint)

            // Protected resource endpoint redirecting to HTML login page must NOT be followed
            metadataRedirects = true
            val rRedirectMeta = OidcDiscovery.probe(base.toHttpUrl(), http)
            assertEquals(OidcProbeResult.NotFrigate, rRedirectMeta)
        } finally {
            server.stop(0)
        }
    }

    // MARK: Single-flight refresh, 401 retry + loop guard, and host scoping

    @Test fun singleFlightProactiveRefreshAndHostScoping() {
        val server = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)
        val port = server.address.port
        val base = "http://127.0.0.1:$port"
        val refreshCalls = AtomicInteger(0)
        val seenAuths = ConcurrentHashMap.newKeySet<String>()

        server.createContext("/token") { ex ->
            val n = refreshCalls.incrementAndGet()
            Thread.sleep(80) // widen race window so concurrent callers pile onto the mutex
            val bytes = """{"access_token":"fresh-$n","refresh_token":"rot-$n","expires_in":3600}""".toByteArray()
            ex.responseHeaders.add("Content-Type", "application/json")
            ex.sendResponseHeaders(200, bytes.size.toLong())
            ex.responseBody.use { it.write(bytes) }
        }
        server.createContext("/api/version") { ex ->
            val auth = ex.requestHeaders.getFirst("Authorization") ?: "NONE"
            seenAuths.add(auth)
            val bytes = "0.18.2".toByteArray()
            ex.sendResponseHeaders(200, bytes.size.toLong())
            ex.responseBody.use { it.write(bytes) }
        }
        server.start()

        try {
            val now = AtomicLong(1_000L)
            val store = InMemoryOidcStore()
            val plainHttp = OkHttpClient()
            val manager = OidcTokenManager(
                store = store,
                clockSeconds = { now.get() },
                tokenClientProvider = { plainHttp },
            )
            manager.save(
                "srv-1",
                OidcSession(
                    issuer = base,
                    tokenEndpoint = "$base/token",
                    clientId = "tender",
                    accessToken = "expiring-token",
                    refreshToken = "rt-initial",
                    expiresAt = 1_030L, // within 60 s -> proactive refresh
                ),
            )
            // Only map 127.0.0.1 (NOT localhost!) to verify strict host scoping.
            manager.updateHosts(mapOf("127.0.0.1" to "srv-1"))

            val client = OkHttpClient.Builder()
                .addInterceptor(OidcTokenManager.BearerInterceptor(manager))
                .authenticator(OidcTokenManager.TokenAuthenticator(manager))
                .build()

            val pool = Executors.newFixedThreadPool(6)
            val startGate = CountDownLatch(1)
            val tasks = (1..6).map {
                pool.submit(Callable {
                    startGate.await(5, TimeUnit.SECONDS)
                    client.newCall(Request.Builder().url("$base/api/version").build()).execute().use { it.code }
                })
            }
            startGate.countDown()
            val codes = tasks.map { it.get(10, TimeUnit.SECONDS) }
            pool.shutdownNow()

            assertEquals(List(6) { 200 }, codes)
            assertEquals(1, refreshCalls.get())
            assertEquals(setOf("Bearer fresh-1"), seenAuths)
            assertEquals("rot-1", manager.session("srv-1")?.refreshToken)

            // Unrelated host ("localhost" instead of "127.0.0.1") must NOT receive the Bearer token.
            seenAuths.clear()
            client.newCall(Request.Builder().url("http://localhost:$port/api/version").build()).execute().use { res ->
                assertEquals(200, res.code)
            }
            assertEquals(setOf("NONE"), seenAuths)

            // Explicit Authorization header must NOT be overwritten.
            seenAuths.clear()
            val explicitReq = Request.Builder()
                .url("$base/api/version")
                .header("Authorization", "Bearer relay-secret")
                .build()
            client.newCall(explicitReq).execute().use { assertEquals(200, it.code) }
            assertEquals(setOf("Bearer relay-secret"), seenAuths)
        } finally {
            server.stop(0)
        }
    }

    @Test fun singleFlightReactive401RetryAndLoopGuard() {
        val server = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)
        val base = "http://127.0.0.1:${server.address.port}"
        val refreshCalls = AtomicInteger(0)
        val apiCalls = AtomicInteger(0)
        val acceptToken = AtomicReference("good-after-refresh")

        server.createContext("/token") { ex ->
            refreshCalls.incrementAndGet()
            Thread.sleep(60)
            // Omit refresh_token to verify the previous refresh_token is preserved per RFC 6749 §6.
            val bytes = """{"access_token":"good-after-refresh","expires_in":3600}""".toByteArray()
            ex.responseHeaders.add("Content-Type", "application/json")
            ex.sendResponseHeaders(200, bytes.size.toLong())
            ex.responseBody.use { it.write(bytes) }
        }
        server.createContext("/api/version") { ex ->
            apiCalls.incrementAndGet()
            val auth = ex.requestHeaders.getFirst("Authorization")
            if (auth == "Bearer ${acceptToken.get()}") {
                val bytes = "0.18.2".toByteArray()
                ex.sendResponseHeaders(200, bytes.size.toLong())
                ex.responseBody.use { it.write(bytes) }
            } else {
                ex.sendResponseHeaders(401, -1)
                ex.close()
            }
        }
        server.start()

        try {
            val reauthEvents = mutableListOf<Pair<String, Boolean>>()
            val store = InMemoryOidcStore()
            val plainHttp = OkHttpClient()
            val manager = OidcTokenManager(
                store = store,
                clockSeconds = { 1_000L },
                tokenClientProvider = { plainHttp },
                onReauthChanged = { id, flag -> synchronized(reauthEvents) { reauthEvents += id to flag } },
            )
            manager.save(
                "srv-1",
                OidcSession(
                    issuer = base,
                    tokenEndpoint = "$base/token",
                    clientId = "tender",
                    accessToken = "stale-token",
                    refreshToken = "keep-me-rt",
                    expiresAt = 5_000L, // not expiring soon -> triggers reactive 401 path
                ),
            )
            manager.updateHosts(mapOf("127.0.0.1" to "srv-1"))

            val client = OkHttpClient.Builder()
                .addInterceptor(OidcTokenManager.BearerInterceptor(manager))
                .authenticator(OidcTokenManager.TokenAuthenticator(manager))
                .build()

            // Concurrent 401s must trigger only ONE refresh and all succeed.
            val pool = Executors.newFixedThreadPool(4)
            val gate = CountDownLatch(1)
            val tasks = (1..4).map {
                pool.submit(Callable {
                    gate.await(5, TimeUnit.SECONDS)
                    client.newCall(Request.Builder().url("$base/api/version").build()).execute().use { it.code }
                })
            }
            gate.countDown()
            val codes = tasks.map { it.get(10, TimeUnit.SECONDS) }
            pool.shutdownNow()

            assertEquals(List(4) { 200 }, codes)
            assertEquals(1, refreshCalls.get())
            assertEquals("keep-me-rt", manager.session("srv-1")?.refreshToken)
            assertFalse(manager.needsReauth("srv-1"))

            // Loop guard: if server STILL returns 401 even after refresh, retry only once and flag needsReauth.
            acceptToken.set("never-matched")
            refreshCalls.set(0)
            apiCalls.set(0)
            val status = client.newCall(Request.Builder().url("$base/api/version").build()).execute().use { it.code }
            assertEquals(401, status)
            assertEquals(1, refreshCalls.get())
            assertEquals(2, apiCalls.get())
            assertTrue(manager.needsReauth("srv-1"))
            assertTrue(reauthEvents.any { it == ("srv-1" to true) })

            // Subsequent request while needsReauth=true must NOT hammer /token again.
            refreshCalls.set(0)
            val after = client.newCall(Request.Builder().url("$base/api/version").build()).execute().use { it.code }
            assertEquals(401, after)
            assertEquals(0, refreshCalls.get())
        } finally {
            server.stop(0)
        }
    }

    @Test fun revokedRefreshTokenMarksNeedsReauth() {
        val server = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)
        val base = "http://127.0.0.1:${server.address.port}"
        val refreshCalls = AtomicInteger(0)

        server.createContext("/token") { ex ->
            refreshCalls.incrementAndGet()
            val bytes = """{"error":"invalid_grant","error_description":"Refresh token expired"}""".toByteArray()
            ex.responseHeaders.add("Content-Type", "application/json")
            ex.sendResponseHeaders(400, bytes.size.toLong())
            ex.responseBody.use { it.write(bytes) }
        }
        server.createContext("/api/version") { ex ->
            ex.sendResponseHeaders(401, -1)
            ex.close()
        }
        server.start()

        try {
            val store = InMemoryOidcStore()
            val plainHttp = OkHttpClient()
            val manager = OidcTokenManager(
                store = store,
                clockSeconds = { 1_000L },
                tokenClientProvider = { plainHttp },
            )
            manager.save(
                "srv-1",
                OidcSession(
                    issuer = base,
                    authorizationEndpoint = "$base/authorize",
                    tokenEndpoint = "$base/token",
                    clientId = "tender",
                    accessToken = "stale",
                    refreshToken = "revoked-rt",
                    expiresAt = 5_000L,
                ),
            )
            manager.updateHosts(mapOf("127.0.0.1" to "srv-1"))

            val client = OkHttpClient.Builder()
                .addInterceptor(OidcTokenManager.BearerInterceptor(manager))
                .authenticator(OidcTokenManager.TokenAuthenticator(manager))
                .build()

            val code = client.newCall(Request.Builder().url("$base/api/version").build()).execute().use { it.code }
            assertEquals(401, code)
            assertEquals(1, refreshCalls.get())
            assertTrue(manager.needsReauth("srv-1"))
            // Config metadata is preserved so one-tap "Sign in again" works without re-discovery.
            val saved = manager.session("srv-1")
            assertNotNull(saved)
            assertEquals("$base/authorize", saved!!.authorizationEndpoint)
            assertEquals("", saved.accessToken)
        } finally {
            server.stop(0)
        }
    }

    @Test fun exchangesAuthorizationCodeWithPkceFormBody() = runBlocking {
        val server = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)
        val base = "http://127.0.0.1:${server.address.port}"
        val receivedBody = AtomicReference("")
        val receivedContentType = AtomicReference("")

        server.createContext("/token") { ex ->
            receivedContentType.set(ex.requestHeaders.getFirst("Content-Type") ?: "")
            receivedBody.set(ex.requestBody.bufferedReader().use { it.readText() })
            val bytes = """{"access_token":"at-123","refresh_token":"rt-456","expires_in":900}""".toByteArray()
            ex.responseHeaders.add("Content-Type", "application/json")
            ex.sendResponseHeaders(200, bytes.size.toLong())
            ex.responseBody.use { it.write(bytes) }
        }
        server.start()
        try {
            val tokens = OidcDiscovery.exchangeAuthorizationCode(
                tokenEndpoint = "$base/token",
                clientId = "tender",
                code = "auth-code-xyz",
                codeVerifier = "verifier-abc",
                http = OkHttpClient(),
            )
            assertEquals("at-123", tokens.accessToken)
            assertEquals("rt-456", tokens.refreshToken)
            assertEquals(900L, tokens.expiresIn)
            assertTrue(receivedContentType.get().startsWith("application/x-www-form-urlencoded"))
            val body = receivedBody.get()
            assertTrue(body.contains("grant_type=authorization_code"))
            assertTrue(body.contains("client_id=tender"))
            assertTrue(body.contains("code=auth-code-xyz"))
            assertTrue(body.contains("code_verifier=verifier-abc"))
            assertTrue(body.contains("redirect_uri=frigate%3A%2F%2Foauth%2Fcallback"))
        } finally {
            server.stop(0)
        }
    }

    private class InMemoryOidcStore : OidcSessionStore {
        private val map = ConcurrentHashMap<String, OidcSession>()
        override fun read(serverId: String): OidcSession? = map[serverId]
        override fun write(serverId: String, session: OidcSession) { map[serverId] = session }
        override fun delete(serverId: String) { map.remove(serverId) }
    }

    private fun <T : Throwable> assertThrows(type: Class<T>, block: () -> Unit) {
        try {
            block()
        } catch (t: Throwable) {
            if (type.isInstance(t)) return
            throw AssertionError("Expected ${type.simpleName} but got ${t.javaClass.simpleName}: ${t.message}", t)
        }
        throw AssertionError("Expected ${type.simpleName} to be thrown")
    }
}
