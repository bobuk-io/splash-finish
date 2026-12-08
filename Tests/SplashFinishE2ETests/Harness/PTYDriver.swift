import Darwin
import Foundation

/// Runs a terminal program on a pseudo-terminal made with `forkpty`.
///
/// It answers the terminal queries TUIs wait for — the cursor position request `ESC[6n`, the
/// device attributes request `ESC[c` and the color queries `OSC 10/11 ; ?` — and keeps
/// everything the program printed. `text` is that output without ANSI codes. Input goes to the
/// program's own terminal only; nothing is sent to the system.
final class PTYDriver: @unchecked Sendable {
    let pid: pid_t
    let columns: UInt16
    let rows: UInt16
    private let master: Int32
    private let lock = NSLock()
    private var output = Data()
    private var status: Int32?
    private var reader: Thread?
    private var closed = false

    /// Starts `executable` in its own session and process group (the child's pid).
    init(executable: URL, arguments: [String], environment: [String: String], directory: URL,
         columns: UInt16 = 120, rows: UInt16 = 40) throws {
        self.columns = columns; self.rows = rows
        // Everything the child needs is prepared before fork: after it, only chdir, execve and _exit run.
        let argv = CStrings([executable.path] + arguments)
        let envp = CStrings(environment.map { "\($0.key)=\($0.value)" }.sorted())
        let path = strdup(executable.path), folder = strdup(directory.path)
        defer { free(path); free(folder) }
        var size = winsize(ws_row: rows, ws_col: columns, ws_xpixel: 0, ws_ypixel: 0)
        var fd: Int32 = -1
        let child = forkpty(&fd, nil, nil, &size)
        if child == 0 {
            _ = chdir(folder)
            argv.pointers.withUnsafeBufferPointer { arguments in
                envp.pointers.withUnsafeBufferPointer { variables in
                    _ = execve(path, arguments.baseAddress, variables.baseAddress)
                }
            }
            _exit(127)
        }
        guard child > 0 else { throw E2EError("forkpty failed: \(String(cString: strerror(errno)))") }
        pid = child; master = fd
        let thread = Thread { [weak self] in self?.readLoop() }
        thread.stackSize = 1 << 20
        reader = thread
        thread.start()
    }

    deinit { terminate() }

    // MARK: Output

    /// Everything the program printed so far, unchanged.
    var raw: Data { lock.lock(); defer { lock.unlock() }; return output }
    /// The program's output as text without ANSI codes (see `PTYDriver.plain`).
    var text: String { Self.plain(raw) }

    private func readLoop() {
        var chunk = [UInt8](repeating: 0, count: 16384)
        var pending = Data() // The tail of an escape sequence split across reads.
        while true {
            let count = read(master, &chunk, chunk.count)
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { break }
            let data = Data(chunk[0..<count])
            lock.lock(); output.append(data); lock.unlock()
            pending.append(data)
            answerQueries(in: &pending)
        }
    }

    /// Replies to terminal queries found in `buffer` and keeps a short tail for split sequences.
    private func answerQueries(in buffer: inout Data) {
        let queries: [(Data, String)] = [
            (Data("\u{1b}[6n".utf8), "\u{1b}[1;1R"),
            (Data("\u{1b}[?6n".utf8), "\u{1b}[?1;1R"),
            (Data("\u{1b}[c".utf8), "\u{1b}[?62;22c"),
            (Data("\u{1b}[0c".utf8), "\u{1b}[?62;22c"),
            (Data("\u{1b}]10;?".utf8), "\u{1b}]10;rgb:dddd/dddd/dddd\u{1b}\\"),
            (Data("\u{1b}]11;?".utf8), "\u{1b}]11;rgb:1111/1111/1111\u{1b}\\"),
        ]
        var index = buffer.startIndex
        var answered = buffer.startIndex
        while index < buffer.endIndex {
            if buffer[index] == 0x1b {
                for (query, reply) in queries where buffer[index...].starts(with: query) {
                    send(reply)
                    answered = index + query.count
                    break
                }
            }
            index += 1
        }
        // Keep at most the last 8 bytes not yet answered: enough for any query above.
        let keepFrom = max(answered, buffer.endIndex - 8)
        buffer = keepFrom < buffer.endIndex ? Data(buffer[keepFrom...]) : Data()
    }

    // MARK: Input

    /// Writes `text` to the program's terminal, as typed.
    func send(_ text: String) { send(Data(text.utf8)) }
    func send(_ data: Data) {
        data.withUnsafeBytes { raw in
            guard var pointer = raw.baseAddress else { return }
            var left = raw.count
            while left > 0 {
                let written = write(master, pointer, left)
                if written < 0 { if errno == EINTR || errno == EAGAIN { continue }; return }
                left -= written; pointer = pointer.advanced(by: written)
            }
        }
    }

    // MARK: Waiting

