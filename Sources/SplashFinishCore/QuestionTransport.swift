import Darwin
import Foundation

/// The command-line side of the question socket.
///
/// It listens on a private Unix socket `<directory>/<id>.sock`, asks the app to
/// connect through `splash-finish://question?id=<id>`, sends one form line, waits
/// for an answer line, confirms the result and closes. Question text and answers
/// travel only over the socket; the deep link carries the random id alone.
public final class QuestionTransport: @unchecked Sendable {
    public enum Outcome: Equatable, Sendable {
        /// A valid answer; the app has been told it was accepted.
        case answered(QuestionResponse)
        /// The person closed the card ("Answer in …" or "Skip"), or the app went away.
        case declined
        /// The socket could not be created, the app could not be opened, or it did not connect.
        case unavailable
        /// No answer before the deadline.
        case timedOut
        /// `cancel()` was called, e.g. the client ended the call.
        case cancelled
    }

    /// `/tmp/sf-<uid>`, the folder the app reads from.
    public static var defaultDirectory: URL { URL(fileURLWithPath: "/tmp/sf-\(getuid())", isDirectory: true) }
    public static let maxBytes = QuestionForm.maxBytes

    public let directory: URL
    public var connectTimeout: TimeInterval
    public var answerTimeout: TimeInterval
    /// Opens the app with the question id. Returns false when the app cannot be reached.
    public var launch: (String) -> Bool
    /// Checked about once a second; returning true ends the wait like `cancel()`.
    public var shouldStop: () -> Bool = { false }

    private let lock = NSLock()
    private var wakeFDs: [Int32] = [-1, -1]
    private var cancelled = false

    public init(directory: URL = QuestionTransport.defaultDirectory, connectTimeout: TimeInterval = 5,
                answerTimeout: TimeInterval = 3590, launch: @escaping (String) -> Bool) {
        self.directory = directory; self.connectTimeout = connectTimeout
        self.answerTimeout = answerTimeout; self.launch = launch
    }

    /// Safe from any thread, including a signal handler queue.
    public func cancel() {
        lock.lock(); cancelled = true; let fd = wakeFDs[1]; lock.unlock()
        if fd >= 0 { var byte: UInt8 = 1; _ = write(fd, &byte, 1) }
    }

