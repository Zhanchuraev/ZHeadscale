import Foundation

@main
enum DeviceDirectoryTests {
    static func main() {
        func peer(_ id: String, _ name: String, online: Bool = true, exit: Bool = false,
                  active: Bool = false, me: Bool = false) -> H2TDevice {
            H2TDevice(id: id, name: name, dnsName: "\(name).example.test", ips: ["100.64.0.\(id)", "fd00::\(id)"],
                      os: id == "2" ? "linux" : "ios", online: online, exitNodeOption: exit,
                      exitNode: active, selfDevice: me, rxBytes: 0, txBytes: 0, relay: "", directAddress: "")
        }
        let router = peer("2","router")
        let me = "100.64.0.1"
        let entry = ZRouterEndpoint(device: router, port: "8092", server: "example", owner: me, page: .files)!
        precondition(entry.url.absoluteString == "http://100.64.0.2:8092/?tab=usb#files")
        for page in ZRouterEndpoint.Page.allCases {
            let item = ZRouterEndpoint(device: router, port: "8092", server: "example", owner: me, page: page)!
            precondition(entry.permits(item.url) && item.url.path == "/" && !page.detail.isEmpty)
            precondition(item.url.query == (page == .files ? "tab=usb" : nil))
            precondition(["overview","publish","fleet","diagnostics","files","monitor","path-choice",
                          "automation","routing","topology"].contains(item.url.fragment ?? ""))
        }
        precondition(entry.matches([router], server:"example", owner:me))
        precondition(!entry.matches([router,router], server:"example", owner:me))
        precondition(!entry.matches([router], server:"other", owner:me))
        precondition(!entry.matches([peer("2","router",online:false)], server:"example", owner:me))
        precondition(entry.permits(URL(string:"http://100.64.0.2:8092/api/usb-download")))
        for value in ["javascript:alert(1)", "file:///etc/hosts", "http://100.64.0.2:8092@elsewhere.example",
                      "http://100.64.0.2:8080/", "http://100.64.0.3:8092/", "http://x@100.64.0.2:8092/"] {
            precondition(!entry.permits(URL(string:value)))
        }
        for value in ["100.100.100.100","100.128.1.1","127.0.0.1","100.064.1.2","100.66.2.1:8080","100.64.1.1/32"] {
            precondition(!ZRouterEndpoint.address(value))
        }
        for value in ["0","-1","65536","22/path","08092"] {
            precondition(ZRouterEndpoint(device:router, port:value, server:"example",owner:me,page:.monitor) == nil)
        }
        let devices = [peer("1", "My phone", me: true), peer("2", "office", exit: true), peer("3", "Garage", online: false),
                       peer("4", "Gateway", active: true), peer("5", "Garage"), peer("2", "duplicate"), peer("", "broken")]
        func list(_ filter: ZDeviceFilter = .all, _ query: String = "") -> ZDeviceDirectory {
            let input = ZDeviceQuery(devices: devices, aliases: ["100.64.0.2": "Офис"], server: "test",
                                     bookmarks: Data(), text: query, filter: filter)
            return ZDeviceDirectory(input, pinned: ["2", "3", "9"])
        }
        let all = list()
        precondition(all.total == 4 && all.online == 3 && all.count == 4)
        precondition(all.favorites.map(\.id) == ["2", "3"])
        precondition(all.others.map(\.id) == ["5", "4"])
        precondition(list(.online).count == 3 && list(.favorites).count == 2)
        precondition(list(.exits).count == 2 && list(.online, "garage").count == 1)
        precondition(list(.all, " ОФИС  Linux 100.64.0.2 ").favorites.first?.name == "Офис")
        precondition(list(.favorites, "FD00::2").count == 1)
        precondition(list(.exits, "OFFICE.example").count == 1)
        precondition(list(.favorites, "Gateway").count == 0 && list(.all, "  ").count == 4)
        precondition(list(.all, "My phone").count == 0)
        precondition(list(.offline).favorites.map(\.id) == ["3"])
        precondition(list(.offline, "office").count == 0)
        let empty = ZDeviceDirectory(ZDeviceQuery(devices: [], aliases: [:], server: "empty", bookmarks: Data(),
                                                 text: "", filter: .all), pinned: [])
        precondition(empty.total == 0 && empty.count == 0 && empty.online == 0)
        let sameID = H2TDevice(id: "2", name: "office", dnsName: "", ips: ["100.65.0.2"],
                               os: "iPadOS", online: true, exitNodeOption: false, exitNode: false,
                               selfDevice: false, rxBytes: 0, txBytes: 0, relay: "", directAddress: "")
        precondition(sameID.symbol == "ipad")
        precondition(ZPeerProbe.retainedIDs(from: devices, to: [sameID, devices[4], devices[0]]) == ["5"])
        precondition(ZPeerProbe.retainedIDs(from: devices, to: [peer("2","office",online:false)]).isEmpty)
        precondition(ZPeerProbe.retainedIDs(from: [sameID], to: []).isEmpty)
        let sample = ZTrafficSample(uptime: 8, rx: 120, tx: 45)
        let rate = sample.rate(since: ZTrafficSample(uptime: 6, rx: 40, tx: 15))
        precondition(rate?.download == 40 && rate?.upload == 15)
        for t in [1.0, 7.5, 9.0] {
            precondition(sample.rate(since: ZTrafficSample(uptime: t, rx: 0, tx: 0)) == nil)
        }
        precondition(sample.rate(since: ZTrafficSample(uptime: 6, rx: 150, tx: 0)) == nil)
        precondition(sample.rate(since: ZTrafficSample(uptime: 6, rx: 0, tx: 55)) == nil)
        print("PASS: device directory, aliases, compound search, favorites, filters and traffic sampling")
    }
}
