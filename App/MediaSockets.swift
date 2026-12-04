import Foundation
import Darwin

/// Dual-stack IPv4/IPv6 peer address helper for CarPlay media/audio/timing sockets.
enum MediaSocketAddress {
    case ipv4(in_addr)
    case ipv6(in6_addr, scopeID: UInt32)

    init?(parsing raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let stripped = (trimmed.hasPrefix("[") && trimmed.hasSuffix("]"))
            ? String(trimmed.dropFirst().dropLast()) : trimmed
        let parts = stripped.split(separator: "%", maxSplits: 1).map(String.init)
        let host = parts[0]
        let zone = parts.count > 1 ? parts[1] : nil
        if host.lowercased().hasPrefix("::ffff:") {
            var v4 = in_addr()
            if inet_pton(AF_INET, String(host.dropFirst(7)), &v4) == 1 {
                self = .ipv4(v4); return
            }
        }
        var v4 = in_addr()
        if inet_pton(AF_INET, host, &v4) == 1 {
            self = .ipv4(v4); return
        }
        var v6 = in6_addr()
        if inet_pton(AF_INET6, host, &v6) == 1 {
            let scope: UInt32 = zone.map { UInt32($0) ?? if_nametoindex($0) } ?? 0
            self = .ipv6(v6, scopeID: scope); return
        }
        return nil
    }

    var family: Int32 {
        switch self {
        case .ipv4: return AF_INET
        case .ipv6: return AF_INET6
        }
    }

    func matches(_ storage: sockaddr_storage) -> Bool {
        var copy = storage
        switch self {
        case .ipv4(let expected):
            if copy.ss_family == sa_family_t(AF_INET) {
                return withUnsafePointer(to: &copy) {
                    $0.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                        $0.pointee.sin_addr.s_addr == expected.s_addr
                    }
                }
            } else if copy.ss_family == sa_family_t(AF_INET6) {
                return withUnsafePointer(to: &copy) {
                    $0.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { ptr in
                        var addr = ptr.pointee.sin6_addr
                        return withUnsafeBytes(of: &addr) { bytes in
                            guard bytes.count == 16,
                                  bytes[0..<10].allSatisfy({ $0 == 0 }),
                                  bytes[10] == 0xff, bytes[11] == 0xff else { return false }
                            var mapped = in_addr()
                            withUnsafeMutableBytes(of: &mapped.s_addr) { dst in
                                dst.copyBytes(from: bytes[12..<16])
                            }
                            return mapped.s_addr == expected.s_addr
                        }
                    }
                }
            }
            return false
        case .ipv6(var expected, _):
            guard copy.ss_family == sa_family_t(AF_INET6) else { return false }
            return withUnsafePointer(to: &copy) {
                $0.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { ptr in
                    var actual = ptr.pointee.sin6_addr
                    return withUnsafeBytes(of: &actual) { a in
                        withUnsafeBytes(of: &expected) { b in a.elementsEqual(b) }
                    }
                }
            }
        }
    }

    static func port(of storage: sockaddr_storage) -> UInt16 {
        var copy = storage
        if copy.ss_family == sa_family_t(AF_INET) {
            return withUnsafePointer(to: &copy) {
                $0.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_port }
            }
        } else if copy.ss_family == sa_family_t(AF_INET6) {
            return withUnsafePointer(to: &copy) {
                $0.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee.sin6_port }
            }
        }
        return 0
    }

    static func bindDualStackSocket(type: Int32) throws -> (fd: Int32, port: UInt16) {
        let fd6 = socket(AF_INET6, type, 0)
        if fd6 >= 0 {
            var off: Int32 = 0
            setsockopt(fd6, IPPROTO_IPV6, IPV6_V6ONLY, &off, socklen_t(MemoryLayout<Int32>.size))
            var addr6 = sockaddr_in6()
            addr6.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            addr6.sin6_family = sa_family_t(AF_INET6)
            addr6.sin6_addr = in6addr_any
            let bound = withUnsafePointer(to: &addr6) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(fd6, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
                }
            }
            if bound == 0 {
                var size = socklen_t(MemoryLayout<sockaddr_in6>.size)
                let named = withUnsafeMutablePointer(to: &addr6) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd6, $0, &size) }
                }
                if named == 0 { return (fd6, UInt16(bigEndian: addr6.sin6_port)) }
            }
            close(fd6)
        }
        let fd4 = socket(AF_INET, type, 0)
        guard fd4 >= 0 else { throw POSIXError(.EIO) }
        var addr4 = sockaddr_in()
        addr4.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr4.sin_family = sa_family_t(AF_INET)
        let bound = withUnsafePointer(to: &addr4) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd4, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else { close(fd4); throw POSIXError(.EIO) }
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &addr4) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd4, $0, &size) }
        }
        guard named == 0 else { close(fd4); throw POSIXError(.EIO) }
        return (fd4, UInt16(bigEndian: addr4.sin_port))
    }
}