    /// Shows the form and blocks until it is answered, declined, timed out or cancelled.
    /// `check` returns nil for an acceptable answer or a message the card shows.
    public func ask(_ form: QuestionForm, check: (QuestionResponse) -> String? = { _ in nil }) -> Outcome {
        guard let formData = try? JSONEncoder().encode(form.validated()), formData.count <= Self.maxBytes else { return .unavailable }
        var pipeFDs: [Int32] = [-1, -1]
        guard pipe(&pipeFDs) == 0 else { return .unavailable }
        lock.lock()
        wakeFDs = pipeFDs
        let alreadyCancelled = cancelled
        lock.unlock()
        defer {
            lock.lock(); wakeFDs = [-1, -1]; lock.unlock()
            close(pipeFDs[0]); close(pipeFDs[1])
        }
        if alreadyCancelled { return .cancelled }
        let start = Date()

        guard let (listener, path) = listen() else { return .unavailable }
        var listenerOpen = true
        func closeListener() {
            if listenerOpen { close(listener); unlink(path); listenerOpen = false }
        }
        defer { closeListener() }
        let id = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
        guard launch(id) else { return .unavailable }

        // Wait for the app to connect.
        var client: Int32 = -1
        while client < 0 {
            let remaining = min(connectTimeout - Date().timeIntervalSince(start), answerTimeout - Date().timeIntervalSince(start))
            guard remaining > 0 else { return .unavailable }
            switch wait(listener, wake: pipeFDs[0], timeout: remaining) {
            case .stop: return .cancelled
            case .timeout: continue
            case .ready:
                let fd = accept(listener, nil, nil)
                guard fd >= 0 else { continue }
                var peer = uid_t(), group = gid_t()
                // Only this user's processes may answer.
                guard getpeereid(fd, &peer, &group) == 0, peer == getuid() else { close(fd); continue }
                client = fd
            }
        }
        // One connection per question; nobody else can connect after this.
        closeListener()
        defer { close(client) }
        var on: Int32 = 1
        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        guard send(client, formData + Data([10])) else { return .declined }

        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 16384)
        while true {
            let remaining = answerTimeout - Date().timeIntervalSince(start)
            guard remaining > 0 else { _ = send(client, Self.line(["type": "closed"])); return .timedOut }
            switch wait(client, wake: pipeFDs[0], timeout: remaining) {
            case .stop: _ = send(client, Self.line(["type": "closed"])); return .cancelled
            case .timeout: continue
            case .ready:
                let count = read(client, &chunk, chunk.count)
                if count < 0 && (errno == EINTR || errno == EAGAIN) { continue }
                guard count > 0 else { return .declined }
                buffer.append(contentsOf: chunk[0..<count])
                guard buffer.count <= Self.maxBytes else { return .declined }
                while let newline = buffer.firstIndex(of: 10) {
                    let line = Data(buffer[buffer.startIndex..<newline])
                    buffer = Data(buffer[buffer.index(after: newline)...])
                    guard let response = try? JSONDecoder().decode(QuestionResponse.self, from: line) else {
                        _ = send(client, Self.line(["type": "result", "ok": false, "message": "Invalid answer."]))
                        continue
                    }
                    if let message = form.problem(with: response) ?? check(response) {
                        _ = send(client, Self.line(["type": "result", "ok": false, "message": message]))
                        continue
                    }
                    _ = send(client, Self.line(["type": "result", "ok": true]))
                    _ = send(client, Self.line(["type": "closed"]))
                    return .answered(response)
                }
            }
        }
    }

    /// Hands a form to the app without waiting for an answer, e.g. Codex questions, which the
    /// app answers itself. True once the app confirms it with `{"type":"received"}`.
    public func deliver(_ form: QuestionForm) -> Bool {
        guard let formData = try? JSONEncoder().encode(form.validated()), formData.count <= Self.maxBytes else { return false }
        var pipeFDs: [Int32] = [-1, -1]
        guard pipe(&pipeFDs) == 0 else { return false }
        lock.lock(); wakeFDs = pipeFDs; let alreadyCancelled = cancelled; lock.unlock()
        defer {
            lock.lock(); wakeFDs = [-1, -1]; lock.unlock()
            close(pipeFDs[0]); close(pipeFDs[1])
        }
        guard !alreadyCancelled, let (listener, path) = listen() else { return false }
        var listenerOpen = true
        func closeListener() { if listenerOpen { close(listener); unlink(path); listenerOpen = false } }
        defer { closeListener() }
        let id = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
        guard launch(id) else { return false }
        let deadline = Date().addingTimeInterval(connectTimeout)
        var client: Int32 = -1
        while client < 0 {
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { return false }
            switch wait(listener, wake: pipeFDs[0], timeout: remaining) {
            case .stop: return false
            case .timeout: continue
            case .ready:
                let fd = accept(listener, nil, nil)
                guard fd >= 0 else { continue }
                var peer = uid_t(), group = gid_t()
                guard getpeereid(fd, &peer, &group) == 0, peer == getuid() else { close(fd); continue }
                client = fd
            }
        }
        closeListener()
        defer { close(client) }
        var on: Int32 = 1
        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        guard send(client, formData + Data([10])) else { return false }
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while true {
            let remaining = deadline.timeIntervalSinceNow + connectTimeout
            guard remaining > 0 else { return false }
            switch wait(client, wake: pipeFDs[0], timeout: remaining) {
            case .stop: return false
            case .timeout: continue
            case .ready:
                let count = read(client, &chunk, chunk.count)
                if count < 0 && (errno == EINTR || errno == EAGAIN) { continue }
                guard count > 0 else { return false }
                buffer.append(contentsOf: chunk[0..<count])
                guard buffer.count <= 4096 else { return false }
                if let newline = buffer.firstIndex(of: 10) {
                    let object = (try? JSONSerialization.jsonObject(with: Data(buffer[buffer.startIndex..<newline]))) as? [String: Any]
                    return object?["type"] as? String == "received"
                }
            }
        }
    }

    private enum Wait { case ready, timeout, stop }
    private func wait(_ fd: Int32, wake: Int32, timeout: TimeInterval) -> Wait {
        lock.lock(); let stop = cancelled; lock.unlock()
        if stop || shouldStop() { return .stop }
        var fds = [pollfd(fd: fd, events: Int16(POLLIN), revents: 0), pollfd(fd: wake, events: Int16(POLLIN), revents: 0)]
        // Wake at least once a second to check `shouldStop`.
        let milliseconds = Int32(max(1, min(timeout, 1) * 1000))
        let result = poll(&fds, 2, milliseconds)
        if fds[1].revents != 0 { return .stop }
        if result > 0 && fds[0].revents != 0 { return .ready }
        lock.lock(); let late = cancelled; lock.unlock()
        return late || shouldStop() ? .stop : .timeout
    }

    private func send(_ fd: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { raw -> Bool in
            guard var pointer = raw.baseAddress else { return true }
            var left = raw.count
            while left > 0 {
                let written = write(fd, pointer, left)
                if written < 0 { if errno == EINTR { continue }; return false }
                left -= written; pointer = pointer.advanced(by: written)
            }
            return true
        }
    }

    private static func line(_ object: [String: Any]) -> Data {
        ((try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data("{}".utf8)) + Data([10])
    }

    /// A private folder owned by this user (mode 0700, not a link) and a fresh socket in it.
    private func listen() -> (Int32, String)? {
        let folder = directory.path
        if mkdir(folder, 0o700) != 0 && errno != EEXIST { return nil }
        var info = stat()
        guard lstat(folder, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              info.st_uid == getuid(), info.st_mode & 0o077 == 0 else { return nil }
        var bytes = [UInt8](repeating: 0, count: 16)
        bytes.withUnsafeMutableBytes { arc4random_buf($0.baseAddress, $0.count) }
        let id = bytes.map { String(format: "%02x", $0) }.joined()
        let path = folder + "/" + id + ".sock"
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard path.utf8.count < capacity else { return nil }
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            buffer.copyBytes(from: path.utf8)
            buffer[path.utf8.count] = 0
        }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0, chmod(path, 0o600) == 0, Darwin.listen(fd, 1) == 0 else {
            close(fd); unlink(path); return nil
        }
        return (fd, path)
    }
}
