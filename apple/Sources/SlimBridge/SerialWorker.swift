//
// The thread that parses the page's messages, so that a flood of large
// messages does not keep the main thread busy (spec §10.2).
//

import Foundation

/// Runs jobs one at a time, in order, on a thread of its own.
///
/// The parser and the release of a parsed value recurse once per nesting
/// level, up to 512 levels (spec §10), and the 512 KB stack of a dispatch
/// queue's thread is too small to rely on for that: the worker makes its own
/// thread. The thread starts with the first job and ends when it has been
/// idle for a while, so a quiet bridge keeps none.
final class SerialWorker: @unchecked Sendable {
    typealias Job = @Sendable () -> Void

    /// The stack size of the thread: that of the main thread on macOS.
    private static let stackSize = 8 << 20
    /// How long the thread waits for another job before it ends.
    private static let idleTime: TimeInterval = 10

    /// Guards the members below, and wakes the thread for a new job.
    private let condition = NSCondition()
    private var jobs: [Job] = []
    private var hasThread = false

    func run(_ job: @escaping Job) {
        condition.lock()
        defer { condition.unlock() }
        jobs.append(job)
        if hasThread {
            condition.signal()
            return
        }
        hasThread = true
        let thread = Thread { self.work() }
        thread.name = "slimbridge-parse"
        thread.stackSize = Self.stackSize
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    private func work() {
        while var batch = nextBatch() {
            // Each job is released as soon as it ran: it holds the text of a
            // message, which must not outlive the count of the backlog.
            while let job = batch.popLast() {
                autoreleasepool { job() }
            }
        }
    }

    /// The waiting jobs, last one first, or `nil` when the thread must end.
    private func nextBatch() -> [Job]? {
        condition.lock()
        defer { condition.unlock() }
        let deadline = Date(timeIntervalSinceNow: Self.idleTime)
        while jobs.isEmpty {
            if !condition.wait(until: deadline), jobs.isEmpty {
                hasThread = false
                return nil
            }
        }
        let batch = Array(jobs.reversed())
        jobs.removeAll()
        return batch
    }
}

/// Where the core parses messages, and how it comes back to the main actor.
/// Both run what they are given one at a time, in order.
struct MessageScheduler: Sendable {
    /// Runs the parsing of a message.
    var parse: @Sendable (@escaping SerialWorker.Job) -> Void
    /// Runs the handling of a parsed message on the main actor.
    var post: @Sendable (@escaping @MainActor @Sendable () -> Void) -> Void

    /// Parses and handles each message in place, on the main actor.
    static let inPlace = MessageScheduler(
        parse: { job in job() },
        post: { action in MainActor.assumeIsolated { action() } })

    /// Parses on a worker thread of its own. The main queue runs its blocks
    /// in the order they were added, which keeps the messages in order.
    static func background() -> MessageScheduler {
        let worker = SerialWorker()
        return MessageScheduler(
            parse: { job in worker.run(job) },
            post: { action in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { action() }
                }
            })
    }
}
