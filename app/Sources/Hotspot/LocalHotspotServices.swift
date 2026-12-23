import Darwin
import Foundation
import Network

// MARK: - Packet Deduplication Loop Guard

final class HotspotPacketDedupCache {
    private let ttlSeconds: TimeInterval
    private let maxEntries: Int
    private var entries: [UInt64: TimeInterval] = [:]
    private let lock = NSLock()

    init(ttlSeconds: TimeInterval = 0.35, maxEntries: Int = 256) {
        self.ttlSeconds = ttlSeconds
        self.maxEntries = maxEntries
    }

    static func fingerprint(port: UInt16, payload: UnsafeBufferPointer<UInt8>) -> UInt64 {
        var hash: UInt64 = 14695981039346656037
        let prime: UInt64 = 1099511628211
        hash ^= UInt64(port & 0xff)
        hash &*= prime
        hash ^= UInt64(port >> 8)
        hash &*= prime
        for byte in payload {
            hash ^= UInt64(byte)
            hash &*= prime
        }
        return hash
    }

    func markIfFresh(hash: UInt64, now: TimeInterval = CFAbsoluteTimeGetCurrent()) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if let prev = entries[hash], (now - prev) < ttlSeconds { return false }
        if entries.count >= maxEntries {
            let cutoff = now - ttlSeconds
            entries = entries.filter { $0.value >= cutoff }
            if entries.count >= maxEntries { entries.removeAll(keepingCapacity: true) }
        }
        entries[hash] = now
        return true
    }
}

// MARK: - Event-Driven UDP Multicast Relay (O+Connect / SSDP / LocalSend)

struct HotspotMulticastRelayStats: Equatable, Sendable {
    let isRunning: Bool
    let activeBindings: Int
    let hotspotToHostPackets: UInt64
    let hostToHotspotPackets: UInt64
    let droppedDuplicates: UInt64
    let bridgeInterface: String?
    let lanInterface: String?
}

final class HotspotMulticastRelay {
    private struct ChannelPair {
        let rule: HotspotMulticastRule
        let groupAddr: in_addr
        let bridgeFD: Int32
        let lanFD: Int32
        let bridgeSource: DispatchSourceRead
        let lanSource: DispatchSourceRead
    }

    private let queue = DispatchQueue(label: "com.djonehub.hotspot.multicast-relay", qos: .utility)
    private let dedup = HotspotPacketDedupCache(ttlSeconds: 0.35, maxEntries: 256)
    private var pairs: [ChannelPair] = []

    private var bridgeName: String?
    private var lanName: String?
    private var bridgeIPNum: UInt32 = 0
    private var lanIPNum: UInt32 = 0

    private var hotspotToHostPackets: UInt64 = 0
    private var hostToHotspotPackets: UInt64 = 0
    private var droppedDuplicates: UInt64 = 0
    private let statsLock = NSLock()

    deinit { stop() }

    func stats() -> HotspotMulticastRelayStats {
        statsLock.lock()
        defer { statsLock.unlock() }
        return HotspotMulticastRelayStats(
            isRunning: !pairs.isEmpty,
            activeBindings: pairs.count,
            hotspotToHostPackets: hotspotToHostPackets,
            hostToHotspotPackets: hostToHotspotPackets,
            droppedDuplicates: droppedDuplicates,
            bridgeInterface: bridgeName,
            lanInterface: lanName
        )
    }

