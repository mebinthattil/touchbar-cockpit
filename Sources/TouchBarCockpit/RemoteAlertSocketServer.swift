import Darwin
import Foundation

/// Zero-polling, kqueue-driven local Unix domain socket listener for SSH-forwarded coding agent alerts.
///
/// Transport:
///   OpenSSH on the Mac forwards remote loopback TCP (e.g. `RemoteForward 127.0.0.1:47891 ~/.cache/touchbar-cockpit/alert.sock`)
///   directly into this `0600` owner-only Unix socket inside a `0700` directory — zero TCP ports opened on macOS,
///   zero stale remote Unix sockets after sleep/disconnect, and 0.00% idle CPU.
///
/// Protocol (single line, max 128 bytes, fire-and-forget):
///   `v1 <64-hex-token> <agent-label>\n`
final class RemoteAlertSocketServer {
    private let queue = DispatchQueue(label: "com.mebin.touchbarcockpit.remote-alert", qos: .utility)
    private let cacheDirPath: String
    private let socketPath: String
    private let tokenPath: String

    private var serverFd: Int32 = -1
    private var acceptSource: DispatchSourceRead?
    private var expectedTokenBytes: [UInt8] = []
    private var lastTriggerTime: TimeInterval = 0
    private var lastTriggerAgent: String = ""

    var onAgentReady: ((String) -> Void)?
    var onCommandDone: ((_ ok: Bool, _ command: String, _ duration: String) -> Void)?

    init() {
        let home = NSHomeDirectory()
        self.cacheDirPath = "\(home)/.cache/touchbar-cockpit"
        self.socketPath = "\(cacheDirPath)/alert.sock"
        self.tokenPath = "\(cacheDirPath)/alert.token"
    }

    deinit {
        stop()
    }

    func start() {
        queue.async { [weak self] in
            self?.startOnQueue()
        }
    }

    func stop() {
        queue.sync {
            if let src = acceptSource {
                acceptSource = nil
                // Let the cancel handler close serverFd once GCD finishes unregistering kqueue (prevents fd close race)
                src.cancel()
            } else if serverFd >= 0 {
                close(serverFd)
                serverFd = -1
            }
            unlink(socketPath)
        }
    }

    private func startOnQueue() {
        guard ensureSecureCacheDir(), let token = loadOrCreateToken() else { return }
        self.expectedTokenBytes = Array(token.utf8)

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return }

        // Prevent fd inheritance and allow non-blocking kqueue accept loop
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let maxPathLen = MemoryLayout.size(ofValue: addr.sun_path)
        let pathUtf8 = Array(socketPath.utf8)
        guard pathUtf8.count < maxPathLen else {
            close(fd)
            return
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { rawBuf in
            rawBuf.initializeMemory(as: UInt8.self, repeating: 0)
            for (i, b) in pathUtf8.enumerated() {
                rawBuf[i] = b
            }
        }
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)

