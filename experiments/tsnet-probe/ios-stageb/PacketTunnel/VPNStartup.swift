#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import Foundation

struct H2TStartupEvent: Codable, Equatable {
    enum Phase: String, Codable {
        case starting, registration, failed
    }

    let phase: Phase
    var message = ""
}

private enum H2TStartupTransport {
    static let portOption = "zheadscaleStartupPort"
    static let keyOption = "zheadscaleStartupKey"
    static let maximumDatagram = 8192

    static func loopback(_ port: UInt16) -> sockaddr_in {
        var address = sockaddr_in()
        #if canImport(Darwin)
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        return address
    }

    static func makeSocket() -> Int32 {
        #if canImport(Darwin)
        socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        #else
        socket(AF_INET, Int32(SOCK_DGRAM.rawValue), Int32(IPPROTO_UDP))
        #endif
    }
}

// The app receives startup events on loopback before iOS can deliver provider
// messages. Only the extension receives the per-attempt key through start options.
@MainActor
final class H2TStartupReceiver {
    private let source: DispatchSourceRead
    private var lastSequence = 0
    let options: [String: NSObject]

    init(receive: @escaping (H2TStartupEvent) -> Void) throws {
        let descriptor = H2TStartupTransport.makeSocket()
        guard descriptor >= 0 else { throw Self.socketError() }

        var address = H2TStartupTransport.loopback(0)
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketAddress in
                bind(descriptor, socketAddress, length) == 0 &&
                    getsockname(descriptor, socketAddress, &length) == 0
            }
        }
        let port = UInt16(bigEndian: address.sin_port)
        guard bound, port != 0, fcntl(descriptor, F_SETFL, O_NONBLOCK) == 0 else {
            close(descriptor)
            throw Self.socketError()
        }

        let key = SymmetricKey(size: .bits256)
        options = [
            H2TStartupTransport.portOption: NSNumber(value: port),
            H2TStartupTransport.keyOption: key.withUnsafeBytes { Data($0) } as NSData
        ]
        source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                var bytes = [UInt8](repeating: 0, count: H2TStartupTransport.maximumDatagram + 1)
                let size = bytes.withUnsafeMutableBytes { recv(descriptor, $0.baseAddress, $0.count, 0) }
                guard (1...H2TStartupTransport.maximumDatagram).contains(size),
                      let sealed = try? ChaChaPoly.SealedBox(combined: Data(bytes.prefix(size))),
                      let data = try? ChaChaPoly.open(sealed, using: key),
                      let packet = try? JSONDecoder().decode(H2TStartupPacket.self, from: data),
                      packet.sequence > self.lastSequence else { return }
                self.lastSequence = packet.sequence
                receive(packet.event)
            }
        }
        source.setCancelHandler { close(descriptor) }
        source.resume()
    }

    deinit { source.cancel() }

    private static func socketError() -> NSError {
        NSError(domain: "ZHeadscale.Startup", code: 1, userInfo: [
            NSLocalizedDescriptionKey: "Не удалось открыть локальный канал регистрации."
        ])
    }
}

struct H2TStartupSender {
    private let port: UInt16
    private let key: SymmetricKey
    private var sequence = 0
    private var lastEvent: H2TStartupEvent?
    private var lastSentAt = -Double.infinity

    init?(options: [String: NSObject]?) {
        guard let port = options?[H2TStartupTransport.portOption] as? NSNumber,
              (1...65535).contains(port.intValue),
              let data = options?[H2TStartupTransport.keyOption] as? Data, data.count == 32 else { return nil }
        self.port = port.uint16Value
        key = SymmetricKey(data: data)
    }

