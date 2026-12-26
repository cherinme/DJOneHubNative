import AppKit
import CoreWLAN
import Darwin
import Foundation
import IOBluetooth
import SystemConfiguration

struct HotspotShellResult: Sendable {
    let exitCode: Int32
    let stdout: String
    let stderr: String
}

enum HotspotShellHelper {
    private final class DataBox: @unchecked Sendable {
        var data = Data()
    }

    @discardableResult
    static func run(_ executable: String, arguments: [String] = [], timeoutSeconds: TimeInterval = 10) -> HotspotShellResult {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = arguments

        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        do {
            try proc.run()
        } catch {
            return HotspotShellResult(exitCode: -1, stdout: "", stderr: error.localizedDescription)
        }

        try? outPipe.fileHandleForWriting.close()
        try? errPipe.fileHandleForWriting.close()

        let outBox = DataBox()
        let errBox = DataBox()
        let group = DispatchGroup()

        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            outBox.data = (try? outPipe.fileHandleForReading.readToEnd()) ?? Data()
            group.leave()
        }
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            errBox.data = (try? errPipe.fileHandleForReading.readToEnd()) ?? Data()
            group.leave()
        }

        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while proc.isRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        if proc.isRunning {
            proc.terminate()
        }
        proc.waitUntilExit()
        _ = group.wait(timeout: .now() + .seconds(2))

        try? outPipe.fileHandleForReading.close()
        try? errPipe.fileHandleForReading.close()

        return HotspotShellResult(
            exitCode: proc.terminationStatus,
            stdout: String(decoding: outBox.data, as: UTF8.self),
            stderr: String(decoding: errBox.data, as: UTF8.self)
        )
    }
}

final class HotspotNetworkInspector: @unchecked Sendable {
    static let natPlistPath = "/Library/Preferences/SystemConfiguration/com.apple.nat.plist"
    static let airportPrefsPlistPath = "/Library/Preferences/SystemConfiguration/com.apple.airport.preferences.plist"
    static let dhcpLeasesPath = "/var/db/dhcpd_leases"

    func interfaceIPv4Map() -> [String: HotspotInterfaceIPv4Info] {
        var result: [String: HotspotInterfaceIPv4Info] = [:]
        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPtr) == 0, let first = ifaddrPtr else { return result }
        defer { freeifaddrs(ifaddrPtr) }

        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let current = cursor {
            defer { cursor = current.pointee.ifa_next }
            guard let sa = current.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) else {
                continue
            }
            let name = String(cString: current.pointee.ifa_name)
            var ipBuf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            var sin = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
            inet_ntop(AF_INET, &sin.sin_addr, &ipBuf, socklen_t(INET_ADDRSTRLEN))
            let ip = String(cString: ipBuf)

            var mask = "255.255.255.0"
            if let netmaskPtr = current.pointee.ifa_netmask {
                var maskBuf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                var msin = netmaskPtr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
                inet_ntop(AF_INET, &msin.sin_addr, &maskBuf, socklen_t(INET_ADDRSTRLEN))
                mask = String(cString: maskBuf)
            }