/// Queue-confined socket helpers. Ports are bound synchronously before SETUP replies.
final class MediaTCPListener {
    let port: UInt16
    private var source: DispatchSourceRead?
    var onConnection: ((MediaTCPConnection) -> Void)?
    init(queue: DispatchQueue, peerAddress: String) throws {
        guard let allowed = MediaSocketAddress(parsing: peerAddress) else {
            throw ProtocolError.malformed(CWL("需要有效的 IPv4 或 IPv6 媒体对端地址"))
        }
        let (fd, boundPort) = try MediaSocketAddress.bindDualStackSocket(type: SOCK_STREAM)
        guard listen(fd, 2) == 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { close(fd); throw POSIXError(.EIO) }
        port = boundPort
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        self.source = source
        source.setEventHandler { [weak self] in
            guard let self else { return }
            var remote = sockaddr_storage()
            var count = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let client = withUnsafeMutablePointer(to: &remote) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { accept(fd, $0, &count) } }
            guard client >= 0 else { return }
            guard allowed.matches(remote), let callback = self.onConnection else { close(client); return }
            callback(MediaTCPConnection(fd: client, queue: queue))
        }
        source.setCancelHandler { close(fd) }; source.resume()
    }
    func stop() { source?.cancel(); source = nil; onConnection = nil }
    deinit { stop() }
}

final class MediaTCPConnection {
    enum End { case eof, rejectedInput, ioError(Int32) }
    private let io: DispatchIO
    private let queue: DispatchQueue
    private var pending = 0
    private var stopped = false
    var onBytes: ((Data) throws -> Void)?
    var onClose: ((End) -> Void)?
    var reportsTerminalState = false
    init(fd: Int32, queue: DispatchQueue) {
        self.queue = queue
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        // Touch and HID reports are tiny; Nagle would hold them back behind unacknowledged data.
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
        io = DispatchIO(type: .stream, fileDescriptor: fd, queue: queue) { _ in close(fd) }
        io.setLimit(lowWater: 1); io.setLimit(highWater: 65536)
    }
    func start() {
        io.read(offset: 0, length: Int.max, queue: queue) { [weak self] done, data, error in
            guard let self, !self.stopped else { return }
            do { if let data, !data.isEmpty { try self.onBytes?(Data(data)) } }
            catch { self.finish(.rejectedInput); return }
            if error != 0 { self.finish(.ioError(error)) }
            else if done { self.finish(.eof) }
        }
    }
    func send(_ data: Data) throws {
        guard !stopped, pending + data.count <= 256 * 1024 else { throw ProtocolError.limitExceeded(CWL("事件输出队列")) }
        pending += data.count
        let bytes = data.withUnsafeBytes { DispatchData(bytes: $0) }
        io.write(offset: 0, data: bytes, queue: queue) { [weak self] done, _, error in
            guard let self, !self.reportsTerminalState || !self.stopped else { return }
            if done { self.pending -= data.count }
            if error != 0 { self.finish(.ioError(error)) }
        }
    }
    private func finish(_ reason: End) {
        guard !reportsTerminalState || !stopped else { return }
        let notify = onClose
        stop()
        notify?(reason)
    }
    func stop() { guard !stopped else { return }; stopped = true; io.close(flags: .stop); onBytes = nil; if reportsTerminalState { onClose = nil } }
    deinit { stop() }
}

