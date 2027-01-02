import Darwin
import Foundation

/// What the hook relay forwards to the app: its raw stdin plus the context only
/// the hook process can see. The app answers with the exact bytes the relay
/// prints to the provider, on the same connection.
public struct HookRequest: Codable, Sendable {
    public var provider: String?
    public var event: String?
    /// Installed with `--answer`: the app may hold the connection until the user answers.
    public var answer: Bool
    public var parentPID: Int32
    public var environment: [String: String]
    public var payload: Data

    public init(
        provider: String?,
        event: String?,
        answer: Bool,
        parentPID: Int32,
        environment: [String: String],
        payload: Data
    ) {
        self.provider = provider
        self.event = event
        self.answer = answer
        self.parentPID = parentPID
        self.environment = environment.filter { Self.environmentKeys.contains($0.key) }
        self.payload = payload
    }

    /// Terminal and host hints used to return the user to the agent.
    public static let environmentKeys: Set<String> = [
        "TERM_PROGRAM", "TERM_SESSION_ID", "ITERM_SESSION_ID", "WEZTERM_PANE", "KITTY_WINDOW_ID", "KITTY_LISTEN_ON",
        "TMUX", "TMUX_PANE", "AGENTS_NOTCH_APPLICATION_URL", "TTY", "__CFBundleIdentifier",
        "AGENTS_NOTCH_BUNDLE_IDENTIFIER", "GROK_HOOK_EVENT",
    ]

    public static let maximumPayloadBytes = 1_048_576
    /// Answer-mode relays give up 10 s before the provider's 120 s hook budget.
    public static let answerTimeoutSeconds = 110

    /// Settings checks the round trip with an acknowledgement distinct from every offline fallback.
    public static let probeEvent = "AgentNotchRelayTest"
    public static let probeResponse = Data("{\"agentNotch\":\"ok\"}\n".utf8)

    /// Stdout for a hook the app did not answer. Claude and Grok Build desktop use silence. Antigravity
    /// Stop needs an explicit decision, everyone else accepts an empty object.
    public static func passiveResponse(provider: String?, event: String?) -> Data {
        switch (provider, event?.lowercased()) {
        case ("claude-code", _), ("cursor", _): Data()
        case ("antigravity", "stop"): Data("{\"decision\":\"stop\"}\n".utf8)
        default: Data("{}\n".utf8)
        }
    }
}