            let flags = Int32(current.pointee.ifa_flags)
            let isUp = (flags & IFF_UP) != 0
            let isRunning = (flags & IFF_RUNNING) != 0
            if result[name] == nil || result[name]?.ip.hasPrefix("169.254.") == true {
                result[name] = HotspotInterfaceIPv4Info(name: name, ip: ip, netmask: mask, isUp: isUp, isRunning: isRunning)
            }
        }
        return result
    }

    func wifiInterfaceName() -> String {
        if let name = CWWiFiClient.shared().interface()?.interfaceName, !name.isEmpty {
            return name
        }
        if let all = SCNetworkInterfaceCopyAll() as? [SCNetworkInterface] {
            for iface in all {
                let type = (SCNetworkInterfaceGetInterfaceType(iface) as String?) ?? ""
                if type == (kSCNetworkInterfaceTypeIEEE80211 as String),
                   let bsd = SCNetworkInterfaceGetBSDName(iface) as String?,
                   !bsd.isEmpty {
                    return bsd
                }
            }
        }
        return "en0"
    }

    func isInterfaceCarrierActive(_ name: String) -> Bool {
        HotspotShellHelper.run("/sbin/ifconfig", arguments: [name]).stdout.contains("status: active")
    }

    func listUpstreamCandidates(preferredModuleBSD: String? = nil) -> [HotspotUpstreamService] {
        let ipv4Map = interfaceIPv4Map()
        guard let prefs = SCPreferencesCreate(nil, "DJOneHubHotspot" as CFString, nil) else {
            return []
        }
        // Only enumerate services in the active Network Set (CurrentSet).
        // SCNetworkServiceCopyAll includes orphaned services from other Locations,
        // which causes configd NetworkSharing to reject PrimaryService with
        // "no interface for external service id".
        let services: [SCNetworkService]
        if let currentSet = SCNetworkSetCopyCurrent(prefs),
           let activeServices = SCNetworkSetCopyServices(currentSet) as? [SCNetworkService],
           !activeServices.isEmpty {
            services = activeServices
        } else if let allServices = SCNetworkServiceCopyAll(prefs) as? [SCNetworkService] {
            services = allServices
        } else {
            return []
        }

        let wifiBSD = wifiInterfaceName()
        var list: [HotspotUpstreamService] = []
        for svc in services {
            guard SCNetworkServiceGetEnabled(svc) else { continue }
            guard let sid = SCNetworkServiceGetServiceID(svc) as String? else { continue }
            let name = (SCNetworkServiceGetName(svc) as String?) ?? sid
            let iface = SCNetworkServiceGetInterface(svc)
            let bsd = (iface.flatMap { SCNetworkInterfaceGetBSDName($0) as String? }) ?? ""
            let ifType = (iface.flatMap { SCNetworkInterfaceGetInterfaceType($0) as String? }) ?? "Unknown"
            let hwType = (iface.flatMap { SCNetworkInterfaceGetLocalizedDisplayName($0) as String? }) ?? ""

            let isVPN = ifType.lowercased().contains("vpn")
                || ifType.lowercased().contains("ppp")
                || ifType.lowercased().contains("ipsec")
                || bsd.hasPrefix("utun")
                || bsd.isEmpty
            let isWiFi = ifType == (kSCNetworkInterfaceTypeIEEE80211 as String)
                || hwType.lowercased().contains("wi-fi")
                || (!bsd.isEmpty && bsd == wifiBSD)

            let ipInfo = bsd.isEmpty ? nil : ipv4Map[bsd]
            let isActive = (ipInfo != nil && ipInfo!.isUp && ipInfo!.isRunning && !ipInfo!.ip.hasPrefix("169.254."))
            list.append(HotspotUpstreamService(
                serviceID: sid,
                name: name,
                bsdName: bsd,
                interfaceType: ifType,
                ipv4Address: ipInfo?.ip,
                isActive: isActive,
                isVPN: isVPN,
                isWiFi: isWiFi
            ))
        }

        return list.sorted { a, b in
            if a.isEligibleHotspotUpstream != b.isEligibleHotspotUpstream {
                return a.isEligibleHotspotUpstream
            }
            if let mod = preferredModuleBSD, !mod.isEmpty {
                let aMod = (a.bsdName == mod)
                let bMod = (b.bsdName == mod)
                if aMod != bMod { return aMod }
            }
            if a.isActive != b.isActive {
                return a.isActive
            }
            return a.name < b.name
        }
    }

    func preferredUpstream(configuredID: String?, preferredModuleBSD: String? = nil) -> HotspotUpstreamService? {
        let all = listUpstreamCandidates(preferredModuleBSD: preferredModuleBSD)
        if let id = configuredID, !id.isEmpty,
           let match = all.first(where: { $0.serviceID == id || $0.bsdName == id || $0.name == id }),
           match.isEligibleHotspotUpstream {
            return match
        }
        if let mod = preferredModuleBSD, !mod.isEmpty,
           let modSvc = all.first(where: { $0.isEligibleHotspotUpstream && $0.bsdName == mod && $0.isActive }) {
            return modSvc
        }
        if let active = all.first(where: { $0.isEligibleHotspotUpstream && $0.isActive }) {
            return active
        }
        return all.first(where: { $0.isEligibleHotspotUpstream })
    }

    func readNATSnapshot() -> HotspotNATSnapshot {
        guard FileManager.default.fileExists(atPath: Self.natPlistPath),
              let dict = NSDictionary(contentsOfFile: Self.natPlistPath) as? [String: Any],
              let nat = dict["NAT"] as? [String: Any] else {
            return HotspotNATSnapshot(
                exists: false, enabled: false, primaryService: nil, sharingDevices: [],
                subnetStart: nil, subnetEnd: nil, subnetMask: nil,
                airPortSSID: nil, airPortChannel: nil, airPortSecurity: nil
            )
        }
        let enabledVal = (nat["Enabled"] as? NSNumber)?.boolValue ?? false
        let primary = nat["PrimaryService"] as? String
        let devices = (nat["SharingDevices"] as? [String]) ?? []
        let start = nat["SharingNetworkNumberStart"] as? String
        let end = nat["SharingNetworkNumberEnd"] as? String
        let mask = nat["SharingNetworkMask"] as? String
        let airport = nat["AirPort"] as? [String: Any]
        let ssid = airport?["NetworkName"] as? String
        let channel = (airport?["Channel"] as? NSNumber)?.intValue
        let security = airport?["SecurityType"] as? String

        return HotspotNATSnapshot(
            exists: true, enabled: enabledVal, primaryService: primary, sharingDevices: devices,
            subnetStart: start, subnetEnd: end, subnetMask: mask,
            airPortSSID: ssid, airPortChannel: channel, airPortSecurity: security
        )
    }

    func readAirPortInternetSharingSnapshot() -> HotspotAirPortSharingSnapshot {
        guard FileManager.default.fileExists(atPath: Self.airportPrefsPlistPath),
              let dict = NSDictionary(contentsOfFile: Self.airportPrefsPlistPath) as? [String: Any],
              let isDict = dict["InternetSharing"] as? [String: Any] else {
            return HotspotAirPortSharingSnapshot(exists: false, ssid: nil, channel: nil, securityType: nil)
        }
        return HotspotAirPortSharingSnapshot(
            exists: true,
            ssid: isDict["SSIDString"] as? String,
            channel: (isDict["Channel"] as? NSNumber)?.intValue,
            securityType: isDict["SecurityType"] as? String
        )
    }

    func findActiveHotspotBridge() -> HotspotInterfaceIPv4Info? {
        let map = interfaceIPv4Map()
        for idx in 100...109 {
            let name = "bridge\(idx)"
            if let info = map[name], info.isUp && info.isRunning {
                return info
            }
        }
        return nil
    }

    func detectHotspotStatus() -> HotspotRuntimeStatus {
        let client = CWWiFiClient.shared()
        let wifiBSD = wifiInterfaceName()
        let iface = client.interface(withName: wifiBSD) ?? client.interface()
        let powerOn = iface?.powerOn() ?? false
        let modeRaw = iface?.interfaceMode() ?? .none
        let modeStr: String
        switch modeRaw {
        case .hostAP: modeStr = "HostAP"
        case .station: modeStr = "Station"
        case .IBSS: modeStr = "IBSS"
        case .none: modeStr = "Off"
        @unknown default: modeStr = "Unknown(\(modeRaw.rawValue))"
        }

        let wlanCh = iface?.wlanChannel()
        let chNum = wlanCh?.channelNumber
        let bandDesc: String
        if let ch = wlanCh {
            switch ch.channelBand {
            case .band2GHz: bandDesc = "2.4 GHz"
            case .band5GHz: bandDesc = "5 GHz"
            case .band6GHz: bandDesc = "6 GHz"
            default: bandDesc = "未知频段"
            }
        } else {
            bandDesc = "-"
        }
        let widthMHz: Int?
        if let ch = wlanCh {
            switch ch.channelWidth {
            case .width20MHz: widthMHz = 20
            case .width40MHz: widthMHz = 40
            case .width80MHz: widthMHz = 80
            case .width160MHz: widthMHz = 160
            default: widthMHz = nil
            }
        } else {
            widthMHz = nil
        }

        let txPower = iface?.transmitPower() ?? 0
        let apActive = isInterfaceCarrierActive("ap1")
        let bridge = findActiveHotspotBridge()
        let nat = readNATSnapshot()
        let ssid = iface?.ssid() ?? nat.airPortSSID
        let running = (nat.enabled && (bridge != nil || apActive)) || (modeRaw == .hostAP)

        return HotspotRuntimeStatus(
            wifiInterfaceName: wifiBSD,
            wifiPowerOn: powerOn,
            wifiInterfaceMode: modeStr,
            apInterfaceActive: apActive,
            bridgeInterface: bridge?.name,
            bridgeIPv4: bridge?.ip,
            bridgeNetmask: bridge?.netmask,
            activeSSID: ssid,
            channelNumber: chNum ?? nat.airPortChannel,
            bandDescription: bandDesc,
            channelWidthMHz: widthMHz,
            transmitPowerMW: txPower,
            natSnapshot: nat,
            isHotspotRunning: running
        )
    }

    func listConnectedClients(bridgeInterface: String? = nil, subnetPrefix: String? = nil) -> [HotspotConnectedClient] {
        guard let activeBridge = bridgeInterface ?? findActiveHotspotBridge()?.name else {
            return []
        }
        let prefix: String?
        if let sp = subnetPrefix {
            prefix = sp.hasSuffix(".") ? sp : "\(sp)."
        } else if let bip = findActiveHotspotBridge()?.ip {
            let parts = bip.split(separator: ".")
            prefix = parts.count == 4 ? "\(parts[0]).\(parts[1]).\(parts[2])." : nil
        } else {
            prefix = nil
        }

        var arpMap: [String: String] = [:]
        let arpOut = HotspotShellHelper.run("/usr/sbin/arp", arguments: ["-an", "-i", activeBridge]).stdout
        for line in arpOut.components(separatedBy: .newlines) {
            guard let lParen = line.firstIndex(of: "("),
                  let rParen = line.firstIndex(of: ")"),
                  lParen < rParen else { continue }
            let ip = String(line[line.index(after: lParen)..<rParen])
            if let atRange = line.range(of: " at ") {
                let afterAt = line[atRange.upperBound...]
                let mac = String(afterAt.prefix(while: { $0 != " " }))
                if mac != "(incomplete)" && mac != "ff:ff:ff:ff:ff:ff" {
                    arpMap[ip] = mac.lowercased()
                }
            }
        }

        var leasesByIP: [String: HotspotDHCPLeaseRecord] = [:]
        if let content = try? String(contentsOfFile: Self.dhcpLeasesPath, encoding: .utf8) {
            let now = Date()
            for lease in HotspotDHCPLeaseParser.parse(content) {
                if let p = prefix, !lease.ipAddress.hasPrefix(p) { continue }
                if let exp = lease.leaseExpiry, exp < now, arpMap[lease.ipAddress] == nil { continue }
                leasesByIP[lease.ipAddress] = lease
            }
        }

        var clients: [HotspotConnectedClient] = []
        var seenIPs = Set<String>()

        for (ip, mac) in arpMap {
            if let p = prefix, !ip.hasPrefix(p) { continue }
            if ip.hasSuffix(".1") || ip.hasSuffix(".255") { continue }
            let lease = leasesByIP[ip]
            clients.append(HotspotConnectedClient(
                ipAddress: ip,
                macAddress: mac,
                hostname: lease?.name ?? "已连接设备",
                leaseExpiry: lease?.leaseExpiry,
                isAliveInARP: true
            ))
            seenIPs.insert(ip)
        }

        for (ip, lease) in leasesByIP where !seenIPs.contains(ip) {
            if ip.hasSuffix(".1") || ip.hasSuffix(".255") { continue }
            clients.append(HotspotConnectedClient(
                ipAddress: ip,
                macAddress: lease.hwAddress,
                hostname: lease.name,
                leaseExpiry: lease.leaseExpiry,
                isAliveInARP: false
            ))
        }

        return clients.sorted { $0.ipAddress < $1.ipAddress }
    }

    func detectVPNAndRoutes(hotspotSubnetBase: String) -> HotspotRouteConflictInfo {
        let store = SCDynamicStoreCreate(nil, "DJOneHubHotspot" as CFString, nil, nil)
        let globalIPv4 = store.flatMap {
            SCDynamicStoreCopyValue($0, "State:/Network/Global/IPv4" as CFString) as? [String: Any]
        }
        let primaryIf = globalIPv4?["PrimaryInterface"] as? String
        let primarySvc = globalIPv4?["PrimaryService"] as? String

        let ipv4Map = interfaceIPv4Map()
        let activeTuns = ipv4Map.values
            .filter { $0.name.hasPrefix("utun") && $0.isUp && $0.isRunning }
            .map { HotspotTUNInterfaceInfo(name: $0.name, ip: $0.ip) }
            .sorted { $0.name < $1.name }

        let testIP = "\(hotspotSubnetBase).2"
        let routeOut = HotspotShellHelper.run("/sbin/route", arguments: ["-n", "get", testIP]).stdout
        var routeIf: String?
        for line in routeOut.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("interface:") {
                routeIf = trimmed.replacingOccurrences(of: "interface:", with: "").trimmingCharacters(in: .whitespaces)
            }
        }

        let bridge = findActiveHotspotBridge()
        let conflict: Bool
        if let bridgeName = bridge?.name {
            conflict = (routeIf != nil && routeIf != bridgeName)
        } else {
            conflict = (routeIf?.hasPrefix("utun") == true)
        }

        return HotspotRouteConflictInfo(
            globalPrimaryInterface: primaryIf,
            globalPrimaryService: primarySvc,
            activeTUNInterfaces: activeTuns,
            hotspotRouteInterface: routeIf,
            hasRouteConflict: conflict
        )
    }

    // MARK: - HostAP Keychain Metadata & Password Sync Detection

    func readHostAPKeychainModDate(wifiBSD: String? = nil) -> String? {
        let bsd = wifiBSD ?? wifiInterfaceName()
        let swapService = "com.apple.network.wlan.swap.ssid.\(bsd)"
        let res = HotspotShellHelper.run(
            "/usr/bin/security",
            arguments: ["find-generic-password", "-s", swapService, "/Library/Keychains/System.keychain"],
            timeoutSeconds: 5
        )
        guard res.exitCode == 0 else { return nil }
        return Self.parseKeychainModDate(res.stdout)
    }

    static func parseKeychainModDate(_ securityOutput: String) -> String? {
        for attr in ["mdat", "cdat"] {
            let pattern = "\"\(attr)\"<timedate>=.*?\"([0-9]{14}Z)"
            if let regex = try? NSRegularExpression(pattern: pattern),
               let match = regex.firstMatch(
                in: securityOutput,
                range: NSRange(securityOutput.startIndex..., in: securityOutput)
               ),
               let range = Range(match.range(at: 1), in: securityOutput) {
                return String(securityOutput[range])
            }
        }
        return nil
    }

    func detectPasswordSyncState(config: LocalHotspotConfig) -> HotspotPasswordSyncState {
        guard let modDate = readHostAPKeychainModDate() else {
            return .systemNotConfigured
        }
        if config.passwordModifiedLocally {
            return .outOfSync(systemModDate: modDate)
        }
        let apSnap = readAirPortInternetSharingSnapshot()
        if let apSSID = apSnap.ssid, !apSSID.isEmpty, apSSID != config.ssid {
            return .outOfSync(systemModDate: modDate)
        }
        if let lastSynced = config.lastSyncedKeychainModDate, lastSynced == modDate {
            return .synced
        }
        return .outOfSync(systemModDate: modDate)
    }

    // MARK: - Active Proxy TUN & Local Proxy Port Detection

    func listProxyTUNCandidates() -> [HotspotProxyTUNInterface] {
        let ipv4Map = interfaceIPv4Map()
        let utuns = ipv4Map.values.filter { $0.name.hasPrefix("utun") && $0.isUp && $0.isRunning }
        guard !utuns.isEmpty else { return [] }

        let routeOut = HotspotShellHelper.run("/usr/sbin/netstat", arguments: ["-rn", "-f", "inet"]).stdout
        var defaultRouteIfs = Set<String>()
        var fakeIPRouteIfs = Set<String>()
        for line in routeOut.components(separatedBy: .newlines) {
            let cols = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            guard cols.count >= 4 else { continue }
            let dest = cols[0]
            let flags = cols[2]
            let netif = cols[3]
            guard netif.hasPrefix("utun") else { continue }
            if (dest == "default" && !flags.contains("I")) || dest == "0/1" || dest == "128.0/1" {
                defaultRouteIfs.insert(netif)
            }
            if dest.hasPrefix("198.18") || dest.hasPrefix("198.19") {
                fakeIPRouteIfs.insert(netif)
            }
        }

        let dnsOut = HotspotShellHelper.run("/usr/sbin/scutil", arguments: ["--dns"]).stdout
        var dnsIfs = Set<String>()
        if let regex = try? NSRegularExpression(pattern: #"\((utun\d+)\)"#) {
            for match in regex.matches(in: dnsOut, range: NSRange(dnsOut.startIndex..., in: dnsOut)) {
                if let r = Range(match.range(at: 1), in: dnsOut) {
                    dnsIfs.insert(String(dnsOut[r]))
                }
            }
        }

        let candidates = utuns.map { info -> HotspotProxyTUNInterface in
            let isFakeIP = info.ip.hasPrefix("198.18.") || info.ip.hasPrefix("198.19.") || fakeIPRouteIfs.contains(info.name)
            return HotspotProxyTUNInterface(
                name: info.name,
                ip: info.ip,
                isDefaultRoute: defaultRouteIfs.contains(info.name),
                isFakeIPRange: isFakeIP,
                isDNSInterface: dnsIfs.contains(info.name)
            )
        }

        return candidates.sorted { a, b in
            if a.isFakeIPRange != b.isFakeIPRange { return a.isFakeIPRange }
            if a.isDefaultRoute != b.isDefaultRoute { return a.isDefaultRoute }
            if a.isDNSInterface != b.isDNSInterface { return a.isDNSInterface }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }

    func preferredProxyTUN(configuredName: String?) -> HotspotProxyTUNInterface? {
        let all = listProxyTUNCandidates()
        if let configured = configuredName?.trimmingCharacters(in: .whitespacesAndNewlines),
           !configured.isEmpty,
           let match = all.first(where: { $0.name == configured }) {
            return match
        }
        return all.first(where: { $0.isLikelyProxyTUN }) ?? all.first
    }

    func detectLocalProxies(listeners: [HotspotLocalListener]? = nil) -> [HotspotProxyCandidate] {
        var results: [HotspotProxyCandidate] = []
        var seenPorts = Set<UInt16>()

        if let proxies = SCDynamicStoreCopyProxies(nil) as? [String: Any] {
            let entries: [(String, String, String, String)] = [
                ("HTTP", "HTTPEnable", "HTTPProxy", "HTTPPort"),
                ("HTTPS", "HTTPSEnable", "HTTPSProxy", "HTTPSPort"),
                ("SOCKS5", "SOCKSEnable", "SOCKSProxy", "SOCKSPort"),
            ]
            for (kind, enableKey, hostKey, portKey) in entries {
                let enabled = (proxies[enableKey] as? NSNumber)?.boolValue ?? false
                guard enabled,
                      let host = proxies[hostKey] as? String, !host.isEmpty,
                      let portNum = (proxies[portKey] as? NSNumber)?.intValue,
                      portNum > 0, portNum <= 65535 else { continue }
                let port = UInt16(portNum)
                if seenPorts.insert(port).inserted {
                    results.append(HotspotProxyCandidate(
                        kind: kind,
                        host: host,
                        port: port,
                        processName: "系统代理",
                        fromSystemProxy: true
                    ))
                }
            }
        }

        let knownProcesses = [
            "clash", "mihomo", "surge", "quantumult", "v2ray", "xray",
            "sing-box", "shadow", "loon", "stash", "nekoray", "hiddify",
            "proxyman", "charles", "privoxy", "tinyproxy"
        ]
        let knownPorts: Set<UInt16> = [7890, 7891, 7897, 6152, 6153, 9090, 1080, 1087, 10808, 10809, 8888, 8118, 20171]
        let allListeners = listeners ?? scanListeners()

        for svc in allListeners where svc.proto == "TCP" {
            let lowerProc = svc.processName.lowercased()
            let procMatches = knownProcesses.contains { lowerProc.contains($0) }
            let portMatches = knownPorts.contains(svc.port)
            guard procMatches || portMatches else { continue }
            guard seenPorts.insert(svc.port).inserted else { continue }
            let kind: String
            switch svc.port {
            case 1080, 6153, 7891, 10808: kind = "SOCKS5"
            case 7890, 7897: kind = "Mixed"
            default: kind = "HTTP/Proxy"
            }
            results.append(HotspotProxyCandidate(
                kind: kind,
                host: svc.isLoopbackOnly ? "127.0.0.1" : svc.bindAddress,
                port: svc.port,
                processName: svc.processName,
                fromSystemProxy: false
            ))
        }

        return results
    }

    func scanListeners() -> [HotspotLocalListener] {
        var listeners: [HotspotLocalListener] = []
        var seen = Set<String>()

        let lsofRes = HotspotShellHelper.run("/usr/sbin/lsof", arguments: ["-nP", "-iTCP", "-sTCP:LISTEN"])
        for listener in Self.parseLsofOutput(lsofRes.stdout) {
            let key = "\(listener.proto)-\(listener.bindAddress)-\(listener.port)-\(listener.pid)"
            if seen.insert(key).inserted {
                listeners.append(listener)
            }
        }

        for proto in ["tcp", "udp"] {
            let res = HotspotShellHelper.run("/usr/sbin/netstat", arguments: ["-anv", "-p", proto])
            guard !res.stdout.isEmpty else { continue }
            for listener in Self.parseNetstatOutput(res.stdout, proto: proto) {
                let key = "\(listener.proto)-\(listener.bindAddress)-\(listener.port)-\(listener.pid)"
                if seen.insert(key).inserted {
                    listeners.append(listener)
                }
            }
        }

        return listeners.sorted { ($0.port, $0.processName) < ($1.port, $1.processName) }
    }

    func detectOPlusConnectStatus(listeners: [HotspotLocalListener]? = nil) -> HotspotOPlusConnectStatus {
        let installed = FileManager.default.fileExists(atPath: "/Applications/O+Connect.app")
        let psOut = HotspotShellHelper.run("/bin/ps", arguments: ["-ax", "-o", "pid=,comm="]).stdout
        var daemonPID: Int?
        var uiRunning = false
        for raw in psOut.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            let lower = line.lowercased()
            if lower.contains("o+connect service") {
                if let sp = line.firstIndex(of: " "), let pid = Int(line[..<sp]) {
                    daemonPID = pid
                }
            } else if lower.contains("o+connect.app/contents/macos/o+connect") {
                uiRunning = true
            }
        }

        let all = listeners ?? scanListeners()
        let tcp10152OK = Self.isLocalTCPPortListening(10152, in: all)
            || (daemonPID != nil && Self.isLocalTCPPortBoundPassively(10152))
        let oppoPorts = all.filter {
            $0.processName.lowercased().contains("o+connect")
                || $0.processName.lowercased().contains("oppo")
                || (daemonPID != nil && $0.pid == daemonPID)
        }

        return HotspotOPlusConnectStatus(
            appInstalled: installed,
            daemonRunning: daemonPID != nil,
            daemonPID: daemonPID,
            uiAppRunning: uiRunning,
            scpPort10152Reachable: tcp10152OK,
            discoveredPorts: oppoPorts
        )
    }

    /// Passively checks whether a local TCP port is in `LISTEN` state from the already-collected
    /// `lsof`/`netstat` listener snapshot.
    static func isLocalTCPPortListening(_ port: UInt16, in listeners: [HotspotLocalListener]) -> Bool {
        listeners.contains { $0.proto == "TCP" && $0.port == port }
    }

    /// Passively checks whether a local TCP port is already bound by attempting a non-reusable
    /// `bind(0.0.0.0:port)` (never calling `listen()` or `connect()`).
    ///
    /// Why not `connect()`? `O+Connect Service` (TCP 10152) leaks an accepted socket FD every time
    /// a probe connects and disconnects without completing the SCP handshake, eventually hitting
    /// `Too many open files (os error 24)`, permanently killing `/tmp/oplus-dsp-ipc` and breaking
    /// O+Connect pairing QR code generation. `bind()` checks kernel port ownership in microseconds
    /// without sending packets, touching the accept queue, or leaking any FDs.
    static func isLocalTCPPortBoundPassively(_ port: UInt16) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr = in_addr(s_addr: INADDR_ANY)

        errno = 0
        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                bind(fd, saPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if rc == 0 { return false }
        return errno == EADDRINUSE
    }

    static func parseLsofOutput(_ output: String) -> [HotspotLocalListener] {
        var listeners: [HotspotLocalListener] = []
        for rawLine in output.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("COMMAND") else { continue }
            let cols = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            guard cols.count >= 9, cols[7] == "TCP" || cols[7] == "UDP" else { continue }
            let procName = cols[0].replacingOccurrences(of: "\\x20", with: " ")
            guard let pid = Int(cols[1]) else { continue }
            let endpoint = cols[8]
            guard let colonIdx = endpoint.lastIndex(of: ":") else { continue }
            var host = String(endpoint[..<colonIdx])
            if host.hasPrefix("[") && host.hasSuffix("]") {
                host = String(host.dropFirst().dropLast())
            }
            let portStr = String(endpoint[endpoint.index(after: colonIdx)...])
            guard let port = UInt16(portStr), port > 0 else { continue }
            listeners.append(HotspotLocalListener(
                proto: cols[7],
                bindAddress: host,
                port: port,
                processName: procName,
                pid: pid
            ))
        }
        return listeners
    }

    static func parseNetstatOutput(_ output: String, proto: String) -> [HotspotLocalListener] {
        var listeners: [HotspotLocalListener] = []
        for line in output.components(separatedBy: .newlines) {
            let cols = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            if proto == "tcp" {
                guard cols.count >= 9, cols[5] == "LISTEN" else { continue }
            } else {
                guard cols.count >= 8, cols[0].hasPrefix("udp") else { continue }
            }
            let localAddr = cols[3]
            guard let lastDot = localAddr.lastIndex(of: ".") else { continue }
            let host = String(localAddr[..<lastDot])
            let portStr = String(localAddr[localAddr.index(after: lastDot)...])
            guard let port = UInt16(portStr), port > 0 else { continue }

            let procField = extractProcessAndPID(from: line)
            listeners.append(HotspotLocalListener(
                proto: proto.uppercased(),
                bindAddress: host,
                port: port,
                processName: procField.name,
                pid: procField.pid
            ))
        }
        return listeners
    }

    private static func extractProcessAndPID(from netstatLine: String) -> (name: String, pid: Int) {
        let pattern = #"([A-Za-z0-9_+.\- ()]+):(\d+)\s+[0-9a-fA-F]{4,8}\s+"#
        if let regex = try? NSRegularExpression(pattern: pattern),
           let match = regex.firstMatch(in: netstatLine, range: NSRange(netstatLine.startIndex..., in: netstatLine)),
           let nameRange = Range(match.range(at: 1), in: netstatLine),
           let pidRange = Range(match.range(at: 2), in: netstatLine),
           let pid = Int(netstatLine[pidRange]) {
            let rawName = String(netstatLine[nameRange]).trimmingCharacters(in: .whitespaces)
            var cleanName = rawName
                .components(separatedBy: "  ")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
                .last ?? rawName
            cleanName = cleanName.replacingOccurrences(of: #"^(\d+\s+)+"#, with: "", options: .regularExpression)
            return (cleanName, pid)
        }
        return ("unknown", 0)
    }
}

