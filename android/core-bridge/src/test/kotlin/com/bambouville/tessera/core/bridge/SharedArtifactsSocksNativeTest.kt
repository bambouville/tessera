package com.bambouville.tessera.core.bridge

import java.io.File
import java.nio.ByteBuffer
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Assume.assumeTrue
import org.junit.Before
import org.junit.Test

class SharedArtifactsSocksNativeTest {
    @Before fun requireCore() { assumeTrue("host shared core required", CoreBridge.inspect() is CoreBridgeState.Ready) }
    private val endpoint = SharedArtifactsSocksEndpoint("nas.home.arpa", 8080)
    private val config get() = SharedArtifactsSocksConfiguration(listOf(endpoint))
    private fun request(host: String = endpoint.host, port: Int = endpoint.port): ByteArray =
        byteArrayOf(5, 1, 0, 3, host.length.toByte()) + host.toByteArray(Charsets.US_ASCII) + byteArrayOf((port shr 8).toByte(), port.toByte())
    private fun feed(bytes: ByteArray, config: SharedArtifactsSocksConfiguration = this.config) = SharedArtifactsSocks.step(SharedArtifactsSocksState(), bytes, config)

    @Test fun goldenWireMatchesSwiftIncludingDeviceFirstRestore() {
        val relative = "Packages/TesseraCore/Tests/TesseraCoreABITests/Fixtures/artifacts-socks-abi-golden.json"
        val root = generateSequence(File(checkNotNull(System.getProperty("user.dir")))) { it.parentFile }
            .firstOrNull { File(it, relative).isFile } ?: error("SOCKS golden fixture missing")
        val cases = JSONObject(File(root, relative).readText()).getJSONArray("cases")
        assertEquals(17, cases.length())
        for (index in 0 until cases.length()) {
            val case = cases.getJSONObject(index)
            val bytes = case.getString("requestJSON").toByteArray(Charsets.UTF_8)
            val buffer = ByteBuffer.allocateDirect(bytes.size).apply { put(bytes); flip() }
            val response = when (case.getString("symbol")) {
                "tessera_artifacts_socks" -> NativeCoreBindings.artifactsSocks(buffer, bytes.size)
                "tessera_artifacts_decode_state" -> NativeCoreBindings.artifactsDecodeState(buffer, bytes.size)
                else -> error("unknown SOCKS fixture symbol")
            }
            assertEquals(case.getString("name"), case.getString("responseJSON"), response)
        }
    }

    @Test fun typedCanonicalizationRefusesIdnAndMatchesIPv6CaseDotsAndPorts() {
        assertEquals(endpoint, SharedArtifactsSocks.canonical("NAS.HOME.ARPA.", 8080))
        assertEquals(SharedArtifactsSocksEndpoint("nas.home.arpa", 443), SharedArtifactsSocks.endpoint("https://nas.home.arpa/"))
        assertEquals(SharedArtifactsSocks.canonical("[FD00::1]", 80), SharedArtifactsSocks.canonical("fd00:0:0:0:0:0:0:1", 80))
        for (host in listOf("é.local", "xn--9ca.local", "[nas]", "nas..", "127.1", "01.2.3.4", "[::1", "fe80::1%0")) assertNull(host, SharedArtifactsSocks.canonical(host, 80))
        assertNull(SharedArtifactsSocks.canonical("nas", 0))
    }

    @Test fun everySplitAndPipelinedPayloadReachesExactDestinationOnlyAfterNegotiation() {
        val frame = byteArrayOf(5, 1, 0) + request()
        for (split in 0 until frame.size) {
            val first = feed(frame.copyOfRange(0, split))
            val last = SharedArtifactsSocks.step(first.state, frame.copyOfRange(split, frame.size) + byteArrayOf(71, 69, 84), config)
            assertArrayEquals(byteArrayOf(5, 0), first.output + last.output)
            assertEquals(endpoint, last.destination)
            assertEquals(SharedArtifactsSocksRoute.ThroughHost, last.route)
            assertArrayEquals(byteArrayOf(71, 69, 84), last.payload)
            assertFalse(last.close)
        }
        assertArrayEquals(byteArrayOf(5, 0, 0, 1, 0, 0, 0, 0, 0, 0), SharedArtifactsSocks.reply(true))
        assertEquals(5, SharedArtifactsSocks.reply(false)[1].toInt())
    }

    @Test fun authenticationCannotDowngradeAndRejectsWrongPassword() {
        val authenticated = config.copy(credentials = SharedArtifactsSocksCredentials("u", "p"))
        assertArrayEquals(byteArrayOf(5, -1), feed(byteArrayOf(5, 1, 0), authenticated).output)
        val success = feed(byteArrayOf(5, 1, 2, 1, 1, 117, 1, 112) + request(), authenticated)
        assertArrayEquals(byteArrayOf(5, 2, 1, 0), success.output)
        assertEquals(endpoint, success.destination)
        val denied = feed(byteArrayOf(5, 1, 2, 1, 1, 117, 1, 120) + request(), authenticated)
        assertTrue(denied.close); assertNull(denied.destination)
        assertArrayEquals(byteArrayOf(5, 2, 1, 1), denied.output)
    }