final class MediaTiming {
    let port: UInt16
    private var source: DispatchSourceRead?
    private var timer: DispatchSourceTimer?
    private var pending: Data?
    private var offset: Double = 0
    private let origin = Date().timeIntervalSince1970 + 2_208_988_800
    private let monotonic = ProcessInfo.processInfo.systemUptime
    private func now() -> Double { origin + ProcessInfo.processInfo.systemUptime - monotonic + offset }
    func timestamp() -> UInt64 { Self.encode(now()).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) } }
    private static func encode(_ time: Double) -> Data {
        let seconds = UInt64(time.rounded(.down)), fraction = UInt64((time - time.rounded(.down)) * 4_294_967_296)
        let value = (seconds << 32) | fraction
        return Data(stride(from: 56, through: 0, by: -8).map { UInt8(truncatingIfNeeded: value >> $0) })
    }
    private static func decode(_ bytes: Data) -> Double {
        let value = bytes.reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        return Double(value >> 32) + Double(value & 0xffffffff) / 4_294_967_296
    }
    init(queue: DispatchQueue, peerAddress: String, peerPort: UInt16) throws {
        guard let allowed = MediaSocketAddress(parsing: peerAddress) else {
            throw ProtocolError.malformed(CWL("时钟同步对端地址"))
        }
        let fd = socket(allowed.family, SOCK_DGRAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        var remoteStorage = sockaddr_storage()
        let remoteLen: socklen_t
        switch allowed {
        case .ipv4(let addr):
            var r = sockaddr_in()
            r.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            r.sin_family = sa_family_t(AF_INET)
            r.sin_port = peerPort.bigEndian
            r.sin_addr = addr
            withUnsafeMutableBytes(of: &remoteStorage) { dst in
                withUnsafeBytes(of: r) { src in dst.copyBytes(from: src) }
            }
            remoteLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            var local = sockaddr_in()
            local.sin_len = r.sin_len; local.sin_family = r.sin_family
            let bound = withUnsafePointer(to: &local) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, remoteLen) } }
            guard bound == 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { close(fd); throw POSIXError(.EIO) }
            var size = remoteLen
            let named = withUnsafeMutablePointer(to: &local) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &size) } }
            guard named == 0 else { close(fd); throw POSIXError(.EIO) }
            port = UInt16(bigEndian: local.sin_port)
        case .ipv6(let addr, let scopeID):
            var r = sockaddr_in6()
            r.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            r.sin6_family = sa_family_t(AF_INET6)
            r.sin6_port = peerPort.bigEndian
            r.sin6_addr = addr
            r.sin6_scope_id = scopeID
            withUnsafeMutableBytes(of: &remoteStorage) { dst in
                withUnsafeBytes(of: r) { src in dst.copyBytes(from: src) }
            }
            remoteLen = socklen_t(MemoryLayout<sockaddr_in6>.size)
            var local = sockaddr_in6()
            local.sin6_len = r.sin6_len; local.sin6_family = r.sin6_family; local.sin6_addr = in6addr_any
            let bound = withUnsafePointer(to: &local) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, remoteLen) } }
            guard bound == 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { close(fd); throw POSIXError(.EIO) }
            var size = remoteLen
            let named = withUnsafeMutablePointer(to: &local) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &size) } }
            guard named == 0 else { close(fd); throw POSIXError(.EIO) }
            port = UInt16(bigEndian: local.sin6_port)
        }
        let expectedPort = peerPort.bigEndian
        let send: (Data) -> Void = { data in
            var target = remoteStorage
            data.withUnsafeBytes { bytes in
                _ = withUnsafePointer(to: &target) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sendto(fd, bytes.baseAddress, bytes.count, 0, $0, remoteLen) } }
            }
        }
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue); self.source = source
        source.setEventHandler { [weak self] in
            guard let self else { return }
            var bytes = [UInt8](repeating: 0, count: 2048), peer = sockaddr_storage(); var count = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let length = withUnsafeMutablePointer(to: &peer) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(fd, &bytes, bytes.count, 0, $0, &count) } }
            guard length == 32, allowed.matches(peer), MediaSocketAddress.port(of: peer) == expectedPort else { return }
            let message = Data(bytes.prefix(length))
            if bytes[1] == 210 {
                var response = Data([0x80, 211, 0, 7]) + Data(count: 4)
                response += message.suffix(8); response += Self.encode(self.now()); response += Self.encode(self.now()); send(response)
            } else if bytes[1] == 211, let pending = self.pending, message.subdata(in: 8..<16) == pending {
                let t1 = Self.decode(pending), t2 = Self.decode(message.subdata(in: 16..<24)), t3 = Self.decode(message.suffix(8)), t4 = self.now()
                let rtt = (t4 - t1) - (t3 - t2)
                if rtt >= 0, rtt < 1 { self.offset += ((t2 - t1) + (t3 - t4)) / 2 }
                self.pending = nil
            }
        }
        source.setCancelHandler { close(fd) }; source.resume()
        if peerPort != 0 {
            let timer = DispatchSource.makeTimerSource(queue: queue); self.timer = timer
            timer.schedule(deadline: .now(), repeating: 1)
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                let stamp = Self.encode(self.now()); self.pending = stamp
                send(Data([0x80, 210, 0, 7]) + Data(count: 20) + stamp)
            }
            timer.resume()
        }
    }
    func stop() { timer?.cancel(); timer = nil; source?.cancel(); source = nil }
    deinit { stop() }
}
