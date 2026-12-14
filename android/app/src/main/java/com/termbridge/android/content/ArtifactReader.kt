package com.termbridge.android.content

import com.termbridge.android.data.ConnectionSettings
import com.termbridge.android.network.ConnectionState
import com.termbridge.android.network.TermbridgeClient
import com.termbridge.android.protocol.ControlMessage
import com.termbridge.android.protocol.SessionFileProtocol
import okhttp3.OkHttpClient
import okhttp3.Request
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.OutputStream
import java.util.ArrayDeque
import java.util.UUID
import java.util.concurrent.CompletableFuture
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.TimeUnit
import java.util.zip.GZIPInputStream

/** Read on a worker thread. No shell, ambient browser cookies, or credential forwarding. */
class ArtifactReader(settings: ConnectionSettings, private val sessionId: String, context: android.content.Context) : AutoCloseable, TermbridgeClient.Listener {
    private val ready = CompletableFuture<Unit>()
    private val pending = ConcurrentHashMap<String, CompletableFuture<ControlMessage>>()
    private val socket = TermbridgeClient(settings, this, context = context.applicationContext)
    private val http = OkHttpClient.Builder().followRedirects(false).followSslRedirects(false)
        .callTimeout(20, TimeUnit.SECONDS).build()
    @Volatile private var closed = false
    private var started = false

    fun read(target: ArtifactTarget): ByteArray {
        check(!closed) { "Preview closed" }
        if (target.remote) {
            require(target.location.startsWith("https://")) { "Only HTTPS content can be previewed" }
            return http.newCall(Request.Builder().url(target.location).build()).execute().use { response ->
                check(response.isSuccessful) { "Preview HTTP ${response.code}; redirects are not followed" }
                val body = response.body
                require(body.contentLength() <= SessionFileProtocol.MAX_FILE_BYTES) { "File exceeds 20 MiB" }
                body.byteStream().use { stream ->
                    val out = ByteArrayOutputStream()
                    val chunk = ByteArray(16 * 1024)
                    while (true) {
                        check(!closed)
                        val count = stream.read(chunk)
                        if (count < 0) break
                        require(out.size() + count <= SessionFileProtocol.MAX_FILE_BYTES) { "File exceeds 20 MiB" }
                        out.write(chunk, 0, count)
                    }
                    out.toByteArray()
                }
            }
        }
        synchronized(this) { check(!closed); if (!started) { started = true; socket.connect() } }
        ready.get(15, TimeUnit.SECONDS)
        val first = requestSingleChunk(target.location, offset = 0, version = null, chunkSize = SessionFileProtocol.MAX_CHUNK_BYTES, download = false)
        val size = first.size
        require(size in 0..SessionFileProtocol.MAX_FILE_BYTES.toLong() && first.offset == 0L)
        val out = ByteArrayOutputStream(size.toInt().coerceAtMost(SessionFileProtocol.MAX_FILE_BYTES))
        out.write(first.data)
        if (first.eof) {
            require(out.size().toLong() == size)
            return out.toByteArray()
        }
        require(first.data.isNotEmpty()) { "Empty file chunk" }
        val step = first.data.size.coerceIn(SessionFileProtocol.DEFAULT_CHUNK_BYTES, SessionFileProtocol.MAX_CHUNK_BYTES)
        streamPipelinedChunks(
            location = target.location,
            startOffset = first.data.size.toLong(),
            totalSize = size,
            version = first.version,
            step = step,
            download = false,
            timeoutSeconds = 20L,
        ) { chunk ->
            out.write(chunk)
        }
        require(out.size().toLong() == size)
        return out.toByteArray()
    }