    @discardableResult
    func start(
        bridgeInterface: String,
        bridgeIP: String,
        lanInterface: String,
        lanIP: String,
        rules: [HotspotMulticastRule]
    ) -> [String] {
        stop()

        let bridgeIdx = if_nametoindex(bridgeInterface)
        let lanIdx = if_nametoindex(lanInterface)
        var bAddr = in_addr()
        var lAddr = in_addr()
        guard bridgeIdx > 0, lanIdx > 0,
              inet_pton(AF_INET, bridgeIP, &bAddr) == 1,
              inet_pton(AF_INET, lanIP, &lAddr) == 1 else {
            return ["无法解析桥接网卡 (\(bridgeInterface)/\(bridgeIP)) 或主机网卡 (\(lanInterface)/\(lanIP))"]
        }

        statsLock.lock()
        bridgeName = bridgeInterface
        lanName = lanInterface
        bridgeIPNum = bAddr.s_addr
        lanIPNum = lAddr.s_addr
        statsLock.unlock()

        var warnings: [String] = []
        for rule in rules where rule.enabled {
            var group = in_addr()
            guard inet_pton(AF_INET, rule.group, &group) == 1 else { continue }

            guard let bFD = Self.makeBoundMulticastSocket(
                group: group, port: rule.port, ifaceIP: bAddr, ifaceIndex: bridgeIdx, enableLoopback: false
            ) else {
                warnings.append("无法在 \(bridgeInterface) 监听 \(rule.group):\(rule.port)")
                continue
            }

            guard let lFD = Self.makeBoundMulticastSocket(
                group: group, port: rule.port, ifaceIP: lAddr, ifaceIndex: lanIdx, enableLoopback: true
            ) else {
                close(bFD)
                warnings.append("无法在 \(lanInterface) 监听 \(rule.group):\(rule.port)")
                continue
            }

            let bSource = DispatchSource.makeReadSource(fileDescriptor: bFD, queue: queue)
            bSource.setEventHandler { [weak self] in
                self?.drainAndForward(fromFD: bFD, toFD: lFD, group: group, port: rule.port, fromHotspot: true)
            }
            bSource.setCancelHandler { close(bFD) }

            let lSource = DispatchSource.makeReadSource(fileDescriptor: lFD, queue: queue)
            lSource.setEventHandler { [weak self] in
                self?.drainAndForward(fromFD: lFD, toFD: bFD, group: group, port: rule.port, fromHotspot: false)
            }
            lSource.setCancelHandler { close(lFD) }

            bSource.resume()
            lSource.resume()

            statsLock.lock()
            pairs.append(ChannelPair(
                rule: rule, groupAddr: group, bridgeFD: bFD, lanFD: lFD, bridgeSource: bSource, lanSource: lSource
            ))
            statsLock.unlock()
        }
        return warnings
    }

    func stop() {
        statsLock.lock()
        let active = pairs
        pairs.removeAll()
        bridgeName = nil
        lanName = nil
        statsLock.unlock()
        for p in active {
            p.bridgeSource.cancel()
            p.lanSource.cancel()
        }
    }

    private func drainAndForward(fromFD: Int32, toFD: Int32, group: in_addr, port: UInt16, fromHotspot: Bool) {
        var buffer = [UInt8](repeating: 0, count: 4096)
        var srcAddr = sockaddr_in()
        var srcLen = socklen_t(MemoryLayout<sockaddr_in>.size)

        while true {
            let received = withUnsafeMutablePointer(to: &srcAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                    recvfrom(fromFD, &buffer, buffer.count, 0, saPtr, &srcLen)
                }
            }
            if received <= 0 { break }
            if fromHotspot && srcAddr.sin_addr.s_addr == bridgeIPNum { continue }

            let hash = buffer.withUnsafeBufferPointer { buf -> UInt64 in
                let slice = UnsafeBufferPointer(start: buf.baseAddress, count: received)
                return HotspotPacketDedupCache.fingerprint(port: port, payload: slice)
            }
            guard dedup.markIfFresh(hash: hash) else {
                statsLock.lock()
                droppedDuplicates &+= 1
                statsLock.unlock()
                continue
            }

            var dst = sockaddr_in()
            dst.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            dst.sin_family = sa_family_t(AF_INET)
            dst.sin_port = port.bigEndian
            dst.sin_addr = group

            let sent = withUnsafePointer(to: &dst) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                    sendto(toFD, buffer, received, 0, saPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            if sent > 0 {
                statsLock.lock()
                if fromHotspot { hotspotToHostPackets &+= 1 } else { hostToHotspotPackets &+= 1 }
                statsLock.unlock()
            }
        }
    }

