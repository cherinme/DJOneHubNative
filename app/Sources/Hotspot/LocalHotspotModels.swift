import AppKit
import CoreImage
import Foundation

enum HotspotPowerProfile: String, Codable, CaseIterable, Identifiable, Sendable {
    case lowPower = "low-power"
    case highSpeed = "high-speed"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .lowPower: return "低功耗 (2.4GHz 20MHz)"
        case .highSpeed: return "高速直连 (5GHz)"
        }
    }

    var shortName: String {
        switch self {
        case .lowPower: return "低功耗 2.4GHz"
        case .highSpeed: return "高速 5GHz"
        }
    }

    var defaultChannel: Int {
        switch self {
        case .lowPower: return 6
        case .highSpeed: return 149
        }
    }
}

struct HotspotExposedPort: Codable, Equatable, Identifiable, Sendable {
    var listenPort: UInt16
    var targetPort: UInt16
    var label: String
    var enabled: Bool

    var id: String { "\(listenPort)->\(targetPort)" }

    init(listenPort: UInt16, targetPort: UInt16? = nil, label: String = "", enabled: Bool = true) {
        self.listenPort = listenPort
        self.targetPort = targetPort ?? listenPort
        self.label = label.isEmpty ? "本地服务 :\(listenPort)" : label
        self.enabled = enabled
    }
}

struct HotspotMulticastRule: Codable, Equatable, Identifiable, Sendable {
    var group: String
    var port: UInt16
    var label: String
    var enabled: Bool

    var id: String { "\(group):\(port)" }

    static let defaultRules: [HotspotMulticastRule] = [
        HotspotMulticastRule(group: "239.255.255.250", port: 10150, label: "O+互联 LAN SDP (10150)", enabled: true),
        HotspotMulticastRule(group: "239.255.255.250", port: 10160, label: "O+互联 UDP 发现 (10160)", enabled: true),
        HotspotMulticastRule(group: "239.255.255.250", port: 1900, label: "SSDP / DLNA / UPnP (1900)", enabled: true),
        HotspotMulticastRule(group: "224.0.0.167", port: 53317, label: "LocalSend 局域网发现 (53317)", enabled: true),
    ]
}

enum HotspotProxyMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case disabled = "disabled"
    case transparentTUN = "transparent-tun"
    case portBridge = "port-bridge"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .disabled: return "关闭（直连）"
        case .transparentTUN: return "TUN 透明代理"
        case .portBridge: return "代理端口桥接"
        }
    }

    var shortLabel: String {
        switch self {
        case .disabled: return "直连"
        case .transparentTUN: return "TUN 代理"
        case .portBridge: return "端口代理"
        }
    }
}

struct HotspotProxyTUNInterface: Equatable, Identifiable, Sendable {
    var id: String { name }
    let name: String
    let ip: String
    let isDefaultRoute: Bool
    let isFakeIPRange: Bool
    let isDNSInterface: Bool

    var isLikelyProxyTUN: Bool {
        isFakeIPRange || isDefaultRoute || isDNSInterface
    }

    var displayLabel: String {
        var tags: [String] = []
        if isFakeIPRange { tags.append("代理 TUN") }
        if isDefaultRoute { tags.append("默认出口") }
        if isDNSInterface { tags.append("DNS") }
        if ip.hasPrefix("100.") { tags.append("VPN/组网") }
        let suffix = tags.isEmpty ? "" : " · \(tags.joined(separator: "/"))"
        return "\(name) (\(ip))\(suffix)"
    }
}

struct HotspotProxyCandidate: Equatable, Identifiable, Sendable {
    var id: String { "\(kind)-\(host):\(port)" }
    let kind: String // "HTTP", "HTTPS", "SOCKS5", "Mixed"
    let host: String
    let port: UInt16
    let processName: String
    let fromSystemProxy: Bool

    var displayLabel: String {
        let src = fromSystemProxy ? "系统代理" : processName
        return "\(kind) :\(port) (\(src))"
    }
}

enum HotspotPasswordSyncState: Equatable, Sendable {
    case synced
    case outOfSync(systemModDate: String?)
    case systemNotConfigured
}