// MARK: - Hotspot Manager (SCPreferences + Privileged Elevation)

final class HotspotManager: @unchecked Sendable {
    static let privilegedFlag = "--hotspot-apply-nat"
    static let syncPasswordFlag = "--hotspot-sync-password"
    static let applyProxyFlag = "--hotspot-apply-proxy"
    static let proxyPFAnchor = "com.apple/900.djonehub-hotspot"

    let inspector: HotspotNetworkInspector
    let configStore: LocalHotspotConfigStore

    init(inspector: HotspotNetworkInspector = HotspotNetworkInspector(),
         configStore: LocalHotspotConfigStore = LocalHotspotConfigStore()) {
        self.inspector = inspector
        self.configStore = configStore
    }

    /// Handles privileged hotspot CLI invocations before SwiftUI launches:
    ///   - `--hotspot-apply-nat <enable|disable> --config <path> [--module-if <bsd>]`
    ///   - `--hotspot-sync-password <push|pull> --config <path>`
    ///   - `--hotspot-apply-proxy <enable|disable> --config <path>`
    /// Returns an exit status if handled, or `nil` for normal app startup.
    static func handlePrivilegedCLIIfRequested(arguments: [String] = CommandLine.arguments) -> Int32? {
        var configPath: String?
        if let cfgIdx = arguments.firstIndex(of: "--config"), cfgIdx + 1 < arguments.count {
            configPath = arguments[cfgIdx + 1]
        }
        let store = configPath.map { LocalHotspotConfigStore(configURL: URL(fileURLWithPath: $0)) }
            ?? LocalHotspotConfigStore()
        let manager = HotspotManager(configStore: store)

        if let flagIdx = arguments.firstIndex(of: privilegedFlag) {
            let action = (flagIdx + 1 < arguments.count) ? arguments[flagIdx + 1] : ""
            guard action == "enable" || action == "disable" else {
                fputs("Invalid action for \(privilegedFlag): expected enable or disable\n", stderr)
                return 1
            }
            var moduleBSD: String?
            if let modIdx = arguments.firstIndex(of: "--module-if"), modIdx + 1 < arguments.count {
                moduleBSD = arguments[modIdx + 1]
            }
            let cfg = store.load()
            let res = manager.applyPrivileged(config: cfg, enable: action == "enable", preferredModuleBSD: moduleBSD)
            return printPrivilegedResult(res)
        }

        if let flagIdx = arguments.firstIndex(of: syncPasswordFlag) {
            let direction = (flagIdx + 1 < arguments.count) ? arguments[flagIdx + 1] : ""
            guard direction == "push" || direction == "pull" else {
                fputs("Invalid action for \(syncPasswordFlag): expected push or pull\n", stderr)
                return 1
            }
            let cfg = store.load()
            let res = manager.syncPasswordPrivileged(config: cfg, pushToSystem: direction == "push")
            return printPrivilegedResult(res)
        }

        if let flagIdx = arguments.firstIndex(of: applyProxyFlag) {
            let action = (flagIdx + 1 < arguments.count) ? arguments[flagIdx + 1] : ""
            guard action == "enable" || action == "disable" else {
                fputs("Invalid action for \(applyProxyFlag): expected enable or disable\n", stderr)
                return 1
            }
            let cfg = store.load()
            let res = manager.applyProxyPrivileged(config: cfg, enable: action == "enable")
            return printPrivilegedResult(res)
        }

        return nil
    }

