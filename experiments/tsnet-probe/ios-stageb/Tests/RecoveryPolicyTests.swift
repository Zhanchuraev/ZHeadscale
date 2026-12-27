import Foundation

@main
struct RecoveryPolicyTests {
    static func main() {
        func health(numeric: Bool = true, named: String = "ok", ok: [String] = ["a"],
                    failed: [String] = [], exit: String = "unavailable", control: String = "unchecked",
                    confirmed: Bool = false, complete: Bool = true, light: Bool = false) -> H2THealthEvidence {
            let data: [String: Any] = ["internet": numeric, "named": named, "peerOK": ok, "peerFailed": failed,
                                        "exit": exit, "control": control, "confirmed": confirmed, "complete": complete]
            return H2THealthEvidence(["ok": true,"health":data], light: light)!
        }
        var watch = ZNetworkWatch()
        precondition(watch.sample("offline", now: 1) == nil)
        precondition(watch.sample(nil, now: 15) == nil)
        precondition(watch.sample("offline", now: 16) == nil)
        precondition(watch.sample("offline", now: 45) == nil)
        precondition(watch.sample("dns", now: 46) == .began("dns"))
        precondition(watch.sample("offline", now: 90) == nil)
        precondition(watch.sample(nil, now: 95) == .ended(79))
        precondition(watch.sample(nil, now: 100) == nil)
        let empty = H2THealthEvidence(["ok":false], light: false)
        precondition(empty == nil)
        var policy = H2TRecoveryPolicy()
        func observe(_ evidence: H2THealthEvidence?, _ t: Double, exit: Bool = false,
                     inbound: Bool = false, wall: Double? = nil) -> H2TRecoveryPolicy.Outcome {
            policy.observe(evidence, exit: exit, recentInbound: inbound, hostOK: false, cellular: true,
                           lowPower: false, uptime: t, wall: wall ?? (2000 + t))
        }
        precondition(observe(health(), 0).healthy)
        let single = health(ok: [], failed: ["a"], confirmed: true)
        let namedFailure = health(named:"dnsFailed", confirmed: true)
        let providerFailure = health(numeric:false, confirmed:true)
        for t in stride(from: 10.0, through: 90.0, by: 10) {
            precondition(observe(single, t).action == .none)
            precondition(observe(namedFailure, t).action == .none)
            precondition(observe(providerFailure, t).action == .none)
            precondition(observe(empty, t).action == .none)
        }
        let dnsWithHostOK = policy.observe(namedFailure, exit: false, recentInbound: false, hostOK: true,
            cellular: true, lowPower: false, uptime: 95, wall: 2095)
        precondition(!dnsWithHostOK.healthy && dnsWithHostOK.status.contains("DNS"))
        let alternateOnly = health(ok: ["b"], failed: ["a"], exit: "failed", confirmed: true)
        let exitUnverified = observe(alternateOnly,96,exit:true)
        precondition(!exitUnverified.healthy && !exitUnverified.exitUnavailable && exitUnverified.action == .none)
        let noData = health(numeric:false, named:"failed",ok:[],failed:["a","b"],confirmed:true)
        policy.changedContext()
        for t in stride(from: 100.0, through: 145.0, by: 5) {
            let result = observe(noData,t)
            precondition(result.action == .none, "no evidence that the mobile network works")
        }
        precondition(observe(health(),146).healthy, "signal recovery can succeed on identical path")
        let unreachableExit = health(numeric:false,named:"failed",ok:["b"],failed:["a"],exit:"failed",confirmed:true)
        for t in [150.0, 165, 180, 200] {
            let result = observe(unreachableExit,t,exit:true)
            precondition(result.exitUnavailable && result.action == .none)
        }
        let allStalled = health(numeric:false,named:"failed",ok:[],failed:["a","b"],exit:"failed",control:"ok",confirmed:true)
        precondition(observe(allStalled,210,exit:true).action == .none)
        precondition(observe(allStalled,225,exit:true).action == .refresh)
        precondition(observe(allStalled,235,exit:true,inbound:true).action == .none, "recent inbound suppresses restarts")
        policy.changedContext()
        precondition(observe(allStalled,255,exit:true).action == .none, "new route cannot inherit failures")
        precondition(observe(allStalled,280,exit:true).action == .refresh)
        precondition(observe(allStalled,310,exit:true).action == .reconnect)
        precondition(observe(allStalled,330,exit:true).action != .reconnect)
        policy = H2TRecoveryPolicy(reconnects: [1_900, 1_950, 1_985])
        _ = observe(health(),0)
        _ = observe(allStalled,1,exit:true)
        _ = observe(allStalled,15,exit:true)
        precondition(observe(allStalled,60,exit:true).action != .reconnect)

        // A clock advance cannot clear the 3/15min cap. The oldest attempt
        // expires exactly at the boundary, even across a network handover.
        precondition(observe(allStalled,70,exit:true,wall:20_070).action == .none)
        policy.changedContext()
        precondition(observe(allStalled,720,exit:true,wall:20_720).action == .none)
        precondition(observe(allStalled,740,exit:true,wall:20_740).action == .refresh)
        precondition(observe(allStalled,799,exit:true,wall:20_799).action == .none)
        precondition(observe(allStalled,800,exit:true,wall:20_800).action == .reconnect)
        precondition(policy.reconnects == [19_950, 19_985, 20_800], "persist in the corrected wall time")

        // A saved future date is treated as a recent attempt. Setting the
        // clock back again must not block recovery for hours.
        policy = H2TRecoveryPolicy(reconnects: [30_000, .nan, 1_000])
        _ = observe(health(),0)
        _ = observe(allStalled,1,exit:true)
        precondition(observe(allStalled,15,exit:true).action == .refresh)
        precondition(observe(allStalled,119,exit:true,wall:1_119).action == .none)
        precondition(observe(allStalled,120,exit:true,wall:1_120).action == .reconnect)
        precondition(policy.reconnects == [1_000, 1_120])
        print("PASS: handovers, peer/provider failures, monotonic restart budget, route epochs, and exit failures")
    }
}