struct LocalHotspotConfig: Codable, Equatable, Sendable {
    var ssid: String
    var password: String
    var powerProfile: HotspotPowerProfile
    var channelOverride: Int?
    var upstreamServiceID: String?
    var subnetBase: String
    var idleShutdownMinutes: Int
    var powerOffWiFiOnStop: Bool
    var enableMulticastRelay: Bool
    var multicastRules: [HotspotMulticastRule]
    var exposedPorts: [HotspotExposedPort]
    var proxyMode: HotspotProxyMode
    var proxyTUNInterface: String?
    var proxyBridgeTargetPort: UInt16
    var proxyBridgeListenPort: UInt16
    var lastSyncedKeychainModDate: String?
    var passwordModifiedLocally: Bool

    var effectiveChannel: Int {
        if let ch = channelOverride, ch > 0 { return ch }
        return powerProfile.defaultChannel
    }

    var gatewayIP: String { "\(subnetBase).1" }
    var dhcpStartIP: String { "\(subnetBase).1" }
    var dhcpEndIP: String { "\(subnetBase).254" }
    var subnetCIDR: String { "\(subnetBase).0/24" }

    init(
        ssid: String = "DJOneHub-Hotspot",
        password: String = LocalHotspotConfig.generateRandomPassword(),
        powerProfile: HotspotPowerProfile = .lowPower,
        channelOverride: Int? = nil,
        upstreamServiceID: String? = nil,
        subnetBase: String = "192.168.137",
        idleShutdownMinutes: Int = 15,
        powerOffWiFiOnStop: Bool = true,
        enableMulticastRelay: Bool = true,
        multicastRules: [HotspotMulticastRule] = HotspotMulticastRule.defaultRules,
        exposedPorts: [HotspotExposedPort] = [],
        proxyMode: HotspotProxyMode = .disabled,
        proxyTUNInterface: String? = nil,
        proxyBridgeTargetPort: UInt16 = 7890,
        proxyBridgeListenPort: UInt16 = 7890,
        lastSyncedKeychainModDate: String? = nil,
        passwordModifiedLocally: Bool = false
    ) {
        self.ssid = ssid
        self.password = password
        self.powerProfile = powerProfile
        self.channelOverride = channelOverride
        self.upstreamServiceID = upstreamServiceID
        self.subnetBase = subnetBase
        self.idleShutdownMinutes = idleShutdownMinutes
        self.powerOffWiFiOnStop = powerOffWiFiOnStop
        self.enableMulticastRelay = enableMulticastRelay
        self.multicastRules = multicastRules
        self.exposedPorts = exposedPorts
        self.proxyMode = proxyMode
        self.proxyTUNInterface = proxyTUNInterface
        self.proxyBridgeTargetPort = proxyBridgeTargetPort
        self.proxyBridgeListenPort = proxyBridgeListenPort
        self.lastSyncedKeychainModDate = lastSyncedKeychainModDate
        self.passwordModifiedLocally = passwordModifiedLocally
    }

