import Foundation

@main
struct VPNStartupTests {
    private static let starting = H2TStartupEvent(phase: .starting)
    private static let registration = H2TStartupEvent(phase: .registration, message: "https://headscale.example.org/register/test")
    private static let failed = H2TStartupEvent(phase: .failed, message: "Test VPN error")

    @MainActor static func main() async throws {
        if CommandLine.arguments.dropFirst().first == "--send" {
            try sendFromExtensionProcess()
            return
        }
        if CommandLine.arguments.dropFirst().first == "--control" {
            try await exerciseBridge()
            return
        }
        var delivered: [H2TStartupEvent] = []
        let receiver = try H2TStartupReceiver { delivered.append($0) }
        let otherReceiver = try H2TStartupReceiver { _ in
            preconditionFailure("An event from another connection was accepted.")
        }
        guard let port = receiver.options.first(where: { $0.value is NSNumber }),
              let otherKey = otherReceiver.options.first(where: { $0.value is NSData }) else {
            preconditionFailure("Invalid startup options.")
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        process.arguments = ["--send"]
        let input = Pipe()
        process.standardInput = input
        let options: [[String: NSObject]] = [receiver.options, [port.key: port.value, otherKey.key: otherKey.value]]
        let data = try PropertyListSerialization.data(fromPropertyList: options, format: .binary, options: 0)
        try process.run()
        try input.fileHandleForWriting.write(contentsOf: data)
        try input.fileHandleForWriting.close()

        for _ in 0..<50 {
            if delivered.count >= 3 { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        process.waitUntilExit()
        precondition(process.terminationStatus == 0)
        precondition(delivered == [starting, registration, failed], "Registration must arrive before the VPN connects.")
        withExtendedLifetime((receiver, otherReceiver)) {}
        try await verifyBridge()
        print("Encrypted startup delivery between processes, duplicate suppression and per-attempt isolation passed")
    }

    private static func exchange(_ data: Data, key: Data) async -> H2TControlChannel.Outcome {
        await withCheckedContinuation { continuation in
            H2TControlChannel.request(data, secret: key, timeout: 3) { continuation.resume(returning: $0) }
        }
    }

    private static func exerciseBridge() async throws {
        let key = FileHandle.standardInput.readDataToEndOfFile()
        if case .unavailable = await exchange(Data([1]), key: H2TControlChannel.newKey()) {} else {
            preconditionFailure("An unrelated profile received a reply")
        }
        for i in [1, 2, 3, 4] {
            let data = Data(repeating: UInt8(i), count: i == 3 ? 131072 : 64)
            guard case .reply(let reply) = await exchange(data, key: key), reply == data + Data([42]) else {
                preconditionFailure("The control channel failed to carry a reply")
            }
        }
        guard case .unconfirmed = await exchange(Data([0]), key: key) else {
            preconditionFailure("Missing acknowledgement was replayed or reported as success")
        }
    }

    @MainActor private static func verifyBridge() async throws {
        let key = H2TControlChannel.newKey()
        var requests = 0
        var listener = H2TControlChannel.Listener(secret: key) { request, reply in
            DispatchQueue.main.async {
                requests += 1
                reply(request == Data([0]) ? nil : request + Data([42]))
            }
        }
        precondition(listener != nil)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        process.arguments = ["--control"]
        let input = Pipe()
        process.standardInput = input
        try process.run()
        try input.fileHandleForWriting.write(contentsOf: key)
        try input.fileHandleForWriting.close()
        for _ in 0..<400 {
            if !process.isRunning { break }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        precondition(!process.isRunning && process.terminationStatus == 0 && requests == 5)
        listener = nil
        try await Task.sleep(nanoseconds: 60_000_000)
        if case .unavailable = await exchange(Data([1]), key: key) {} else {
            preconditionFailure("Control listener did not stop")
        }
        print("Control channel across processes passed, including large payload, profile isolation, lost acknowledgement and stopped tunnel")
    }

    private static func sendFromExtensionProcess() throws {
        let input = FileHandle.standardInput.readDataToEndOfFile()
        let decoded = try PropertyListSerialization.propertyList(from: input, options: [], format: nil)
        let options = decoded as! [[String: NSObject]]
        var sender = H2TStartupSender(options: options[0])!
        var otherSender = H2TStartupSender(options: options[1])!
        otherSender.send(H2TStartupEvent(phase: .registration, message: "https://other.example.org/register/test"))
        sender.send(starting)
        sender.send(registration)
        sender.send(registration)
        sender.send(failed)
    }
}
