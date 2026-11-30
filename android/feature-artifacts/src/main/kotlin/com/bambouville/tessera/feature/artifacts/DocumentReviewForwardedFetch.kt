package com.bambouville.tessera.feature.artifacts

import com.bambouville.tessera.core.bridge.SharedDocumentReview
import java.io.ByteArrayOutputStream
import java.net.HttpURLConnection
import java.net.Proxy
import java.net.URI
import kotlinx.coroutines.*

internal const val DOCUMENT_REVIEW_HTML_ACCEPT = "text/html,application/xhtml+xml,application/xml;q=0.9,image/avif,image/webp,*/*;q=0.8"
internal data class DocumentReviewPageFetchRequest(
    val initialURL: String,
    val url: String,
    val userAgent: String,
    // Called on the caller's Main context, once for each URL (cookie path rules still apply).
    val cookie: (String) -> String?,
)
internal fun interface DocumentReviewPageFetcher {
    suspend fun fetch(request: DocumentReviewPageFetchRequest): ByteArray
}
internal data class DocumentReviewHTTPResponse(val status: Int, val contentType: String?, val location: String?, val bytes: ByteArray)
internal fun interface DocumentReviewHTTPTransport {
    suspend fun get(url: String, headers: Map<String, String>, deadlineNanos: Long): DocumentReviewHTTPResponse
}

/** Exact main-resource bytes only. No DOM serialization, cookie writes, proxy or forward acquisition. */
internal class DocumentReviewForwardedFetcher(
    private val transport: DocumentReviewHTTPTransport = DocumentReviewURLTransport(),
    private val timeoutMillis: Long = 10_000,
) : DocumentReviewPageFetcher {
    override suspend fun fetch(request: DocumentReviewPageFetchRequest): ByteArray = withTimeout(timeoutMillis) {
        val origin = documentReviewFetchOrigin(request.initialURL)
        var url = URI(request.url.substringBefore('#')).toASCIIString()
        require(documentReviewFetchOrigin(url) == origin)
        val deadline = System.nanoTime() + timeoutMillis * 1_000_000
        var redirects = 0
        while (true) {
            val headers = mutableMapOf("User-Agent" to request.userAgent, "Accept" to DOCUMENT_REVIEW_HTML_ACCEPT,
                "Accept-Encoding" to "identity")
            request.cookie(url)?.takeIf { it.isNotEmpty() }?.let { headers["Cookie"] = it }
            val response = transport.get(url, headers, deadline)
            if (response.status in setOf(301, 302, 303, 307, 308)) {
                require(redirects++ < 5)
                val next = URI(url).resolve(requireNotNull(response.location))
                require(documentReviewFetchOrigin(next.toString()) == origin)
                // Never fetch a foreign origin, even if it would redirect back to the forward.
                url = next.toString().substringBefore('#')
                continue
            }
            require(response.status in 200..299)
            require(response.contentType?.substringBefore(';')?.trim()?.lowercase() in setOf("text/html", "application/xhtml+xml"))
            require(response.bytes.size <= SharedDocumentReview.MAX_SOURCE_BYTES)
            return@withTimeout response.bytes
        }
        @Suppress("UNREACHABLE_CODE") error("no response")
    }
}

/**
 * A refetched forwarded page stands for the displayed one only when the WebView's
 * navigation entry reports a decoded body of the same size. An unknown or zero size
 * keeps the page drafts-only rather than saving another revision as the baseline.
 */
internal fun documentReviewRefetchMatches(bodySize: Any?, fetchedBytes: Int): Boolean {
    val size = (bodySize as? Number)?.toDouble() ?: return false
    return size > 0 && size == fetchedBytes.toDouble()
}

/** Strict HTTP origin; credentials and opaque URLs never reach the transport. */
internal fun documentReviewFetchOrigin(url: String): Triple<String, String, Int> {
    val uri = URI(url)
    val scheme = uri.scheme?.lowercase()
    require(scheme in setOf("http", "https") && uri.host != null && uri.rawUserInfo == null)
    require(uri.port in -1..65535 && uri.port != 0)
    return Triple(requireNotNull(scheme), uri.host.lowercase(), uri.port.takeIf { it >= 0 } ?: if (scheme == "https") 443 else 80)
}

private class DocumentReviewURLTransport : DocumentReviewHTTPTransport {
    override suspend fun get(url: String, headers: Map<String, String>, deadlineNanos: Long): DocumentReviewHTTPResponse = coroutineScope {
        fun remaining(): Int = ((deadlineNanos - System.nanoTime()) / 1_000_000).also {
            if (it <= 0) throw java.net.SocketTimeoutException()
        }.coerceAtMost(Int.MAX_VALUE.toLong()).toInt().coerceAtLeast(1)
        val connection = URI(url).toURL().openConnection(Proxy.NO_PROXY) as HttpURLConnection
        // Socket I/O need not respond to Thread.interrupt. An IO child disconnects it
        // at the total deadline or on caller cancellation, including a stalled header read.
        val deadline = launch(Dispatchers.IO, start = CoroutineStart.UNDISPATCHED) {
            try { delay(remaining().toLong()) } finally { connection.disconnect() }
        }
        try {
            runInterruptible(Dispatchers.IO) {
                connection.requestMethod = "GET"
                connection.instanceFollowRedirects = false
                connection.useCaches = false
                connection.connectTimeout = remaining()
                connection.readTimeout = remaining()
                headers.forEach { (name, value) -> connection.setRequestProperty(name, value) }
                connection.connect()
                connection.readTimeout = remaining()
                val status = connection.responseCode
                val type = connection.contentType
                val location = connection.getHeaderField("Location")
                val bytes = if (status in 200..299) {
                    require(type?.substringBefore(';')?.trim()?.lowercase() in setOf("text/html", "application/xhtml+xml"))
                    require(connection.contentLengthLong <= SharedDocumentReview.MAX_SOURCE_BYTES)
                    connection.inputStream.use { input ->
                        val output = ByteArrayOutputStream()
                        val buffer = ByteArray(8192)
                        while (true) {
                            connection.readTimeout = remaining()
                            val count = input.read(buffer, 0, minOf(buffer.size, SharedDocumentReview.MAX_SOURCE_BYTES + 1 - output.size()))
                            if (count < 0) break
                            output.write(buffer, 0, count)
                            require(output.size() <= SharedDocumentReview.MAX_SOURCE_BYTES)
                        }
                        output.toByteArray()
                    }
                } else byteArrayOf()
                DocumentReviewHTTPResponse(status, type, location, bytes)
            }
        } finally { deadline.cancel(); withContext(NonCancellable) { deadline.join() } }
    }
}

/** Each bridge owns one capture. Invalidate on start/detach, including same-URL reloads. */
internal class DocumentReviewForwardedCapture(
    private val fetcher: DocumentReviewPageFetcher,
    private val available: suspend (String) -> Boolean,
) {
    private var epoch = 0L
    fun invalidate() { epoch++ }
    suspend fun isAvailable(url: String) = available(url)
    suspend fun capture(request: DocumentReviewPageFetchRequest): ByteArray? {
        val token = epoch
        if (!available(request.url)) return null
        val bytes = try { fetcher.fetch(request) }
        catch (timeout: TimeoutCancellationException) { return null }
        catch (cancelled: CancellationException) { throw cancelled }
        catch (_: Exception) { return null }
        return bytes.takeIf { token == epoch && available(request.url) }
    }
}