    private static func printPrivilegedResult(_ res: HotspotActionResult) -> Int32 {
        switch res {
        case .started(let bIf, let bIP, let ch, let band, let syncedPW, let syncedMdat, let appliedTUN):
            print("STARTED:\(bIf):\(bIP):\(ch ?? 0):\(band)")
            if let pw = syncedPW {
                print("SYNCED_PASSWORD:\(Data(pw.utf8).base64EncodedString())")
            }
            if let mdat = syncedMdat {
                print("SYNCED_MDAT:\(mdat)")
            }
            if let tun = appliedTUN {
                print("PROXY_TUN:\(tun)")
            }
            return 0
        case .stopped(let off):
            print("STOPPED:wifiOff=\(off)")
            return 0
        case .passwordSynced(let pw, let mdat, let restarted):
            print("PASSWORD_SYNCED:restarted=\(restarted)")
            if let pw {
                print("SYNCED_PASSWORD:\(Data(pw.utf8).base64EncodedString())")
            }
            if let mdat {
                print("SYNCED_MDAT:\(mdat)")
            }
            return 0
        case .proxyApplied(let tun):
            print("PROXY_APPLIED:\(tun ?? "disabled")")
            return 0
        case .needsInitialWiFiOptionsSetup(let reason):
            print("NEEDS_WIFI_SETUP:\(reason)")
            return 0
        case .requiresAdministrator(let hint):
            fputs("需要管理员权限：\(hint)\n", stderr)
            return 2
        case .failed(let msg):
            fputs("\(msg)\n", stderr)
            return 1
        }
    }

    static func buildProxyPFRules(bridgeInterface: String, subnetCIDR: String, tunInterface: String) -> String {
        """
        no nat on \(tunInterface) inet from \(subnetCIDR) to \(subnetCIDR)
        no nat on \(tunInterface) inet from \(subnetCIDR) to 224.0.0.0/4
        no nat on \(tunInterface) inet from \(subnetCIDR) to 255.255.255.255/32
        nat on \(tunInterface) inet from \(subnetCIDR) to !\(subnetCIDR) -> (\(tunInterface))
        pass in quick on \(bridgeInterface) inet from \(subnetCIDR) to \(subnetCIDR) keep state
        pass in quick on \(bridgeInterface) inet from \(subnetCIDR) to 224.0.0.0/4 no state
        pass out quick on \(tunInterface) inet from (\(tunInterface)) to any keep state
        """
    }

