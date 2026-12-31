import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// One server-sent event: its name (`message` when the server gave none) and its data.
struct StreamEvent: Sendable, Equatable {
    let name: String
    let data: String
}

/// Reads server-sent events from a body as its chunks arrive, as the WHATWG event-stream
/// format reads them: lines ending in `\n`, `\r\n` or `\r`, a blank line ending an event,
/// and `:` comments (the server's ping) skipped.
struct EventStreamParser {
    /// The longest line held while waiting for its end: a delivery is at most 100 KB
    /// (format 18), so a line much longer than that is a broken stream.
    static let maxLineBytes = 1024 * 1024

    struct LineTooLong: Error, CustomStringConvertible {
        var description: String { "the stream sent a line over 1 MB" }
    }

    private var buffer = Data()
    /// How far into `buffer` has been looked at for a line's end, so each byte is looked
    /// at once however many chunks a long line takes.
    private var scanned = 0
    private var name = ""
    private var data: [String] = []

    /// The events `chunk` completes, in order.
    mutating func feed(_ chunk: Data) throws -> [StreamEvent] {
        buffer.append(chunk)
        var events: [StreamEvent] = []
        var lineStart = buffer.startIndex
        var from = buffer.startIndex + scanned
        // A `\r` at the very end may be half of a `\r\n`: it's looked at again next time.
        var heldBack = false
        while let end = buffer[from...].firstIndex(where: { $0 == 0x0A || $0 == 0x0D }) {
            var next = buffer.index(after: end)
            if buffer[end] == 0x0D {
                if next == buffer.endIndex {
                    heldBack = true
                    break
                }
                if buffer[next] == 0x0A { next = buffer.index(after: next) }
            }
            if let event = take(String(decoding: buffer[lineStart..<end], as: UTF8.self)) {
                events.append(event)
            }
            lineStart = next
            from = next
        }
        // The unfinished line has been looked at up to its end, or to the `\r` held back.
        scanned = buffer.distance(from: lineStart, to: buffer.endIndex) - (heldBack ? 1 : 0)
        if lineStart > buffer.startIndex { buffer.removeSubrange(..<lineStart) }
        if buffer.count > Self.maxLineBytes { throw LineTooLong() }
        return events
    }

    /// One line; the event it ends, if it's a blank line after data.
    private mutating func take(_ line: String) -> StreamEvent? {
        if line.isEmpty {
            defer {
                name = ""
                data = []
            }
            guard !data.isEmpty else { return nil }
            return StreamEvent(name: name.isEmpty ? "message" : name, data: data.joined(separator: "\n"))
        }
        // A comment, such as the server's ping.
        if line.hasPrefix(":") { return nil }
        let field: Substring
        var value: Substring
        if let colon = line.firstIndex(of: ":") {
            field = line[..<colon]
            value = line[line.index(after: colon)...]
            if value.hasPrefix(" ") { value = value.dropFirst() }
        } else {
            field = Substring(line)
            value = ""
        }
        switch field {
        case "event": name = String(value)
        case "data": data.append(String(value))
        default: break
        }
        return nil
    }
}

/// Opens a request whose body is read as it arrives: URLSession in the app, a fake in
/// tests.
protocol StreamTransport: Sendable {
    /// The response's status and headers once they arrive, and its body in chunks after.
    /// Ending the body's iteration, or cancelling the task opening it, cancels the request.
    func open(_ request: URLRequest) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, Error>)
}

/// Streams through URLSession's data delegate, which works back to iOS 13
/// (`URLSession.bytes(for:)` is iOS 15).
final class URLSessionStreamTransport: StreamTransport {
    static let shared = URLSessionStreamTransport()

    private let delegate = StreamDelegate()
    private let session: URLSession

    private init() {
        // Silence between chunks: longer than the in-app stream's own 45 seconds, which is
        // what notices a stream gone quiet. Kirora closes every stream within 70 minutes.
        let configuration = URLSessionConfiguration.kirora(idle: 60, total: 2 * 60 * 60)
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        queue.name = "io.kirora.sdk.stream"
        session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: queue)
    }

    func open(_ request: URLRequest) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, Error>) {
        let (body, continuation) = AsyncThrowingStream<Data, Error>.makeStream(bufferingPolicy: .unbounded)
        let task = session.dataTask(with: request)
        // The reader finished with it, or dropped it: the request goes too.
        continuation.onTermination = { _ in task.cancel() }
        let response = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { head in
                delegate.add(task.taskIdentifier, head: head, body: continuation)
                task.resume()
                if Task.isCancelled { task.cancel() }
            }
        } onCancel: {
            task.cancel()
        }
        return (response, body)
    }
}

/// URLSession's delegate for every stream: hands each task's head, then its chunks, on.
/// It holds only the body's continuation, so a reader dropping the body cancels the task.
private final class StreamDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private struct Open {
        var head: CheckedContinuation<HTTPURLResponse, Error>?
        let body: AsyncThrowingStream<Data, Error>.Continuation
    }

    private let open = Locked<[Int: Open]>([:])

    func add(_ id: Int, head: CheckedContinuation<HTTPURLResponse, Error>, body: AsyncThrowingStream<Data, Error>.Continuation) {
        open.withLock { $0[id] = Open(head: head, body: body) }
    }

    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        let head = open.withLock { open -> CheckedContinuation<HTTPURLResponse, Error>? in
            defer { open[dataTask.taskIdentifier]?.head = nil }
            return open[dataTask.taskIdentifier]?.head
        }
        guard let head else { return completionHandler(.cancel) }
        guard let response = response as? HTTPURLResponse else {
            head.resume(throwing: URLError(.badServerResponse))
            return completionHandler(.cancel)
        }
        head.resume(returning: response)
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        _ = open.withLock { $0[dataTask.taskIdentifier]?.body }?.yield(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let ended = open.withLock({ $0.removeValue(forKey: task.taskIdentifier) }) else { return }
        ended.head?.resume(throwing: error ?? URLError(.badServerResponse))
        if let error {
            ended.body.finish(throwing: error)
        } else {
            ended.body.finish()
        }
    }
}