public enum HookSocket {
    public static var defaultURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".agentnotch/agent.sock")
    }

    public enum Failure: LocalizedError {
        case pathTooLong
        case alreadyInUse
        case system(String, Int32)

        public var errorDescription: String? {
            switch self {
            case .pathTooLong: "The Unix socket path is too long."
            case .alreadyInUse: "Another Agent Notch instance is already listening."
            case let .system(call, code): "\(call) failed: \(String(cString: strerror(code)))"
            }
        }
    }

    /// Sends `request` using compact v2 binary framing and returns everything the app writes
    /// back before closing, or nil when it is unreachable or silent past `timeout`.
    /// The connection stays open both ways, so closing it tells the app the relay left.
    public static func send(_ request: HookRequest, to url: URL = defaultURL, timeout: Int) -> Data? {
        guard let frame = encodeRequest(request), let fd = try? connect(to: url) else { return nil }
        defer { close(fd) }
        setTimeout(fd, SO_RCVTIMEO, seconds: timeout)
        guard writeAll(frame, to: fd) else { return nil }
        return read(from: fd, limit: maximumResponseBytes)
    }

    /// Leading magic byte for v2 binary framing:
    /// `[0x02][4B BE headerLen][4B BE payloadLen][header JSON][raw payload]`.
    public static let v2Magic: UInt8 = 0x02
    public static let maximumHeaderBytes = 65_536

    /// Terminates legacy NDJSON request lines. JSONEncoder escapes newlines inside strings.
    public static let newline = UInt8(ascii: "\n")

    private struct FrameHeader: Codable, Sendable {
        var provider: String?
        var event: String?
        var answer: Bool
        var parentPID: Int32
        var environment: [String: String]

        init(provider: String?, event: String?, answer: Bool, parentPID: Int32, environment: [String: String]) {
            self.provider = provider
            self.event = event
            self.answer = answer
            self.parentPID = parentPID
            self.environment = environment
        }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            provider = try values.decodeIfPresent(String.self, forKey: .provider)
            event = try values.decodeIfPresent(String.self, forKey: .event)
            answer = try values.decodeIfPresent(Bool.self, forKey: .answer) ?? false
            parentPID = try values.decodeIfPresent(Int32.self, forKey: .parentPID) ?? 0
            environment = try values.decodeIfPresent([String: String].self, forKey: .environment) ?? [:]
        }
    }

    /// Encodes `request` into a v2 binary frame (no base64 payload encoding).
    public static func encodeRequest(_ request: HookRequest) -> Data? {
        guard request.payload.count <= HookRequest.maximumPayloadBytes else { return nil }
        let header = FrameHeader(
            provider: request.provider,
            event: request.event,
            answer: request.answer,
            parentPID: request.parentPID,
            environment: request.environment
        )
        guard let headerData = try? JSONEncoder().encode(header), headerData.count <= maximumHeaderBytes else { return nil }
        var frame = Data(capacity: 9 + headerData.count + request.payload.count)
        frame.append(v2Magic)
        appendBigEndian(UInt32(headerData.count), to: &frame)
        appendBigEndian(UInt32(request.payload.count), to: &frame)
        frame.append(headerData)
        frame.append(request.payload)
        return frame
    }

    /// Reads either a v2 binary frame (leading `0x02`) or a legacy NDJSON request line.
    public static func readRequest(from fd: Int32) -> HookRequest? {
        var first: UInt8 = 0
        guard readExact(into: &first, count: 1, from: fd) else { return nil }
        if first == v2Magic {
            var lengths = [UInt8](repeating: 0, count: 8)
            guard lengths.withUnsafeMutableBytes({ buf in
                guard let base = buf.baseAddress else { return false }
                return readExact(into: base, count: 8, from: fd)
            }) else { return nil }
            let headerLength = Int(readBigEndianUInt32(lengths, offset: 0))
            let payloadLength = Int(readBigEndianUInt32(lengths, offset: 4))
            guard headerLength > 0, headerLength <= maximumHeaderBytes,
                  payloadLength <= HookRequest.maximumPayloadBytes,
                  let headerData = readExactData(count: headerLength, from: fd),
                  let payloadData = readExactData(count: payloadLength, from: fd),
                  let header = try? JSONDecoder().decode(FrameHeader.self, from: headerData)
            else { return nil }
            return HookRequest(
                provider: header.provider,
                event: header.event,
                answer: header.answer,
                parentPID: header.parentPID,
                environment: header.environment,
                payload: payloadData
            )
        }
        guard first != newline else { return nil }
        guard let body = read(from: fd, limit: HookRequest.maximumPayloadBytes * 2, through: newline, prefix: Data([first])),
              let request = try? JSONDecoder().decode(HookRequest.self, from: body)
        else { return nil }
        return request
    }

    public static func connect(to url: URL) throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw Failure.system("socket", errno) }
        setNoSigPipe(fd)
        setTimeout(fd, SO_SNDTIMEO, seconds: 1)
        do {
            guard try withAddress(url.path, { Darwin.connect(fd, $0, $1) }) == 0 else { throw Failure.system("connect", errno) }
            return fd
        } catch {
            close(fd)
            throw error
        }
    }

    /// The listener owns the sidecar lock until its dispatch source finishes canceling.
    public final class Listener: Sendable {
        public let descriptor: Int32
        private let lock: Int32
        private let url: URL
        private let inode: ino_t

        fileprivate init(descriptor: Int32, lock: Int32, url: URL, inode: ino_t) {
            self.descriptor = descriptor
            self.lock = lock
            self.url = url
            self.inode = inode
        }

        deinit {
            var info = stat()
            if lstat(url.path, &info) == 0, info.st_ino == inode { unlink(url.path) }
            close(descriptor)
            close(lock)
        }
    }

    /// Binds under an exclusive lock. Probing also respects older listeners without the lock.
    public static func listen(at url: URL) throws -> Listener {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if url == defaultURL { try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path) }
        let lock = open(url.path + ".lock", O_CREAT | O_RDWR | O_EXLOCK | O_NONBLOCK | O_CLOEXEC, 0o600)
        guard lock >= 0 else { throw errno == EWOULDBLOCK ? Failure.alreadyInUse : Failure.system("lock", errno) }
        do {
            do {
                close(try connect(to: url))
                throw Failure.alreadyInUse
            } catch Failure.system("connect", ENOENT) {
                // No existing socket.
            } catch Failure.system("connect", ECONNREFUSED) {
                var old = stat()
                guard lstat(url.path, &old) == 0, old.st_mode & S_IFMT == S_IFSOCK else { throw Failure.alreadyInUse }
                guard unlink(url.path) == 0 else { throw Failure.system("unlink", errno) }
            }
            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { throw Failure.system("socket", errno) }
            do {
                guard try withAddress(url.path, { bind(fd, $0, $1) }) == 0 else { throw Failure.system("bind", errno) }
                var info = stat()
                guard lstat(url.path, &info) == 0, chmod(url.path, 0o600) == 0, Darwin.listen(fd, SOMAXCONN) == 0 else {
                    throw Failure.system("listen", errno)
                }
                return Listener(descriptor: fd, lock: lock, url: url, inode: info.st_ino)
            } catch {
                close(fd)
                throw error
            }
        } catch {
            close(lock)
            throw error
        }
    }

    /// Reads until EOF, or until the data ends with `delimiter` when one is given.
    /// Nil on error, timeout, a missing delimiter, or past `limit` bytes.
    public static func read(from fd: Int32, limit: Int, through delimiter: UInt8? = nil, prefix: Data = Data()) -> Data? {
        guard prefix.count <= limit else { return nil }
        var data = prefix
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count < 0, errno == EINTR { continue }
            if count == 0 { return delimiter == nil ? data : nil }
            guard count > 0, data.count + count <= limit else { return nil }
            data.append(buffer, count: count)
            if let delimiter, data.last == delimiter { return data }
        }
    }

    @discardableResult
    public static func writeAll(_ data: Data, to fd: Int32) -> Bool {
        data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                guard let base = bytes.baseAddress else { return false }
                let written = write(fd, base + offset, bytes.count - offset)
                if written < 0, errno == EINTR { continue }
                guard written > 0 else { return false }
                offset += written
            }
            return true
        }
    }

    private static func readExact(into buffer: UnsafeMutableRawPointer, count: Int, from fd: Int32) -> Bool {
        var offset = 0
        while offset < count {
            let n = Darwin.read(fd, buffer + offset, count - offset)
            if n < 0, errno == EINTR { continue }
            guard n > 0 else { return false }
            offset += n
        }
        return true
    }

    private static func readExactData(count: Int, from fd: Int32) -> Data? {
        guard count > 0 else { return Data() }
        var data = Data(count: count)
        let ok = data.withUnsafeMutableBytes { buf -> Bool in
            guard let base = buf.baseAddress else { return false }
            return readExact(into: base, count: count, from: fd)
        }
        return ok ? data : nil
    }

    private static func appendBigEndian(_ value: UInt32, to data: inout Data) {
        var be = value.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
    }

    private static func readBigEndianUInt32(_ bytes: [UInt8], offset: Int) -> UInt32 {
        (UInt32(bytes[offset]) << 24)
            | (UInt32(bytes[offset + 1]) << 16)
            | (UInt32(bytes[offset + 2]) << 8)
            | UInt32(bytes[offset + 3])
    }

    public static func setTimeout(_ fd: Int32, _ option: Int32, seconds: Int) {
        var value = timeval(tv_sec: seconds, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, option, &value, socklen_t(MemoryLayout<timeval>.size))
    }

    public static func setNoSigPipe(_ fd: Int32) {
        var enabled: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size))
    }

    private static let maximumResponseBytes = 1_048_576

    private static func withAddress<T>(_ path: String, _ body: (UnsafePointer<sockaddr>, socklen_t) throws -> T) throws -> T {
        var address = sockaddr_un()
        let bytes = Array(path.utf8CString)
        guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else { throw Failure.pathTooLong }
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes.map(UInt8.init(bitPattern:))) }
        let length = socklen_t((MemoryLayout<sockaddr_un>.offset(of: \.sun_path) ?? 2) + bytes.count)
        address.sun_len = UInt8(length)
        return try withUnsafePointer(to: &address) {
            try $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { try body($0, length) }
        }
    }
}