    private static func makeBoundMulticastSocket(
        group: in_addr,
        port: UInt16,
        ifaceIP: in_addr,
        ifaceIndex: UInt32,
        enableLoopback: Bool
    ) -> Int32? {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return nil }

        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 { _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK) }

        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &one, socklen_t(MemoryLayout<Int32>.size))

        var idx = ifaceIndex
        _ = setsockopt(fd, IPPROTO_IP, IP_BOUND_IF, &idx, socklen_t(MemoryLayout<UInt32>.size))

        var bindAddr = sockaddr_in()
        bindAddr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        bindAddr.sin_family = sa_family_t(AF_INET)
        bindAddr.sin_port = port.bigEndian
        bindAddr.sin_addr = in_addr(s_addr: INADDR_ANY)

        let bindRes = withUnsafePointer(to: &bindAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                bind(fd, saPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRes == 0 else {
            close(fd)
            return nil
        }

        var mreq = ip_mreq(imr_multiaddr: group, imr_interface: ifaceIP)
        if setsockopt(fd, IPPROTO_IP, IP_ADD_MEMBERSHIP, &mreq, socklen_t(MemoryLayout<ip_mreq>.size)) != 0 {
            close(fd)
            return nil
        }

        var outIP = ifaceIP
        _ = setsockopt(fd, IPPROTO_IP, IP_MULTICAST_IF, &outIP, socklen_t(MemoryLayout<in_addr>.size))
        var ttl: UInt8 = 2
        _ = setsockopt(fd, IPPROTO_IP, IP_MULTICAST_TTL, &ttl, socklen_t(MemoryLayout<UInt8>.size))
        var loop: UInt8 = enableLoopback ? 1 : 0
        _ = setsockopt(fd, IPPROTO_IP, IP_MULTICAST_LOOP, &loop, socklen_t(MemoryLayout<UInt8>.size))

        return fd
    }
}

// MARK: - Scoped Bridge-Only TCP Forwarder (127.0.0.1 -> bridge100)

struct HotspotForwarderStatus: Equatable, Identifiable, Sendable {
    var id: String { "\(bindHost):\(listenPort)->127.0.0.1:\(targetPort)" }
    let bindHost: String
    let listenPort: UInt16
    let targetPort: UInt16
    let label: String
    let isListening: Bool
    let activeConnections: Int
    let errorMessage: String?
}

final class HotspotLocalPortForwarder {
    private final class RuleHandle {
        let bindHost: String
        let rule: HotspotExposedPort
        let listener: NWListener
        var isListening = false
        var errorMessage: String?
        var activeConnections = 0

        init(bindHost: String, rule: HotspotExposedPort, listener: NWListener) {
            self.bindHost = bindHost
            self.rule = rule
            self.listener = listener
        }
    }

    private let queue = DispatchQueue(label: "com.djonehub.hotspot.port-forwarder", qos: .utility)
    private let lock = NSLock()
    private var handles: [UInt16: RuleHandle] = [:]

    deinit { stopAll() }

    func sync(bindHost: String, rules: [HotspotExposedPort]) {
        stopAll()
        for rule in rules where rule.enabled {
            _ = startForwarding(bindHost: bindHost, rule: rule)
        }
    }

    @discardableResult
    func startForwarding(bindHost: String, rule: HotspotExposedPort) -> Bool {
        guard let nwPort = NWEndpoint.Port(rawValue: rule.listenPort),
              let ipv4 = IPv4Address(bindHost) else {
            return false
        }
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(ipv4), port: nwPort)