    static func buildNATDictionary(
        config: LocalHotspotConfig,
        upstreamService: HotspotUpstreamService?,
        enable: Bool,
        wifiInterfaceName: String = "en0",
        existingNAT: [String: Any]? = nil
    ) -> [String: Any] {
        var nat = existingNAT ?? [:]
        nat["Enabled"] = enable ? 1 : 0

        if let upstream = upstreamService {
            nat["PrimaryService"] = upstream.serviceID
            nat["PrimaryInterface"] = [
                "Device": upstream.bsdName,
                "Enabled": 1,
                "HardwareKey": "",
                "PrimaryUserReadable": upstream.name,
            ] as [String: Any]
        }

        nat["SharingDevices"] = [wifiInterfaceName]
        nat["SharingNetworkNumberStart"] = config.dhcpStartIP
        nat["SharingNetworkNumberEnd"] = config.dhcpEndIP
        nat["SharingNetworkMask"] = "255.255.255.0"

        nat["EnableDHCP"] = 1
        nat["EnableDNS"] = 1
        nat["EnableNATPMP"] = 0
        nat["NatPortMapDisabled"] = true

        var airport = (nat["AirPort"] as? [String: Any]) ?? [:]
        // Never emit legacy 40BitEncrypt / NetworkPassword keys (causes airportd WEP104 0x20 failure)
        airport.removeValue(forKey: "40BitEncrypt")
        airport.removeValue(forKey: "NetworkPassword")
        airport["Enabled"] = enable ? 1 : 0
        airport["NetworkName"] = config.ssid
        airport["Channel"] = config.effectiveChannel
        airport["SecurityType"] = "WPA2 Personal"
        nat["AirPort"] = airport

        return nat
    }

    static func buildAirPortInternetSharingDictionary(
        config: LocalHotspotConfig,
        existing: [String: Any]? = nil
    ) -> [String: Any] {
        var dict = existing ?? [:]
        dict["SSID"] = Data(config.ssid.utf8)
        dict["SSIDString"] = config.ssid
        dict["Channel"] = config.effectiveChannel
        if let currentSec = existing?["SecurityType"] as? String,
           currentSec == "WPA2 Personal" || currentSec == "WPA2/WPA3 Personal" || currentSec == "WPA3 Personal" {
            dict["SecurityType"] = currentSec
        } else {
            dict["SecurityType"] = "WPA2 Personal"
        }
        return dict
    }

    func resolveNonConflictingSubnet(preferredBase: String, upstreamIP: String?) -> String {
        guard let upIP = upstreamIP else { return preferredBase }
        let parts = upIP.split(separator: ".")
        guard parts.count == 4 else { return preferredBase }
        let upBase = "\(parts[0]).\(parts[1]).\(parts[2])"
        if preferredBase != upBase { return preferredBase }
        for candidate in ["192.168.137", "192.168.138", "192.168.88", "10.88.1"] {
            if candidate != upBase { return candidate }
        }
        return "192.168.139"
    }

    func applyPrivileged(
        config: LocalHotspotConfig,
        enable: Bool,
        preferredModuleBSD: String? = nil
    ) -> HotspotActionResult {
        guard geteuid() == 0 else {
            return .requiresAdministrator(commandHint: "需要管理员授权以修改系统共享配置")
        }

        do {
            try config.validate()
        } catch {
            return .failed("配置校验失败：\(error.localizedDescription)")
        }

        var effectiveConfig = config
        let upstream = inspector.preferredUpstream(
            configuredID: config.upstreamServiceID,
            preferredModuleBSD: preferredModuleBSD
        )
        let wifiBSD = inspector.wifiInterfaceName()
        var syncedPassword: String?
        var syncedModDate: String?

        if enable {
            guard let up = upstream else {
                return .failed("未找到可用的物理有线或 4G 模块网卡（macOS 无法将 Wi-Fi 共享回同一块 Wi-Fi 网卡）。")
            }
            effectiveConfig.subnetBase = resolveNonConflictingSubnet(
                preferredBase: config.subnetBase,
                upstreamIP: up.ipv4Address
            )
            if !setWiFiPower(on: true) {
                return .failed("无法开启 Wi-Fi 网卡电源，请检查系统 Wi-Fi 硬件状态。")
            }
            Thread.sleep(forTimeInterval: 0.35)

            // Disassociate from any client Wi-Fi network so en0/ap1 can enter HostAP mode cleanly.
            if let wifiIface = CWWiFiClient.shared().interface(withName: wifiBSD) ?? CWWiFiClient.shared().interface(),
               wifiIface.interfaceMode() == .station {
                wifiIface.disassociate()
                Thread.sleep(forTimeInterval: 0.25)
            }

            _ = writeAirPortInternetSharingPrefs(config: effectiveConfig)
            // Keep System.keychain HostAP password synchronized with DJOneHub QR code:
            // - If the user has never synced yet and didn't explicitly edit password, try reading the
            //   existing System Settings password first so phones already saved don't lose access.
            // - Otherwise write DJOneHub's password into System.keychain with trusted Apple system ACLs.
            if !effectiveConfig.passwordModifiedLocally,
               effectiveConfig.lastSyncedKeychainModDate == nil,
               let existingSystemPW = readHostAPPasswordFromSystem(wifiBSD: wifiBSD) {
                syncedPassword = existingSystemPW
                syncedModDate = inspector.readHostAPKeychainModDate(wifiBSD: wifiBSD)
            } else {
                if writeHostAPPasswordToSystem(wifiBSD: wifiBSD, password: effectiveConfig.password) == nil {
                    syncedPassword = effectiveConfig.password
                    syncedModDate = inspector.readHostAPKeychainModDate(wifiBSD: wifiBSD)
                }
            }

            let prevNAT = inspector.readNATSnapshot()
            if prevNAT.enabled && inspector.findActiveHotspotBridge() == nil {
                _ = writeNATPrefs(config: effectiveConfig, upstream: upstream, enable: false)
                Thread.sleep(forTimeInterval: 0.35)
            }
        } else {
            // Always clean up managed hotspot PF proxy rules when stopping hotspot.
            _ = clearProxyPFAnchor()
        }

        if let err = writeNATPrefs(config: effectiveConfig, upstream: upstream, enable: enable) {
            return .failed(err)
        }

        if !enable {
            for _ in 0..<16 {
                if inspector.findActiveHotspotBridge() == nil { break }
                Thread.sleep(forTimeInterval: 0.25)
            }
            var poweredOff = false
            if effectiveConfig.powerOffWiFiOnStop {
                poweredOff = setWiFiPower(on: false)
            }
            return .stopped(wifiPoweredOff: poweredOff)
        }

        for _ in 0..<40 {
            let st = inspector.detectHotspotStatus()
            if let bIf = st.bridgeInterface, let bIP = st.bridgeIPv4, st.isHotspotRunning {
                var appliedTUN: String?
                if effectiveConfig.proxyMode == .transparentTUN {
                    if let tun = inspector.preferredProxyTUN(configuredName: effectiveConfig.proxyTUNInterface) {
                        let cidr = Self.subnetCIDR(fromBridgeIP: bIP) ?? effectiveConfig.subnetCIDR
                        if applyProxyPFAnchor(bridgeInterface: bIf, subnetCIDR: cidr, tunInterface: tun.name) == nil {
                            appliedTUN = tun.name
                        }
                    }
                } else {
                    _ = clearProxyPFAnchor()
                }
                return .started(
                    bridgeInterface: bIf,
                    bridgeIP: bIP,
                    channel: st.channelNumber,
                    band: st.bandDescription,
                    syncedPassword: syncedPassword,
                    syncedModDate: syncedModDate,
                    appliedProxyTUN: appliedTUN
                )
            }
            Thread.sleep(forTimeInterval: 0.25)
        }

        _ = writeNATPrefs(config: effectiveConfig, upstream: upstream, enable: false)

        let logRes = HotspotShellHelper.run(
            "/usr/bin/log",
            arguments: [
                "show", "--last", "20s", "--style", "compact",
                "--predicate",
                "subsystem == 'com.apple.NetworkSharing' OR process == 'InternetSharing' OR (process == 'airportd' AND (eventMessage CONTAINS[c] 'HOSTAP' OR eventMessage CONTAINS[c] 'SWAP' OR eventMessage CONTAINS[c] 'security type' OR eventMessage CONTAINS[c] 'Keychain'))"
            ],
            timeoutSeconds: 5
        )
        let lines = logRes.stdout
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("Timestamp") && !$0.hasPrefix("Filtering the log") }
        let logTail = lines.suffix(6).joined(separator: "\n")
        let lower = logTail.lowercased()

        if lower.contains("no interface for external service id") {
            return .failed("所选上游网卡不在当前系统网络位置中（\(upstream?.name ?? "未知")），请刷新上游网卡列表后重试。")
        }

