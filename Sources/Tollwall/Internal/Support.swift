import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// MARK: - Logging

/// Leveled logging through a sink, so tests can silence or capture it.
struct Log: Sendable {
    let level: TollwallLogLevel
    let sink: @Sendable (TollwallLogLevel, String) -> Void

    func error(_ message: @autoclosure () -> String) { write(.error, message) }
    func warn(_ message: @autoclosure () -> String) { write(.warn, message) }
    func info(_ message: @autoclosure () -> String) { write(.info, message) }
    func debug(_ message: @autoclosure () -> String) { write(.debug, message) }

    private func write(_ at: TollwallLogLevel, _ message: () -> String) {
        guard level != .none, at <= level else { return }
        sink(at, message())
    }

    static let none = Log(level: .none) { _, _ in }

    static func console(_ level: TollwallLogLevel) -> Log {
        Log(level: level) { at, message in
            let tag: String
            switch at {
            case .error: tag = "error"
            case .warn: tag = "warning"
            case .info: tag = "info"
            default: tag = "debug"
            }
            print("[Tollwall] \(tag): \(message)")
        }
    }

    /// `tw_pk_test_…jvs` style: the prefix and the last 4 characters only.
    static func redactKey(_ key: String) -> String {
        var prefix = ""
        let parts = key.split(separator: "_", omittingEmptySubsequences: false)
        if parts.count >= 4, parts[0] == "tw", parts[1].count == 2 {
            prefix = "tw_\(parts[1])_\(parts[2])_"
        }
        return prefix + "…" + String(key.suffix(4))
    }
}

// MARK: - Locks

extension NSLock {
    @discardableResult
    func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock()
        defer { unlock() }
        return try body()
    }
}

/// Serializes async sections (a Kotlin `Mutex`): waiters run one at a time, in arrival order.
final class AsyncMutex: @unchecked Sendable {
    private let lock = NSLock()
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func acquire() async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            lock.lock()
            if !busy {
                busy = true
                lock.unlock()
                c.resume()
            } else {
                waiters.append(c)
                lock.unlock()
            }
        }
    }

    func release() {
        lock.lock()
        if waiters.isEmpty {
            busy = false
            lock.unlock()
        } else {
            let next = waiters.removeFirst()
            lock.unlock()
            next.resume()
        }
    }

    func run<T>(_ body: () async throws -> T) async rethrows -> T {
        await acquire()
        defer { release() }
        return try await body()
    }
}

/// A value that becomes available once (a Kotlin `CompletableDeferred<Unit>`).
final class Latch: @unchecked Sendable {
    private let lock = NSLock()
    private var open = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func signal() {
        let waiting: [CheckedContinuation<Void, Never>] = lock.locked {
            open = true
            defer { waiters = [] }
            return waiters
        }
        waiting.forEach { $0.resume() }
    }

    func wait() async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            let resumeNow: Bool = lock.locked {
                if open { return true }
                waiters.append(c)
                return false
            }
            if resumeNow { c.resume() }
        }
    }
}

/// Resumes a continuation at most once, whoever comes first.
final class Once<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Never>?

    init(_ continuation: CheckedContinuation<T, Never>) { self.continuation = continuation }

    func resume(_ value: T) {
        let c: CheckedContinuation<T, Never>? = lock.locked {
            defer { continuation = nil }
            return continuation
        }
        c?.resume(returning: value)
    }
}

// MARK: - Storage

/// Small named text blobs. Implementations are thread-safe; calls may block on disk.
protocol KeyValueStore: AnyObject, Sendable {
    func read(_ name: String) -> String?
    func write(_ name: String, _ value: String)
    func remove(_ name: String)
}

final class MemoryStore: KeyValueStore, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: String] = [:]
    func read(_ name: String) -> String? { lock.locked { values[name] } }
    func write(_ name: String, _ value: String) { lock.locked { values[name] = value } }
    func remove(_ name: String) { lock.locked { _ = values.removeValue(forKey: name) } }
}

/// One file per name in a directory created on first use. Writes are atomic.
final class FileStore: KeyValueStore, @unchecked Sendable {
    private let lock = NSLock()
    private let directory: URL
    private var created = false

    init(directory: URL) { self.directory = directory }

    private func ensureDirectory() {
        guard !created else { return }
        created = true
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        #if canImport(Darwin)
        // A cache: never back it up (it is rebuilt from the server).
        var url = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
        #endif
    }

    func read(_ name: String) -> String? {
        lock.locked {
            ensureDirectory()
            return try? String(contentsOf: directory.appendingPathComponent(name), encoding: .utf8)
        }
    }

    func write(_ name: String, _ value: String) {
        lock.locked {
            ensureDirectory()
            // A failed cache write only costs a later refetch.
            try? Data(value.utf8).write(to: directory.appendingPathComponent(name), options: .atomic)
        }
    }

    func remove(_ name: String) {
        lock.locked {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
    }
}

// MARK: - HTTP

struct HTTPRequest: Sendable {
    let method: String
    let url: String
    var headers: [String: String] = [:]
    var body: String?
}

/// `headers` has lowercase names.
struct HTTPResponse: Sendable {
    let status: Int
    var headers: [String: String] = [:]
    var body: String = ""
}

/// The server could not be reached (or the answer could not be read).
struct NetworkError: Error {
    let reason: String
}

/// The one seam for the network. Throws ``NetworkError`` when the server is unreachable.
protocol HTTPTransport: Sendable {
    func execute(_ request: HTTPRequest) async throws -> HTTPResponse
}

/// `URLSession` without a cache (the SDK revalidates the configuration with its own ETag) and
/// without following redirects.
final class URLSessionTransport: NSObject, HTTPTransport, URLSessionTaskDelegate, @unchecked Sendable {
    private static let maxBodyBytes = 1024 * 1024
    private lazy var session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 30
        return URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    }()

    func execute(_ request: HTTPRequest) async throws -> HTTPResponse {
        guard let url = URL(string: request.url) else { throw NetworkError(reason: "bad URL") }
        var r = URLRequest(url: url)
        r.httpMethod = request.method
        for (name, value) in request.headers { r.setValue(value, forHTTPHeaderField: name) }
        if let body = request.body { r.httpBody = Data(body.utf8) }
        return try await withCheckedThrowingContinuation { continuation in
            let task = session.dataTask(with: r) { data, response, error in
                if let error {
                    continuation.resume(throwing: NetworkError(reason: String(describing: type(of: error))))
                    return
                }
                guard let http = response as? HTTPURLResponse else {
                    continuation.resume(throwing: NetworkError(reason: "no HTTP response"))
                    return
                }
                let bytes = data ?? Data()
                if bytes.count > URLSessionTransport.maxBodyBytes {
                    continuation.resume(throwing: NetworkError(reason: "response too large"))
                    return
                }
                var headers: [String: String] = [:]
                for (name, value) in http.allHeaderFields {
                    if let name = name as? String { headers[name.lowercased()] = "\(value)" }
                }
                continuation.resume(returning: HTTPResponse(status: http.statusCode, headers: headers, body: String(decoding: bytes, as: UTF8.self)))
            }
            task.resume()
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil) // the API never redirects; do not follow anything
    }
}
