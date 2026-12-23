import Foundation
import Network

func assertEqual<T: Equatable>(_ lhs: T, _ rhs: T, _ label: String) {
    guard lhs == rhs else {
        fputs("FAIL [\(label)]: expected \(rhs), got \(lhs)\n", stderr)
        exit(1)
    }
}

func assertTrue(_ cond: Bool, _ label: String) {
    guard cond else {
        fputs("FAIL [\(label)]\n", stderr)
        exit(1)
    }
}

// 1. Subnet validation & config persistence (0600)
assertTrue(LocalHotspotConfig.isValidSubnetBase("192.168.137"), "valid 192.168")
assertTrue(LocalHotspotConfig.isValidSubnetBase("10.88.1"), "valid 10.x")
assertTrue(!LocalHotspotConfig.isValidSubnetBase("8.8.8"), "reject public subnet")
assertTrue(!LocalHotspotConfig.isValidSubnetBase("172.32.1"), "reject non-RFC1918")

let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("djonehub-hotspot-probe-\(UUID().uuidString)")
defer { try? FileManager.default.removeItem(at: tmpDir) }
let cfgURL = tmpDir.appendingPathComponent("hotspot.json")
let store = LocalHotspotConfigStore(configURL: cfgURL)
let cfg = LocalHotspotConfig(ssid: "DJOneHub-Test", password: "StrongPassword123", powerProfile: .lowPower)
try! store.save(cfg)
assertEqual(store.load(), cfg, "config round-trip")
let perms = (try! FileManager.default.attributesOfItem(atPath: cfgURL.path)[.posixPermissions] as? NSNumber)?.intValue
assertEqual(perms, 0o600, "config 0600 permissions")

// 2. NAT & AirPort InternetSharing dictionary (regression guard against WEP104 0x20)
let mgr = HotspotManager(configStore: store)
assertEqual(mgr.resolveNonConflictingSubnet(preferredBase: "192.168.137", upstreamIP: "192.168.225.25"), "192.168.137", "no conflict")
assertTrue(mgr.resolveNonConflictingSubnet(preferredBase: "192.168.137", upstreamIP: "192.168.137.10") != "192.168.137", "avoid conflict")

let upstream = HotspotUpstreamService(
    serviceID: "SVC-1", name: "Baiwang", bsdName: "en7", interfaceType: "Ethernet",
    ipv4Address: "192.168.225.25", isActive: true, isVPN: false, isWiFi: false
)
let nat = HotspotManager.buildNATDictionary(config: cfg, upstreamService: upstream, enable: true, wifiInterfaceName: "en1")
assertEqual(nat["Enabled"] as? Int, 1, "NAT enabled")
assertEqual(nat["SharingDevices"] as? [String], ["en1"], "dynamic Wi-Fi BSD name")
let ap = nat["AirPort"] as? [String: Any]
assertEqual(ap?["SecurityType"] as? String, "WPA2 Personal", "WPA2 security")
assertTrue(ap?["40BitEncrypt"] == nil, "must omit legacy 40BitEncrypt")

let repaired = HotspotManager.buildAirPortInternetSharingDictionary(config: cfg, existing: ["SecurityType": "WEP104 SharedKey"])
assertEqual(repaired["SecurityType"] as? String, "WPA2 Personal", "repair legacy WEP")

// 3. DHCP lease parser & multicast dedup guard
let leases = HotspotDHCPLeaseParser.parse("{\nname=OPPO-Find\nip_address=192.168.137.2\nhw_address=1,aa:bb:cc:dd:ee:ff\nlease=0x694a0000\n}\n")
assertEqual(leases.count, 1, "DHCP lease count")
assertEqual(leases[0].name, "OPPO-Find", "DHCP lease name")

let dedup = HotspotPacketDedupCache(ttlSeconds: 0.3, maxEntries: 32)
let payload: [UInt8] = Array("M-SEARCH * HTTP/1.1".utf8)
let fp = payload.withUnsafeBufferPointer { HotspotPacketDedupCache.fingerprint(port: 10150, payload: $0) }
assertTrue(dedup.markIfFresh(hash: fp, now: 10.0), "fresh packet")
assertTrue(!dedup.markIfFresh(hash: fp, now: 10.1), "drop duplicate within TTL")
assertTrue(dedup.markIfFresh(hash: fp, now: 10.5), "accept after TTL")

// 4. Wi-Fi QR escaping & image generation
let qrPayload = HotspotQRCodeGenerator.wifiPayload(ssid: "DJ:One;Hub", password: #"p@ss\,w"rd"#)
assertEqual(qrPayload, #"WIFI:T:WPA;S:DJ\:One\;Hub;P:p@ss\\\,w\"rd;;"#, "QR payload escaping")
assertTrue(HotspotQRCodeGenerator.renderNSImage(from: qrPayload, size: 128) != nil, "QR NSImage render")

// 5. Scoped local TCP port forwarder end-to-end echo
let q = DispatchQueue(label: "probe.echo")
let echoParams = NWParameters.tcp
echoParams.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
let echoListener = try! NWListener(using: echoParams)
let readySem = DispatchSemaphore(value: 0)
echoListener.stateUpdateHandler = { if case .ready = $0 { readySem.signal() } }
echoListener.newConnectionHandler = { conn in
    conn.start(queue: q)
    conn.receive(minimumIncompleteLength: 1, maximumLength: 1024) { data, _, _, _ in
        if let data { conn.send(content: data, completion: .contentProcessed { _ in conn.cancel() }) }
    }
}
echoListener.start(queue: q)
assertTrue(readySem.wait(timeout: .now() + 3) == .success, "echo listener ready")
let targetPort = echoListener.port!.rawValue
let fwdPort: UInt16 = targetPort < 60000 ? targetPort + 19 : targetPort - 19
let fwd = HotspotLocalPortForwarder()
assertTrue(fwd.startForwarding(bindHost: "127.0.0.1", rule: HotspotExposedPort(listenPort: fwdPort, targetPort: targetPort, label: "Probe")), "forwarder start")
Thread.sleep(forTimeInterval: 0.25)

let replySem = DispatchSemaphore(value: 0)
var echoed: String?
let client = NWConnection(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: fwdPort)!, using: .tcp)
client.stateUpdateHandler = { state in
    if case .ready = state {
        client.send(content: Data("DJONEHUB_HOTSPOT_OK".utf8), completion: .contentProcessed { _ in
            client.receive(minimumIncompleteLength: 1, maximumLength: 1024) { data, _, _, _ in
                echoed = data.flatMap { String(data: $0, encoding: .utf8) }
                replySem.signal()
            }
        })
    }
}
client.start(queue: q)
assertTrue(replySem.wait(timeout: .now() + 3) == .success, "forwarder echo reply")
assertEqual(echoed, "DJONEHUB_HOTSPOT_OK", "forwarder echo payload")
client.cancel()
fwd.stopAll()
echoListener.cancel()

// 6. Live inspector sanity check (dynamic Wi-Fi interface + doctor)
let insp = HotspotNetworkInspector()
assertTrue(!insp.wifiInterfaceName().isEmpty, "wifi interface non-empty")
let doc = HotspotNetworkDoctor(inspector: insp).runFullCheck(config: cfg, relayStats: nil)
assertTrue(!doc.items.isEmpty, "doctor report non-empty")

print("HotspotProbe: ALL CHECKS PASSED (wifi=\(insp.wifiInterfaceName()), checks=\(doc.items.count))")