        unlink(socketPath)
        let bindResult = withUnsafePointer(to: &addr) { ptr -> Int32 in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindResult == 0 else {
            close(fd)
            return
        }

        // Restrict socket strictly to current user
        chmod(socketPath, 0o600)

        guard listen(fd, 8) == 0 else {
            close(fd)
            unlink(socketPath)
            return
        }

        self.serverFd = fd
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in
            self?.drainIncomingConnections()
        }
        source.setCancelHandler { [weak self] in
            if let sfd = self?.serverFd, sfd >= 0 {
                close(sfd)
                self?.serverFd = -1
            }
        }
        self.acceptSource = source
        source.resume()
    }

    private func ensureSecureCacheDir() -> Bool {
        let fm = FileManager.default
        let parent = (cacheDirPath as NSString).deletingLastPathComponent
        do {
            if !fm.fileExists(atPath: parent) {
                try fm.createDirectory(atPath: parent, withIntermediateDirectories: true)
            }
            if !fm.fileExists(atPath: cacheDirPath) {
                try fm.createDirectory(
                    atPath: cacheDirPath,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
            }
            chmod(cacheDirPath, 0o700)
            return true
        } catch {
            return false
        }
    }

    private func loadOrCreateToken() -> String? {
        if let existing = try? String(contentsOfFile: tokenPath, encoding: .utf8) {
            let trimmed = existing.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.count == 64 && trimmed.unicodeScalars.allSatisfy({
                ($0.value >= 48 && $0.value <= 57) || ($0.value >= 97 && $0.value <= 102)
            }) {
                chmod(tokenPath, 0o600)
                return trimmed
            }
        }

        // Generate 256-bit cryptographically random hex token using Darwin CSPRNG
        var rawBytes = [UInt8](repeating: 0, count: 32)
        arc4random_buf(&rawBytes, rawBytes.count)
        let hexChars: [UInt8] = Array("0123456789abcdef".utf8)
        var hex = [UInt8]()
        hex.reserveCapacity(64)
        for b in rawBytes {
            hex.append(hexChars[Int(b >> 4)])
            hex.append(hexChars[Int(b & 0x0F)])
        }
        guard let token = String(bytes: hex, encoding: .ascii) else { return nil }

        // Create atomically with mode 0600 from birth (never world-readable)
        let tmpPath = "\(tokenPath).tmp.\(getpid())"
        let fd = open(tmpPath, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { return nil }
        let payload = Array((token + "\n").utf8)
        let written = payload.withUnsafeBytes { buf -> Int in
            guard let base = buf.baseAddress else { return -1 }
            return write(fd, base, buf.count)
        }
        close(fd)
        guard written == payload.count else {
            unlink(tmpPath)
            return nil
        }
        chmod(tmpPath, 0o600)
        guard rename(tmpPath, tokenPath) == 0 else {
            unlink(tmpPath)
            return nil
        }
        return token
    }

    private func drainIncomingConnections() {
        while serverFd >= 0 {
            let clientFd = accept(serverFd, nil, nil)
            if clientFd < 0 {
                break
            }
            handleClient(clientFd)
        }
    }

    private func handleClient(_ fd: Int32) {
        defer { close(fd) }

        var nosigpipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &nosigpipe, socklen_t(MemoryLayout<Int32>.size))

        var tv = timeval(tv_sec: 0, tv_usec: 150_000) // 150ms strict read timeout
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var buf = [UInt8](repeating: 0, count: 128)
        let maxBytes = buf.count
        var totalRead = 0
        while totalRead < maxBytes {
            let remaining = maxBytes - totalRead
            let n = buf.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return recv(fd, base.advanced(by: totalRead), remaining, 0)
            }
            if n <= 0 { break }
            totalRead += n
            if buf[0..<totalRead].contains(0x0A) { // newline received
                break
            }
        }
        guard totalRead > 0 else { return }

        let slice = buf[0..<totalRead]
        guard let rawLine = String(bytes: slice, encoding: .utf8) else { return }
        let line = rawLine.split(whereSeparator: { $0 == "\n" || $0 == "\r" }).first.map(String.init) ?? ""
        let parts = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
        guard parts.count >= 2, parts[0] == "v1" else { return }

        // Constant-time token comparison
        let provided = Array(String(parts[1]).utf8)
        guard constantTimeEqual(provided, expectedTokenBytes) else { return }

        let rawPayload = parts.count >= 3 ? String(parts[2]) : "SSH"

        // Support remote build/command completion alerts: `v1 <token> cmd:ok:18s:cargo build`
        if rawPayload.hasPrefix("cmd:") {
            let sub = rawPayload.dropFirst(4).split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
            let ok = (sub.first.map(String.init)?.lowercased() ?? "ok") == "ok"
            let dur = sub.count >= 2 ? sanitizeLabel(String(sub[1]), maxLen: 10) : ""
            let cmd = sub.count >= 3 ? sanitizeLabel(String(sub[2]), maxLen: 28) : "SSH CMD"
            let now = ProcessInfo.processInfo.systemUptime
            if (now - lastTriggerTime) < 0.4 { return }
            lastTriggerTime = now
            let cb = onCommandDone
            DispatchQueue.main.async {
                cb?(ok, cmd, dur)
            }
            return
        }

        let agent = sanitizeAgentLabel(rawPayload)

        // Coalesce duplicate triggers (e.g. Claude firing Stop + Notification together)
        let now = ProcessInfo.processInfo.systemUptime
        if agent == lastTriggerAgent && (now - lastTriggerTime) < 1.2 {
            return
        }
        if (now - lastTriggerTime) < 0.4 {
            return
        }
        lastTriggerTime = now
        lastTriggerAgent = agent

        let callback = onAgentReady
        DispatchQueue.main.async {
            callback?(agent)
        }
    }

    private func constantTimeEqual(_ a: [UInt8], _ b: [UInt8]) -> Bool {
        guard a.count == b.count, !a.isEmpty else { return false }
        var diff: UInt8 = 0
        for i in 0..<a.count {
            diff |= a[i] ^ b[i]
        }
        return diff == 0
    }

    private func sanitizeAgentLabel(_ raw: String) -> String {
        let s = sanitizeLabel(raw, maxLen: 16)
        return s.isEmpty ? "SSH" : s
    }

    private func sanitizeLabel(_ raw: String, maxLen: Int) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        var out = String()
        out.reserveCapacity(min(maxLen, trimmed.count))
        for scalar in trimmed.unicodeScalars {
            let v = scalar.value
            let isAsciiAlnum = (v >= 48 && v <= 57) || (v >= 65 && v <= 90) || (v >= 97 && v <= 122)
            let isAllowedPunct = (v == 32 || v == 45 || v == 46 || v == 47 || v == 64 || v == 95 || v == 0x00B7)
            if isAsciiAlnum || isAllowedPunct {
                out.unicodeScalars.append(scalar)
                if out.unicodeScalars.count >= maxLen { break }
            }
        }
        return out.trimmingCharacters(in: .whitespaces)
    }
}