    enum CodingKeys: String, CodingKey {
        case ssid, password, powerProfile, channelOverride, upstreamServiceID
        case subnetBase, idleShutdownMinutes, powerOffWiFiOnStop
        case enableMulticastRelay, multicastRules, exposedPorts
        case proxyMode, proxyTUNInterface, proxyBridgeTargetPort, proxyBridgeListenPort
        case lastSyncedKeychainModDate, passwordModifiedLocally
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ssid = try c.decodeIfPresent(String.self, forKey: .ssid) ?? "DJOneHub-Hotspot"
        password = try c.decodeIfPresent(String.self, forKey: .password) ?? LocalHotspotConfig.generateRandomPassword()
        powerProfile = try c.decodeIfPresent(HotspotPowerProfile.self, forKey: .powerProfile) ?? .lowPower
        channelOverride = try c.decodeIfPresent(Int.self, forKey: .channelOverride)
        upstreamServiceID = try c.decodeIfPresent(String.self, forKey: .upstreamServiceID)
        subnetBase = try c.decodeIfPresent(String.self, forKey: .subnetBase) ?? "192.168.137"
        idleShutdownMinutes = try c.decodeIfPresent(Int.self, forKey: .idleShutdownMinutes) ?? 15
        powerOffWiFiOnStop = try c.decodeIfPresent(Bool.self, forKey: .powerOffWiFiOnStop) ?? true
        enableMulticastRelay = try c.decodeIfPresent(Bool.self, forKey: .enableMulticastRelay) ?? true
        multicastRules = try c.decodeIfPresent([HotspotMulticastRule].self, forKey: .multicastRules) ?? HotspotMulticastRule.defaultRules
        exposedPorts = try c.decodeIfPresent([HotspotExposedPort].self, forKey: .exposedPorts) ?? []
        proxyMode = try c.decodeIfPresent(HotspotProxyMode.self, forKey: .proxyMode) ?? .disabled
        proxyTUNInterface = try c.decodeIfPresent(String.self, forKey: .proxyTUNInterface)
        proxyBridgeTargetPort = try c.decodeIfPresent(UInt16.self, forKey: .proxyBridgeTargetPort) ?? 7890
        proxyBridgeListenPort = try c.decodeIfPresent(UInt16.self, forKey: .proxyBridgeListenPort) ?? 7890
        lastSyncedKeychainModDate = try c.decodeIfPresent(String.self, forKey: .lastSyncedKeychainModDate)
        passwordModifiedLocally = try c.decodeIfPresent(Bool.self, forKey: .passwordModifiedLocally) ?? false
    }

    static func generateRandomPassword(length: Int = 12) -> String {
        let chars = Array("abcdefghjkmnpqrstuvwxyzABCDEFGHJKMNPQRSTUVWXYZ23456789")
        var rng = SystemRandomNumberGenerator()
        return String((0..<length).map { _ in chars[Int.random(in: 0..<chars.count, using: &rng)] })
    }

    static func isValidSubnetBase(_ base: String) -> Bool {
        let parts = base.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return false }
        let nums = parts.compactMap { Int($0) }
        guard nums.count == 3, nums.allSatisfy({ $0 >= 0 && $0 <= 255 }) else { return false }
        if nums[0] == 10 { return true }
        if nums[0] == 172 && nums[1] >= 16 && nums[1] <= 31 { return true }
        if nums[0] == 192 && nums[1] == 168 { return true }
        return false
    }

    func validate() throws {
        let trimmedSSID = ssid.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedSSID.isEmpty, trimmedSSID.utf8.count <= 32 else {
            throw HotspotConfigError.invalid("热点名称 (SSID) 长度必须在 1~32 字节之间")
        }
        guard password.count >= 8 && password.count <= 63 else {
            throw HotspotConfigError.invalid("WPA2 热点密码长度必须在 8~63 位之间")
        }
        guard Self.isValidSubnetBase(subnetBase) else {
            throw HotspotConfigError.invalid("网段前缀 \(subnetBase) 不是合法的私有网段（示例：192.168.137 或 10.88.1）")
        }
        guard idleShutdownMinutes >= 0 && idleShutdownMinutes <= 1440 else {
            throw HotspotConfigError.invalid("无人自动休眠时间需在 0~1440 分钟之间")
        }
    }
}

enum HotspotConfigError: LocalizedError {
    case invalid(String)
    var errorDescription: String? {
        if case .invalid(let msg) = self { return msg }
        return nil
    }
}

final class LocalHotspotConfigStore: @unchecked Sendable {
    let configURL: URL

    static var defaultURL: URL {
        if let sudoUser = ProcessInfo.processInfo.environment["SUDO_USER"], !sudoUser.isEmpty,
           let home = homeDirectory(forUser: sudoUser) {
            return home.appendingPathComponent("Library/Application Support/DJOneHubNative/hotspot.json")
        }
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return support
            .appendingPathComponent("DJOneHubNative", isDirectory: true)
            .appendingPathComponent("hotspot.json")
    }

    private static func homeDirectory(forUser user: String) -> URL? {
        guard let pw = getpwnam(user), let dir = pw.pointee.pw_dir else { return nil }
        return URL(fileURLWithPath: String(cString: dir))
    }

    init(configURL: URL = LocalHotspotConfigStore.defaultURL) {
        self.configURL = configURL
    }

