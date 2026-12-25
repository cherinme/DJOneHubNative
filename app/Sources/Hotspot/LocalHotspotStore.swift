import AppKit
import Combine
import Foundation

@MainActor
final class LocalHotspotStore: ObservableObject {
    @Published var config: LocalHotspotConfig
    @Published private(set) var status: HotspotRuntimeStatus
    @Published private(set) var upstreams: [HotspotUpstreamService] = []
    @Published private(set) var clients: [HotspotConnectedClient] = []
    @Published private(set) var listeners: [HotspotLocalListener] = []
    @Published private(set) var oppoStatus: HotspotOPlusConnectStatus?
    @Published private(set) var relayStats: HotspotMulticastRelayStats
    @Published private(set) var forwarderStatuses: [HotspotForwarderStatus] = []
    @Published private(set) var doctorReport: HotspotDiagnosticReport?
    @Published private(set) var passwordSyncState: HotspotPasswordSyncState = .systemNotConfigured
    @Published private(set) var proxyTUNCandidates: [HotspotProxyTUNInterface] = []
    @Published private(set) var localProxies: [HotspotProxyCandidate] = []
    @Published private(set) var appliedProxyTUN: String?
    @Published private(set) var isBusy = false
    @Published var bannerMessage: String?
    @Published var needsSystemWiFiSetup = false
    @Published private(set) var remainingIdleSeconds: Int?
    @Published var preferredModuleInterface: String?

    // View state kept on store for SwiftUI compatibility without requiring SwiftUIMacros
    @Published var showQRCode = false
    @Published var customPortInput = ""
    @Published var customLabelInput = ""
    @Published var proxyTargetPortInput = "7890"
    @Published var proxyListenPortInput = "7890"
    @Published var copiedBypassRules = false
    @Published var copiedProxyAddress = false

    let configStore = LocalHotspotConfigStore()
    let inspector = HotspotNetworkInspector()
    let manager: HotspotManager
    let relay = HotspotMulticastRelay()
    let forwarder = HotspotLocalPortForwarder()
    let idleWatcher: HotspotIdlePowerWatcher
    let doctor: HotspotNetworkDoctor

    private var refreshTimer: Timer?
    private var idleWatcherActive = false

    init() {
        self.manager = HotspotManager(inspector: inspector, configStore: configStore)
        self.idleWatcher = HotspotIdlePowerWatcher(inspector: inspector)
        self.doctor = HotspotNetworkDoctor(inspector: inspector)
        let loaded = configStore.load()
        self.config = loaded
        self.proxyTargetPortInput = String(loaded.proxyBridgeTargetPort)
        self.proxyListenPortInput = String(loaded.proxyBridgeListenPort)
        self.status = inspector.detectHotspotStatus()
        self.relayStats = relay.stats()
        refreshAll(runDoctor: false)
        syncRuntimeServicesIfNeeded()
        setPolling(activeView: false)
    }

    var menuBarStatusText: String {
        if isBusy { return "切换中…" }
        guard status.isHotspotRunning else { return "已关闭" }
        let proxyTag: String
        switch config.proxyMode {
        case .disabled: proxyTag = ""
        case .transparentTUN: proxyTag = appliedProxyTUN != nil ? " · TUN代理" : ""
        case .portBridge: proxyTag = " · 端口代理"
        }
        if clients.isEmpty { return "运行中\(proxyTag)" }
        return "运行中\(proxyTag) · \(clients.count) 台"
    }