        do {
            let listener = try NWListener(using: params)
            let handle = RuleHandle(bindHost: bindHost, rule: rule, listener: listener)

            listener.stateUpdateHandler = { [weak self, weak handle] state in
                guard let self, let handle else { return }
                self.lock.lock()
                switch state {
                case .ready:
                    handle.isListening = true
                    handle.errorMessage = nil
                case .failed(let err):
                    handle.isListening = false
                    handle.errorMessage = err.localizedDescription
                case .cancelled:
                    handle.isListening = false
                default:
                    break
                }
                self.lock.unlock()
            }

            listener.newConnectionHandler = { [weak self, weak handle] inbound in
                guard let self, let handle else {
                    inbound.cancel()
                    return
                }
                self.bridgeConnection(inbound: inbound, handle: handle)
            }

            lock.lock()
            handles[rule.listenPort]?.listener.cancel()
            handles[rule.listenPort] = handle
            lock.unlock()

            listener.start(queue: queue)
            return true
        } catch {
            return false
        }
    }

    func stopAll() {
        lock.lock()
        let all = Array(handles.values)
        handles.removeAll()
        lock.unlock()
        for h in all { h.listener.cancel() }
    }

    func statuses() -> [HotspotForwarderStatus] {
        lock.lock()
        defer { lock.unlock() }
        return handles.values.map {
            HotspotForwarderStatus(
                bindHost: $0.bindHost,
                listenPort: $0.rule.listenPort,
                targetPort: $0.rule.targetPort,
                label: $0.rule.label,
                isListening: $0.isListening,
                activeConnections: $0.activeConnections,
                errorMessage: $0.errorMessage
            )
        }.sorted { $0.listenPort < $1.listenPort }
    }

    private func bridgeConnection(inbound: NWConnection, handle: RuleHandle) {
        guard let dstPort = NWEndpoint.Port(rawValue: handle.rule.targetPort) else {
            inbound.cancel()
            return
        }
        let outbound = NWConnection(host: .ipv4(.loopback), port: dstPort, using: .tcp)

        var closed = false
        let closeLock = NSLock()
        let closeBoth: () -> Void = { [weak self, weak handle] in
            closeLock.lock()
            if closed {
                closeLock.unlock()
                return
            }
            closed = true
            closeLock.unlock()

            inbound.cancel()
            outbound.cancel()
            if let self, let handle {
                self.lock.lock()
                handle.activeConnections = max(0, handle.activeConnections - 1)
                self.lock.unlock()
            }
        }

        lock.lock()
        handle.activeConnections += 1
        lock.unlock()

        outbound.stateUpdateHandler = { state in
            switch state {
            case .ready:
                Self.pump(from: inbound, to: outbound, onClose: closeBoth)
                Self.pump(from: outbound, to: inbound, onClose: closeBoth)
            case .failed, .cancelled:
                closeBoth()
            default:
                break
            }
        }
        inbound.stateUpdateHandler = { state in
            if case .failed = state { closeBoth() }
            if case .cancelled = state { closeBoth() }
        }

        inbound.start(queue: queue)
        outbound.start(queue: queue)
    }

    private static func pump(from src: NWConnection, to dst: NWConnection, onClose: @escaping () -> Void) {
        src.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, isComplete, error in
            if let data, !data.isEmpty {
                dst.send(content: data, completion: .contentProcessed { sendErr in
                    if sendErr != nil {
                        onClose()
                    } else if isComplete {
                        dst.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
                            onClose()
                        })
                    } else {
                        pump(from: src, to: dst, onClose: onClose)
                    }
                })
                return
            }
            if isComplete || error != nil {
                onClose()
            }
        }
    }
}

// MARK: - Low-Power Idle Client Watcher

final class HotspotIdlePowerWatcher {
    private let inspector: HotspotNetworkInspector
    private let queue = DispatchQueue(label: "com.djonehub.hotspot.idle-watcher", qos: .background)
    private var timer: DispatchSourceTimer?
    private var leaseFileWatcher: DispatchSourceFileSystemObject?

    private let lock = NSLock()
    private var idleMinutes: Int = 15
    private var lastClientSeenAt: Date = Date()
    private var onIdleTimeout: (() -> Void)?

    init(inspector: HotspotNetworkInspector = HotspotNetworkInspector()) {
        self.inspector = inspector
    }

    deinit { stop() }

    func start(idleMinutes: Int, onIdleTimeout: @escaping () -> Void) {
        stop()
        lock.lock()
        self.idleMinutes = idleMinutes
        self.lastClientSeenAt = Date()
        self.onIdleTimeout = onIdleTimeout
        lock.unlock()

        let fd = open(HotspotNetworkInspector.dhcpLeasesPath, O_EVTONLY)
        if fd >= 0 {
            let src = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: fd,
                eventMask: [.write, .rename, .extend],
                queue: queue
            )
            src.setEventHandler { [weak self] in self?.evaluate() }
            src.setCancelHandler { close(fd) }
            src.resume()
            leaseFileWatcher = src
        }

        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + .seconds(5), repeating: .seconds(30), leeway: .seconds(5))
        t.setEventHandler { [weak self] in self?.evaluate() }
        t.resume()
        timer = t
    }

    func stop() {
        timer?.cancel()
        timer = nil
        leaseFileWatcher?.cancel()
        leaseFileWatcher = nil
    }

    func remainingIdleSeconds() -> Int? {
        lock.lock()
        let limit = idleMinutes
        let lastSeen = lastClientSeenAt
        lock.unlock()
        guard limit > 0 else { return nil }
        return max(0, limit * 60 - Int(Date().timeIntervalSince(lastSeen)))
    }

    private func evaluate() {
        let status = inspector.detectHotspotStatus()
        guard status.isHotspotRunning else { return }
        let clients = inspector.listConnectedClients(bridgeInterface: status.bridgeInterface)
        let count = clients.count

        lock.lock()
        if count > 0 { lastClientSeenAt = Date() }
        let limit = idleMinutes
        let elapsed = Date().timeIntervalSince(lastClientSeenAt)
        let cb = onIdleTimeout
        lock.unlock()

        if limit > 0 && count == 0 && elapsed >= TimeInterval(limit * 60) {
            stop()
            cb?()
        }
    }
}