    func load() -> LocalHotspotConfig {
        guard FileManager.default.fileExists(atPath: configURL.path),
              let data = try? Data(contentsOf: configURL),
              let decoded = try? JSONDecoder().decode(LocalHotspotConfig.self, from: data) else {
            let fresh = LocalHotspotConfig()
            try? save(fresh)
            return fresh
        }
        return decoded
    }

    func save(_ config: LocalHotspotConfig) throws {
        try config.validate()
        let dir = configURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(config)
        try data.write(to: configURL, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: configURL.path)
    }
}

// MARK: - Runtime & Diagnostic Models

struct HotspotUpstreamService: Equatable, Identifiable, Sendable {
    var id: String { serviceID }
    let serviceID: String
    let name: String
    let bsdName: String
    let interfaceType: String
    let ipv4Address: String?
    let isActive: Bool
    let isVPN: Bool
    let isWiFi: Bool

    var isEligibleHotspotUpstream: Bool {
        !isWiFi && !isVPN && !bsdName.isEmpty
    }
}

struct HotspotConnectedClient: Equatable, Identifiable, Sendable {
    var id: String { "\(ipAddress)-\(macAddress)" }
    let ipAddress: String
    let macAddress: String
    let hostname: String
    let leaseExpiry: Date?
    let isAliveInARP: Bool
}

struct HotspotOPlusConnectStatus: Equatable, Sendable {
    let appInstalled: Bool
    let daemonRunning: Bool
    let daemonPID: Int?
    let uiAppRunning: Bool
    let scpPort10152Reachable: Bool
    let discoveredPorts: [HotspotLocalListener]
}

struct HotspotLocalListener: Equatable, Identifiable, Sendable {
    var id: String { "\(proto)-\(bindAddress)-\(port)-\(pid)" }
    let proto: String
    let bindAddress: String
    let port: UInt16
    let processName: String
    let pid: Int

    var isLoopbackOnly: Bool {
        bindAddress == "127.0.0.1" || bindAddress == "::1" || bindAddress == "localhost"
    }

    var isAllInterfaces: Bool {
        bindAddress == "*" || bindAddress == "0.0.0.0" || bindAddress == "::"
    }
}

struct HotspotNATSnapshot: Equatable, Sendable {
    let exists: Bool
    let enabled: Bool
    let primaryService: String?
    let sharingDevices: [String]
    let subnetStart: String?
    let subnetEnd: String?
    let subnetMask: String?
    let airPortSSID: String?
    let airPortChannel: Int?
    let airPortSecurity: String?
}

struct HotspotAirPortSharingSnapshot: Equatable, Sendable {
    let exists: Bool
    let ssid: String?
    let channel: Int?
    let securityType: String?

    var isLegacyWEP: Bool {
        securityType?.lowercased().contains("wep") == true
    }
}

struct HotspotRuntimeStatus: Equatable, Sendable {
    let wifiInterfaceName: String
    let wifiPowerOn: Bool
    let wifiInterfaceMode: String
    let apInterfaceActive: Bool
    let bridgeInterface: String?
    let bridgeIPv4: String?
    let bridgeNetmask: String?
    let activeSSID: String?
    let channelNumber: Int?
    let bandDescription: String
    let channelWidthMHz: Int?
    let transmitPowerMW: Int
    let natSnapshot: HotspotNATSnapshot
    let isHotspotRunning: Bool
}

struct HotspotTUNInterfaceInfo: Equatable, Sendable {
    let name: String
    let ip: String
}

struct HotspotRouteConflictInfo: Equatable, Sendable {
    let globalPrimaryInterface: String?
    let globalPrimaryService: String?
    let activeTUNInterfaces: [HotspotTUNInterfaceInfo]
    let hotspotRouteInterface: String?
    let hasRouteConflict: Bool
}

struct HotspotDHCPLeaseRecord: Equatable, Sendable {
    let name: String
    let ipAddress: String
    let hwAddress: String
    let leaseExpiry: Date?
}

struct HotspotInterfaceIPv4Info: Equatable, Sendable {
    let name: String
    let ip: String
    let netmask: String
    let isUp: Bool
    let isRunning: Bool
}

