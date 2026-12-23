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
    @Published private(set) var isBusy = false
    @Published var bannerMessage: String?
    @Published var needsSystemWiFiSetup = false
    @Published private(set) var remainingIdleSeconds: Int?
    @Published var preferredModuleInterface: String?

    // View state kept on store for SwiftUI compatibility without requiring SwiftUIMacros
    @Published var showQRCode = false
    @Published var customPortInput = ""
    @Published var customLabelInput = ""
    @Published var copiedBypassRules = false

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
        self.status = inspector.detectHotspotStatus()
        self.relayStats = relay.stats()
        refreshAll(runDoctor: false)
        syncRuntimeServicesIfNeeded()
        setPolling(activeView: false)
    }

    var menuBarStatusText: String {
        if isBusy { return "切换中…" }
        guard status.isHotspotRunning else { return "已关闭" }
        if clients.isEmpty { return "运行中" }
        return "运行中 · \(clients.count) 台"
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
                case .started(let bIf, let bIP, _, _):
                    self.bannerMessage = "热点已启动（\(bIf) · \(bIP)），O+互联 组播中继与本机转发已就绪。"
                    self.needsSystemWiFiSetup = false
                case .stopped(let wifiOff):
                    self.relay.stop()
                    self.forwarder.stopAll()
                    self.idleWatcher.stop()
                    self.idleWatcherActive = false
                    self.bannerMessage = wifiOff ? "热点已关闭，Wi-Fi 网卡已断电（0 mW）。" : "热点已关闭。"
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

        let desired = config.exposedPorts.filter(\.enabled)
        let currentPorts = Set(forwarder.statuses().map(\.listenPort))
        let desiredPorts = Set(desired.map(\.listenPort))
        if currentPorts != desiredPorts {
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