    @Test fun allowlistDeniesOtherPortSuffixAndHostWhileDirectRemainsDeviceRoute() {
        for (frame in listOf(request(port = 8081), request(host = "nas.home.arpa.evil"), request(host = "other.home.arpa"))) {
            val denied = feed(byteArrayOf(5, 1, 0) + frame)
            assertTrue(denied.close); assertNull(denied.destination)
            assertEquals(2, denied.output[3].toInt())
            val direct = feed(byteArrayOf(5, 1, 0) + frame, config.copy(nonAllowed = SharedArtifactsSocksNonAllowed.Direct))
            assertEquals(SharedArtifactsSocksRoute.Direct, direct.route)
        }
    }

    @Test fun punycodeIsValidForDeviceDirectButIneligibleForApproval() {
        val idn = SharedArtifactsSocksEndpoint("xn--bcher-kva.de", 443)
        assertNull(SharedArtifactsSocks.canonical(idn.host, idn.port))
        assertNull(SharedArtifactsSocks.endpoint("https://xn--bcher-kva.de/image.png"))
        val configuration = config.copy(allowed = listOf(endpoint, idn), nonAllowed = SharedArtifactsSocksNonAllowed.Direct)
        val direct = feed(byteArrayOf(5, 1, 0) + request("XN--BCHER-KVA.DE.", 443), configuration)
        assertEquals(idn, direct.destination)
        assertEquals(SharedArtifactsSocksRoute.Direct, direct.route)
        assertFalse(direct.close)
        assertArrayEquals(byteArrayOf(5, 0), direct.output)
        val refused = feed(byteArrayOf(5, 1, 0) + request(idn.host, 443), configuration.copy(nonAllowed = SharedArtifactsSocksNonAllowed.Refuse))
        assertTrue(refused.close)
        assertEquals(2, refused.output[3].toInt())
        for (host in listOf("bad..de", "bad_name.de", "-bad.de", "bad.de/evil")) {
            val malformed = feed(byteArrayOf(5, 1, 0) + request(host, 443), configuration)
            assertTrue(host, malformed.close)
            assertNull(host, malformed.destination)
            assertEquals(host, 8, malformed.output[3].toInt())
        }
    }

    @Test fun malformedCommandsAndAddressTypesRefuseWithoutDestination() {
        for ((frame, code) in listOf(byteArrayOf(5, 2, 0, 1) to 7, byteArrayOf(5, 1, 1, 1) to 1,
            byteArrayOf(5, 1, 0, 2) to 8, request(port = 0) to 8, request(host = "xn--9ca.local") to 2)) {
            val denied = feed(byteArrayOf(5, 1, 0) + frame)
            assertTrue(denied.close); assertNull(denied.destination)
            assertEquals(code, denied.output[3].toInt())
        }
        val ipv4 = SharedArtifactsSocksEndpoint("192.168.1.2", 80)
        val ipv6 = SharedArtifactsSocks.canonical("fd00::1", 443)!!
        val literals = config.copy(allowed = listOf(ipv4, ipv6))
        assertEquals(ipv4, feed(byteArrayOf(5, 1, 0, 5, 1, 0, 1, -64, -88, 1, 2, 0, 80), literals).destination)
        val address = byteArrayOf(-3, 0) + ByteArray(13) + byteArrayOf(1)
        assertEquals(ipv6, feed(byteArrayOf(5, 1, 0, 5, 1, 0, 4) + address + byteArrayOf(1, -69), literals).destination)
    }
    @Test fun throughHostNavigationStoresOnlyApprovedPairAndRestoresDeviceFirst() {
        val target = SharedArtifactsTarget.Web("http://nas.home.arpa:8080/start", true)
        val tab = SharedArtifactTab("t", "h", "dev", target, SharedArtifactsKind.Pages, "nas", "files", null, 1, 1, false, null, false, null)
        val state = SharedArtifactsState(tabs = listOf(tab), selectedId = "t")
        val committed = "http://NAS.HOME.ARPA.:8080/dashboard?q=1#here"
        val updated = SharedArtifacts.reduce(state, SharedArtifactsAction.WebNavigationCommitted("t", committed, 2)).state
        assertEquals(committed, updated.tabs[0].currentURL)
        for (url in listOf("http://nas.home.arpa:8081/x", "http://other.home.arpa:8080/x", "https://example.com/")) {
            assertEquals(committed, SharedArtifacts.reduce(updated, SharedArtifactsAction.WebNavigationCommitted("t", url, 3)).state.tabs[0].currentURL)
        }
        val restored = SharedArtifacts.decodeState(SharedArtifacts.encodeState(updated))
        assertEquals(SharedArtifactsTarget.Web("http://nas.home.arpa:8080/start", false), restored.tabs[0].target)
        assertEquals(committed, restored.tabs[0].currentURL)
    }

}