enum HotspotCheckSeverity: String, Sendable {
    case pass = "PASS"
    case warn = "WARN"
    case fail = "FAIL"
}

struct HotspotDiagnosticItem: Equatable, Identifiable, Sendable {
    var id: String { title }
    let severity: HotspotCheckSeverity
    let title: String
    let detail: String
    let suggestion: String?
}

struct HotspotDiagnosticReport: Equatable, Sendable {
    let timestamp: Date
    let items: [HotspotDiagnosticItem]
    let proxyBypassSnippet: String
}

enum HotspotActionResult: Equatable, Sendable {
    case started(
        bridgeInterface: String,
        bridgeIP: String,
        channel: Int?,
        band: String,
        syncedPassword: String? = nil,
        syncedModDate: String? = nil,
        appliedProxyTUN: String? = nil
    )
    case stopped(wifiPoweredOff: Bool)
    case passwordSynced(password: String?, modDate: String?, restartedHotspot: Bool)
    case proxyApplied(tunInterface: String?)
    case needsInitialWiFiOptionsSetup(reason: String)
    case requiresAdministrator(commandHint: String)
    case failed(String)
}

enum HotspotDHCPLeaseParser {
    static func parse(_ content: String) -> [HotspotDHCPLeaseRecord] {
        var results: [HotspotDHCPLeaseRecord] = []
        var inBlock = false
        var name = ""
        var ip = ""
        var hw = ""
        var leaseHex: String?

        for rawLine in content.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line == "{" {
                inBlock = true
                name = ""
                ip = ""
                hw = ""
                leaseHex = nil
                continue
            }
            if line == "}" {
                if inBlock && !ip.isEmpty {
                    let expiry: Date?
                    if let hex = leaseHex {
                        let cleaned = hex.hasPrefix("0x") ? String(hex.dropFirst(2)) : hex
                        if let secs = UInt64(cleaned, radix: 16) {
                            expiry = Date(timeIntervalSince1970: TimeInterval(secs))
                        } else {
                            expiry = nil
                        }
                    } else {
                        expiry = nil
                    }
                    let cleanMAC = hw.hasPrefix("1,") ? String(hw.dropFirst(2)) : hw
                    results.append(HotspotDHCPLeaseRecord(
                        name: name.isEmpty ? "已连接设备" : name,
                        ipAddress: ip,
                        hwAddress: cleanMAC.lowercased(),
                        leaseExpiry: expiry
                    ))
                }
                inBlock = false
                continue
            }
            guard inBlock, let eq = line.firstIndex(of: "=") else { continue }
            let key = String(line[..<eq]).trimmingCharacters(in: .whitespaces)
            let val = String(line[line.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
            switch key {
            case "name": name = val
            case "ip_address": ip = val
            case "hw_address": hw = val
            case "lease": leaseHex = val
            default: break
            }
        }
        return results
    }
}

enum HotspotQRCodeGenerator {
    static func escapeWiFiField(_ value: String) -> String {
        var out = ""
        out.reserveCapacity(value.count)
        for ch in value {
            switch ch {
            case "\\", ";", ",", "\"", ":":
                out.append("\\")
                out.append(ch)
            default:
                out.append(ch)
            }
        }
        return out
    }

    static func wifiPayload(ssid: String, password: String, hidden: Bool = false) -> String {
        let s = escapeWiFiField(ssid)
        let p = escapeWiFiField(password)
        let h = hidden ? "H:true;" : ""
        return "WIFI:T:WPA;S:\(s);P:\(p);\(h);"
    }

    static func renderNSImage(from text: String, size: CGFloat = 180) -> NSImage? {
        guard let data = text.data(using: .utf8),
              let filter = CIFilter(name: "CIQRCodeGenerator") else {
            return nil
        }
        filter.setValue(data, forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let ciImage = filter.outputImage else { return nil }

        let scaleX = size / ciImage.extent.width
        let scaleY = size / ciImage.extent.height
        let scaled = ciImage.transformed(by: CGAffineTransform(scaleX: scaleX, y: scaleY))

        let rep = NSCIImageRep(ciImage: scaled)
        let img = NSImage(size: NSSize(width: size, height: size))
        img.addRepresentation(rep)
        return img
    }
}