    /** Stream up to [SessionFileProtocol.MAX_DOWNLOAD_BYTES] directly to disk without buffering the full file in RAM. */
    fun downloadTo(
        target: ArtifactTarget,
        output: OutputStream,
        onProgress: (received: Long, total: Long) -> Unit = { _, _ -> },
    ): Long {
        check(!closed) { "Preview closed" }
        if (target.remote) {
            require(target.location.startsWith("https://")) { "Only HTTPS content can be downloaded" }
            val downloadClient = http.newBuilder().callTimeout(5, TimeUnit.MINUTES).build()
            return downloadClient.newCall(Request.Builder().url(target.location).build()).execute().use { response ->
                check(response.isSuccessful) { "Download HTTP ${response.code}" }
                val body = response.body
                val declared = body.contentLength()
                require(declared <= SessionFileProtocol.MAX_DOWNLOAD_BYTES.toLong()) { "File exceeds 200 MiB" }
                var received = 0L
                body.byteStream().use { stream ->
                    val chunk = ByteArray(32 * 1024)
                    while (true) {
                        check(!closed) { "Download cancelled" }
                        val count = stream.read(chunk)
                        if (count < 0) break
                        received += count
                        require(received <= SessionFileProtocol.MAX_DOWNLOAD_BYTES.toLong()) { "File exceeds 200 MiB" }
                        output.write(chunk, 0, count)
                        onProgress(received, declared.coerceAtLeast(0L))
                    }
                }
                output.flush()
                received
            }
        }
        synchronized(this) { check(!closed); if (!started) { started = true; socket.connect() } }
        ready.get(15, TimeUnit.SECONDS)
        val first = requestSingleChunk(target.location, offset = 0, version = null, chunkSize = SessionFileProtocol.MAX_CHUNK_BYTES, download = true, timeoutSeconds = 30L)
        val size = first.size
        require(size in 0..SessionFileProtocol.MAX_DOWNLOAD_BYTES.toLong() && first.offset == 0L)
        output.write(first.data)
        var received = first.data.size.toLong()
        onProgress(received, size)
        if (first.eof) {
            require(received == size)
            output.flush()
            return received
        }
        require(first.data.isNotEmpty()) { "Empty file chunk" }
        val step = first.data.size.coerceIn(SessionFileProtocol.DEFAULT_CHUNK_BYTES, SessionFileProtocol.MAX_CHUNK_BYTES)
        streamPipelinedChunks(
            location = target.location,
            startOffset = received,
            totalSize = size,
            version = first.version,
            step = step,
            download = true,
            timeoutSeconds = 30L,
        ) { chunk ->
            output.write(chunk)
            received += chunk.size
            onProgress(received, size)
        }
        require(received == size)
        output.flush()
        return received
    }

    private data class DecodedChunk(
        val size: Long,
        val offset: Long,
        val version: String,
        val data: ByteArray,
        val eof: Boolean,
    )

    private fun launchChunkRequest(
        location: String,
        offset: Long,
        version: String?,
        chunkSize: Int,
        download: Boolean,
    ): Pair<String, CompletableFuture<ControlMessage>> {
        val id = UUID.randomUUID().toString()
        val future = CompletableFuture<ControlMessage>()
        pending[id] = future
        val fields = mutableListOf<Pair<String, Any>>(
            "t" to SessionFileProtocol.READ,
            "requestId" to id,
            "sessionId" to sessionId,
            "path" to location,
            "offset" to offset,
            "chunkSize" to chunkSize,
            "acceptEncoding" to SessionFileProtocol.ENCODING_GZIP,
        )
        if (download) fields.add("download" to true)
        version?.let { fields.add("version" to it) }
        if (!socket.sendControl(*fields.toTypedArray())) {
            pending.remove(id)
            error("Failed to send file chunk request")
        }
        return id to future
    }

    private fun decodeChunkMessage(message: ControlMessage, maxTotalBytes: Long): DecodedChunk {
        message.string("error")?.let { error(it) }
        val size = (message.fields["size"] as? Number)?.toLong() ?: error("Missing file size")
        val offset = (message.fields["offset"] as? Number)?.toLong() ?: -1L
        val currentVersion = message.string("version") ?: error("Missing file version")
        require(size in 0..maxTotalBytes && offset in 0..size)
        val wireData = message.bytes("data") ?: error("Missing file data")
        val encoding = message.string("encoding")
        val data = when (encoding) {
            null -> wireData
            SessionFileProtocol.ENCODING_GZIP -> {
                val expectedRaw = (message.fields["rawLength"] as? Number)?.toInt()
                gunzipBounded(wireData, expectedRaw, SessionFileProtocol.MAX_CHUNK_BYTES)
            }
            else -> error("Unsupported chunk encoding: $encoding")
        }
        require(data.size <= SessionFileProtocol.MAX_CHUNK_BYTES && offset + data.size <= size)
        val eof = message.boolean("eof") == true
        require(eof == (offset + data.size == size))
        return DecodedChunk(size = size, offset = offset, version = currentVersion, data = data, eof = eof)
    }

