import Foundation
@main
struct ConnectivityProbeTests {
    static func main() async throws {
        let cases: [(String, String?)] = [
            ("ip=145.241.199.87\n", "145.241.199.87"),
            ("fl=abc\nip=82.39.5.69\ntls=TLSv1.3\n", "82.39.5.69"),
            ("ip=2001:db8::1\n", "2001:db8::1"),
            ("ip=not-an-address\n", nil),
            ("ip=1.2.3.999\n", nil),
            ("other=1.1.1.1\n", nil),
            ("<html>Error</html>", nil),
            ("ip=\n", nil),
        ]
        for (input, expected) in cases {
            precondition(H2TConnectivityProbe.traceIP(Data(input.utf8)) == expected)
        }
        let local = try await H2TConnectivityProbe.resolve("localhost")
        precondition(local.contains("127.0.0.1") || local.contains("::1"))
        print("PASS: 8 trace parser cases and system DNS lookup")
    }
}