    mutating func send(_ event: H2TStartupEvent) {
        let now = ProcessInfo.processInfo.systemUptime
        guard event != lastEvent || now - lastSentAt >= 2 else { return }
        sequence += 1
        let packet = H2TStartupPacket(sequence: sequence, event: event)
        guard let plaintext = try? JSONEncoder().encode(packet),
              let datagram = try? ChaChaPoly.seal(plaintext, using: key).combined,
              datagram.count <= H2TStartupTransport.maximumDatagram else { return }
        let descriptor = H2TStartupTransport.makeSocket()
        guard descriptor >= 0 else { return }
        defer { close(descriptor) }

        var address = H2TStartupTransport.loopback(port)
        let sent = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketAddress in
                datagram.withUnsafeBytes {
                    sendto(descriptor, $0.baseAddress, $0.count, Int32(MSG_DONTWAIT),
                           socketAddress, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
        if sent == datagram.count {
            lastEvent = event
            lastSentAt = now
        }
    }
}

private struct H2TStartupPacket: Codable {
    let sequence: Int
    let event: H2TStartupEvent
}


// NETunnelProviderSession may report a running VPN but return nil for messages.
// This optional channel lives only on the device. The 256-bit pairing value
// travels via the system VPN profile, never in a URL, log, or network packet.
// It is independent of the tunnel's machine key and Headscale credentials.
enum H2TControlChannel {
    static let configurationKey = "zheadscaleControlV1"
    static func newKey() -> Data { SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) } }

    private enum Failure: Error { case transport, frame, authentication }
    private static let maximumFrame = 2 * 1024 * 1024
    private static let challengeLabel = Data("zhs1:hello".utf8)
    private static func ports(_ secret: Data) -> [UInt16] {
        guard secret.count == 32 else { return [] }
        let bytes = Array(SHA256.hash(data: secret))
        return [0, 2, 4].map { i in 49152 | UInt16(bytes[i]) << 8 | UInt16(bytes[i+1]) }
    }

    private static func makeStream() -> Int32 {
        #if canImport(Darwin)
        let fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        #else
        let fd = socket(AF_INET, Int32(SOCK_STREAM.rawValue), Int32(IPPROTO_TCP))
        #endif
        if fd >= 0 { _ = fcntl(fd, F_SETFL, O_NONBLOCK) }
        return fd
    }