    private fun gunzipBounded(compressed: ByteArray, expectedLength: Int?, maxBytes: Int): ByteArray {
        val limit = expectedLength?.also { require(it in 0..maxBytes) } ?: maxBytes
        val out = ByteArrayOutputStream(limit.coerceAtMost(maxBytes))
        GZIPInputStream(ByteArrayInputStream(compressed)).use { gzip ->
            val buf = ByteArray(16 * 1024)
            var total = 0
            while (true) {
                val n = gzip.read(buf)
                if (n < 0) break
                total += n
                require(total <= maxBytes) { "Decompressed chunk exceeds limit" }
                out.write(buf, 0, n)
            }
        }
        val decoded = out.toByteArray()
        if (expectedLength != null) require(decoded.size == expectedLength) { "Decompressed length mismatch" }
        return decoded
    }

    private fun requestSingleChunk(
        location: String,
        offset: Long,
        version: String?,
        chunkSize: Int,
        download: Boolean,
        timeoutSeconds: Long = 20L,
    ): DecodedChunk {
        check(!closed) { if (download) "Download cancelled" else "Preview closed" }
        val (id, future) = launchChunkRequest(location, offset, version, chunkSize, download)
        val message = try {
            future.get(timeoutSeconds, TimeUnit.SECONDS)
        } finally {
            pending.remove(id)
        }
        val maxBytes = if (download) SessionFileProtocol.MAX_DOWNLOAD_BYTES.toLong() else SessionFileProtocol.MAX_FILE_BYTES.toLong()
        return decodeChunkMessage(message, maxBytes)
    }

    private fun streamPipelinedChunks(
        location: String,
        startOffset: Long,
        totalSize: Long,
        version: String,
        step: Int,
        download: Boolean,
        timeoutSeconds: Long,
        onChunk: (ByteArray) -> Unit,
    ) {
        val maxInFlight = 4
        val maxBytes = if (download) SessionFileProtocol.MAX_DOWNLOAD_BYTES.toLong() else SessionFileProtocol.MAX_FILE_BYTES.toLong()
        val queue = ArrayDeque<Triple<Long, String, CompletableFuture<ControlMessage>>>()
        var nextOffset = startOffset
        try {
            while (queue.size < maxInFlight && nextOffset < totalSize) {
                check(!closed) { if (download) "Download cancelled" else "Preview closed" }
                val (id, future) = launchChunkRequest(location, nextOffset, version, step, download)
                queue.addLast(Triple(nextOffset, id, future))
                nextOffset += step
            }
            var expectedOffset = startOffset
            while (queue.isNotEmpty()) {
                val (reqOffset, id, future) = queue.removeFirst()
                val message = try {
                    future.get(timeoutSeconds, TimeUnit.SECONDS)
                } finally {
                    pending.remove(id)
                }
                val chunk = decodeChunkMessage(message, maxBytes)
                require(chunk.offset == expectedOffset && chunk.offset == reqOffset) { "File chunk offset mismatch" }
                require(chunk.size == totalSize && chunk.version == version) { "File changed; reopen it" }
                require(chunk.data.isNotEmpty() || chunk.eof) { "Empty file chunk" }
                onChunk(chunk.data)
                expectedOffset += chunk.data.size
                while (queue.size < maxInFlight && nextOffset < totalSize) {
                    check(!closed) { if (download) "Download cancelled" else "Preview closed" }
                    val (nextId, nextFuture) = launchChunkRequest(location, nextOffset, version, step, download)
                    queue.addLast(Triple(nextOffset, nextId, nextFuture))
                    nextOffset += step
                }
            }
        } finally {
            while (queue.isNotEmpty()) {
                val (_, id, future) = queue.removeFirst()
                pending.remove(id)
                future.cancel(true)
            }
        }
    }

    override fun onReady(client: TermbridgeClient) { ready.complete(Unit) }
    override fun onControl(message: ControlMessage) {
        if (message.type == SessionFileProtocol.RESULT && message.string("sessionId") == sessionId) {
            message.string("requestId")?.let { pending[it]?.complete(message) }
        }
    }
    override fun onConnectionState(state: ConnectionState) {
        if (state is ConnectionState.Failed || state == ConnectionState.Disconnected) {
            val error = IllegalStateException("Host disconnected; reopen the preview")
            ready.completeExceptionally(error); pending.values.forEach { it.completeExceptionally(error) }
        }
    }
    override fun onPtyOutput(sid: Int, data: ByteArray) = Unit
    @Synchronized override fun close() {
        closed = true; ready.cancel(true); pending.values.forEach { it.cancel(true) }; pending.clear()
        socket.disconnect(); http.dispatcher.cancelAll(); http.connectionPool.evictAll()
    }
}
