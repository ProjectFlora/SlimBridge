//
// A minimal HTTP server for the instrumented tests that need a real response
// with headers: the redirect tests (issue #319) need a 302 the web view
// follows, which `shouldInterceptRequest` cannot provide (a redirect response
// returned from interception is not followed). It runs on a background thread
// and serves the pages given at construction as `text/html`; an unknown path
// gets a 404. Every response closes the connection.
//

package net.projectflora.slimbridge

import java.io.BufferedReader
import java.io.InputStreamReader
import java.net.InetAddress
import java.net.ServerSocket
import java.net.Socket

/**
 * A minimal HTTP/1.1 server for the instrumented tests, see the file comment.
 * Two servers on different ports are two origins.
 */
internal class LocalServer(private val pages: Map<String, Page>) : AutoCloseable {
    /** A page the server serves: its status, its body, and the URL a redirect status points to. */
    internal class Page(val status: Int = 200, val body: String = "", val location: String? = null)

    /** The server's origin, as the bridge reports it: `http://127.0.0.1:port`. */
    val origin: String

    private val server: ServerSocket
    private val thread: Thread

    init {
        server = ServerSocket(0, 16, InetAddress.getByName("127.0.0.1"))
        origin = "http://127.0.0.1:${server.localPort}"
        thread = Thread({ serve() }, "slimbridge-test-server")
        thread.isDaemon = true
        thread.start()
    }

    private fun serve() {
        while (!server.isClosed) {
            val socket = try {
                server.accept()
            } catch (e: Exception) {
                // The server was closed: the run ends.
                return
            }
            try {
                socket.use { respond(it) }
            } catch (e: Exception) {
                // A failed response ends that request; the test fails on its
                // own assertion.
            }
        }
    }

    private fun respond(socket: Socket) {
        // A client that connects but never sends must not block the loop.
        socket.soTimeout = 2000
        val reader = BufferedReader(InputStreamReader(socket.getInputStream()))
        val requestLine = reader.readLine() ?: return
        val path = requestLine.split(" ").getOrNull(1) ?: return
        // Drain the headers so the client sees a clean close.
        while (true) {
            val line = reader.readLine() ?: break
            if (line.isEmpty()) break
        }
        val page = pages[path]
        val statusLine: String
        val body: String
        if (page != null) {
            body = page.body
            statusLine = when (page.status) {
                200 -> "HTTP/1.1 200 OK"
                302 -> "HTTP/1.1 302 Found"
                else -> "HTTP/1.1 ${page.status} Status"
            }
        } else {
            body = ""
            statusLine = "HTTP/1.1 404 Not Found"
        }
        val bodyBytes = body.toByteArray()
        val header = buildString {
            append(statusLine).append("\r\n")
            if (page?.location != null) {
                append("Location: ").append(page.location).append("\r\n")
            }
            if (page != null && page.status == 200) {
                append("Content-Type: text/html; charset=utf-8\r\n")
            }
            append("Content-Length: ").append(bodyBytes.size).append("\r\n")
            append("Connection: close\r\n\r\n")
        }
        val out = socket.getOutputStream()
        out.write(header.toByteArray())
        out.write(bodyBytes)
        out.flush()
    }

    override fun close() {
        server.close()
        thread.join(5000)
    }
}