        if lower.contains("cwkeychainfindhostapmodepassword")
            || lower.contains("keychain")
            || lower.contains("invalid security type")
            || lower.contains("ap start failed")
            || lower.contains("failed to start swap")
            || lines.isEmpty {
            return .needsInitialWiFiOptionsSetup(
                reason: "热点配置已写入，但 macOS 要求首次在系统设置中保存一次“互联网共享 → Wi-Fi 选项”密码。请点击「打开系统互联网共享设置」，在“互联网共享 → i → Wi-Fi 选项”填入密码点“好”保存一次，之后即可直接一键启停。"
            )
        }
        return .failed("热点在 10 秒内未就绪。系统日志：\n\(logTail)")
    }

    func applyWithGUIElevation(
        enable: Bool,
        configPath: String,
        preferredModuleBSD: String? = nil
    ) -> HotspotActionResult {
        guard let exePath = Bundle.main.executablePath, FileManager.default.isExecutableFile(atPath: exePath) else {
            return .failed("无法定位当前应用可执行文件路径。")
        }
        let action = enable ? "enable" : "disable"
        var parts = [
            Self.shellSingleQuote(exePath),
            Self.privilegedFlag,
            action,
            "--config",
            Self.shellSingleQuote(configPath),
        ]
        if let mod = preferredModuleBSD, !mod.isEmpty {
            parts.append("--module-if")
            parts.append(Self.shellSingleQuote(mod))
        }
        let shellCmd = parts.joined(separator: " ")
        let appleScript = "do shell script \"\(Self.appleScriptEscape(shellCmd))\" with administrator privileges"

        let res = HotspotShellHelper.run("/usr/bin/osascript", arguments: ["-e", appleScript], timeoutSeconds: 45)
        let out = res.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        if res.exitCode != 0 {
            if res.stderr.contains("-128") || res.stderr.lowercased().contains("canceled") || res.stderr.contains("取消") {
                return .failed("已取消管理员授权。")
            }
            if out.contains("NEEDS_WIFI_SETUP:") {
                let reason = out.replacingOccurrences(of: "NEEDS_WIFI_SETUP:", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
                return .needsInitialWiFiOptionsSetup(reason: reason)
            }
            let detail = res.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            return .failed(detail.isEmpty ? out : detail)
        }

        if out.contains("NEEDS_WIFI_SETUP:") {
            let reason = out.replacingOccurrences(of: "NEEDS_WIFI_SETUP:", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
            return .needsInitialWiFiOptionsSetup(reason: reason)
        }

        if enable {
            let parsed = Self.parseKeyValueLines(out)
            let syncedPW = parsed["SYNCED_PASSWORD"].flatMap { Data(base64Encoded: $0) }.flatMap { String(data: $0, encoding: .utf8) }
            let syncedMdat = parsed["SYNCED_MDAT"]
            let appliedTUN = parsed["PROXY_TUN"]
            let st = inspector.detectHotspotStatus()
            if let bIf = st.bridgeInterface, let bIP = st.bridgeIPv4 {
                return .started(
                    bridgeInterface: bIf,
                    bridgeIP: bIP,
                    channel: st.channelNumber,
                    band: st.bandDescription,
                    syncedPassword: syncedPW,
                    syncedModDate: syncedMdat,
                    appliedProxyTUN: appliedTUN
                )
            }
            return .needsInitialWiFiOptionsSetup(reason: "配置已提交，如未看到热点信号请在系统设置「互联网共享 → Wi-Fi 选项」确认一次密码。")
        } else {
            let st = inspector.detectHotspotStatus()
            return .stopped(wifiPoweredOff: !st.wifiPowerOn)
        }
    }

    func syncPasswordPrivileged(config: LocalHotspotConfig, pushToSystem: Bool) -> HotspotActionResult {
        guard geteuid() == 0 else {
            return .requiresAdministrator(commandHint: "需要管理员授权以同步系统热点密码")
        }
        let wifiBSD = inspector.wifiInterfaceName()

        if !pushToSystem {
            guard let systemPW = readHostAPPasswordFromSystem(wifiBSD: wifiBSD) else {
                return .failed("系统钥匙串 ACL 限制直接读取由「系统设置」创建的旧密码。请点击「同步此密码到系统设置」将软件密码写入系统，之后两者即可长期双向同步。")
            }
            let mdat = inspector.readHostAPKeychainModDate(wifiBSD: wifiBSD)
            return .passwordSynced(password: systemPW, modDate: mdat, restartedHotspot: false)
        }

        do {
            try config.validate()
        } catch {
            return .failed("配置校验失败：\(error.localizedDescription)")
        }

        _ = writeAirPortInternetSharingPrefs(config: config)
        if let err = writeHostAPPasswordToSystem(wifiBSD: wifiBSD, password: config.password) {
            return .failed(err)
        }

        let mdat = inspector.readHostAPKeychainModDate(wifiBSD: wifiBSD)
        let current = inspector.detectHotspotStatus()
        var restarted = false
        if current.isHotspotRunning {
            let upstream = inspector.preferredUpstream(configuredID: config.upstreamServiceID)
            _ = writeNATPrefs(config: config, upstream: upstream, enable: false)
            Thread.sleep(forTimeInterval: 0.6)
            if writeNATPrefs(config: config, upstream: upstream, enable: true) == nil {
                for _ in 0..<24 {
                    let st = inspector.detectHotspotStatus()
                    if st.isHotspotRunning, let bIf = st.bridgeInterface, let bIP = st.bridgeIPv4 {
                        restarted = true
                        if config.proxyMode == .transparentTUN,
                           let tun = inspector.preferredProxyTUN(configuredName: config.proxyTUNInterface) {
                            let cidr = Self.subnetCIDR(fromBridgeIP: bIP) ?? config.subnetCIDR
                            _ = applyProxyPFAnchor(bridgeInterface: bIf, subnetCIDR: cidr, tunInterface: tun.name)
                        }
                        break
                    }
                    Thread.sleep(forTimeInterval: 0.25)
                }
            }
        } else {
            let upstream = inspector.preferredUpstream(configuredID: config.upstreamServiceID)
            _ = writeNATPrefs(config: config, upstream: upstream, enable: false)
        }

        return .passwordSynced(password: config.password, modDate: mdat, restartedHotspot: restarted)
    }

    func syncPasswordWithGUIElevation(pushToSystem: Bool, configPath: String) -> HotspotActionResult {
        guard let exePath = Bundle.main.executablePath, FileManager.default.isExecutableFile(atPath: exePath) else {
            return .failed("无法定位当前应用可执行文件路径。")
        }
        let action = pushToSystem ? "push" : "pull"
        let shellCmd = [
            Self.shellSingleQuote(exePath),
            Self.syncPasswordFlag,
            action,
            "--config",
            Self.shellSingleQuote(configPath),
        ].joined(separator: " ")
        let appleScript = "do shell script \"\(Self.appleScriptEscape(shellCmd))\" with administrator privileges"
        let res = HotspotShellHelper.run("/usr/bin/osascript", arguments: ["-e", appleScript], timeoutSeconds: 45)
        let out = res.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        if res.exitCode != 0 {
            if res.stderr.contains("-128") || res.stderr.lowercased().contains("canceled") || res.stderr.contains("取消") {
                return .failed("已取消管理员授权。")
            }
            let detail = res.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            return .failed(detail.isEmpty ? out : detail)
        }
        let parsed = Self.parseKeyValueLines(out)
        let pw = parsed["SYNCED_PASSWORD"].flatMap { Data(base64Encoded: $0) }.flatMap { String(data: $0, encoding: .utf8) }
        let mdat = parsed["SYNCED_MDAT"]
        let restarted = out.contains("restarted=true")
        return .passwordSynced(password: pw, modDate: mdat, restartedHotspot: restarted)
    }

    func applyProxyPrivileged(config: LocalHotspotConfig, enable: Bool) -> HotspotActionResult {
        guard geteuid() == 0 else {
            return .requiresAdministrator(commandHint: "需要管理员授权以配置热点代理转发规则")
        }
        guard enable, config.proxyMode == .transparentTUN else {
            if let err = clearProxyPFAnchor() {
                return .failed(err)
            }
            return .proxyApplied(tunInterface: nil)
        }

        let st = inspector.detectHotspotStatus()
        guard st.isHotspotRunning, let bIf = st.bridgeInterface, let bIP = st.bridgeIPv4 else {
            return .failed("请先开启本地热点，再应用 TUN 透明代理转发。")
        }
        guard let tun = inspector.preferredProxyTUN(configuredName: config.proxyTUNInterface) else {
            return .failed("未检测到活跃的代理 TUN 虚拟网卡（如 Quantumult X / Clash TUN / Surge 增强模式的 utun）。请先在本机开启代理 TUN 模式。")
        }
        let cidr = Self.subnetCIDR(fromBridgeIP: bIP) ?? config.subnetCIDR
        if let err = applyProxyPFAnchor(bridgeInterface: bIf, subnetCIDR: cidr, tunInterface: tun.name) {
            return .failed(err)
        }
        return .proxyApplied(tunInterface: tun.name)
    }

    func applyProxyWithGUIElevation(enable: Bool, configPath: String) -> HotspotActionResult {
        guard let exePath = Bundle.main.executablePath, FileManager.default.isExecutableFile(atPath: exePath) else {
            return .failed("无法定位当前应用可执行文件路径。")
        }
        let action = enable ? "enable" : "disable"
        let shellCmd = [
            Self.shellSingleQuote(exePath),
            Self.applyProxyFlag,
            action,
            "--config",
            Self.shellSingleQuote(configPath),
        ].joined(separator: " ")
        let appleScript = "do shell script \"\(Self.appleScriptEscape(shellCmd))\" with administrator privileges"
        let res = HotspotShellHelper.run("/usr/bin/osascript", arguments: ["-e", appleScript], timeoutSeconds: 30)
        let out = res.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        if res.exitCode != 0 {
            if res.stderr.contains("-128") || res.stderr.lowercased().contains("canceled") || res.stderr.contains("取消") {
                return .failed("已取消管理员授权。")
            }
            let detail = res.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            return .failed(detail.isEmpty ? out : detail)
        }
        let parsed = Self.parseKeyValueLines(out)
        let tun = parsed["PROXY_APPLIED"]
        return .proxyApplied(tunInterface: (tun == nil || tun == "disabled") ? nil : tun)
    }

    @discardableResult
    func setWiFiPower(on: Bool) -> Bool {
        let wifiBSD = inspector.wifiInterfaceName()
        if let iface = CWWiFiClient.shared().interface(withName: wifiBSD) ?? CWWiFiClient.shared().interface() {
            if (try? iface.setPower(on)) != nil { return true }
        }
        return HotspotShellHelper.run("/usr/sbin/networksetup", arguments: ["-setairportpower", wifiBSD, on ? "on" : "off"]).exitCode == 0
    }

    static func openSystemSharingSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Sharing-Settings.extension?InternetSharing") {
            NSWorkspace.shared.open(url)
        }
    }

    private func readHostAPPasswordFromSystem(wifiBSD: String) -> String? {
        let swapService = "com.apple.network.wlan.swap.ssid.\(wifiBSD)"
        let res = HotspotShellHelper.run(
            "/usr/bin/security",
            arguments: ["find-generic-password", "-w", "-a", "AirPort", "-s", swapService, "/Library/Keychains/System.keychain"],
            timeoutSeconds: 5
        )
        guard res.exitCode == 0 else { return nil }
        let pw = res.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        return pw.count >= 8 ? pw : nil
    }

    private func writeHostAPPasswordToSystem(wifiBSD: String, password: String) -> String? {
        let swapService = "com.apple.network.wlan.swap.ssid.\(wifiBSD)"
        _ = HotspotShellHelper.run(
            "/usr/bin/security",
            arguments: ["delete-generic-password", "-a", "AirPort", "-s", swapService, "/Library/Keychains/System.keychain"],
            timeoutSeconds: 5
        )
        var args = [
            "add-generic-password",
            "-a", "AirPort",
            "-s", swapService,
            "-l", wifiBSD,
            "-D", "Internet-sharing password",
            "-w", password,
        ]
        let trustedApps = [
            "/usr/libexec/airportd",
            "/usr/libexec/InternetSharing",
            "/System/Library/CoreServices/ControlCenter.app",
            "/System/Library/ExtensionKit/Extensions/Sharing.appex/Contents/MacOS/Sharing",
            "/System/Applications/System Settings.app",
            "/usr/bin/security",
        ]
        for appPath in trustedApps where FileManager.default.fileExists(atPath: appPath) {
            args.append("-T")
            args.append(appPath)
        }
        args.append("/Library/Keychains/System.keychain")

        let res = HotspotShellHelper.run("/usr/bin/security", arguments: args, timeoutSeconds: 8)
        guard res.exitCode == 0 else {
            let detail = res.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            return "写入系统钥匙串热点密码失败：\(detail.isEmpty ? "exit \(res.exitCode)" : detail)"
        }
        return nil
    }

    private func applyProxyPFAnchor(bridgeInterface: String, subnetCIDR: String, tunInterface: String) -> String? {
        _ = HotspotShellHelper.run("/usr/sbin/sysctl", arguments: ["-w", "net.inet.ip.forwarding=1"], timeoutSeconds: 5)
        let rules = Self.buildProxyPFRules(
            bridgeInterface: bridgeInterface,
            subnetCIDR: subnetCIDR,
            tunInterface: tunInterface
        ) + "\n"
        let tempURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("djonehub-hotspot-proxy-\(UUID().uuidString).pf")
        defer { try? FileManager.default.removeItem(at: tempURL) }
        do {
            try rules.write(to: tempURL, atomically: true, encoding: .utf8)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tempURL.path)
        } catch {
            return "生成 PF 代理转发规则失败：\(error.localizedDescription)"
        }

        let loadRes = HotspotShellHelper.run(
            "/sbin/pfctl",
            arguments: ["-a", Self.proxyPFAnchor, "-f", tempURL.path],
            timeoutSeconds: 8
        )
        guard loadRes.exitCode == 0 else {
            let detail = loadRes.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            return "加载 PF 透明代理锚点失败：\(detail.isEmpty ? "exit \(loadRes.exitCode)" : detail)"
        }

        let infoOut = HotspotShellHelper.run("/sbin/pfctl", arguments: ["-s", "info"], timeoutSeconds: 5).stdout
        if !infoOut.contains("Status: Enabled") {
            _ = HotspotShellHelper.run("/sbin/pfctl", arguments: ["-e"], timeoutSeconds: 5)
        }
        return nil
    }

    private func clearProxyPFAnchor() -> String? {
        let res = HotspotShellHelper.run(
            "/sbin/pfctl",
            arguments: ["-a", Self.proxyPFAnchor, "-F", "all"],
            timeoutSeconds: 5
        )
        if res.exitCode != 0 {
            let err = res.stderr.lowercased()
            // Clearing a non-existent anchor is harmless.
            if err.contains("no such") || err.contains("does not exist") || err.isEmpty {
                return nil
            }
            return "清理 PF 热点代理规则失败：\(res.stderr.trimmingCharacters(in: .whitespacesAndNewlines))"
        }
        return nil
    }

    private static func subnetCIDR(fromBridgeIP ip: String) -> String? {
        let parts = ip.split(separator: ".")
        guard parts.count == 4 else { return nil }
        return "\(parts[0]).\(parts[1]).\(parts[2]).0/24"
    }

    private static func parseKeyValueLines(_ output: String) -> [String: String] {
        var result: [String: String] = [:]
        for line in output.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let colon = trimmed.firstIndex(of: ":") else { continue }
            let key = String(trimmed[..<colon])
            let val = String(trimmed[trimmed.index(after: colon)...])
            result[key] = val
        }
        return result
    }

    private func writeNATPrefs(config: LocalHotspotConfig, upstream: HotspotUpstreamService?, enable: Bool) -> String? {
        guard let prefs = SCPreferencesCreate(nil, "DJOneHubHotspot" as CFString, "com.apple.nat.plist" as CFString) else {
            return "无法打开 com.apple.nat.plist（错误码：\(SCError())）"
        }
        guard SCPreferencesLock(prefs, true) else {
            return "无法锁定 com.apple.nat.plist（\(String(cString: SCErrorString(SCError())))）"
        }
        defer { SCPreferencesUnlock(prefs) }

        let existingNAT = SCPreferencesGetValue(prefs, "NAT" as CFString) as? [String: Any]
        let newNAT = Self.buildNATDictionary(
            config: config,
            upstreamService: upstream,
            enable: enable,
            wifiInterfaceName: inspector.wifiInterfaceName(),
            existingNAT: existingNAT
        )
        guard SCPreferencesSetValue(prefs, "NAT" as CFString, newNAT as CFDictionary),
              SCPreferencesCommitChanges(prefs),
              SCPreferencesApplyChanges(prefs) else {
            return "保存 com.apple.nat.plist 失败（\(String(cString: SCErrorString(SCError())))）"
        }
        return nil
    }

    @discardableResult
    private func writeAirPortInternetSharingPrefs(config: LocalHotspotConfig) -> Bool {
        guard let prefs = SCPreferencesCreate(nil, "DJOneHubHotspot" as CFString, "com.apple.airport.preferences.plist" as CFString) else {
            return false
        }
        guard SCPreferencesLock(prefs, true) else { return false }
        defer { SCPreferencesUnlock(prefs) }

        let existing = SCPreferencesGetValue(prefs, "InternetSharing" as CFString) as? [String: Any]
        let updated = Self.buildAirPortInternetSharingDictionary(config: config, existing: existing)
        guard SCPreferencesSetValue(prefs, "InternetSharing" as CFString, updated as CFDictionary),
              SCPreferencesCommitChanges(prefs),
              SCPreferencesApplyChanges(prefs) else {
            return false
        }
        return true
    }

    private static func shellSingleQuote(_ str: String) -> String {
        "'" + str.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func appleScriptEscape(_ str: String) -> String {
        str.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }
}