    private static func atPort(_ port: UInt16, _ body: (UnsafePointer<sockaddr>, socklen_t) -> Int32) -> Int32 {
        var address = H2TStartupTransport.loopback(port)
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                body($0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
    }

    private final class Stream {
        let fd: Int32
        var deadline: TimeInterval = 0

        init(_ fd: Int32, seconds: TimeInterval) {
            self.fd = fd
            deadline = ProcessInfo.processInfo.systemUptime + seconds
            _ = fcntl(fd, F_SETFL, O_NONBLOCK)
            #if canImport(Darwin)
            var flag: Int32 = 1
            _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &flag, socklen_t(MemoryLayout.size(ofValue: flag)))
            #endif
        }
        deinit { close(fd) }

        func wait(_ events: Int32) throws {
            var entry = pollfd(fd: fd, events: Int16(events), revents: 0)
            while true {
                let remaining = Int32((deadline - ProcessInfo.processInfo.systemUptime) * 1000)
                guard remaining > 0 else { throw Failure.transport }
                let result = poll(&entry, 1, remaining)
                if result < 0 && errno == EINTR { continue }
                guard result == 1, entry.revents & Int16(events) != 0 else { throw Failure.transport }
                return
            }
        }
        func open(_ port: UInt16) throws {
            if atPort(port, { connect(fd, $0, $1) }) == 0 { return }
            guard errno == EINPROGRESS else { throw Failure.transport }
            try wait(Int32(POLLOUT))
            var code: Int32 = 0
            var length = socklen_t(MemoryLayout<Int32>.size)
            guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &code, &length) == 0, code == 0 else { throw Failure.transport }
        }
        func read(_ count: Int) throws -> Data {
            guard (1...maximumFrame).contains(count) else { throw Failure.frame }
            var bytes = Data(count: count)
            try bytes.withUnsafeMutableBytes { raw in
                var offset = 0
                while offset < count {
                    try wait(Int32(POLLIN))
                    let n = recv(fd, raw.baseAddress!.advanced(by: offset), count - offset, 0)
                    if n < 0 && (errno == EAGAIN || errno == EINTR) { continue }
                    guard n > 0 else { throw Failure.transport }
                    offset += n
                }
            }
            return bytes
        }
        func receive(key: SymmetricKey, context: Data) throws -> Data {
            let length = try read(4).reduce(0) { $0 * 256 + Int($1) }
            let box = try ChaChaPoly.SealedBox(combined: read(length))
            return try ChaChaPoly.open(box, using: key, authenticating: context)
        }
        func transmit(_ body: Data, key: SymmetricKey, context: Data) throws {
            guard body.count <= maximumFrame - 28 else { throw Failure.frame }
            let frame = try ChaChaPoly.seal(body, using: key, authenticating: context).combined
            var size = UInt32(frame.count).bigEndian
            let bytes = withUnsafeBytes(of: &size) { Data($0) } + frame
            try bytes.withUnsafeBytes { raw in
                var offset = 0
                while offset < raw.count {
                    try wait(Int32(POLLOUT))
                    #if canImport(Darwin)
                    let flags: Int32 = 0
                    #else
                    let flags = Int32(MSG_NOSIGNAL)
                    #endif
                    let n = send(fd, raw.baseAddress!.advanced(by: offset), raw.count - offset, flags)
                    if n < 0 && (errno == EAGAIN || errno == EINTR) { continue }
                    guard n > 0 else { throw Failure.transport }
                    offset += n
                }
            }
        }
    }

    // No blind resubmission of a command whose acknowledgement was lost.
    enum Outcome { case reply(Data), unavailable, unconfirmed }

    static func request(_ data: Data, secret: Data, timeout: TimeInterval,
                        completion: @escaping (Outcome) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let key = SymmetricKey(data: secret)
            for port in ports(secret) {
                let fd = makeStream()
                guard fd >= 0 else { continue }
                let stream = Stream(fd, seconds: 0.5)
                do {
                    try stream.open(port)
                    let challenge = try stream.receive(key: key, context: challengeLabel)
                    guard challenge.count == 32 else { throw Failure.authentication }
                    stream.deadline = ProcessInfo.processInfo.systemUptime + timeout
                    let nonce = newKey()
                    try stream.transmit(nonce + data, key: key, context: Data([1]) + challenge)
                    do {
                        let reply = try stream.receive(key: key, context: Data([2]) + challenge + nonce)
                        completion(.reply(reply))
                    } catch { completion(.unconfirmed) }
                    return
                } catch { continue }
            }
            completion(.unavailable)
        }
    }

    final class Listener {
        typealias Handler = (Data, @escaping (Data?) -> Void) -> Void
        private let source: DispatchSourceRead
        private let workers = DispatchSemaphore(value: 4)
        private let handler: Handler
        private let key: SymmetricKey

        init?(secret: Data, handler: @escaping Handler) {
            let descriptor = makeStream()
            guard descriptor >= 0 else { return nil }
            var reuse: Int32 = 1
            _ = setsockopt(descriptor, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
            guard ports(secret).contains(where: { port in
                atPort(port) { bind(descriptor, $0, $1) } == 0
            }), listen(descriptor, 4) == 0 else { close(descriptor); return nil }
            key = SymmetricKey(data: secret)
            self.handler = handler
            let queue = DispatchQueue(label: "tech.zhanchuraev.zhs.control")
            source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
            source.setCancelHandler { close(descriptor) }
            source.setEventHandler { [weak self] in
                guard let self else { return }
                let fd = accept(descriptor, nil, nil)
                guard fd >= 0 else { return }
                guard self.workers.wait(timeout: .now()) == .success else { close(fd); return }
                DispatchQueue.global(qos: .userInitiated).async { [weak self, workers = self.workers, key = self.key] in
                    let stream = Stream(fd, seconds: 2)
                    do {
                        let challenge = newKey()
                        try stream.transmit(challenge, key: key, context: challengeLabel)
                        let body = try stream.receive(key: key, context: Data([1]) + challenge)
                        guard body.count > 32, let self else { throw Failure.frame }
                        let replyContext = Data([2]) + challenge + body.prefix(32)
                        self.handler(Data(body.dropFirst(32))) { answer in
                            DispatchQueue.global(qos: .userInitiated).async {
                                defer { workers.signal() }
                                guard let answer else { return }
                                stream.deadline = ProcessInfo.processInfo.systemUptime + 2
                                try? stream.transmit(answer, key: key, context: replyContext)
                            }
                        }
                    } catch { workers.signal() }
                }
            }
            source.resume()
        }

        deinit { source.cancel() }
    }
}