    func setPolling(activeView: Bool) {
        refreshTimer?.invalidate()
        let interval: TimeInterval = activeView ? 3.0 : 30.0
        let timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.refreshAll(runDoctor: false)
                self?.syncRuntimeServicesIfNeeded()
            }
        }
        timer.tolerance = activeView ? 0.5 : 5.0
        refreshTimer = timer
    }

    func stopBackgroundServices() {
        refreshTimer?.invalidate()
        refreshTimer = nil
        relay.stop()
        forwarder.stopAll()
        idleWatcher.stop()
        idleWatcherActive = false
    }

    func refreshAll(runDoctor: Bool = false) {
        let insp = inspector
        let cfg = config
        let modIf = preferredModuleInterface
        let relaySnapshot = relay.stats()
        let fwdSnapshot = forwarder.statuses()
        let idleRem = idleWatcherActive ? idleWatcher.remainingIdleSeconds() : nil
        let doc = doctor

        DispatchQueue.global(qos: .utility).async { [weak self] in
            let st = insp.detectHotspotStatus()
            let ups = insp.listUpstreamCandidates(preferredModuleBSD: modIf)
            let cls = insp.listConnectedClients(bridgeInterface: st.bridgeInterface)
            let lst = insp.scanListeners()
            let oppo = insp.detectOPlusConnectStatus(listeners: lst)
            let pwSync = insp.detectPasswordSyncState(config: cfg)
            let tuns = insp.listProxyTUNCandidates()
            let proxies = insp.detectLocalProxies(listeners: lst)
            let report = runDoctor ? doc.runFullCheck(config: cfg, relayStats: relaySnapshot, preferredModuleBSD: modIf) : nil

            DispatchQueue.main.async {
                guard let self else { return }
                self.status = st
                self.upstreams = ups
                if let savedID = self.config.upstreamServiceID,
                   !savedID.isEmpty,
                   !ups.contains(where: { $0.serviceID == savedID && $0.isEligibleHotspotUpstream }) {
                    // Self-heal stale service IDs left over from inactive Network Locations.
                    self.config.upstreamServiceID = nil
                    try? self.configStore.save(self.config)
                }
                self.clients = cls
                self.listeners = lst
                self.oppoStatus = oppo
                self.passwordSyncState = pwSync
                self.proxyTUNCandidates = tuns
                self.localProxies = proxies
                if !st.isHotspotRunning {
                    self.appliedProxyTUN = nil
                }
                self.relayStats = relaySnapshot
                self.forwarderStatuses = fwdSnapshot
                self.remainingIdleSeconds = st.isHotspotRunning ? idleRem : nil
                if let report { self.doctorReport = report }
            }
        }
    }

    func saveConfig() {
        do {
            try configStore.save(config)
            bannerMessage = nil
            syncRuntimeServicesIfNeeded()
        } catch {
            bannerMessage = error.localizedDescription
        }
    }

    func setHotspotEnabled(_ enable: Bool) {
        guard !isBusy, status.isHotspotRunning != enable else { return }
        if let savedID = config.upstreamServiceID, !savedID.isEmpty {
            let validUpstreams = inspector.listUpstreamCandidates(preferredModuleBSD: preferredModuleInterface)
            if !validUpstreams.contains(where: { $0.serviceID == savedID && $0.isEligibleHotspotUpstream }) {
                config.upstreamServiceID = nil
            }
        }
        do {
            try configStore.save(config)
        } catch {
            bannerMessage = error.localizedDescription
            return
        }

        isBusy = true
        bannerMessage = enable ? "正在请求管理员授权并启动低功耗热点…" : "正在关闭热点并断电 Wi-Fi 网卡…"
        needsSystemWiFiSetup = false

        let cfgPath = configStore.configURL.path
        let modIf = preferredModuleInterface
        let mgr = manager

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = mgr.applyWithGUIElevation(
                enable: enable,
                configPath: cfgPath,
                preferredModuleBSD: modIf
            )
            DispatchQueue.main.async {
                guard let self else { return }
                self.isBusy = false
                switch result {
                case .started(let bIf, let bIP, _, _, let syncedPW, let syncedMdat, let appliedTUN):
                    if let pw = syncedPW, !pw.isEmpty {
                        self.config.password = pw
                    }
                    if let mdat = syncedMdat, !mdat.isEmpty {
                        self.config.lastSyncedKeychainModDate = mdat
                        self.config.passwordModifiedLocally = false
                        try? self.configStore.save(self.config)
                    }
                    self.appliedProxyTUN = appliedTUN
                    let proxyHint: String
                    if let tun = appliedTUN {
                        proxyHint = "，已开启 TUN 透明代理（\(tun)）"
                    } else if self.config.proxyMode == .portBridge {
                        proxyHint = "，已开启代理端口桥接（\(bIP):\(self.config.proxyBridgeListenPort)）"
                    } else {
                        proxyHint = ""
                    }
                    self.bannerMessage = "热点已启动（\(bIf) · \(bIP)）\(proxyHint)，密码已与系统同步，O+互联 与本机服务已就绪。"
                    self.needsSystemWiFiSetup = false
                case .stopped(let wifiOff):
                    self.appliedProxyTUN = nil
                    self.relay.stop()
                    self.forwarder.stopAll()
                    self.idleWatcher.stop()
                    self.idleWatcherActive = false
                    self.bannerMessage = wifiOff ? "热点已关闭，Wi-Fi 网卡已断电（0 mW）。" : "热点已关闭。"
                case .passwordSynced, .proxyApplied:
                    break
                case .needsInitialWiFiOptionsSetup(let reason):
                    self.needsSystemWiFiSetup = true
                    self.bannerMessage = reason
                case .requiresAdministrator(let hint):
                    self.bannerMessage = hint
                case .failed(let msg):
                    self.bannerMessage = msg
                }
                self.refreshAll(runDoctor: true)
                self.syncRuntimeServicesIfNeeded()
            }
        }
    }

    func markPasswordOrSSIDEdited() {
        config.passwordModifiedLocally = true
        if case .synced = passwordSyncState {
            passwordSyncState = .outOfSync(systemModDate: config.lastSyncedKeychainModDate)
        }
    }

    func syncPasswordWithSystem(pushToSystem: Bool) {
        guard !isBusy else { return }
        if pushToSystem {
            do {
                try configStore.save(config)
            } catch {
                bannerMessage = error.localizedDescription
                return
            }
        }

        isBusy = true
        bannerMessage = pushToSystem
            ? "正在将热点名称与密码同步到系统设置…"
            : "正在尝试从系统设置读取热点密码…"

        let cfgPath = configStore.configURL.path
        let mgr = manager

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let res = mgr.syncPasswordWithGUIElevation(pushToSystem: pushToSystem, configPath: cfgPath)
            DispatchQueue.main.async {
                guard let self else { return }
                self.isBusy = false
                switch res {
                case .passwordSynced(let pw, let mdat, let restarted):
                    if let pw, !pw.isEmpty {
                        self.config.password = pw
                    }
                    if let mdat, !mdat.isEmpty {
                        self.config.lastSyncedKeychainModDate = mdat
                    }
                    self.config.passwordModifiedLocally = false
                    if !pushToSystem {
                        let ap = self.inspector.readAirPortInternetSharingSnapshot()
                        if let ssid = ap.ssid, !ssid.isEmpty {
                            self.config.ssid = ssid
                        }
                    }
                    try? self.configStore.save(self.config)
                    if pushToSystem {
                        self.bannerMessage = restarted
                            ? "密码已同步至系统设置并重启热点生效，二维码现已完全一致。"
                            : "密码已同步至系统设置，二维码与系统互联网共享现已完全一致。"
                    } else {
                        self.bannerMessage = "已从系统设置同步热点密码，二维码已更新。"
                    }
                case .failed(let msg):
                    self.bannerMessage = msg
                case .requiresAdministrator(let hint):
                    self.bannerMessage = hint
                default:
                    break
                }
                self.refreshAll(runDoctor: true)
            }
        }
    }

    func applyHotspotProxyMode() {
        guard !isBusy else { return }

        if config.proxyMode == .portBridge {
            if let target = UInt16(proxyTargetPortInput.trimmingCharacters(in: .whitespaces)), target > 0 {
                config.proxyBridgeTargetPort = target
            }
            if let listen = UInt16(proxyListenPortInput.trimmingCharacters(in: .whitespaces)), listen > 0 {
                config.proxyBridgeListenPort = listen
            }
        }

        do {
            try configStore.save(config)
        } catch {
            bannerMessage = error.localizedDescription
            return
        }

        // Switching to portBridge when no PF TUN rule is active needs no elevation.
        if config.proxyMode == .portBridge && appliedProxyTUN == nil {
            syncRuntimeServicesIfNeeded()
            let bIP = status.bridgeIPv4 ?? config.gatewayIP
            bannerMessage = status.isHotspotRunning
                ? "热点代理端口桥接已生效：手机 Wi-Fi 代理填写 \(bIP):\(config.proxyBridgeListenPort)（转发至 127.0.0.1:\(config.proxyBridgeTargetPort)）。"
                : "已保存代理端口桥接配置（\(config.proxyBridgeListenPort) → 127.0.0.1:\(config.proxyBridgeTargetPort)），开启热点后自动生效。"
            refreshAll(runDoctor: true)
            return
        }

        // If hotspot is not running yet, just save the preference; it applies automatically on hotspot start.
        guard status.isHotspotRunning else {
            appliedProxyTUN = nil
            bannerMessage = config.proxyMode == .transparentTUN
                ? "已配置 TUN 透明代理，开启热点后将自动启用转发（手机免配置）。"
                : "已关闭热点代理转发，开启热点后将直连物理上游网卡。"
            refreshAll(runDoctor: true)
            return
        }

        let enableTUN = (config.proxyMode == .transparentTUN)
        isBusy = true
        bannerMessage = enableTUN
            ? "正在请求管理员授权并启用热点 TUN 透明代理转发…"
            : "正在清理热点 TUN 透明代理转发规则…"

        let cfgPath = configStore.configURL.path
        let mgr = manager

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let res = mgr.applyProxyWithGUIElevation(enable: enableTUN, configPath: cfgPath)
            DispatchQueue.main.async {
                guard let self else { return }
                self.isBusy = false
                switch res {
                case .proxyApplied(let tun):
                    self.appliedProxyTUN = tun
                    if let tun {
                        self.bannerMessage = "热点 TUN 透明代理已生效（\(self.status.bridgeInterface ?? "bridge100") → \(tun)），手机无需配置代理；O+互联 与热点内网保持直连。"
                    } else if self.config.proxyMode == .portBridge {
                        let bIP = self.status.bridgeIPv4 ?? self.config.gatewayIP
                        self.bannerMessage = "已切换为代理端口桥接：手机 Wi-Fi 代理填写 \(bIP):\(self.config.proxyBridgeListenPort)。"
                    } else {
                        self.bannerMessage = "已关闭热点透明代理，热点设备已恢复直连上游网卡。"
                    }
                case .failed(let msg):
                    self.bannerMessage = msg
                case .requiresAdministrator(let hint):
                    self.bannerMessage = hint
                default:
                    break
                }
                self.syncRuntimeServicesIfNeeded()
                self.refreshAll(runDoctor: true)
            }
        }
    }

    func selectDetectedLocalProxy(_ candidate: HotspotProxyCandidate) {
        config.proxyBridgeTargetPort = candidate.port
        config.proxyBridgeListenPort = candidate.port
        proxyTargetPortInput = String(candidate.port)
        proxyListenPortInput = String(candidate.port)
        saveConfig()
    }

    func copyBridgeProxyAddress() {
        let bIP = status.bridgeIPv4 ?? config.gatewayIP
        let text = "\(bIP):\(config.proxyBridgeListenPort)"
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        copiedProxyAddress = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            self?.copiedProxyAddress = false
        }
    }

    func syncRuntimeServicesIfNeeded() {
        guard status.isHotspotRunning,
              let bridgeIf = status.bridgeInterface,
              let bridgeIP = status.bridgeIPv4 else {
            relay.stop()
            forwarder.stopAll()
            idleWatcher.stop()
            idleWatcherActive = false
            relayStats = relay.stats()
            forwarderStatuses = []
            return
        }

        if config.enableMulticastRelay {
            if !relay.stats().isRunning,
               let up = inspector.preferredUpstream(
                   configuredID: config.upstreamServiceID,
                   preferredModuleBSD: preferredModuleInterface
               ),
               let lanIP = up.ipv4Address {
                _ = relay.start(
                    bridgeInterface: bridgeIf,
                    bridgeIP: bridgeIP,
                    lanInterface: up.bsdName,
                    lanIP: lanIP,
                    rules: config.multicastRules
                )
            }
        } else {
            relay.stop()
        }

        var desired = config.exposedPorts.filter(\.enabled)
        if config.proxyMode == .portBridge,
           config.proxyBridgeListenPort > 0,
           config.proxyBridgeTargetPort > 0 {
            desired.removeAll { $0.listenPort == config.proxyBridgeListenPort }
            desired.append(HotspotExposedPort(
                listenPort: config.proxyBridgeListenPort,
                targetPort: config.proxyBridgeTargetPort,
                label: "热点代理端口桥接",
                enabled: true
            ))
        }
        let currentKeys = Set(forwarder.statuses().map { "\($0.bindHost):\($0.listenPort)->\($0.targetPort)" })
        let desiredKeys = Set(desired.map { "\(bridgeIP):\($0.listenPort)->\($0.targetPort)" })
        if currentKeys != desiredKeys {
            forwarder.sync(bindHost: bridgeIP, rules: desired)
        }

        if config.idleShutdownMinutes > 0 {
            if !idleWatcherActive {
                idleWatcherActive = true
                idleWatcher.start(idleMinutes: config.idleShutdownMinutes) { [weak self] in
                    Task { @MainActor in
                        guard let self, self.status.isHotspotRunning else { return }
                        self.setHotspotEnabled(false)
                    }
                }
            }
        } else if idleWatcherActive {
            idleWatcher.stop()
            idleWatcherActive = false
        }

        relayStats = relay.stats()
        forwarderStatuses = forwarder.statuses()
    }

    func toggleExposedPort(port: UInt16, label: String) {
        if let idx = config.exposedPorts.firstIndex(where: { $0.listenPort == port }) {
            config.exposedPorts.remove(at: idx)
        } else {
            config.exposedPorts.append(HotspotExposedPort(listenPort: port, targetPort: port, label: label, enabled: true))
        }
        saveConfig()
    }

    func addCustomExposedPort() {
        guard let port = UInt16(customPortInput.trimmingCharacters(in: .whitespaces)), port > 0 else { return }
        let trimmedLabel = customLabelInput.trimmingCharacters(in: .whitespaces)
        let label = trimmedLabel.isEmpty ? "本地服务 :\(port)" : trimmedLabel
        config.exposedPorts.removeAll { $0.listenPort == port }
        config.exposedPorts.append(HotspotExposedPort(listenPort: port, targetPort: port, label: label, enabled: true))
        customPortInput = ""
        customLabelInput = ""
        saveConfig()
    }

    func isPortExposed(_ port: UInt16) -> Bool {
        config.exposedPorts.contains { $0.listenPort == port && $0.enabled }
    }

    func copyProxyBypassRules() {
        guard let snippet = doctorReport?.proxyBypassSnippet else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(snippet, forType: .string)
        copiedBypassRules = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            self?.copiedBypassRules = false
        }
    }
}
