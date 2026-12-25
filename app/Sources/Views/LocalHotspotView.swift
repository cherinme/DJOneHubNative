import AppKit
import SwiftUI

/// 本地低功耗热点与 O+互联 / 局域网服务互通工作台。
struct LocalHotspotView: View {
    @EnvironmentObject private var hotspot: LocalHotspotStore

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                header

                if let banner = hotspot.bannerMessage, !banner.isEmpty {
                    bannerPanel(banner)
                }

                statusAndRadioPanel
                proxyForwardingPanel
                clientsAndOPlusPanel
                localServicesPanel
                diagnosticsPanel
            }
            .padding(18)
            .frame(maxWidth: 900, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .top)
        }
        .navigationTitle("本地热点")
        .onAppear {
            hotspot.refreshAll(runDoctor: true)
            hotspot.setPolling(activeView: true)
        }
        .onDisappear {
            hotspot.setPolling(activeView: false)
        }
    }

    // MARK: - Header

    private var header: some View {
        HStack(alignment: .center, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text("本地热点")
                    .font(.title2.bold())
                Text("发出低功耗本机 Wi-Fi 热点，共享 4G 模块或物理有线网络，并打通 O+互联 与本机局域网服务。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 20)
            HStack(spacing: 8) {
                if hotspot.isBusy {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityLabel(hotspot.status.isHotspotRunning ? "正在关闭热点" : "正在开启热点")
                }
                Toggle("开启热点", isOn: Binding(
                    get: { hotspot.status.isHotspotRunning },
                    set: { hotspot.setHotspotEnabled($0) }
                ))
                .toggleStyle(.switch)
                .disabled(hotspot.isBusy)
            }
        }
        .padding(.horizontal, 2)
    }

    private func bannerPanel(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: hotspot.needsSystemWiFiSetup ? "exclamationmark.triangle.fill" : "info.circle.fill")
                .foregroundStyle(hotspot.needsSystemWiFiSetup ? .orange : .accentColor)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 6) {
                Text(message)
                    .font(.callout)
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                if hotspot.needsSystemWiFiSetup {
                    Button("打开系统互联网共享设置") {
                        HotspotManager.openSystemSharingSettings()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
            }
            Spacer()
            Button {
                hotspot.bannerMessage = nil
            } label: {
                Image(systemName: "xmark")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("关闭提示")
        }
        .hotspotPanel()
    }

    // MARK: - Status & Radio Configuration

    private var statusAndRadioPanel: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 10) {
                Text("射频与低功耗配置")
                    .font(.headline)
                Spacer()
                runtimeBadge
                Button {
                    hotspot.refreshAll(runDoctor: true)
                } label: {
                    Label("刷新", systemImage: "arrow.clockwise")
                }
                .controlSize(.small)
                .disabled(hotspot.isBusy)
            }

            Divider()

            HStack(spacing: 20) {
                metricCell(
                    title: "网桥地址",
                    value: hotspot.status.bridgeIPv4 ?? "未分配"
                )
                metricCell(
                    title: "射频频段 / 信道",
                    value: radioSummaryText
                )
                metricCell(
                    title: "硬件发射功率",
                    value: hotspot.status.isHotspotRunning
                        ? (hotspot.status.transmitPowerMW > 0 ? "\(hotspot.status.transmitPowerMW) mW" : "硬件自适应")
                        : (hotspot.status.wifiPowerOn ? "待机" : "0 mW（已断电）")
                )
                metricCell(
                    title: "无人自动休眠",
                    value: idleSummaryText
                )
            }

            Divider()

            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 14, verticalSpacing: 10) {
                GridRow {
                    Text("热点名称 (SSID)")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    TextField("DJOneHub-Hotspot", text: Binding(
                        get: { hotspot.config.ssid },
                        set: {
                            guard $0 != hotspot.config.ssid else { return }
                            hotspot.config.ssid = $0
                            hotspot.markPasswordOrSSIDEdited()
                        }
                    ))
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 280)
                    .disabled(hotspot.isBusy)
                }

                GridRow {
                    Text("WPA2 密码")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    HStack(spacing: 8) {
                        TextField("至少 8 位密码", text: Binding(
                            get: { hotspot.config.password },
                            set: {
                                guard $0 != hotspot.config.password else { return }
                                hotspot.config.password = $0
                                hotspot.markPasswordOrSSIDEdited()
                            }
                        ))
                        .textFieldStyle(.roundedBorder)
                        .frame(maxWidth: 220)
                        .disabled(hotspot.isBusy)
                        passwordSyncBadge
                    }
                }

                GridRow {
                    Text("功耗模式")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Picker("功耗模式", selection: $hotspot.config.powerProfile) {
                        ForEach(HotspotPowerProfile.allCases) { profile in
                            Text(profile.displayName).tag(profile)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(maxWidth: 360)
                    .disabled(hotspot.isBusy)
                    .onChange(of: hotspot.config.powerProfile) { _ in
                        hotspot.config.channelOverride = nil
                        hotspot.saveConfig()
                    }
                }

                GridRow {
                    Text("物理上游网卡")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Picker("物理上游网卡", selection: Binding(
                        get: { hotspot.config.upstreamServiceID ?? "" },
                        set: {
                            hotspot.config.upstreamServiceID = $0.isEmpty ? nil : $0
                            hotspot.saveConfig()
                        }
                    )) {
                        Text("自动优先（4G 模块 / 在线物理有线）").tag("")
                        ForEach(hotspot.upstreams.filter(\.isEligibleHotspotUpstream)) { up in
                            let modTag = (up.bsdName == hotspot.preferredModuleInterface) ? " [4G 模块]" : ""
                            let stateTag = up.isActive ? " · 在线" : " · 未连接"
                            Text("\(up.name) (\(up.bsdName))\(modTag)\(stateTag)").tag(up.serviceID)
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: 360)
                    .disabled(hotspot.isBusy)
                }

                GridRow {
                    Text("无人自动关闭")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Picker("无人自动关闭", selection: $hotspot.config.idleShutdownMinutes) {
                        Text("5 分钟").tag(5)
                        Text("15 分钟").tag(15)
                        Text("30 分钟").tag(30)
                        Text("60 分钟").tag(60)
                        Text("不自动关闭").tag(0)
                    }
                    .labelsHidden()
                    .frame(width: 140)
                    .onChange(of: hotspot.config.idleShutdownMinutes) { _ in hotspot.saveConfig() }
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                Toggle("关闭热点时自动断电 Wi-Fi 网卡（0 mW 零待机功耗）", isOn: $hotspot.config.powerOffWiFiOnStop)
                    .onChange(of: hotspot.config.powerOffWiFiOnStop) { _ in hotspot.saveConfig() }
                Toggle("启用 O+互联 / 局域网组播发现中继（239.255.255.250 & LocalSend）", isOn: $hotspot.config.enableMulticastRelay)
                    .onChange(of: hotspot.config.enableMulticastRelay) { _ in hotspot.saveConfig() }
            }
            .font(.callout)

            HStack(spacing: 8) {
                Button(hotspot.showQRCode ? "隐藏扫码二维码" : "显示手机扫码二维码") {
                    hotspot.saveConfig()
                    hotspot.showQRCode.toggle()
                }
                .controlSize(.small)

                Button("同步密码到系统") {
                    hotspot.syncPasswordWithSystem(pushToSystem: true)
                }
                .controlSize(.small)
                .disabled(hotspot.isBusy)
                .help("将软件内的热点名称与密码写入系统设置与钥匙串（运行中会自动平滑重启热点生效），保证扫码密码与系统设置一致")

                Button("从系统读取") {
                    hotspot.syncPasswordWithSystem(pushToSystem: false)
                }
                .controlSize(.small)
                .disabled(hotspot.isBusy)
                .help("尝试从系统钥匙串读取「互联网共享」密码到本软件与二维码")

                Button("系统共享设置") {
                    HotspotManager.openSystemSharingSettings()
                }
                .controlSize(.small)

                Spacer()

                Button("保存配置") {
                    hotspot.saveConfig()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(hotspot.isBusy)
            }

            if hotspot.showQRCode {
                let payload = HotspotQRCodeGenerator.wifiPayload(
                    ssid: hotspot.config.ssid,
                    password: hotspot.config.password
                )
                if let img = HotspotQRCodeGenerator.renderNSImage(from: payload, size: 170) {
                    Divider()
                    HStack(spacing: 16) {
                        Image(nsImage: img)
                            .interpolation(.none)
                            .resizable()
                            .frame(width: 148, height: 148)
                            .background(Color.white)
                            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        VStack(alignment: .leading, spacing: 5) {
                            HStack(spacing: 8) {
                                Text("手机扫码直连热点")
                                    .font(.callout.bold())
                                passwordSyncBadge
                            }
                            Text("名称：\(hotspot.config.ssid)")
                                .font(.caption.monospaced())
                            Text("密码：\(hotspot.config.password)")
                                .font(.caption.monospaced())
                            if hotspot.passwordSyncState != .synced {
                                Text("提示：当前密码尚未与系统设置同步，请点击上方「同步密码到系统」后再扫码。")
                                    .font(.caption)
                                    .foregroundStyle(.orange)
                            } else {
                                Text("密码已与系统设置同步；连接后可直接与本机 O+互联 及本地服务互通。")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                    }
                }
            }
        }
        .hotspotPanel()
    }

    // MARK: - Hotspot Proxy Forwarding

    private var proxyForwardingPanel: some View {
        let bridgeIP = hotspot.status.bridgeIPv4 ?? hotspot.config.gatewayIP

        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("热点走本机代理")
                        .font(.headline)
                    Text("本机开启代理软件（Quantumult X / Clash / Surge 等）时，让连入热点的手机/设备共享本机代理，同时保持 O+互联 与热点内网直连。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                proxyStatusBadge
            }

            Divider()

            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 14, verticalSpacing: 10) {
                GridRow {
                    Text("代理模式")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Picker("代理模式", selection: $hotspot.config.proxyMode) {
                        ForEach(HotspotProxyMode.allCases) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(maxWidth: 380)
                    .disabled(hotspot.isBusy)
                }

                if hotspot.config.proxyMode == .transparentTUN {
                    GridRow {
                        Text("本机代理 TUN")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        Picker("本机代理 TUN", selection: Binding(
                            get: { hotspot.config.proxyTUNInterface ?? "" },
                            set: { hotspot.config.proxyTUNInterface = $0.isEmpty ? nil : $0 }
                        )) {
                            if let autoTUN = hotspot.proxyTUNCandidates.first(where: \.isLikelyProxyTUN) ?? hotspot.proxyTUNCandidates.first {
                                Text("自动检测（当前：\(autoTUN.displayLabel)）").tag("")
                            } else {
                                Text("自动检测（当前未发现活跃代理 TUN）").tag("")
                            }
                            ForEach(hotspot.proxyTUNCandidates) { tun in
                                Text(tun.displayLabel).tag(tun.name)
                            }
                        }
                        .labelsHidden()
                        .frame(maxWidth: 380)
                        .disabled(hotspot.isBusy)
                    }
                }

                if hotspot.config.proxyMode == .portBridge {
                    GridRow {
                        Text("本机代理端口")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        HStack(spacing: 8) {
                            TextField("7890", text: $hotspot.proxyTargetPortInput)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 90)
                                .disabled(hotspot.isBusy)
                            Text("→ 热点暴露端口")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            TextField("7890", text: $hotspot.proxyListenPortInput)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 90)
                                .disabled(hotspot.isBusy)
                        }
                    }
                }
            }

            if hotspot.config.proxyMode == .transparentTUN {
                Text("通过独立 PF 锚点（com.apple/900.djonehub-hotspot）将热点公网与 Fake-IP 流量透明 NAT 至本机代理 TUN，手机无需手动设置代理；关闭热点或切回直连时自动清理规则。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if hotspot.config.proxyMode == .portBridge {
                if !hotspot.localProxies.isEmpty {
                    HStack(spacing: 6) {
                        Text("检测到本机代理：")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        ForEach(hotspot.localProxies.prefix(4)) { cand in
                            Button(cand.displayLabel) {
                                hotspot.selectDetectedLocalProxy(cand)
                            }
                            .controlSize(.mini)
                        }
                    }
                }
                HStack(spacing: 10) {
                    Text("手机 Wi-Fi 手动 HTTP 代理：服务器 \(bridgeIP)  端口 \(hotspot.config.proxyBridgeListenPort)（免管理员权限，仅限热点内网访问）")
                        .font(.caption.monospaced())
                        .foregroundStyle(.primary)
                    Spacer()
                    Button(hotspot.copiedProxyAddress ? "已复制" : "复制地址") {
                        hotspot.copyBridgeProxyAddress()
                    }
                    .controlSize(.small)
                }
            }

            HStack(spacing: 10) {
                Button(hotspot.config.proxyMode == .disabled ? "应用关闭代理" : "保存并应用代理转发") {
                    hotspot.applyHotspotProxyMode()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(hotspot.isBusy)

                if hotspot.config.proxyMode == .transparentTUN,
                   hotspot.status.isHotspotRunning,
                   let applied = hotspot.appliedProxyTUN {
                    Label("已生效：\(hotspot.status.bridgeInterface ?? "bridge100") → \(applied)", systemImage: "checkmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.green)
                } else if hotspot.config.proxyMode == .portBridge,
                          hotspot.status.isHotspotRunning {
                    Label("桥接监听中：\(bridgeIP):\(hotspot.config.proxyBridgeListenPort)", systemImage: "checkmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.green)
                }
                Spacer()
            }
        }
        .hotspotPanel()
    }

    // MARK: - Clients & O+Connect Interop

    private var clientsAndOPlusPanel: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("已连设备与 O+互联 互通")
                    .font(.headline)
                Spacer()
                Text("已连 \(hotspot.clients.count) 台")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                let oppo = hotspot.oppoStatus
                let running = oppo?.daemonRunning ?? false
                HStack(spacing: 8) {
                    Image(systemName: running ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .foregroundStyle(running ? .green : .orange)
                        .accessibilityHidden(true)
                    if running {
                        let scpText = (oppo?.scpPort10152Reachable == true) ? " · 核心端口 10152 可达" : ""
                        Text("O+Connect Service 运行中（PID \(oppo?.daemonPID ?? 0)）\(scpText)")
                            .font(.callout)
                    } else {
                        Text("未检测到运行中的 O+Connect 后台服务")
                            .font(.callout)
                    }
                }

                HStack(spacing: 8) {
                    Image(systemName: hotspot.relayStats.isRunning ? "dot.radiowaves.left.and.right" : "pause.circle")
                        .foregroundStyle(hotspot.relayStats.isRunning ? .green : .secondary)
                        .accessibilityHidden(true)
                    if hotspot.relayStats.isRunning {
                        Text("组播中继运行中（\(hotspot.relayStats.bridgeInterface ?? "-") ↔ \(hotspot.relayStats.lanInterface ?? "-") · 手机→Mac \(hotspot.relayStats.hotspotToHostPackets) / Mac→手机 \(hotspot.relayStats.hostToHotspotPackets) / 防环去重 \(hotspot.relayStats.droppedDuplicates)）")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Text("组播中继待命：开启热点后自动在热点网桥与主机网卡之间转发 O+互联 (239.255.255.250:10150/10160) 与 LocalSend 发现报文。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Divider()

            if hotspot.clients.isEmpty {
                Text("当前没有设备连接到本机热点。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(hotspot.clients) { client in
                        HStack(spacing: 10) {
                            Image(systemName: client.isAliveInARP ? "iphone.radiowaves.left.and.right" : "iphone")
                                .foregroundStyle(client.isAliveInARP ? .green : .secondary)
                                .accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(client.hostname)
                                    .font(.callout.weight(.medium))
                                Text("\(client.ipAddress) · \(client.macAddress)")
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Text(client.isAliveInARP ? "在线" : "租约缓存")
                                .font(.caption)
                                .foregroundStyle(client.isAliveInARP ? .green : .secondary)
                        }
                    }
                }
            }
        }
        .hotspotPanel()
    }

    // MARK: - Scoped Localhost Port Forwarding

    private var localServicesPanel: some View {
        let bridgeIP = hotspot.status.bridgeIPv4 ?? hotspot.config.gatewayIP
        let loopback = hotspot.listeners.filter { $0.proto == "TCP" && $0.isLoopbackOnly }

        return VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("本机服务安全暴露（仅限热点网桥 \(bridgeIP)）")
                    .font(.headline)
                Text("监听 0.0.0.0 的服务（如 O+互联）连入热点即可直接互通；下方可将仅限 127.0.0.1 的本机服务转发给热点设备，且绝不暴露给外网。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 8) {
                TextField("端口（如 8000）", text: $hotspot.customPortInput)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 130)
                TextField("备注名称（可选）", text: $hotspot.customLabelInput)
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 220)
                Button("添加转发") {
                    hotspot.addCustomExposedPort()
                }
                .controlSize(.small)
                Spacer()
            }

            if !hotspot.config.exposedPorts.isEmpty {
                Divider()
                VStack(alignment: .leading, spacing: 6) {
                    Text("已配置暴露规则")
                        .font(.caption.bold())
                        .foregroundStyle(.secondary)
                    ForEach(hotspot.config.exposedPorts) { rule in
                        HStack {
                            Text("\(rule.label)  (\(bridgeIP):\(rule.listenPort) → 127.0.0.1:\(rule.targetPort))")
                                .font(.caption.monospaced())
                            Spacer()
                            Button("移除", role: .destructive) {
                                hotspot.toggleExposedPort(port: rule.listenPort, label: rule.label)
                            }
                            .controlSize(.small)
                        }
                    }
                }
            }

            if !loopback.isEmpty {
                Divider()
                VStack(alignment: .leading, spacing: 6) {
                    Text("自动发现的仅本机 TCP 服务 (\(loopback.count))")
                        .font(.caption.bold())
                        .foregroundStyle(.secondary)
                    ForEach(loopback.prefix(12)) { svc in
                        HStack {
                            VStack(alignment: .leading, spacing: 1) {
                                Text("\(svc.processName)  :\(svc.port)")
                                    .font(.callout)
                                if hotspot.isPortExposed(svc.port) {
                                    Text("热点访问：\(bridgeIP):\(svc.port)")
                                        .font(.caption.monospaced())
                                        .foregroundStyle(.green)
                                }
                            }
                            Spacer()
                            Toggle("暴露端口 \(svc.port)", isOn: Binding(
                                get: { hotspot.isPortExposed(svc.port) },
                                set: { _ in hotspot.toggleExposedPort(port: svc.port, label: svc.processName) }
                            ))
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.small)
                        }
                    }
                }
            }
        }
        .hotspotPanel()
    }

    // MARK: - Diagnostics

    private var diagnosticsPanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("互通全链路诊断")
                    .font(.headline)
                Spacer()
                if hotspot.doctorReport != nil {
                    Button(hotspot.copiedBypassRules ? "已复制代理跳过规则" : "复制代理跳过规则") {
                        hotspot.copyProxyBypassRules()
                    }
                    .controlSize(.small)
                }
                Button("重新体检") {
                    hotspot.refreshAll(runDoctor: true)
                }
                .controlSize(.small)
            }

            if let report = hotspot.doctorReport {
                Divider()
                ForEach(report.items) { item in
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: severityIcon(item.severity))
                            .foregroundStyle(severityColor(item.severity))
                            .frame(width: 16)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.title)
                                .font(.callout.weight(.medium))
                            Text(item.detail)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            if let sug = item.suggestion {
                                Text("建议：\(sug)")
                                    .font(.caption)
                                    .foregroundStyle(.primary)
                            }
                        }
                        Spacer()
                    }
                }
            } else {
                Text("点击「重新体检」检查热点射频、安全模式、物理上游、代理/TUN 路由冲突、防火墙与 O+互联状态。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .hotspotPanel()
    }

    // MARK: - Helpers

    private var runtimeBadge: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(hotspot.status.isHotspotRunning ? Color.green : Color.secondary)
                .frame(width: 7, height: 7)
            Text(hotspot.status.isHotspotRunning ? "运行中" : "已关闭")
                .font(.caption.weight(.medium))
                .foregroundStyle(hotspot.status.isHotspotRunning ? .primary : .secondary)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(Color(nsColor: .windowBackgroundColor))
        .clipShape(Capsule())
    }

    private var passwordSyncBadge: some View {
        let isSynced = (hotspot.passwordSyncState == .synced)
        let text: String
        switch hotspot.passwordSyncState {
        case .synced: text = "已与系统同步"
        case .outOfSync: text = "与系统不同步"
        case .systemNotConfigured: text = "系统未写入"
        }
        return HStack(spacing: 4) {
            Image(systemName: isSynced ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .font(.caption2)
                .foregroundStyle(isSynced ? Color.green : Color.orange)
            Text(text)
                .font(.caption2.weight(.medium))
                .foregroundStyle(isSynced ? Color.secondary : Color.orange)
        }
    }

    private var proxyStatusBadge: some View {
        let active: Bool
        let text: String
        switch hotspot.config.proxyMode {
        case .disabled:
            active = false
            text = "直连"
        case .transparentTUN:
            active = (hotspot.appliedProxyTUN != nil && hotspot.status.isHotspotRunning)
            text = active ? "TUN 已转发 (\(hotspot.appliedProxyTUN ?? ""))" : "TUN 待应用"
        case .portBridge:
            active = hotspot.status.isHotspotRunning
            text = active ? "端口桥接运行中" : "端口桥接待启动"
        }
        return HStack(spacing: 5) {
            Circle()
                .fill(active ? Color.green : Color.secondary)
                .frame(width: 7, height: 7)
            Text(text)
                .font(.caption.weight(.medium))
                .foregroundStyle(active ? .primary : .secondary)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(Color(nsColor: .windowBackgroundColor))
        .clipShape(Capsule())
    }

    private var radioSummaryText: String {
        if hotspot.status.isHotspotRunning, let ch = hotspot.status.channelNumber {
            let w = hotspot.status.channelWidthMHz.map { " \($0)MHz" } ?? ""
            return "\(hotspot.status.bandDescription)\(w) · 信道 \(ch)"
        }
        return "\(hotspot.config.powerProfile.shortName) · 目标信道 \(hotspot.config.effectiveChannel)"
    }

    private var idleSummaryText: String {
        guard hotspot.config.idleShutdownMinutes > 0 else { return "已关闭" }
        if let rem = hotspot.remainingIdleSeconds, hotspot.status.isHotspotRunning, hotspot.clients.isEmpty {
            return "剩 \(rem / 60)分\(rem % 60)秒"
        }
        return "\(hotspot.config.idleShutdownMinutes) 分钟"
    }

    private func metricCell(title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.callout.monospacedDigit().weight(.medium))
        }
    }

    private func severityIcon(_ severity: HotspotCheckSeverity) -> String {
        switch severity {
        case .pass: return "checkmark.circle.fill"
        case .warn: return "exclamationmark.triangle.fill"
        case .fail: return "xmark.octagon.fill"
        }
    }

    private func severityColor(_ severity: HotspotCheckSeverity) -> Color {
        switch severity {
        case .pass: return .green
        case .warn: return .orange
        case .fail: return .red
        }
    }
}

private extension View {
    func hotspotPanel() -> some View {
        padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(nsColor: .controlBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .stroke(Color(nsColor: .separatorColor), lineWidth: 1)
            )
    }
}