// MARK: - Interoperability Doctor

final class HotspotNetworkDoctor: @unchecked Sendable {
    let inspector: HotspotNetworkInspector

    init(inspector: HotspotNetworkInspector = HotspotNetworkInspector()) {
        self.inspector = inspector
    }

    func runFullCheck(
        config: LocalHotspotConfig,
        relayStats: HotspotMulticastRelayStats?,
        preferredModuleBSD: String? = nil
    ) -> HotspotDiagnosticReport {
        var items: [HotspotDiagnosticItem] = []

        let status = inspector.detectHotspotStatus()
        if status.isHotspotRunning {
            let chStr = status.channelNumber.map { "信道 \($0)" } ?? "自动信道"
            let wStr = status.channelWidthMHz.map { " \($0)MHz" } ?? ""
            let txStr = status.transmitPowerMW > 0 ? "\(status.transmitPowerMW) mW" : "硬件自适应"
            items.append(HotspotDiagnosticItem(
                severity: .pass,
                title: "Wi-Fi 热点运行中",
                detail: "SSID: \(status.activeSSID ?? config.ssid) | 网桥: \(status.bridgeInterface ?? "-") (\(status.bridgeIPv4 ?? "-")) | \(status.bandDescription)\(wStr) \(chStr) | 发射功率: \(txStr)",
                suggestion: nil
            ))
        } else {
            items.append(HotspotDiagnosticItem(
                severity: .warn,
                title: "Wi-Fi 热点未开启",
                detail: "\(status.wifiInterfaceName) 电源: \(status.wifiPowerOn ? "开" : "关") | 模式: \(status.wifiInterfaceMode) | ap1: \(status.apInterfaceActive ? "活跃" : "未激活")",
                suggestion: "点击页面右上角「开启」即可启动低功耗本地热点。"
            ))
        }

        let apSharing = inspector.readAirPortInternetSharingSnapshot()
        if apSharing.isLegacyWEP {
            items.append(HotspotDiagnosticItem(
                severity: .fail,
                title: "系统热点安全类型异常 (\(apSharing.securityType ?? "WEP"))",
                detail: "com.apple.airport.preferences.plist 中记录了已废弃的 WEP 安全模式，macOS 会拒绝启动热点。",
                suggestion: "点击开启热点自动修复为 WPA2 Personal，或在系统设置「互联网共享 → Wi-Fi 选项」重新保存密码。"
            ))
        }

        let pwSync = inspector.detectPasswordSyncState(config: config)
        switch pwSync {
        case .synced:
            items.append(HotspotDiagnosticItem(
                severity: .pass,
                title: "二维码密码与系统设置已同步",
                detail: "System.keychain 中的互联网共享密码与软件内配置一致。",
                suggestion: nil
            ))
        case .outOfSync:
            items.append(HotspotDiagnosticItem(
                severity: .warn,
                title: "软件密码与系统设置可能不同步",
                detail: "系统钥匙串中的互联网共享密码修改时间与软件记录不一致，扫码连接可能密码错误。",
                suggestion: "点击上方「同步密码到系统」或「从系统读取」保持一致。"
            ))
        case .systemNotConfigured:
            items.append(HotspotDiagnosticItem(
                severity: .warn,
                title: "系统尚未保存热点密码",
                detail: "System.keychain 中未找到互联网共享密码项。",
                suggestion: "点击开启热点或「同步密码到系统」自动写入。"
            ))
        }

        if let preferred = inspector.preferredUpstream(
            configuredID: config.upstreamServiceID,
            preferredModuleBSD: preferredModuleBSD
        ), preferred.isActive {
            let tag = (preferred.bsdName == preferredModuleBSD) ? " [4G 模块]" : ""
            items.append(HotspotDiagnosticItem(
                severity: .pass,
                title: "物理上游网卡就绪",
                detail: "\(preferred.name) (\(preferred.bsdName))\(tag) IP: \(preferred.ipv4Address ?? "-")",
                suggestion: nil
            ))
        } else {
            items.append(HotspotDiagnosticItem(
                severity: .warn,
                title: "未检测到在线的物理上游网卡",
                detail: "macOS 无法将 Wi-Fi 共享回同一块 Wi-Fi 网卡，需要 4G 模块或物理有线网卡在线。",
                suggestion: "请连接 DJI 4G 模块或有线网卡后再开启热点。"
            ))
        }

        let subnetBase = status.bridgeIPv4.flatMap { ip -> String? in
            let parts = ip.split(separator: ".")
            return parts.count == 4 ? "\(parts[0]).\(parts[1]).\(parts[2])" : nil
        } ?? config.subnetBase
        let routeInfo = inspector.detectVPNAndRoutes(hotspotSubnetBase: subnetBase)
        let tunCandidates = inspector.listProxyTUNCandidates()
        if routeInfo.hasRouteConflict {
            items.append(HotspotDiagnosticItem(
                severity: .fail,
                title: "检测到代理/TUN 路由冲突",
                detail: "热点网段 \(subnetBase).0/24 当前路由指向 \(routeInfo.hotspotRouteInterface ?? "未知")。",
                suggestion: "请在代理软件（Quantumult X / Clash / Surge）跳过列表中添加下方规则。"
            ))
        } else if config.proxyMode == .transparentTUN {
            if let tun = inspector.preferredProxyTUN(configuredName: config.proxyTUNInterface) {
                items.append(HotspotDiagnosticItem(
                    severity: .pass,
                    title: "热点透明代理目标就绪 (\(tun.name))",
                    detail: "已识别本机代理 TUN \(tun.displayLabel)，且热点内网 \(subnetBase).0/24 保持直连不影响 O+互联。",
                    suggestion: nil
                ))
            } else {
                items.append(HotspotDiagnosticItem(
                    severity: .warn,
                    title: "已启用 TUN 透明代理，但未检测到活跃代理 TUN",
                    detail: "当前没有可用的 utun IPv4 代理接口，热点设备将暂走直连。",
                    suggestion: "请先在本机启动 Quantumult X / Clash TUN / Surge 增强模式，再点击「应用代理转发」。"
                ))
            }
        } else if config.proxyMode == .portBridge {
            let bIP = status.bridgeIPv4 ?? "\(subnetBase).1"
            items.append(HotspotDiagnosticItem(
                severity: .pass,
                title: "热点代理端口桥接已配置",
                detail: "热点设备可将 Wi-Fi HTTP 代理设为 \(bIP):\(config.proxyBridgeListenPort)（转发至 127.0.0.1:\(config.proxyBridgeTargetPort)）。",
                suggestion: nil
            ))
        } else if !tunCandidates.isEmpty {
            let bestTUN = tunCandidates[0]
            items.append(HotspotDiagnosticItem(
                severity: .warn,
                title: "检测到本机代理 TUN (\(bestTUN.name))，热点当前未走代理",
                detail: "热点内网路由正常（不影响 O+互联）。如需让连入热点的设备也走本机代理，可在上方开启「热点走本机代理 → TUN 透明代理」。",
                suggestion: "打开上方「热点走本机代理」选择 TUN 透明代理并应用即可。"
            ))
        } else {
            items.append(HotspotDiagnosticItem(
                severity: .pass,
                title: "本地路由干净无 TUN 冲突",
                detail: "当前主接口：\(routeInfo.globalPrimaryInterface ?? "-")",
                suggestion: nil
            ))
        }

        let fwState = HotspotShellHelper.run("/usr/libexec/ApplicationFirewall/socketfilterfw", arguments: ["--getglobalstate"]).stdout
        let stealthState = HotspotShellHelper.run("/usr/libexec/ApplicationFirewall/socketfilterfw", arguments: ["--getstealthmode"]).stdout
        let stealthEnabled = stealthState.lowercased().contains("enabled") || stealthState.contains("mode is on")
        let fwEnabled = fwState.lowercased().contains("enabled") || fwState.contains("State = 1") || fwState.contains("State = 2")
        if stealthEnabled {
            items.append(HotspotDiagnosticItem(
                severity: .fail,
                title: "防火墙隐身模式已开启",
                detail: "隐身模式可能阻断局域网设备发现与 ping 探测。",
                suggestion: "前往 系统设置 → 网络 → 防火墙 → 选项 关闭隐身模式。"
            ))
        } else if fwEnabled {
            items.append(HotspotDiagnosticItem(
                severity: .warn,
                title: "应用防火墙已启用",
                detail: "请确保 O+Connect 及需要互通的本地程序允许传入连接。",
                suggestion: nil
            ))
        } else {
            items.append(HotspotDiagnosticItem(
                severity: .pass,
                title: "系统防火墙未拦截本地互通",
                detail: "防火墙与隐身模式均为关闭状态。",
                suggestion: nil
            ))
        }

        let listeners = inspector.scanListeners()
        let oppo = inspector.detectOPlusConnectStatus(listeners: listeners)
        if oppo.daemonRunning {
            var details: [String] = []
            if let pid = oppo.daemonPID { details.append("O+Connect Service (PID \(pid)) 运行中") }
            if oppo.scpPort10152Reachable { details.append("SCP 端口 10152 可达") }
            items.append(HotspotDiagnosticItem(
                severity: .pass,
                title: "O+互联 后台服务运行正常",
                detail: details.joined(separator: " | "),
                suggestion: nil
            ))
        } else if oppo.appInstalled {
            items.append(HotspotDiagnosticItem(
                severity: .warn,
                title: "已安装 O+互联，但未检测到后台服务",
                detail: "未找到运行中的 O+Connect Service 进程。",
                suggestion: "请打开 O+Connect.app 并登录与手机相同的欢太账号。"
            ))
        }

        let btPower = IOBluetoothHostController.default()?.powerState == kBluetoothHCIPowerStateON
        items.append(HotspotDiagnosticItem(
            severity: btPower ? .pass : .warn,
            title: btPower ? "蓝牙已开启（支持 O+互联 无感发现）" : "蓝牙未开启",
            detail: btPower ? "蓝牙状态正常，手机连入热点时可配合 BLE 握手。" : "O+互联 自动发现依赖蓝牙广播握手。",
            suggestion: btPower ? nil : "建议开启本机与手机蓝牙。"
        ))

        if let stats = relayStats, stats.isRunning {
            items.append(HotspotDiagnosticItem(
                severity: .pass,
                title: "组播发现中继已激活",
                detail: "\(stats.bridgeInterface ?? "-") ↔ \(stats.lanInterface ?? "-")（\(stats.activeBindings) 组规则 · ↑\(stats.hotspotToHostPackets) ↓\(stats.hostToHotspotPackets)）",
                suggestion: nil
            ))
        }

        let bypass = """
        # Quantumult X / Clash / Surge 跳过列表建议（确保热点设备与本机 O+互联/局域网互通）
        \(subnetBase).0/24
        239.255.255.250/32
        224.0.0.251/32
        224.0.0.167/32
        """
        return HotspotDiagnosticReport(timestamp: Date(), items: items, proxyBypassSnippet: bypass)
    }
}
