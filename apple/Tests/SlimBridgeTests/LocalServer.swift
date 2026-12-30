#if os(macOS)
import Darwin
import Foundation
import os

/// A minimal HTTP/1.1 server for the integration tests that need a real
/// response with headers: the redirect tests (issue #319) need a 302 that the
/// web view follows, which `WKURLSchemeHandler` cannot provide (it does not
/// follow redirects from a custom scheme: the navigation fails with "Frame
/// load interrupted" instead of committing the target). It runs on a
/// background thread and serves the pages given at construction as
/// `text/html`; an unknown path gets a 404. Every response closes the
/// connection, and the server reads each request in a single `recv`: enough
/// for the test pages' small requests.
final class LocalServer: @unchecked Sendable {
    /// A page the server serves: its status, its body, and the URL a redirect
    /// status points to.
    struct Page: Sendable {
        var status: Int
        var body: String
        var location: String?

        init(status: Int = 200, body: String = "", location: String? = nil) {
            self.status = status
            self.body = body
            self.location = location
        }
    }

    /// The server's origin, as the bridge reports it: `http://127.0.0.1:port`.
    let origin: String

    private let pages: [String: Page]
    private let listenFD: Int32
    private var thread: Thread? = nil
    private let stopping = OSAllocatedUnfairLock<Bool>(initialState: false)
    private let finished = DispatchSemaphore(value: 0)

    init(pages: [String: Page]) {
        self.pages = pages
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        precondition(fd >= 0, "LocalServer: socket failed")
        var reuse: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        var loopback = in_addr()
        _ = withUnsafeMutablePointer(to: &loopback) { inet_pton(AF_INET, "127.0.0.1", $0) }
        address.sin_addr = loopback
        address.sin_port = 0
        let bound = withUnsafePointer(to: &address) { pointer -> Bool in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
        precondition(bound, "LocalServer: bind failed")
        var name = sockaddr_in()
        var nameLength = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &name) { pointer -> Bool in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &nameLength) == 0
            }
        }
        precondition(named, "LocalServer: getsockname failed")
        precondition(listen(fd, 16) == 0, "LocalServer: listen failed")
        self.listenFD = fd
        self.origin = "http://127.0.0.1:\(Int(UInt16(bigEndian: name.sin_port)))"
        // The serving thread captures these values, not `self`, so the server
        // can be deallocated (and `stop` called from its `deinit`) while the
        // thread runs.
        let stoppingLock = stopping
        let finishedSemaphore = finished
        let serving = Thread {
            LocalServer.serve(listenFD: fd, pages: pages, stopping: stoppingLock, finished: finishedSemaphore)
        }
        thread = serving
        serving.start()
    }

    deinit {
        stop()
    }

    /// Stops the server: the serving thread notices within one poll interval
    /// and exits, then the listener is closed. Idempotent.
    func stop() {
        let already = stopping.withLock { value -> Bool in
            if value { return true }
            value = true
            return false
        }
        if already { return }
        _ = finished.wait(timeout: .now() + 5)
        close(listenFD)
    }

    /// The serving loop. It does not capture `self`, so the server can be
    /// deallocated (and `stop` called from its `deinit`) while this runs.
    private static func serve(
        listenFD: Int32,
        pages: [String: Page],
        stopping: OSAllocatedUnfairLock<Bool>,
        finished: DispatchSemaphore
    ) {
        while !stopping.withLock({ $0 }) {
            var watch = pollfd(fd: listenFD, events: Int16(POLLIN), revents: 0)
            let ready = poll(&watch, 1, 200)
            if ready < 0 {
                // The listener went away or the call was interrupted: end.
                break
            }
            if ready == 0 {
                // A poll timeout: recheck the stopping flag.
                continue
            }
            let client = accept(listenFD, nil, nil)
            if client >= 0 {
                serve(client: client, pages: pages)
                close(client)
            }
        }
        finished.signal()
    }

    private static func serve(client: Int32, pages: [String: Page]) {
        // A client that connects but never sends must not block the loop.
        var receiveTimeout = timeval(tv_sec: 2, tv_usec: 0)
        _ = setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &receiveTimeout, socklen_t(MemoryLayout<timeval>.size))
        // A client that cancels while the response is being sent must not end
        // the process with SIGPIPE: the option turns the write into an EPIPE
        // the send loop handles.
        var noSIGPIPE: Int32 = 1
        _ = setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSIGPIPE, socklen_t(MemoryLayout<Int32>.size))
        var buffer = [UInt8](repeating: 0, count: 8192)
        let received = recv(client, &buffer, buffer.count, 0)
        guard received > 0 else { return }
        let request = String(decoding: buffer[0..<received], as: UTF8.self)
        guard let firstLine = request.split(separator: "\r\n", maxSplits: 1).first else { return }
        let parts = firstLine.split(separator: " ")
        guard parts.count >= 2 else { return }
        respond(client: client, toPath: String(parts[1]), pages: pages)
    }

    private static func respond(client: Int32, toPath path: String, pages: [String: Page]) {
        var head = ""
        var body = ""
        if let page = pages[path] {
            body = page.body
            var statusText = "\(page.status) Status"
            if page.status == 200 {
                statusText = "200 OK"
            } else if page.status == 302 {
                statusText = "302 Found"
            }
            head = "HTTP/1.1 \(statusText)\r\n"
            if let location = page.location {
                head += "Location: \(location)\r\n"
            }
            if page.status == 200 {
                head += "Content-Type: text/html; charset=utf-8\r\n"
            }
        } else {
            head = "HTTP/1.1 404 Not Found\r\n"
        }
        head += "Content-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n"
        let message = Array((head + body).utf8)
        message.withUnsafeBufferPointer { buffer in
            var sent = 0
            while sent < buffer.count {
                let written = send(client, buffer.baseAddress! + sent, buffer.count - sent, 0)
                if written <= 0 { return }
                sent += written
            }
        }
    }
}
#endif