    /// Waits until `text` contains `needle`; returns the text. Does not block the main actor.
    @discardableResult
    func waitFor(_ needle: String, timeout: TimeInterval) async throws -> String {
        let deadline = Date().addingTimeInterval(timeout)
        var exitedAt: Date?
        while true {
            let current = text
            if current.contains(needle) { return current }
            // After the program ends, its last output still has a moment to arrive.
            if exitedAt == nil, exitStatus != nil { exitedAt = Date() }
            let gone = exitedAt.map { Date().timeIntervalSince($0) > 0.5 } ?? false
            if Date() >= deadline || gone {
                let reason = gone ? "the program ended (status \(exitStatus ?? -1))" : "timed out after \(Int(timeout)) s"
                throw E2EError("\(reason) waiting for \"\(needle)\" on the terminal. Screen:\n\(current.suffix(3000))")
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    /// The exit status once the program has ended (128 + signal for a signal).
    var exitStatus: Int32? {
        lock.lock(); defer { lock.unlock() }
        if status == nil {
            var raw: Int32 = 0
            if waitpid(pid, &raw, WNOHANG) == pid {
                let signal = raw & 0x7f
                status = signal == 0 ? (raw >> 8) & 0xff : 128 + signal
            }
        }
        return status
    }

    func exit(within seconds: TimeInterval) async -> Int32? {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if let status = exitStatus { return status }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return exitStatus
    }

    /// Ends the program's process group (SIGTERM, then SIGKILL) and closes the terminal.
    func terminate() {
        lock.lock(); let wasClosed = closed; closed = true; lock.unlock()
        guard !wasClosed else { return }
        if exitStatus == nil {
            killpg(pid, SIGTERM)
            let deadline = Date().addingTimeInterval(2)
            while exitStatus == nil && Date() < deadline { usleep(20_000) }
            if exitStatus == nil { killpg(pid, SIGKILL); kill(pid, SIGKILL) }
            let late = Date().addingTimeInterval(2)
            while exitStatus == nil && Date() < late { usleep(20_000) }
        }
        close(master)
    }

    // MARK: ANSI

    /// `data` as text without escape sequences: CSI, OSC, DCS and two-byte ESC sequences are
    /// removed, cursor moves to the right become spaces and other cursor moves line breaks (so
    /// words drawn apart stay apart), `\r\n` and `\r` become `\n`, and other control characters go.
    static func plain(_ data: Data) -> String {
        let bytes = [UInt8](data)
        var result = [UInt8]()
        result.reserveCapacity(bytes.count)
        var index = 0
        while index < bytes.count {
            let byte = bytes[index]
            if byte == 0x1b, index + 1 < bytes.count {
                let kind = bytes[index + 1]
                if kind == UInt8(ascii: "[") {
                    // CSI: parameters 0x30–0x3F, intermediates 0x20–0x2F, final 0x40–0x7E.
                    var end = index + 2
                    while end < bytes.count, (0x20...0x3f).contains(bytes[end]) { end += 1 }
                    guard end < bytes.count else { break }
                    let final = bytes[end]
                    let parameters = String(decoding: bytes[(index + 2)..<end], as: UTF8.self)
                    switch final {
                    case UInt8(ascii: "C"):
                        let count = min(Int(parameters) ?? 1, 400)
                        result.append(contentsOf: [UInt8](repeating: 0x20, count: max(count, 1)))
                    case UInt8(ascii: "G"): result.append(0x20)
                    case UInt8(ascii: "A"), UInt8(ascii: "B"), UInt8(ascii: "E"), UInt8(ascii: "F"),
                         UInt8(ascii: "H"), UInt8(ascii: "f"), UInt8(ascii: "d"):
                        if result.last != 0x0a { result.append(0x0a) }
                    default: break
                    }
                    index = end + 1
                    continue
                }
                if kind == UInt8(ascii: "]") || kind == UInt8(ascii: "P") || kind == UInt8(ascii: "_") || kind == UInt8(ascii: "^") {
                    // OSC, DCS, APC, PM: up to BEL or ESC \.
                    var end = index + 2
                    while end < bytes.count {
                        if bytes[end] == 0x07 { end += 1; break }
                        if bytes[end] == 0x1b, end + 1 < bytes.count, bytes[end + 1] == UInt8(ascii: "\\") { end += 2; break }
                        end += 1
                    }
                    index = end
                    continue
                }
                // ESC ( B and other charset selections take one more byte.
                if [UInt8(ascii: "("), UInt8(ascii: ")"), UInt8(ascii: "*"), UInt8(ascii: "+")].contains(kind) {
                    index += 3; continue
                }
                index += 2
                continue
            }
            switch byte {
            case 0x0d:
                if index + 1 < bytes.count, bytes[index + 1] == 0x0a { index += 1 }
                result.append(0x0a)
            case 0x0a, 0x09: result.append(byte)
            case 0x00..<0x20, 0x7f: break
            default: result.append(byte)
            }
            index += 1
        }
        return String(decoding: result, as: UTF8.self)
    }
}
