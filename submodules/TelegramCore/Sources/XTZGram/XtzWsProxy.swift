import Foundation
import Network
import Security
import CommonCrypto
import Postbox
import MtProtoKit
import SwiftSignalKit

/// Native in-process Telegram MTProxy-to-WebSocket bridge (Flowseal/tg-ws-proxy v2 protocol).
/// Listens on 127.0.0.1:<port> with a local dd-secret, parses the 64-byte obfuscated2 handshake,
/// splits MTProto transport frames, and tunnels over WebSocket with:
/// - Per-DC pre-warmed WS connection pool (0ms pickup + automatic rotation)
/// - Parallel Happy Eyeballs racing across SNI-Fronted (`sprinthost.ru`), Direct TLS,
///   and Cloudflare proxy mirrors (TLS:443 + HTTP:80 + live GitHub domain refresh)
/// - Per-DC route health memory and failure cooldowns
/// - TCP keepalive + NWConnection viability monitoring (no client-initiated WS Ping)
/// - Automatic iOS foreground/background and NWPathMonitor network transition recovery.
public final class XtzWsProxy {
    public static let shared = XtzWsProxy()

    private let controlQueue = DispatchQueue(label: "tech.xtzhub.xtzgram.wsproxy.control", qos: .userInitiated)
    private let stateLock = NSLock()

    private var listener: NWListener?
    private var pathMonitor: NWPathMonitor?
    private var lastNetworkSignature: String?
    private var sessions: [ObjectIdentifier: XtzWsSession] = [:]
    private weak var lastAccountManager: AccountManager<TelegramAccountManagerTypes>?

    private var _isRunning = false
    private var _boundPort: UInt16 = 0
    private var _activeCount: Int = 0
    private var _wsCount: Int = 0
    private var _cfCount: Int = 0
    private var _lastRoute: String = "Init"
    private var _lastError: String = ""

    private var activeSecret: Data = Data()
    private var nextSessionId: UInt64 = 1
    private var isStopping = false
    private var isInBackground = false
    private var lifecycleRegistered = false
    private var listenerRestartWorkItem: DispatchWorkItem?
    private var listenerFailureStreak: Int = 0
    private var lastForegroundRecoverAt: TimeInterval = 0
    private var lastNotifyAt: TimeInterval = 0
    private var cfRefreshTimer: DispatchSourceTimer?
    private var lastCfRefreshAt: TimeInterval = 0

    private let routeHealth = XtzRouteHealth()
    private let cfStore = XtzCfDomainStore()
    private let wsPool: XtzWsPool

    private init() {
        self.wsPool = XtzWsPool(routeHealth: self.routeHealth, cfStore: self.cfStore)
        self.wsPool.setOnPoolChanged { [weak self] in
            self?.notifyStatusChangedThrottled()
        }
    }

    public var isRunning: Bool {
        self.stateLock.lock()
        defer { self.stateLock.unlock() }
        return self._isRunning
    }

    public var boundPort: UInt16 {
        self.stateLock.lock()
        defer { self.stateLock.unlock() }
        return self._boundPort
    }

    public static func isInternalServer(_ server: ProxyServerSettings) -> Bool {
        guard server.host == "127.0.0.1", case let .mtp(secret) = server.connection else {
            return false
        }
        let expected = Data([0xDD]) + XtzConfig.getOrCreateWsProxySecret()
        if secret == expected {
            return true
        }
        let configuredPort = XtzConfig.wsProxyPort
        let currentPort = Int32(XtzWsProxy.shared.boundPort)
        if server.port == configuredPort || (currentPort > 0 && server.port == currentPort) || server.port == 1443 {
            return secret.first == 0xDD
        }
        return false
    }

    public func statusText() -> String {
        let poolCount = self.wsPool.totalIdleCount()
        self.stateLock.lock()
        let running = self._isRunning
        let port = self._boundPort
        let active = self._activeCount
        let ws = self._wsCount
        let cf = self._cfCount
        let route = self._lastRoute
        let lastErr = self._lastError
        self.stateLock.unlock()

        if !running || port == 0 {
            return lastErr.isEmpty ? "Stopped" : "Stopped (\(lastErr))"
        }
        var text = "127.0.0.1:\(port) • \(route) • pool:\(poolCount) • active:\(active) • WS:\(ws) • CF:\(cf)"
        if ws == 0 && cf == 0 && !lastErr.isEmpty {
            text += " • \(lastErr)"
        }
        return text
    }

    public func syncWithConfig(accountManager: AccountManager<TelegramAccountManagerTypes>) {
        if XtzConfig.wsProxyEnabled {
            self.start(accountManager: accountManager)
        } else {
            self.stop(accountManager: accountManager)
        }
    }

    public func restart(accountManager: AccountManager<TelegramAccountManagerTypes>) {
        self.controlQueue.async {
            self.lastAccountManager = accountManager
            self.stopLocked(resetRoutes: true)
            if XtzConfig.wsProxyEnabled {
                self.startLocked(accountManager: accountManager)
            }
        }
    }

    public func start(accountManager: AccountManager<TelegramAccountManagerTypes>) {
        self.controlQueue.async {
            self.lastAccountManager = accountManager
            self.startLocked(accountManager: accountManager)
        }
    }

    public func stop(accountManager: AccountManager<TelegramAccountManagerTypes>) {
        self.controlQueue.async {
            self.lastAccountManager = accountManager
            let previousSecret = self.activeSecret
            self.stopLocked(resetRoutes: false)
            self.disableOurTelegramProxy(accountManager: accountManager, secret: previousSecret)
        }
    }

    private func registerLifecycleObserversLocked() {
        guard !self.lifecycleRegistered else {
            return
        }
        self.lifecycleRegistered = true
        let center = NotificationCenter.default
        let willEnterForeground = Notification.Name("UIApplicationWillEnterForegroundNotification")
        let didBecomeActive = Notification.Name("UIApplicationDidBecomeActiveNotification")
        let didEnterBackground = Notification.Name("UIApplicationDidEnterBackgroundNotification")

        let _ = center.addObserver(forName: willEnterForeground, object: nil, queue: nil) { [weak self] _ in
            self?.controlQueue.async {
                self?.handleForegroundResumeLocked()
            }
        }
        let _ = center.addObserver(forName: didBecomeActive, object: nil, queue: nil) { [weak self] _ in
            self?.controlQueue.async {
                self?.handleForegroundResumeLocked()
            }
        }
        let _ = center.addObserver(forName: didEnterBackground, object: nil, queue: nil) { [weak self] _ in
            self?.controlQueue.async {
                self?.handleDidEnterBackgroundLocked()
            }
        }
    }

    private func handleDidEnterBackgroundLocked() {
        self.isInBackground = true
        self.wsPool.setPaused(true)
    }

    private func handleForegroundResumeLocked() {
        self.isInBackground = false
        self.wsPool.setPaused(false)

        guard XtzConfig.wsProxyEnabled else {
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        if now - self.lastForegroundRecoverAt < 1.0 {
            return
        }
        self.lastForegroundRecoverAt = now

        if let accountManager = self.lastAccountManager {
            let listenerReady: Bool
            if let currentListener = self.listener, case .ready = currentListener.state, self.isRunning {
                listenerReady = true
            } else {
                listenerReady = false
            }

            if !listenerReady {
                self.listener?.stateUpdateHandler = nil
                self.listener?.newConnectionHandler = nil
                self.listener?.cancel()
                self.listener = nil
                self.startLocked(accountManager: accountManager, forceAnyPort: false)
            } else {
                let port = self.boundPort
                if port > 0 && !self.activeSecret.isEmpty {
                    self.applyTelegramProxy(accountManager: accountManager, port: Int32(port), secret: self.activeSecret)
                }
            }
        }

        // Purge pooled sockets that may have gone stale during background suspension and re-warm.
        self.wsPool.purgeStaleAndRewarm(maxAge: 30.0)
        if now - self.lastCfRefreshAt >= 3600.0 {
            self.triggerCfDomainRefreshLocked()
        }
        self.notifyStatusChangedThrottled(force: true)
    }

    private func startPathMonitorLocked() {
        guard self.pathMonitor == nil else {
            return
        }
        let monitor = NWPathMonitor()
        self.lastNetworkSignature = nil
        monitor.pathUpdateHandler = { [weak self] path in
            self?.handleNetworkPathUpdateLocked(path)
        }
        monitor.start(queue: self.controlQueue)
        self.pathMonitor = monitor
    }

    private func stopPathMonitorLocked() {
        self.pathMonitor?.pathUpdateHandler = nil
        self.pathMonitor?.cancel()
        self.pathMonitor = nil
        self.lastNetworkSignature = nil
    }

    private func handleNetworkPathUpdateLocked(_ path: NWPath) {
        let isSatisfied: Bool
        if case .satisfied = path.status {
            isSatisfied = true
        } else {
            isSatisfied = false
        }
        let primaryIf = path.availableInterfaces.first?.name ?? ""
        let sig = "\(isSatisfied ? "up" : "down")|w:\(path.usesInterfaceType(.wifi))|c:\(path.usesInterfaceType(.cellular))|e:\(path.usesInterfaceType(.wiredEthernet))|o:\(path.usesInterfaceType(.other))|if:\(primaryIf)"

        // Ignore the initial registration callback so we do not flush the fresh startup pool.
        guard let previousSig = self.lastNetworkSignature else {
            self.lastNetworkSignature = sig
            return
        }
        if sig == previousSig {
            return
        }
        self.lastNetworkSignature = sig

        guard XtzConfig.wsProxyEnabled else {
            return
        }

        self.wsPool.flushAll()
        if !isSatisfied {
            self.updateLastError("Offline")
            self.notifyStatusChangedThrottled(force: true)
            return
        }

        self.routeHealth.resetAll()
        self.updateLastError("")

        // Close active sessions bound to the previous interface/network so MTProtoKit
        // immediately reconnects through 127.0.0.1 onto the new interface.
        let staleSessions = Array(self.sessions.values)
        if !staleSessions.isEmpty {
            self.sessions.removeAll()
            self.stateLock.lock()
            self._activeCount = 0
            self.stateLock.unlock()
            for session in staleSessions {
                session.cancel()
            }
        }

        if let accountManager = self.lastAccountManager {
            let listenerReady: Bool
            if let currentListener = self.listener, case .ready = currentListener.state, self.isRunning {
                listenerReady = true
            } else {
                listenerReady = false
            }
            if !listenerReady {
                self.listener?.stateUpdateHandler = nil
                self.listener?.newConnectionHandler = nil
                self.listener?.cancel()
                self.listener = nil
                self.startLocked(accountManager: accountManager, forceAnyPort: false)
            }
        }

        if !self.isInBackground {
            self.wsPool.warmDefaultBuckets()
        }
        self.notifyStatusChangedThrottled(force: true)
    }

    private func startCfRefreshTimerLocked() {
        if self.cfRefreshTimer != nil {
            return
        }
        self.triggerCfDomainRefreshLocked()
        let timer = DispatchSource.makeTimerSource(queue: self.controlQueue)
        timer.schedule(deadline: .now() + 3600.0, repeating: 3600.0, leeway: .seconds(30))
        timer.setEventHandler { [weak self] in
            self?.triggerCfDomainRefreshLocked()
        }
        timer.resume()
        self.cfRefreshTimer = timer
    }

    private func stopCfRefreshTimerLocked() {
        self.cfRefreshTimer?.cancel()
        self.cfRefreshTimer = nil
    }

    private func triggerCfDomainRefreshLocked() {
        self.lastCfRefreshAt = ProcessInfo.processInfo.systemUptime
        self.cfStore.refreshFromGitHubAsync()
    }

    private func startLocked(accountManager: AccountManager<TelegramAccountManagerTypes>, forceAnyPort: Bool = false) {
        self.isStopping = false
        self.lastAccountManager = accountManager
        self.registerLifecycleObserversLocked()
        self.listenerRestartWorkItem?.cancel()
        self.listenerRestartWorkItem = nil

        if let existing = self.listener, case .ready = existing.state, self.isRunning {
            let port = self.boundPort
            if port > 0 {
                self.applyTelegramProxy(accountManager: accountManager, port: Int32(port), secret: self.activeSecret)
            }
            self.startPathMonitorLocked()
            self.startCfRefreshTimerLocked()
            self.wsPool.startMaintenance()
            if !self.isInBackground {
                self.wsPool.warmDefaultBuckets()
            }
            return
        }

        if let stale = self.listener {
            stale.stateUpdateHandler = nil
            stale.newConnectionHandler = nil
            stale.cancel()
            self.listener = nil
        }

        let secret = XtzConfig.getOrCreateWsProxySecret()
        self.activeSecret = secret
        let preferredPort: UInt16 = forceAnyPort ? 0 : UInt16(clamping: max(1024, min(65000, Int(XtzConfig.wsProxyPort))))

        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true
        let params = NWParameters(tls: nil, tcp: tcpOptions)
        params.allowLocalEndpointReuse = true
        params.preferNoProxies = true
        let endpointPort: NWEndpoint.Port = (preferredPort > 0 ? NWEndpoint.Port(rawValue: preferredPort) : nil) ?? .any
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: endpointPort)

        var createdListener: NWListener?
        if let candidate = try? NWListener(using: params) {
            createdListener = candidate
        } else {
            let fallbackParams = NWParameters(tls: nil, tcp: tcpOptions)
            fallbackParams.allowLocalEndpointReuse = true
            fallbackParams.preferNoProxies = true
            fallbackParams.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
            createdListener = try? NWListener(using: fallbackParams)
        }

        guard let listener = createdListener else {
            self.updateLastError("Listener bind failed")
            self.scheduleListenerRestartLocked(accountManager: accountManager, forceAnyPort: true)
            self.notifyStatusChangedThrottled(force: true)
            return
        }

        self.listener = listener
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            guard let self = self, let listener = listener else {
                return
            }
            guard self.listener === listener else {
                return
            }
            switch state {
            case .ready:
                let actualPort = listener.port?.rawValue ?? preferredPort
                self.listenerFailureStreak = 0
                self.stateLock.lock()
                self._isRunning = true
                self._boundPort = actualPort
                self._lastError = ""
                self.stateLock.unlock()
                if actualPort > 0 && XtzConfig.wsProxyPort != Int32(actualPort) {
                    XtzConfig.wsProxyPort = Int32(actualPort)
                }
                self.applyTelegramProxy(accountManager: accountManager, port: Int32(actualPort), secret: secret)
                self.startPathMonitorLocked()
                self.startCfRefreshTimerLocked()
                self.wsPool.startMaintenance()
                if !self.isInBackground {
                    self.wsPool.warmDefaultBuckets()
                }
                self.notifyStatusChangedThrottled(force: true)
            case .failed:
                self.stateLock.lock()
                self._isRunning = false
                self._boundPort = 0
                self._lastError = "Listener err"
                self.stateLock.unlock()
                listener.stateUpdateHandler = nil
                listener.newConnectionHandler = nil
                listener.cancel()
                self.listener = nil
                if !self.isStopping && XtzConfig.wsProxyEnabled {
                    self.scheduleListenerRestartLocked(accountManager: accountManager, forceAnyPort: preferredPort != 0)
                }
                self.notifyStatusChangedThrottled(force: true)
            case .cancelled:
                self.stateLock.lock()
                self._isRunning = false
                self._boundPort = 0
                self.stateLock.unlock()
                self.listener = nil
                if !self.isStopping && !self.isInBackground && XtzConfig.wsProxyEnabled {
                    self.scheduleListenerRestartLocked(accountManager: accountManager, forceAnyPort: false)
                }
                self.notifyStatusChangedThrottled(force: true)
            default:
                break
            }
        }

        listener.newConnectionHandler = { [weak self] connection in
            guard let self = self else {
                connection.cancel()
                return
            }
            let sessionId = self.nextSessionId
            self.nextSessionId &+= 1
            let sessionQueue = DispatchQueue(label: "tech.xtzhub.xtzgram.wsproxy.s.\(sessionId)", qos: .userInitiated)
            let session = XtzWsSession(
                clientConnection: connection,
                secret: secret,
                queue: sessionQueue,
                pool: self.wsPool,
                routeHealth: self.routeHealth,
                cfStore: self.cfStore,
                onConnected: { [weak self] routeKind in
                    guard let self = self else { return }
                    self.stateLock.lock()
                    switch routeKind {
                    case .cfTls, .cfHttp:
                        self._cfCount += 1
                    case .fronted, .direct:
                        self._wsCount += 1
                    }
                    self._lastRoute = routeKind.rawValue
                    self._lastError = ""
                    self.stateLock.unlock()
                    self.notifyStatusChangedThrottled()
                },
                onTcpFallback: { [weak self] in
                    guard let self = self else { return }
                    self.stateLock.lock()
                    self._lastRoute = "TCP"
                    self.stateLock.unlock()
                    self.notifyStatusChangedThrottled()
                },
                onFailure: { [weak self] reason in
                    self?.updateLastError(reason)
                    self?.notifyStatusChangedThrottled()
                },
                onClose: { [weak self] finished in
                    guard let self = self else { return }
                    self.controlQueue.async {
                        let key = ObjectIdentifier(finished)
                        if self.sessions.removeValue(forKey: key) != nil {
                            self.stateLock.lock()
                            self._activeCount = max(0, self._activeCount - 1)
                            self.stateLock.unlock()
                            self.notifyStatusChangedThrottled()
                        }
                    }
                }
            )
            let key = ObjectIdentifier(session)
            self.sessions[key] = session
            self.stateLock.lock()
            self._activeCount += 1
            self.stateLock.unlock()
            session.start()
        }

        listener.start(queue: self.controlQueue)
    }

    private func scheduleListenerRestartLocked(accountManager: AccountManager<TelegramAccountManagerTypes>, forceAnyPort: Bool) {
        self.listenerRestartWorkItem?.cancel()
        self.listenerFailureStreak = min(self.listenerFailureStreak + 1, 6)
        let delay: TimeInterval = (self.listenerFailureStreak == 1) ? 0.4 : min(8.0, Double(self.listenerFailureStreak) * 1.5)
        let work = DispatchWorkItem { [weak self, weak accountManager] in
            guard let self = self, let accountManager = accountManager else {
                return
            }
            guard !self.isStopping && XtzConfig.wsProxyEnabled else {
                return
            }
            self.startLocked(accountManager: accountManager, forceAnyPort: forceAnyPort)
        }
        self.listenerRestartWorkItem = work
        self.controlQueue.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func stopLocked(resetRoutes: Bool) {
        self.isStopping = true
        self.listenerRestartWorkItem?.cancel()
        self.listenerRestartWorkItem = nil
        self.listenerFailureStreak = 0
        self.stopPathMonitorLocked()
        self.stopCfRefreshTimerLocked()
        self.wsPool.stopAndFlush()
        if resetRoutes {
            self.routeHealth.resetAll()
        }

        if let currentListener = self.listener {
            currentListener.stateUpdateHandler = nil
            currentListener.newConnectionHandler = nil
            currentListener.cancel()
            self.listener = nil
        }

        let activeSessions = Array(self.sessions.values)
        self.sessions.removeAll()
        for session in activeSessions {
            session.cancel()
        }

        self.stateLock.lock()
        self._isRunning = false
        self._boundPort = 0
        self._activeCount = 0
        if resetRoutes {
            self._lastRoute = "Init"
            self._lastError = ""
        }
        self.stateLock.unlock()
        self.notifyStatusChangedThrottled(force: true)
    }

    private func updateLastError(_ message: String) {
        self.stateLock.lock()
        self._lastError = message
        self.stateLock.unlock()
    }

    private func notifyStatusChangedThrottled(force: Bool = false) {
        let now = ProcessInfo.processInfo.systemUptime
        self.stateLock.lock()
        if !force && (now - self.lastNotifyAt) < 1.2 {
            self.stateLock.unlock()
            return
        }
        self.lastNotifyAt = now
        self.stateLock.unlock()
        XtzConfig.notifyChanged()
    }

    private func applyTelegramProxy(accountManager: AccountManager<TelegramAccountManagerTypes>, port: Int32, secret: Data) {
        var ddSecret = Data([0xDD])
        ddSecret.append(secret)
        let targetServer = ProxyServerSettings(host: "127.0.0.1", port: port, connection: .mtp(secret: ddSecret))

        let _ = updateProxySettingsInteractively(accountManager: accountManager, { current in
            if current.enabled && current.activeServer == targetServer && current.servers.first == targetServer {
                let internalCount = current.servers.filter { XtzWsProxy.isInternalServer($0) }.count
                if internalCount == 1 {
                    return current
                }
            }
            var servers = current.servers.filter { server in
                return !XtzWsProxy.isInternalServer(server)
            }
            servers.insert(targetServer, at: 0)
            return ProxySettings(
                enabled: true,
                servers: servers,
                activeServer: targetServer,
                useForCalls: current.useForCalls
            )
        }).start()
    }

    private func disableOurTelegramProxy(accountManager: AccountManager<TelegramAccountManagerTypes>, secret: Data) {
        var ddSecret = Data([0xDD])
        ddSecret.append(secret)
        let _ = updateProxySettingsInteractively(accountManager: accountManager, { current in
            let remainingServers = current.servers.filter { server in
                if XtzWsProxy.isInternalServer(server) {
                    return false
                }
                if server.host == "127.0.0.1", case let .mtp(s) = server.connection, !secret.isEmpty && s == ddSecret {
                    return false
                }
                return true
            }
            let activeIsOurs: Bool
            if let active = current.activeServer {
                if XtzWsProxy.isInternalServer(active) {
                    activeIsOurs = true
                } else if active.host == "127.0.0.1", case let .mtp(activeSecret) = active.connection, (secret.isEmpty || activeSecret == ddSecret) {
                    activeIsOurs = true
                } else {
                    activeIsOurs = false
                }
            } else {
                activeIsOurs = false
            }
            if activeIsOurs || remainingServers.count != current.servers.count {
                return ProxySettings(
                    enabled: activeIsOurs ? false : current.enabled,
                    servers: remainingServers,
                    activeServer: activeIsOurs ? nil : current.activeServer,
                    useForCalls: current.useForCalls
                )
            }
            return current
        }).start()
    }
}

// MARK: - Protocol Constants & Endpoints

private let xtzProtoAbridged: UInt32 = 0xEFEFEFEF
private let xtzProtoIntermediate: UInt32 = 0xEEEEEEEE
private let xtzProtoPaddedIntermediate: UInt32 = 0xDDDDDDDD

private let xtzFrontingSni = "sprinthost.ru"
private let xtzMaxWsMessageLen = 16 * 1024 * 1024
private let xtzAttemptTimeout: TimeInterval = 3.5
private let xtzPoolMaxPerBucket = 2
private let xtzPoolMaxIdleAge: TimeInterval = 75.0

private let xtzDcWsIps: [Int: [String]] = [
    1: ["149.154.174.100"],
    2: ["149.154.167.220", "149.154.167.99"],
    3: ["149.154.174.100"],
    4: ["149.154.167.220", "149.154.167.99"],
    5: ["149.154.170.100"],
    203: ["149.154.167.220", "149.154.167.99"]
]

private let xtzDcFallbackIps: [Int: String] = [
    1: "149.154.175.50",
    2: "149.154.167.51",
    3: "149.154.175.100",
    4: "149.154.167.91",
    5: "149.154.171.5",
    203: "91.105.192.100"
]

private let xtzDcTestIps: [Int: String] = [
    1: "149.154.175.10",
    2: "149.154.167.40",
    3: "149.154.175.117"
]

// Flowseal/tg-ws-proxy encoded Cloudflare proxy mirror domains + GitHub refresh URL.
private let xtzCfDomainsUrl = "https://raw.githubusercontent.com/Flowseal/tg-ws-proxy/main/.github/cfproxy-domains.txt"

private let xtzCfEncodedDomains: [String] = [
    "virkgj.com",
    "vmmzovy.com",
    "mkuosckvso.com",
    "zaewayzmplad.com",
    "twdmbzcm.com",
    "awzwsldi.com",
    "clngqrflngqin.com",
    "tjacxbqtj.com",
    "bxaxtxmrw.com",
    "dmohrsgmohcrwb.com",
    "vwbmtmoi.com",
    "khgrre.com",
    "ulihssf.com",
    "tmhqsdqmfpmk.com",
    "xwuwoqbm.com",
    "orgcnunpj.com",
    "zhkuldz.com",
    "zypoljnslxa.com",
    "efabnxaowuzs.com",
    "zaftuzsftqdq.com"
]

private func xtzDecodeCfDomain(_ encoded: String) -> String {
    let trimmed = encoded.trimmingCharacters(in: .whitespacesAndNewlines)
    guard trimmed.hasSuffix(".com"), trimmed.count > 4 else {
        return trimmed.lowercased()
    }
    let prefix = trimmed.dropLast(4)
    var letterCount = 0
    for scalar in prefix.unicodeScalars {
        let v = scalar.value
        if (v >= 65 && v <= 90) || (v >= 97 && v <= 122) {
            letterCount += 1
        }
    }
    var out = ""
    out.reserveCapacity(prefix.count + 6)
    for scalar in prefix.unicodeScalars {
        let v = Int(scalar.value)
        if v >= 97 && v <= 122 {
            let shifted = ((v - 97 - letterCount) % 26 + 26) % 26 + 97
            out.append(Character(UnicodeScalar(shifted)!))
        } else if v >= 65 && v <= 90 {
            let shifted = ((v - 65 - letterCount) % 26 + 26) % 26 + 65
            out.append(Character(UnicodeScalar(shifted)!))
        } else {
            out.append(Character(scalar))
        }
    }
    out.append(".co.uk")
    return out.lowercased()
}

private func xtzIsValidDomain(_ domain: String) -> Bool {
    if domain.isEmpty || domain.count > 253 {
        return false
    }
    if domain.hasPrefix(".") || domain.hasSuffix(".") {
        return false
    }
    let labels = domain.split(separator: ".", omittingEmptySubsequences: false)
    if labels.count < 2 {
        return false
    }
    for label in labels {
        if label.isEmpty || label.count > 63 {
            return false
        }
        if label.hasPrefix("-") || label.hasSuffix("-") {
            return false
        }
        for scalar in label.unicodeScalars {
            let v = scalar.value
            let isAlphaNum = (v >= 48 && v <= 57) || (v >= 65 && v <= 90) || (v >= 97 && v <= 122)
            if !isAlphaNum && v != 45 {
                return false
            }
        }
    }
    if let tld = labels.last {
        if tld.count < 2 {
            return false
        }
        var hasLetter = false
        for scalar in tld.unicodeScalars {
            let v = scalar.value
            if (v >= 65 && v <= 90) || (v >= 97 && v <= 122) {
                hasLetter = true
                break
            }
        }
        if !hasLetter {
            return false
        }
    }
    return true
}

private final class XtzCfDomainStore {
    private let lock = NSLock()
    private var domains: [String]
    private var cursor: Int = 0
    private var isRefreshing = false

    init() {
        var decoded: [String] = []
        var seen = Set<String>()
        for enc in xtzCfEncodedDomains {
            let d = xtzDecodeCfDomain(enc)
            if xtzIsValidDomain(d) && seen.insert(d).inserted {
                decoded.append(d)
            }
        }
        decoded.shuffle()
        self.domains = decoded
    }

    func snapshot(limit: Int) -> [String] {
        self.lock.lock()
        defer { self.lock.unlock() }
        guard !self.domains.isEmpty else {
            return []
        }
        let count = min(limit, self.domains.count)
        var result: [String] = []
        result.reserveCapacity(count)
        let start = self.cursor % self.domains.count
        self.cursor = (start + 1) % self.domains.count
        for i in 0 ..< count {
            result.append(self.domains[(start + i) % self.domains.count])
        }
        return result
    }

    func refreshFromGitHubAsync() {
        self.lock.lock()
        if self.isRefreshing {
            self.lock.unlock()
            return
        }
        self.isRefreshing = true
        self.lock.unlock()

        let letters = Array("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ")
        var suffix = ""
        for _ in 0 ..< 7 {
            suffix.append(letters[Int.random(in: 0 ..< letters.count)])
        }
        guard let url = URL(string: "\(xtzCfDomainsUrl)?\(suffix)") else {
            self.lock.lock()
            self.isRefreshing = false
            self.lock.unlock()
            return
        }

        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 10.0)
        request.setValue("tg-ws-proxy", forHTTPHeaderField: "User-Agent")

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 10.0
        config.timeoutIntervalForResource = 12.0
        let session = URLSession(configuration: config)
        let task = session.dataTask(with: request) { [weak self] data, response, error in
            defer {
                self?.lock.lock()
                self?.isRefreshing = false
                self?.lock.unlock()
            }
            guard error == nil,
                  let http = response as? HTTPURLResponse,
                  http.statusCode == 200,
                  let body = data,
                  let text = String(data: body, encoding: .utf8) else {
                return
            }
            var parsed: [String] = []
            var seen = Set<String>()
            for rawLine in text.components(separatedBy: .newlines) {
                let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                if line.isEmpty || line.hasPrefix("#") {
                    continue
                }
                let decoded = xtzDecodeCfDomain(line)
                if xtzIsValidDomain(decoded) && seen.insert(decoded).inserted {
                    parsed.append(decoded)
                }
            }
            guard parsed.count >= 3, let self = self else {
                return
            }
            parsed.shuffle()
            self.lock.lock()
            self.domains = parsed
            self.cursor = 0
            self.lock.unlock()
        }
        task.resume()
        session.finishTasksAndInvalidate()
    }
}

// MARK: - Route Health & Per-DC Cooldowns

private enum XtzRouteKind: String {
    case fronted = "Front"
    case direct = "Direct"
    case cfTls = "CF-TLS"
    case cfHttp = "CF-80"

    var isCloudflare: Bool {
        return self == .cfTls || self == .cfHttp
    }
}

private struct XtzWsCandidate: Hashable {
    let kind: XtzRouteKind
    let connectHost: String
    let port: UInt16
    let useTls: Bool
    let sniHost: String?
    let caChainOnlyVerify: Bool
    let httpHost: String
    let path: String
    let routeKey: String
}

private struct XtzPoolKey: Hashable {
    let dc: Int
    let isMedia: Bool
    let isTest: Bool
}

private final class XtzRouteHealth {
    private let lock = NSLock()
    private var preferredByDc: [Int: XtzWsCandidate] = [:]
    private var cooldownUntil: [String: TimeInterval] = [:]
    private var failureStreaks: [String: Int] = [:]

    func resetAll() {
        self.lock.lock()
        self.preferredByDc.removeAll()
        self.cooldownUntil.removeAll()
        self.failureStreaks.removeAll()
        self.lock.unlock()
    }

    func recordSuccess(dc: Int, candidate: XtzWsCandidate) {
        let key = "\(dc):\(candidate.routeKey)"
        self.lock.lock()
        self.preferredByDc[dc] = candidate
        self.cooldownUntil.removeValue(forKey: key)
        self.failureStreaks.removeValue(forKey: key)
        self.lock.unlock()
    }

    func recordFailure(dc: Int, candidate: XtzWsCandidate, severe: Bool = false) {
        let now = ProcessInfo.processInfo.systemUptime
        let key = "\(dc):\(candidate.routeKey)"
        self.lock.lock()
        let streak = (self.failureStreaks[key] ?? 0) + 1
        self.failureStreaks[key] = min(streak, 4)
        let duration: TimeInterval = severe ? 60.0 : min(60.0, 30.0 * Double(min(streak, 2)))
        self.cooldownUntil[key] = now + duration
        if self.preferredByDc[dc]?.routeKey == candidate.routeKey {
            self.preferredByDc.removeValue(forKey: dc)
        }
        if self.cooldownUntil.count > 256 {
            self.cooldownUntil = self.cooldownUntil.filter { $0.value > now }
        }
        self.lock.unlock()
    }

    func buildCandidateWaves(dc: Int, isMedia: Bool, isTest: Bool, cfStore: XtzCfDomainStore) -> [[XtzWsCandidate]] {
        let mappedDc = (dc == 203) ? 2 : dc
        let path = isTest ? "/apiws_test" : "/apiws"
        let primaryWsDomain = isMedia ? "kws\(mappedDc)-1.web.telegram.org" : "kws\(mappedDc).web.telegram.org"
        let fallbackWsDomain = "kws\(mappedDc).web.telegram.org"

        var tier1Raw: [XtzWsCandidate] = []
        if !isTest, let pinnedIps = xtzDcWsIps[dc] {
            for ip in pinnedIps {
                tier1Raw.append(XtzWsCandidate(
                    kind: .fronted,
                    connectHost: ip,
                    port: 443,
                    useTls: true,
                    sniHost: xtzFrontingSni,
                    caChainOnlyVerify: true,
                    httpHost: primaryWsDomain,
                    path: path,
                    routeKey: "front:\(ip):\(primaryWsDomain)"
                ))
                tier1Raw.append(XtzWsCandidate(
                    kind: .direct,
                    connectHost: ip,
                    port: 443,
                    useTls: true,
                    sniHost: primaryWsDomain,
                    caChainOnlyVerify: false,
                    httpHost: primaryWsDomain,
                    path: path,
                    routeKey: "direct:\(ip):\(primaryWsDomain)"
                ))
            }
            if isMedia, let firstIp = pinnedIps.first {
                tier1Raw.append(XtzWsCandidate(
                    kind: .fronted,
                    connectHost: firstIp,
                    port: 443,
                    useTls: true,
                    sniHost: xtzFrontingSni,
                    caChainOnlyVerify: true,
                    httpHost: fallbackWsDomain,
                    path: path,
                    routeKey: "front:\(firstIp):\(fallbackWsDomain)"
                ))
            }
        }
        tier1Raw.append(XtzWsCandidate(
            kind: .direct,
            connectHost: primaryWsDomain,
            port: 443,
            useTls: true,
            sniHost: primaryWsDomain,
            caChainOnlyVerify: false,
            httpHost: primaryWsDomain,
            path: path,
            routeKey: "dns:\(primaryWsDomain)"
        ))

        var tier2Raw: [XtzWsCandidate] = []
        if !isTest {
            let cfDomains = cfStore.snapshot(limit: 6)
            for domain in cfDomains {
                // Critical CF media rule: ALWAYS use kws{dc}.<domain>, NEVER kws{dc}-1.<domain>.
                let cfHost = "kws\(mappedDc).\(domain)"
                tier2Raw.append(XtzWsCandidate(
                    kind: .cfTls,
                    connectHost: cfHost,
                    port: 443,
                    useTls: true,
                    sniHost: cfHost,
                    caChainOnlyVerify: false,
                    httpHost: cfHost,
                    path: path,
                    routeKey: "cftls:\(domain)"
                ))
                tier2Raw.append(XtzWsCandidate(
                    kind: .cfHttp,
                    connectHost: cfHost,
                    port: 80,
                    useTls: false,
                    sniHost: nil,
                    caChainOnlyVerify: false,
                    httpHost: cfHost,
                    path: path,
                    routeKey: "cf80:\(domain)"
                ))
            }
        }

        let now = ProcessInfo.processInfo.systemUptime
        self.lock.lock()
        let preferred = self.preferredByDc[dc]
        let cooldownSnapshot = self.cooldownUntil
        self.lock.unlock()

        let filterTier: ([XtzWsCandidate]) -> [XtzWsCandidate] = { list in
            var active: [XtzWsCandidate] = []
            var cooled: [(XtzWsCandidate, TimeInterval)] = []
            for item in list {
                let until = cooldownSnapshot["\(dc):\(item.routeKey)"] ?? 0
                if until <= now {
                    active.append(item)
                } else {
                    cooled.append((item, until))
                }
            }
            if !active.isEmpty {
                return active
            }
            return cooled.sorted(by: { $0.1 < $1.1 }).map { $0.0 }
        }

        var tier1 = filterTier(tier1Raw)
        var tier2 = filterTier(tier2Raw)

        // Promote DC's preferred winning route to the very front (adapting host/routeKey for media/non-media).
        var preferCfFirst = false
        if !isTest, let pref = preferred {
            let prefUntil = cooldownSnapshot["\(dc):\(pref.routeKey)"] ?? 0
            if prefUntil <= now {
                if pref.kind.isCloudflare {
                    preferCfFirst = true
                    tier2.removeAll { $0.routeKey == pref.routeKey }
                    tier2.insert(pref, at: 0)
                } else {
                    let isDns = pref.routeKey.hasPrefix("dns:")
                    let adaptedConnectHost = isDns ? primaryWsDomain : pref.connectHost
                    let adaptedKey: String
                    if isDns {
                        adaptedKey = "dns:\(primaryWsDomain)"
                    } else if pref.caChainOnlyVerify {
                        adaptedKey = "front:\(adaptedConnectHost):\(primaryWsDomain)"
                    } else {
                        adaptedKey = "direct:\(adaptedConnectHost):\(primaryWsDomain)"
                    }
                    let adapted = XtzWsCandidate(
                        kind: pref.kind,
                        connectHost: adaptedConnectHost,
                        port: pref.port,
                        useTls: pref.useTls,
                        sniHost: pref.caChainOnlyVerify ? xtzFrontingSni : primaryWsDomain,
                        caChainOnlyVerify: pref.caChainOnlyVerify,
                        httpHost: primaryWsDomain,
                        path: path,
                        routeKey: adaptedKey
                    )
                    tier1.removeAll { $0.routeKey == adapted.routeKey }
                    tier1.insert(adapted, at: 0)
                }
            }
        }

        var waves: [[XtzWsCandidate]] = []
        if preferCfFirst {
            if !tier2.isEmpty {
                waves.append(Array(tier2.prefix(3)))
            }
            if !tier1.isEmpty {
                waves.append(Array(tier1.prefix(3)))
            }
            if tier2.count > 3 {
                waves.append(Array(tier2.dropFirst(3).prefix(3)))
            }
        } else {
            if !tier1.isEmpty {
                waves.append(Array(tier1.prefix(3)))
            }
            if !tier2.isEmpty {
                waves.append(Array(tier2.prefix(3)))
            }
            if tier2.count > 3 {
                waves.append(Array(tier2.dropFirst(3).prefix(3)))
            }
        }
        return waves
    }
}

// MARK: - Persistent Streaming AES-256-CTR (CommonCrypto Hardware Accelerated)

private final class XtzAesCtrStream {
    private let cryptor: CCCryptorRef

    init?(key: Data, iv: Data) {
        guard key.count == 32, iv.count == 16 else {
            return nil
        }
        var created: CCCryptorRef?
        let status: CCCryptorStatus = key.withUnsafeBytes { keyPtr in
            iv.withUnsafeBytes { ivPtr in
                return CCCryptorCreateWithMode(
                    CCOperation(kCCEncrypt),
                    CCMode(kCCModeCTR),
                    CCAlgorithm(kCCAlgorithmAES),
                    CCPadding(ccNoPadding),
                    ivPtr.baseAddress,
                    keyPtr.baseAddress,
                    key.count,
                    nil,
                    0,
                    0,
                    CCModeOptions(kCCModeOptionCTR_BE),
                    &created
                )
            }
        }
        guard status == CCCryptorStatus(kCCSuccess), let ref = created else {
            return nil
        }
        self.cryptor = ref
    }

    deinit {
        CCCryptorRelease(self.cryptor)
    }

    func process(_ input: Data) -> Data {
        if input.isEmpty {
            return Data()
        }
        let count = input.count
        var output = Data(count: count)
        var moved = 0
        let status: CCCryptorStatus = input.withUnsafeBytes { inPtr in
            output.withUnsafeMutableBytes { outPtr in
                return CCCryptorUpdate(self.cryptor, inPtr.baseAddress, count, outPtr.baseAddress, count, &moved)
            }
        }
        guard status == CCCryptorStatus(kCCSuccess), moved == count else {
            return Data()
        }
        return output
    }
}

// MARK: - MTProto Frame Splitter (O(1) Amortized Offset Cursor + EOF Flush)

private final class XtzMsgSplitter {
    private let proto: UInt32
    private var cipherBuf: [UInt8] = []
    private var plainBuf: [UInt8] = []
    private var readOffset: Int = 0
    private var disabled = false

    init(proto: UInt32) {
        self.proto = proto
    }

    func split(cipher: Data, plain: Data) -> [Data] {
        if cipher.isEmpty {
            return []
        }
        if self.disabled {
            return [cipher]
        }
        self.cipherBuf.append(contentsOf: cipher)
        self.plainBuf.append(contentsOf: plain)

        var result: [Data] = []
        let total = min(self.cipherBuf.count, self.plainBuf.count)
        while self.readOffset < total {
            guard let pktLen = self.nextPacketLen(offset: self.readOffset, avail: total - self.readOffset) else {
                break
            }
            if pktLen <= 0 {
                result.append(Data(self.cipherBuf[self.readOffset ..< total]))
                self.readOffset = total
                self.disabled = true
                break
            }
            result.append(Data(self.cipherBuf[self.readOffset ..< (self.readOffset + pktLen)]))
            self.readOffset += pktLen
        }

        self.compactIfNeeded()
        return result
    }

    func flush() -> Data? {
        guard self.readOffset < self.cipherBuf.count else {
            return nil
        }
        let remaining = Data(self.cipherBuf[self.readOffset ..< self.cipherBuf.count])
        self.cipherBuf.removeAll(keepingCapacity: false)
        self.plainBuf.removeAll(keepingCapacity: false)
        self.readOffset = 0
        return remaining.isEmpty ? nil : remaining
    }

    private func compactIfNeeded() {
        if self.readOffset == 0 {
            return
        }
        if self.readOffset >= self.cipherBuf.count && self.readOffset >= self.plainBuf.count {
            self.cipherBuf.removeAll(keepingCapacity: true)
            self.plainBuf.removeAll(keepingCapacity: true)
            self.readOffset = 0
        } else if self.readOffset >= 4096 && self.readOffset * 2 >= self.cipherBuf.count {
            self.cipherBuf = Array(self.cipherBuf[self.readOffset ..< self.cipherBuf.count])
            self.plainBuf = Array(self.plainBuf[self.readOffset ..< self.plainBuf.count])
            self.readOffset = 0
        }
    }

    private func nextPacketLen(offset: Int, avail: Int) -> Int? {
        if avail <= 0 {
            return nil
        }
        if self.proto == xtzProtoAbridged {
            let first = self.plainBuf[offset]
            let payloadLen: Int
            let headerLen: Int
            if first == 0x7F || first == 0xFF {
                if avail < 4 { return nil }
                let b1 = Int(self.plainBuf[offset + 1])
                let b2 = Int(self.plainBuf[offset + 2])
                let b3 = Int(self.plainBuf[offset + 3])
                payloadLen = (b1 | (b2 << 8) | (b3 << 16)) * 4
                headerLen = 4
            } else {
                payloadLen = Int(first & 0x7F) * 4
                headerLen = 1
            }
            if payloadLen <= 0 || payloadLen > xtzMaxWsMessageLen { return 0 }
            let packetLen = headerLen + payloadLen
            return avail >= packetLen ? packetLen : nil
        } else if self.proto == xtzProtoIntermediate || self.proto == xtzProtoPaddedIntermediate {
            if avail < 4 { return nil }
            let b0 = UInt32(self.plainBuf[offset])
            let b1 = UInt32(self.plainBuf[offset + 1])
            let b2 = UInt32(self.plainBuf[offset + 2])
            let b3 = UInt32(self.plainBuf[offset + 3])
            let payloadLen = Int((b0 | (b1 << 8) | (b2 << 16) | (b3 << 24)) & 0x7FFFFFFF)
            if payloadLen <= 0 || payloadLen > xtzMaxWsMessageLen { return 0 }
            let packetLen = 4 + payloadLen
            return avail >= packetLen ? packetLen : nil
        }
        return 0
    }
}

// MARK: - Single WS Handshake Attempt & Parallel Happy Eyeballs Racer

private struct XtzUpgradedWs {
    let connection: NWConnection
    let queue: DispatchQueue
    let candidate: XtzWsCandidate
    let leftover: Data
    let createdAt: TimeInterval
}

private enum XtzWsAttemptResult {
    case success(XtzUpgradedWs)
    case failure(severe: Bool, reason: String)
}

private final class XtzWsAttempt {
    private let candidate: XtzWsCandidate
    private let queue: DispatchQueue
    private let timeout: TimeInterval
    private var connection: NWConnection?
    private var timeoutWorkItem: DispatchWorkItem?
    private var handshakeBuffer: [UInt8] = []
    private var finished = false
    private var onComplete: ((XtzWsAttemptResult) -> Void)?

    init(candidate: XtzWsCandidate, queue: DispatchQueue, timeout: TimeInterval = xtzAttemptTimeout) {
        self.candidate = candidate
        self.queue = queue
        self.timeout = timeout
    }

    func start(completion: @escaping (XtzWsAttemptResult) -> Void) {
        self.queue.async {
            guard !self.finished else { return }
            self.onComplete = completion

            guard let nwPort = NWEndpoint.Port(rawValue: self.candidate.port) else {
                self.finish(.failure(severe: true, reason: "Invalid port"))
                return
            }

            let tcpOptions = NWProtocolTCP.Options()
            tcpOptions.noDelay = true
            tcpOptions.connectionTimeout = max(2, Int(ceil(self.timeout)))
            tcpOptions.enableKeepalive = true
            tcpOptions.keepaliveIdle = 25
            tcpOptions.keepaliveInterval = 10
            tcpOptions.keepaliveCount = 3

            let params: NWParameters
            if self.candidate.useTls {
                let tlsOptions = NWProtocolTLS.Options()
                let secOpts = tlsOptions.securityProtocolOptions
                if let sni = self.candidate.sniHost {
                    sec_protocol_options_set_tls_server_name(secOpts, sni)
                }
                if self.candidate.caChainOnlyVerify {
                    // Fronted Telegram edges serve IP-default certs (*.telegram.org / *.telesco.pe / *.t.me).
                    // Validate standard TLS CA chain without pinning hostname to kws{dc}.web.telegram.org.
                    sec_protocol_options_set_verify_block(secOpts, { _, secTrust, verifyComplete in
                        let trust = sec_trust_copy_ref(secTrust).takeRetainedValue()
                        let policy = SecPolicyCreateSSL(true, nil)
                        guard SecTrustSetPolicies(trust, policy) == errSecSuccess else {
                            verifyComplete(false)
                            return
                        }
                        let ok = SecTrustEvaluateWithError(trust, nil)
                        verifyComplete(ok)
                    }, self.queue)
                }
                params = NWParameters(tls: tlsOptions, tcp: tcpOptions)
            } else {
                params = NWParameters(tls: nil, tcp: tcpOptions)
            }
            params.preferNoProxies = true

            let conn = NWConnection(host: NWEndpoint.Host(self.candidate.connectHost), port: nwPort, using: params)
            self.connection = conn

            let timer = DispatchWorkItem { [weak self] in
                self?.finish(.failure(severe: false, reason: "Timeout"))
            }
            self.timeoutWorkItem = timer
            self.queue.asyncAfter(deadline: .now() + self.timeout, execute: timer)

            conn.stateUpdateHandler = { [weak self, weak conn] state in
                guard let self = self, let conn = conn, !self.finished, self.connection === conn else {
                    return
                }
                switch state {
                case .ready:
                    self.sendUpgrade(conn: conn)
                case .failed:
                    self.finish(.failure(severe: false, reason: "Connect failed"))
                case .cancelled:
                    self.finish(.failure(severe: false, reason: "Cancelled"))
                default:
                    break
                }
            }

            conn.start(queue: self.queue)
        }
    }

    func cancel() {
        self.queue.async {
            if self.finished {
                return
            }
            self.finished = true
            self.timeoutWorkItem?.cancel()
            self.timeoutWorkItem = nil
            self.onComplete = nil
            if let conn = self.connection {
                self.connection = nil
                conn.stateUpdateHandler = nil
                conn.viabilityUpdateHandler = nil
                conn.cancel()
            }
        }
    }

    private func sendUpgrade(conn: NWConnection) {
        var keyBytes = [UInt8](repeating: 0, count: 16)
        let _ = SecRandomCopyBytes(kSecRandomDefault, keyBytes.count, &keyBytes)
        let wsKey = Data(keyBytes).base64EncodedString()

        let request = "GET \(self.candidate.path) HTTP/1.1\r\n"
            + "Host: \(self.candidate.httpHost)\r\n"
            + "Upgrade: websocket\r\n"
            + "Connection: Upgrade\r\n"
            + "Sec-WebSocket-Key: \(wsKey)\r\n"
            + "Sec-WebSocket-Version: 13\r\n"
            + "Sec-WebSocket-Protocol: binary\r\n\r\n"

        guard let requestData = request.data(using: .utf8) else {
            self.finish(.failure(severe: true, reason: "Bad upgrade req"))
            return
        }

        conn.send(content: requestData, completion: .contentProcessed({ [weak self, weak conn] error in
            guard let self = self, let conn = conn, !self.finished, self.connection === conn else {
                return
            }
            if error != nil {
                self.finish(.failure(severe: false, reason: "Upgrade write err"))
                return
            }
            self.readUpgradeResponse(conn: conn)
        }))
    }

    private func readUpgradeResponse(conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self, weak conn] data, _, isComplete, error in
            guard let self = self, let conn = conn, !self.finished, self.connection === conn else {
                return
            }
            if error != nil || (isComplete && (data == nil || data?.isEmpty == true)) {
                self.finish(.failure(severe: false, reason: "Upgrade EOF"))
                return
            }
            if let chunk = data {
                self.handshakeBuffer.append(contentsOf: chunk)
            }
            let handshakeData = Data(self.handshakeBuffer)
            let delimiter = Data([0x0D, 0x0A, 0x0D, 0x0A])
            if let range = handshakeData.range(of: delimiter) {
                let headerData = handshakeData.subdata(in: 0 ..< range.lowerBound)
                let leftover = Data(self.handshakeBuffer[range.upperBound ..< self.handshakeBuffer.count])
                let headerText = String(data: headerData, encoding: .utf8) ?? ""
                let firstLine = headerText.components(separatedBy: "\r\n").first ?? ""
                let parts = firstLine.split(separator: " ", maxSplits: 2)
                let statusCode = (parts.count >= 2) ? (Int(parts[1]) ?? 0) : 0
                if statusCode == 101 {
                    self.succeed(conn: conn, leftover: leftover)
                } else {
                    let isSevere = (statusCode == 301 || statusCode == 302 || statusCode == 403 || statusCode == 404)
                    self.finish(.failure(severe: isSevere, reason: "HTTP \(statusCode)"))
                }
            } else if isComplete {
                self.finish(.failure(severe: false, reason: "Upgrade EOF"))
            } else if self.handshakeBuffer.count > 16384 {
                self.finish(.failure(severe: true, reason: "Header too big"))
            } else {
                self.readUpgradeResponse(conn: conn)
            }
        }
    }

    private func succeed(conn: NWConnection, leftover: Data) {
        guard !self.finished else { return }
        self.finished = true
        self.timeoutWorkItem?.cancel()
        self.timeoutWorkItem = nil
        conn.stateUpdateHandler = nil
        self.connection = nil
        let cb = self.onComplete
        self.onComplete = nil
        let upgraded = XtzUpgradedWs(
            connection: conn,
            queue: self.queue,
            candidate: self.candidate,
            leftover: leftover,
            createdAt: ProcessInfo.processInfo.systemUptime
        )
        cb?(.success(upgraded))
    }

    private func finish(_ result: XtzWsAttemptResult) {
        guard !self.finished else { return }
        self.finished = true
        self.timeoutWorkItem?.cancel()
        self.timeoutWorkItem = nil
        if let conn = self.connection {
            self.connection = nil
            conn.stateUpdateHandler = nil
            conn.viabilityUpdateHandler = nil
            conn.cancel()
        }
        let cb = self.onComplete
        self.onComplete = nil
        cb?(result)
    }
}

private final class XtzWsRacer {
    private let dc: Int
    private let waves: [[XtzWsCandidate]]
    private let queue: DispatchQueue
    private let routeHealth: XtzRouteHealth

    private var activeAttempts: [XtzWsAttempt] = []
    private var scheduledWorkItems: [DispatchWorkItem] = []
    private var wavePendingCounts: [Int: Int] = [:]
    private var launchedWaveIndices = Set<Int>()
    private var totalRemaining: Int = 0
    private var finished = false
    private var lastReason: String = "No routes"
    private var onComplete: ((XtzUpgradedWs?, String) -> Void)?

    init(dc: Int, waves: [[XtzWsCandidate]], queue: DispatchQueue, routeHealth: XtzRouteHealth) {
        self.dc = dc
        self.waves = waves
        self.queue = queue
        self.routeHealth = routeHealth
    }

    func start(completion: @escaping (XtzUpgradedWs?, String) -> Void) {
        self.queue.async {
            guard !self.finished else { return }
            self.onComplete = completion
            let total = self.waves.reduce(0) { $0 + $1.count }
            if total == 0 {
                self.complete(winner: nil, reason: "No WS routes")
                return
            }
            self.totalRemaining = total
            for (idx, wave) in self.waves.enumerated() {
                self.wavePendingCounts[idx] = wave.count
            }
            self.launchWave(0)

            // If Wave 0 is blackholed by DPI, start Wave 1 (CF mirrors) early at 1.6s in parallel.
            if self.waves.count > 1 {
                let overlapWork = DispatchWorkItem { [weak self] in
                    self?.launchWave(1)
                }
                self.scheduledWorkItems.append(overlapWork)
                self.queue.asyncAfter(deadline: .now() + 1.6, execute: overlapWork)
            }
        }
    }

    func cancel() {
        self.queue.async {
            guard !self.finished else { return }
            self.finished = true
            self.onComplete = nil
            self.cleanupAllInFlight()
        }
    }

    private func launchWave(_ waveIndex: Int) {
        guard !self.finished, waveIndex < self.waves.count else { return }
        guard self.launchedWaveIndices.insert(waveIndex).inserted else { return }

        let candidates = self.waves[waveIndex]
        for (idx, candidate) in candidates.enumerated() {
            let stagger = Double(idx) * 0.20
            let work = DispatchWorkItem { [weak self] in
                self?.startCandidate(candidate, waveIndex: waveIndex)
            }
            self.scheduledWorkItems.append(work)
            if stagger == 0 {
                work.perform()
            } else {
                self.queue.asyncAfter(deadline: .now() + stagger, execute: work)
            }
        }
    }

    private func startCandidate(_ candidate: XtzWsCandidate, waveIndex: Int) {
        guard !self.finished else { return }
        let attempt = XtzWsAttempt(candidate: candidate, queue: self.queue, timeout: xtzAttemptTimeout)
        self.activeAttempts.append(attempt)
        attempt.start { [weak self, weak attempt] result in
            guard let self = self, !self.finished else {
                if case let .success(upgraded) = result {
                    upgraded.connection.stateUpdateHandler = nil
                    upgraded.connection.viabilityUpdateHandler = nil
                    upgraded.connection.cancel()
                }
                return
            }
            if let attempt = attempt {
                self.activeAttempts.removeAll { $0 === attempt }
            }
            switch result {
            case let .success(upgraded):
                self.routeHealth.recordSuccess(dc: self.dc, candidate: candidate)
                self.complete(winner: upgraded, reason: "")
            case let .failure(severe, reason):
                self.lastReason = reason
                self.routeHealth.recordFailure(dc: self.dc, candidate: candidate, severe: severe)
                self.totalRemaining -= 1
                let remInWave = max(0, (self.wavePendingCounts[waveIndex] ?? 1) - 1)
                self.wavePendingCounts[waveIndex] = remInWave
                if remInWave == 0 && (waveIndex + 1) < self.waves.count {
                    self.launchWave(waveIndex + 1)
                }
                if self.totalRemaining <= 0 {
                    self.complete(winner: nil, reason: self.lastReason)
                }
            }
        }
    }

    private func complete(winner: XtzUpgradedWs?, reason: String) {
        guard !self.finished else { return }
        self.finished = true
        self.cleanupAllInFlight()
        let cb = self.onComplete
        self.onComplete = nil
        cb?(winner, reason)
    }

    private func cleanupAllInFlight() {
        for work in self.scheduledWorkItems {
            work.cancel()
        }
        self.scheduledWorkItems.removeAll()
        let attempts = self.activeAttempts
        self.activeAttempts.removeAll()
        for attempt in attempts {
            attempt.cancel()
        }
    }
}

// MARK: - Pre-Warmed Per-DC WS Connection Pool

private final class XtzPooledWsEntry {
    let ws: XtzUpgradedWs
    private let lock = NSLock()
    private var _claimed = false

    init(ws: XtzUpgradedWs) {
        self.ws = ws
    }

    var isClaimed: Bool {
        self.lock.lock()
        defer { self.lock.unlock() }
        return self._claimed
    }

    func tryClaim() -> Bool {
        self.lock.lock()
        defer { self.lock.unlock() }
        if self._claimed {
            return false
        }
        self._claimed = true
        return true
    }
}

private final class XtzWsPool {
    private let poolQueue = DispatchQueue(label: "tech.xtzhub.xtzgram.wsproxy.pool", qos: .utility)
    private let lock = NSLock()
    private let routeHealth: XtzRouteHealth
    private let cfStore: XtzCfDomainStore
    private var onPoolChanged: (() -> Void)?

    private var buckets: [XtzPoolKey: [XtzPooledWsEntry]] = [:]
    private var lastUsedByBucket: [XtzPoolKey: TimeInterval] = [:]
    private var inFlightCountByBucket: [XtzPoolKey: Int] = [:]
    private var backoffUntilByBucket: [XtzPoolKey: TimeInterval] = [:]
    private var backoffStepByBucket: [XtzPoolKey: Int] = [:]
    private var activeRacers: [ObjectIdentifier: XtzWsRacer] = [:]
    private var maintenanceTimer: DispatchSourceTimer?
    private var isPaused = false
    private var isRunning = false
    private var generation: UInt64 = 0

    init(routeHealth: XtzRouteHealth, cfStore: XtzCfDomainStore) {
        self.routeHealth = routeHealth
        self.cfStore = cfStore
    }

    func setOnPoolChanged(_ handler: @escaping () -> Void) {
        self.lock.lock()
        self.onPoolChanged = handler
        self.lock.unlock()
    }

    private func notifyPoolChanged() {
        self.lock.lock()
        let cb = self.onPoolChanged
        self.lock.unlock()
        cb?()
    }

    func totalIdleCount() -> Int {
        self.lock.lock()
        defer { self.lock.unlock() }
        var total = 0
        for entries in self.buckets.values {
            total += entries.count
        }
        return total
    }

    func startMaintenance() {
        self.poolQueue.async {
            self.lock.lock()
            self.isRunning = true
            self.lock.unlock()

            if self.maintenanceTimer == nil {
                let timer = DispatchSource.makeTimerSource(queue: self.poolQueue)
                timer.schedule(deadline: .now() + 10.0, repeating: 10.0, leeway: .seconds(2))
                timer.setEventHandler { [weak self] in
                    self?.runMaintenanceTick()
                }
                timer.resume()
                self.maintenanceTimer = timer
            }
        }
    }

    func setPaused(_ paused: Bool) {
        self.lock.lock()
        self.isPaused = paused
        self.lock.unlock()
    }

    func warmDefaultBuckets() {
        let now = ProcessInfo.processInfo.systemUptime
        let defaults = [
            XtzPoolKey(dc: 2, isMedia: false, isTest: false),
            XtzPoolKey(dc: 4, isMedia: false, isTest: false)
        ]
        self.lock.lock()
        for key in defaults {
            self.lastUsedByBucket[key] = now
        }
        self.lock.unlock()
        for key in defaults {
            self.scheduleRefill(for: key)
        }
    }

    func markActiveAndEnsureWarmed(key: XtzPoolKey) {
        let now = ProcessInfo.processInfo.systemUptime
        self.lock.lock()
        self.lastUsedByBucket[key] = now
        self.lock.unlock()
        self.scheduleRefill(for: key)
    }

    func acquire(key: XtzPoolKey) -> XtzUpgradedWs? {
        let now = ProcessInfo.processInfo.systemUptime
        var picked: XtzUpgradedWs?
        var discarded: [NWConnection] = []

        self.lock.lock()
        self.lastUsedByBucket[key] = now
        if var entries = self.buckets[key], !entries.isEmpty {
            // LIFO: prefer the freshest pre-warmed socket to minimize carrier NAT idle risk.
            while let entry = entries.popLast() {
                let age = now - entry.ws.createdAt
                let ready: Bool
                if case .ready = entry.ws.connection.state {
                    ready = true
                } else {
                    ready = false
                }
                if age <= xtzPoolMaxIdleAge && ready && entry.tryClaim() {
                    picked = entry.ws
                    break
                } else if entry.tryClaim() {
                    discarded.append(entry.ws.connection)
                }
            }
            if entries.isEmpty {
                self.buckets.removeValue(forKey: key)
            } else {
                self.buckets[key] = entries
            }
        }
        self.lock.unlock()

        if let pickedWs = picked {
            pickedWs.connection.stateUpdateHandler = nil
            pickedWs.connection.viabilityUpdateHandler = nil
        }

        for conn in discarded {
            conn.stateUpdateHandler = nil
            conn.viabilityUpdateHandler = nil
            conn.cancel()
        }

        self.scheduleRefill(for: key)
        if picked != nil || !discarded.isEmpty {
            self.notifyPoolChanged()
        }
        return picked
    }

    func purgeStaleAndRewarm(maxAge: TimeInterval) {
        let now = ProcessInfo.processInfo.systemUptime
        var discarded: [NWConnection] = []
        var keysToWarm: [XtzPoolKey] = []

        self.lock.lock()
        self.backoffUntilByBucket.removeAll()
        self.backoffStepByBucket.removeAll()
        for (key, entries) in self.buckets {
            var kept: [XtzPooledWsEntry] = []
            for entry in entries {
                let age = now - entry.ws.createdAt
                let ready: Bool
                if case .ready = entry.ws.connection.state {
                    ready = true
                } else {
                    ready = false
                }
                if age <= maxAge && ready && !entry.isClaimed {
                    kept.append(entry)
                } else if entry.tryClaim() {
                    discarded.append(entry.ws.connection)
                }
            }
            if kept.isEmpty {
                self.buckets.removeValue(forKey: key)
            } else {
                self.buckets[key] = kept
            }
        }
        for (key, lastUsed) in self.lastUsedByBucket where (now - lastUsed) < 600.0 {
            keysToWarm.append(key)
        }
        if keysToWarm.isEmpty {
            keysToWarm = [
                XtzPoolKey(dc: 2, isMedia: false, isTest: false),
                XtzPoolKey(dc: 4, isMedia: false, isTest: false)
            ]
        }
        self.lock.unlock()

        for conn in discarded {
            conn.stateUpdateHandler = nil
            conn.viabilityUpdateHandler = nil
            conn.cancel()
        }
        for key in keysToWarm {
            self.scheduleRefill(for: key)
        }
        self.notifyPoolChanged()
    }

    func flushAll() {
        var discarded: [NWConnection] = []
        var racers: [XtzWsRacer] = []

        self.lock.lock()
        self.generation &+= 1
        for entries in self.buckets.values {
            for entry in entries {
                if entry.tryClaim() {
                    discarded.append(entry.ws.connection)
                }
            }
        }
        self.buckets.removeAll()
        self.inFlightCountByBucket.removeAll()
        self.backoffUntilByBucket.removeAll()
        self.backoffStepByBucket.removeAll()
        racers = Array(self.activeRacers.values)
        self.activeRacers.removeAll()
        self.lock.unlock()

        for racer in racers {
            racer.cancel()
        }
        for conn in discarded {
            conn.stateUpdateHandler = nil
            conn.viabilityUpdateHandler = nil
            conn.cancel()
        }
        self.notifyPoolChanged()
    }

    func stopAndFlush() {
        self.poolQueue.async {
            self.maintenanceTimer?.cancel()
            self.maintenanceTimer = nil
        }
        self.lock.lock()
        self.isRunning = false
        self.lock.unlock()
        self.flushAll()
    }

    private func runMaintenanceTick() {
        let now = ProcessInfo.processInfo.systemUptime
        var discarded: [NWConnection] = []
        var keysToRefill: [XtzPoolKey] = []

        self.lock.lock()
        let active = self.isRunning && !self.isPaused
        for (key, entries) in self.buckets {
            var kept: [XtzPooledWsEntry] = []
            for entry in entries {
                let age = now - entry.ws.createdAt
                let ready: Bool
                if case .ready = entry.ws.connection.state {
                    ready = true
                } else {
                    ready = false
                }
                if age <= xtzPoolMaxIdleAge && ready && !entry.isClaimed {
                    kept.append(entry)
                } else if entry.tryClaim() {
                    discarded.append(entry.ws.connection)
                }
            }
            if kept.isEmpty {
                self.buckets.removeValue(forKey: key)
            } else {
                self.buckets[key] = kept
            }
        }
        if active {
            for (key, lastUsed) in self.lastUsedByBucket where (now - lastUsed) < 600.0 {
                let have = (self.buckets[key]?.count ?? 0) + (self.inFlightCountByBucket[key] ?? 0)
                if have < xtzPoolMaxPerBucket {
                    keysToRefill.append(key)
                }
            }
        }
        self.lock.unlock()

        for conn in discarded {
            conn.stateUpdateHandler = nil
            conn.viabilityUpdateHandler = nil
            conn.cancel()
        }
        for key in keysToRefill {
            self.scheduleRefill(for: key)
        }
        if !discarded.isEmpty {
            self.notifyPoolChanged()
        }
    }

    private func scheduleRefill(for key: XtzPoolKey) {
        let now = ProcessInfo.processInfo.systemUptime
        self.lock.lock()
        guard self.isRunning && !self.isPaused else {
            self.lock.unlock()
            return
        }
        let backoffUntil = self.backoffUntilByBucket[key] ?? 0
        if backoffUntil > now {
            self.lock.unlock()
            return
        }
        let existingCount = self.buckets[key]?.count ?? 0
        let inFlight = self.inFlightCountByBucket[key] ?? 0
        let deficit = xtzPoolMaxPerBucket - (existingCount + inFlight)
        guard deficit > 0 else {
            self.lock.unlock()
            return
        }
        // Refill 1 connection per call to avoid connection bursts on iOS.
        self.inFlightCountByBucket[key] = inFlight + 1
        let gen = self.generation
        self.lock.unlock()

        let waves = self.routeHealth.buildCandidateWaves(dc: key.dc, isMedia: key.isMedia, isTest: key.isTest, cfStore: self.cfStore)
        let warmQueue = DispatchQueue(label: "tech.xtzhub.xtzgram.wsproxy.warm.dc\(key.dc)", qos: .utility)
        let racer = XtzWsRacer(dc: key.dc, waves: waves, queue: warmQueue, routeHealth: self.routeHealth)
        let racerId = ObjectIdentifier(racer)

        self.lock.lock()
        guard self.generation == gen && self.isRunning else {
            self.inFlightCountByBucket[key] = max(0, (self.inFlightCountByBucket[key] ?? 1) - 1)
            self.lock.unlock()
            return
        }
        self.activeRacers[racerId] = racer
        self.lock.unlock()

        racer.start { [weak self] upgraded, _ in
            guard let self = self else {
                if let ws = upgraded {
                    ws.connection.stateUpdateHandler = nil
                    ws.connection.viabilityUpdateHandler = nil
                    ws.connection.cancel()
                }
                return
            }
            self.handleRefillResult(key: key, gen: gen, racerId: racerId, upgraded: upgraded)
        }
    }

    private func handleRefillResult(key: XtzPoolKey, gen: UInt64, racerId: ObjectIdentifier, upgraded: XtzUpgradedWs?) {
        var shouldCancelUpgraded = false
        var shouldRefillMore = false

        self.lock.lock()
        self.activeRacers.removeValue(forKey: racerId)
        if self.generation == gen {
            self.inFlightCountByBucket[key] = max(0, (self.inFlightCountByBucket[key] ?? 1) - 1)
        }

        guard self.generation == gen && self.isRunning && !self.isPaused else {
            shouldCancelUpgraded = (upgraded != nil)
            self.lock.unlock()
            if shouldCancelUpgraded, let ws = upgraded {
                ws.connection.stateUpdateHandler = nil
                ws.connection.viabilityUpdateHandler = nil
                ws.connection.cancel()
            }
            return
        }

        if let ws = upgraded {
            let current = self.buckets[key] ?? []
            if current.count >= xtzPoolMaxPerBucket {
                shouldCancelUpgraded = true
            } else {
                let entry = XtzPooledWsEntry(ws: ws)
                var updated = current
                updated.append(entry)
                self.buckets[key] = updated
                self.backoffStepByBucket.removeValue(forKey: key)
                self.backoffUntilByBucket.removeValue(forKey: key)
                self.attachIdleWatchers(entry: entry, key: key)
                let totalNow = updated.count + (self.inFlightCountByBucket[key] ?? 0)
                shouldRefillMore = totalNow < xtzPoolMaxPerBucket
            }
        } else {
            let step = min((self.backoffStepByBucket[key] ?? 0) + 1, 6)
            self.backoffStepByBucket[key] = step
            let delay = min(60.0, pow(2.0, Double(step - 1)))
            self.backoffUntilByBucket[key] = ProcessInfo.processInfo.systemUptime + delay
        }
        self.lock.unlock()

        if shouldCancelUpgraded, let ws = upgraded {
            ws.connection.stateUpdateHandler = nil
            ws.connection.viabilityUpdateHandler = nil
            ws.connection.cancel()
            return
        }

        self.notifyPoolChanged()
        if shouldRefillMore {
            self.scheduleRefill(for: key)
        }
    }

    private func attachIdleWatchers(entry: XtzPooledWsEntry, key: XtzPoolKey) {
        let conn = entry.ws.connection
        conn.stateUpdateHandler = { [weak self, weak entry] state in
            guard let self = self, let entry = entry, !entry.isClaimed else { return }
            switch state {
            case .failed, .cancelled:
                self.evictEntry(entry, key: key)
            default:
                break
            }
        }
        conn.viabilityUpdateHandler = { [weak self, weak entry] isViable in
            guard let self = self, let entry = entry, !entry.isClaimed else { return }
            if !isViable {
                self.evictEntry(entry, key: key)
            }
        }
    }

    private func evictEntry(_ entry: XtzPooledWsEntry, key: XtzPoolKey) {
        guard entry.tryClaim() else { return }
        self.lock.lock()
        if var list = self.buckets[key] {
            list.removeAll { $0 === entry }
            if list.isEmpty {
                self.buckets.removeValue(forKey: key)
            } else {
                self.buckets[key] = list
            }
        }
        self.lock.unlock()

        entry.ws.connection.stateUpdateHandler = nil
        entry.ws.connection.viabilityUpdateHandler = nil
        entry.ws.connection.cancel()
        self.notifyPoolChanged()
    }
}

// MARK: - Per-Client Proxy Session

private final class XtzWsSession {
    private let clientConnection: NWConnection
    private let secret: Data
    private let queue: DispatchQueue
    private let pool: XtzWsPool
    private let routeHealth: XtzRouteHealth
    private let cfStore: XtzCfDomainStore
    private let onConnected: (XtzRouteKind) -> Void
    private let onTcpFallback: () -> Void
    private let onFailure: (String) -> Void
    private let onClose: (XtzWsSession) -> Void

    private var upstreamConnection: NWConnection?
    private var activeRacer: XtzWsRacer?
    private var handshakeTimeoutWorkItem: DispatchWorkItem?
    private var viabilityTimeoutWorkItem: DispatchWorkItem?
    private var isClosed = false
    private var isPumpingStarted = false

    private var cltDec: XtzAesCtrStream?
    private var cltEnc: XtzAesCtrStream?
    private var tgEnc: XtzAesCtrStream?
    private var tgDec: XtzAesCtrStream?
    private var splitter: XtzMsgSplitter?
    private var relayInit = Data()
    private var targetDc: Int = 2
    private var targetIsMedia: Bool = false
    private var targetIsTest: Bool = false
    private var fallbackIp: String?

    private var wsReceiveBuffer: [UInt8] = []
    private var wsReceiveOffset: Int = 0
    private var wsFragmentBuffer: [UInt8] = []

    init(
        clientConnection: NWConnection,
        secret: Data,
        queue: DispatchQueue,
        pool: XtzWsPool,
        routeHealth: XtzRouteHealth,
        cfStore: XtzCfDomainStore,
        onConnected: @escaping (XtzRouteKind) -> Void,
        onTcpFallback: @escaping () -> Void,
        onFailure: @escaping (String) -> Void,
        onClose: @escaping (XtzWsSession) -> Void
    ) {
        self.clientConnection = clientConnection
        self.secret = secret
        self.queue = queue
        self.pool = pool
        self.routeHealth = routeHealth
        self.cfStore = cfStore
        self.onConnected = onConnected
        self.onTcpFallback = onTcpFallback
        self.onFailure = onFailure
        self.onClose = onClose
    }

    func start() {
        self.clientConnection.stateUpdateHandler = { [weak self] state in
            guard let self = self else { return }
            switch state {
            case .ready:
                self.readClientHandshake()
            case .failed, .cancelled:
                self.close()
            default:
                break
            }
        }
        self.clientConnection.start(queue: self.queue)
    }

    func cancel() {
        self.queue.async {
            self.close()
        }
    }

    private func close() {
        if self.isClosed {
            return
        }
        self.isClosed = true

        self.handshakeTimeoutWorkItem?.cancel()
        self.handshakeTimeoutWorkItem = nil
        self.viabilityTimeoutWorkItem?.cancel()
        self.viabilityTimeoutWorkItem = nil

        self.activeRacer?.cancel()
        self.activeRacer = nil

        self.clientConnection.stateUpdateHandler = nil
        self.clientConnection.cancel()

        if let upstream = self.upstreamConnection {
            self.upstreamConnection = nil
            upstream.stateUpdateHandler = nil
            upstream.viabilityUpdateHandler = nil
            upstream.cancel()
        }

        self.wsReceiveBuffer.removeAll(keepingCapacity: false)
        self.wsFragmentBuffer.removeAll(keepingCapacity: false)
        self.onClose(self)
    }

    private func readClientHandshake() {
        let timer = DispatchWorkItem { [weak self] in
            self?.close()
        }
        self.handshakeTimeoutWorkItem = timer
        self.queue.asyncAfter(deadline: .now() + 10.0, execute: timer)

        self.clientConnection.receive(minimumIncompleteLength: 64, maximumLength: 64) { [weak self] data, _, _, error in
            guard let self = self, !self.isClosed else { return }
            self.handshakeTimeoutWorkItem?.cancel()
            self.handshakeTimeoutWorkItem = nil
            guard error == nil, let handshake = data, handshake.count == 64 else {
                self.close()
                return
            }
            self.handleClientHandshake(handshake)
        }
    }

    private func handleClientHandshake(_ rawHandshake: Data) {
        let handshakeBytes = Array(rawHandshake)
        guard handshakeBytes.count == 64 else {
            self.close()
            return
        }
        let handshake = Data(handshakeBytes)
        let prekeyAndIv = Data(handshakeBytes[8 ..< 56])
        let prekey = Data(handshakeBytes[8 ..< 40])
        let iv = Data(handshakeBytes[40 ..< 56])

        var keyInput = Data()
        keyInput.append(prekey)
        keyInput.append(self.secret)
        let decKey = MTSha256(keyInput)

        guard let probeCtr = XtzAesCtrStream(key: decKey, iv: iv) else {
            self.close()
            return
        }
        let decrypted = probeCtr.process(handshake)
        guard decrypted.count == 64 else {
            self.close()
            return
        }

        let decBytes = Array(decrypted)
        let tag = (UInt32(decBytes[56]) << 24)
            | (UInt32(decBytes[57]) << 16)
            | (UInt32(decBytes[58]) << 8)
            | UInt32(decBytes[59])
        guard tag == xtzProtoAbridged || tag == xtzProtoIntermediate || tag == xtzProtoPaddedIntermediate else {
            self.close()
            return
        }

        let dcRaw = UInt16(decBytes[60]) | (UInt16(decBytes[61]) << 8)
        let dcSigned = Int16(bitPattern: dcRaw)
        var dc = abs(Int(dcSigned))
        let isMedia = dcSigned < 0
        var isTest = false
        if dc >= 10000 {
            isTest = true
            dc -= 10000
        }
        guard dc > 0 && dc <= 250 else {
            self.close()
            return
        }

        let protoTagBytes = Array(decBytes[56 ..< 60])
        let dcIdx = Int16(isMedia ? -dc : dc)
        guard let generatedInit = Self.generateRelayInit(protoTagBytes: protoTagBytes, dcIdx: dcIdx) else {
            self.close()
            return
        }
        self.relayInit = generatedInit

        // Build client and relay AES-256-CTR ciphers (persistent CCCryptorRef instances).
        let revClient = Data(prekeyAndIv.reversed())
        var encKeyInput = Data()
        encKeyInput.append(revClient.subdata(in: 0 ..< 32))
        encKeyInput.append(self.secret)
        let cltEncKey = MTSha256(encKeyInput)
        let cltEncIv = revClient.subdata(in: 32 ..< 48)

        let relayKeyIv = generatedInit.subdata(in: 8 ..< 56)
        let relayEncKey = relayKeyIv.subdata(in: 0 ..< 32)
        let relayEncIv = relayKeyIv.subdata(in: 32 ..< 48)
        let revRelay = Data(relayKeyIv.reversed())
        let relayDecKey = revRelay.subdata(in: 0 ..< 32)
        let relayDecIv = revRelay.subdata(in: 32 ..< 48)

        guard let cDec = XtzAesCtrStream(key: decKey, iv: iv),
              let cEnc = XtzAesCtrStream(key: cltEncKey, iv: cltEncIv),
              let tEnc = XtzAesCtrStream(key: relayEncKey, iv: relayEncIv),
              let tDec = XtzAesCtrStream(key: relayDecKey, iv: relayDecIv) else {
            self.close()
            return
        }
        let zero64 = Data(count: 64)
        let _ = cDec.process(zero64)
        let _ = tEnc.process(zero64)

        self.cltDec = cDec
        self.cltEnc = cEnc
        self.tgEnc = tEnc
        self.tgDec = tDec
        self.splitter = XtzMsgSplitter(proto: tag)

        self.targetDc = dc
        self.targetIsMedia = isMedia
        self.targetIsTest = isTest
        self.fallbackIp = isTest ? xtzDcTestIps[dc] : xtzDcFallbackIps[dc]

        // 1. Instant 0ms pickup from per-DC pre-warmed WS pool if available.
        let poolKey = XtzPoolKey(dc: dc, isMedia: isMedia, isTest: isTest)
        if let pooledWs = self.pool.acquire(key: poolKey) {
            self.adoptUpgradedWs(pooledWs, fromPool: true)
            return
        }

        // 2. Pool miss: race Happy Eyeballs waves across Fronted/Direct + CF mirrors.
        self.startHappyEyeballsRace()
    }

    private func startHappyEyeballsRace() {
        guard !self.isClosed else { return }
        let waves = self.routeHealth.buildCandidateWaves(
            dc: self.targetDc,
            isMedia: self.targetIsMedia,
            isTest: self.targetIsTest,
            cfStore: self.cfStore
        )
        let racer = XtzWsRacer(dc: self.targetDc, waves: waves, queue: self.queue, routeHealth: self.routeHealth)
        self.activeRacer = racer
        racer.start { [weak self, weak racer] upgraded, lastReason in
            guard let self = self, !self.isClosed else {
                if let ws = upgraded {
                    ws.connection.stateUpdateHandler = nil
                    ws.connection.viabilityUpdateHandler = nil
                    ws.connection.cancel()
                }
                return
            }
            if self.activeRacer === racer {
                self.activeRacer = nil
            }
            if let ws = upgraded {
                let poolKey = XtzPoolKey(dc: self.targetDc, isMedia: self.targetIsMedia, isTest: self.targetIsTest)
                self.pool.markActiveAndEnsureWarmed(key: poolKey)
                self.adoptUpgradedWs(ws, fromPool: false)
            } else {
                self.onFailure(lastReason)
                if let ip = self.fallbackIp {
                    self.fallbackIp = nil
                    self.connectTcpFallback(ip: ip)
                } else {
                    self.close()
                }
            }
        }
    }

    private func adoptUpgradedWs(_ ws: XtzUpgradedWs, fromPool: Bool) {
        guard !self.isClosed else {
            ws.connection.stateUpdateHandler = nil
            ws.connection.viabilityUpdateHandler = nil
            ws.connection.cancel()
            return
        }

        let conn = ws.connection
        self.upstreamConnection = conn
        self.wsReceiveBuffer = Array(ws.leftover)
        self.wsReceiveOffset = 0
        self.wsFragmentBuffer = []

        // Always bounce NWConnection callbacks onto self.queue for strict single-queue safety
        // (pooled connections were started on a pool warm queue).
        conn.stateUpdateHandler = { [weak self, weak conn] state in
            guard let self = self, let conn = conn else { return }
            self.queue.async {
                guard !self.isClosed, self.upstreamConnection === conn else { return }
                switch state {
                case .failed, .cancelled:
                    if fromPool && !self.isPumpingStarted {
                        self.retryAfterDeadPooledSocket(deadConn: conn)
                    } else {
                        self.close()
                    }
                default:
                    break
                }
            }
        }

        conn.viabilityUpdateHandler = { [weak self, weak conn] isViable in
            guard let self = self, let conn = conn else { return }
            self.queue.async {
                guard !self.isClosed, self.upstreamConnection === conn else { return }
                if !isViable && fromPool && !self.isPumpingStarted {
                    self.retryAfterDeadPooledSocket(deadConn: conn)
                } else {
                    self.handleUpstreamViability(isViable: isViable)
                }
            }
        }

        if fromPool {
            let sendGuard = DispatchWorkItem { [weak self, weak conn] in
                guard let self = self, let conn = conn, !self.isClosed, !self.isPumpingStarted, self.upstreamConnection === conn else { return }
                self.retryAfterDeadPooledSocket(deadConn: conn)
            }
            self.handshakeTimeoutWorkItem?.cancel()
            self.handshakeTimeoutWorkItem = sendGuard
            self.queue.asyncAfter(deadline: .now() + 3.0, execute: sendGuard)
        }

        let initFrame = Self.buildWsFrame(opcode: 0x2, payload: self.relayInit)
        conn.send(content: initFrame, completion: .contentProcessed({ [weak self, weak conn] sendErr in
            guard let self = self, let conn = conn else { return }
            self.queue.async {
                guard !self.isClosed, self.upstreamConnection === conn else { return }
                self.handshakeTimeoutWorkItem?.cancel()
                self.handshakeTimeoutWorkItem = nil
                if sendErr != nil {
                    if fromPool && !self.isPumpingStarted {
                        self.retryAfterDeadPooledSocket(deadConn: conn)
                    } else {
                        self.close()
                    }
                    return
                }
                self.isPumpingStarted = true
                self.onConnected(ws.candidate.kind)
                let initialOutput = self.processWsBuffer(connection: conn)
                if !initialOutput.data.isEmpty {
                    self.clientConnection.send(content: initialOutput.data, completion: .contentProcessed({ [weak self] err in
                        guard let self = self else { return }
                        if err != nil || initialOutput.receivedClose {
                            self.close()
                        }
                    }))
                } else if initialOutput.receivedClose {
                    self.close()
                    return
                }
                if !self.isClosed && !initialOutput.receivedClose {
                    self.pumpUpstreamWs(connection: conn)
                    self.pumpClientToWs(connection: conn)
                }
            }
        }))
    }

    private func retryAfterDeadPooledSocket(deadConn: NWConnection) {
        // Pooled socket died before relayInit was accepted; ciphers are completely untouched.
        if self.upstreamConnection === deadConn {
            self.upstreamConnection = nil
        }
        deadConn.stateUpdateHandler = nil
        deadConn.viabilityUpdateHandler = nil
        deadConn.cancel()
        self.handshakeTimeoutWorkItem?.cancel()
        self.handshakeTimeoutWorkItem = nil
        self.viabilityTimeoutWorkItem?.cancel()
        self.viabilityTimeoutWorkItem = nil
        self.wsReceiveBuffer.removeAll(keepingCapacity: false)
        self.wsReceiveOffset = 0
        self.wsFragmentBuffer.removeAll(keepingCapacity: false)
        self.startHappyEyeballsRace()
    }

    private func handleUpstreamViability(isViable: Bool) {
        if isViable {
            self.viabilityTimeoutWorkItem?.cancel()
            self.viabilityTimeoutWorkItem = nil
            return
        }
        if self.viabilityTimeoutWorkItem != nil {
            return
        }
        let work = DispatchWorkItem { [weak self] in
            self?.close()
        }
        self.viabilityTimeoutWorkItem = work
        self.queue.asyncAfter(deadline: .now() + 3.0, execute: work)
    }

    private func pumpClientToWs(connection: NWConnection) {
        self.clientConnection.receive(minimumIncompleteLength: 1, maximumLength: 32768) { [weak self, weak connection] data, _, isComplete, error in
            guard let self = self, let connection = connection, !self.isClosed, self.upstreamConnection === connection else { return }

            var combined = Data()
            if let chunk = data, !chunk.isEmpty,
               let cDec = self.cltDec, let tEnc = self.tgEnc, let splitter = self.splitter {
                let plain = cDec.process(chunk)
                let tgCipher = tEnc.process(plain)
                let packets = splitter.split(cipher: tgCipher, plain: plain)
                for pkt in packets where !pkt.isEmpty {
                    combined.append(Self.buildWsFrame(opcode: 0x2, payload: pkt))
                }
            }
            if isComplete, let leftover = self.splitter?.flush(), !leftover.isEmpty {
                combined.append(Self.buildWsFrame(opcode: 0x2, payload: leftover))
            }

            let shouldCloseAfterSend = (error != nil || isComplete)
            if !combined.isEmpty {
                // Backpressure: wait for .contentProcessed before re-arming client receive.
                connection.send(content: combined, completion: .contentProcessed({ [weak self, weak connection] sendErr in
                    guard let self = self, let connection = connection else { return }
                    self.queue.async {
                        guard !self.isClosed, self.upstreamConnection === connection else { return }
                        if sendErr != nil || shouldCloseAfterSend {
                            self.close()
                            return
                        }
                        self.pumpClientToWs(connection: connection)
                    }
                }))
            } else if shouldCloseAfterSend {
                self.close()
            } else {
                self.pumpClientToWs(connection: connection)
            }
        }
    }

    private func pumpUpstreamWs(connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self, weak connection] data, _, isComplete, error in
            guard let self = self, let connection = connection else { return }
            self.queue.async {
                guard !self.isClosed, self.upstreamConnection === connection else { return }
                var parsed = XtzWsProcessOutput(data: Data(), receivedClose: false)
                if let chunk = data, !chunk.isEmpty {
                    self.wsReceiveBuffer.append(contentsOf: chunk)
                    parsed = self.processWsBuffer(connection: connection)
                }

                let shouldCloseAfterSend = (error != nil || isComplete || parsed.receivedClose)
                if !parsed.data.isEmpty {
                    // Backpressure: wait for client send completion before re-arming upstream receive.
                    self.clientConnection.send(content: parsed.data, completion: .contentProcessed({ [weak self, weak connection] sendErr in
                        guard let self = self, let connection = connection else { return }
                        self.queue.async {
                            guard !self.isClosed else { return }
                            if sendErr != nil || shouldCloseAfterSend {
                                self.close()
                                return
                            }
                            guard self.upstreamConnection === connection else { return }
                            self.pumpUpstreamWs(connection: connection)
                        }
                    }))
                } else if shouldCloseAfterSend {
                    self.close()
                } else {
                    self.pumpUpstreamWs(connection: connection)
                }
            }
        }
    }

    private struct XtzWsProcessOutput {
        let data: Data
        let receivedClose: Bool
    }

    private func processWsBuffer(connection: NWConnection) -> XtzWsProcessOutput {
        var clientOut = Data()
        var receivedClose = false

        while !self.isClosed {
            let count = self.wsReceiveBuffer.count
            let avail = count - self.wsReceiveOffset
            if avail < 2 {
                break
            }
            let base = self.wsReceiveOffset
            let b0 = self.wsReceiveBuffer[base]
            let b1 = self.wsReceiveBuffer[base + 1]
            let fin = (b0 & 0x80) != 0
            let opcode = b0 & 0x0F
            let masked = (b1 & 0x80) != 0
            var payloadLen = Int(b1 & 0x7F)
            var headerLen = 2

            if payloadLen == 126 {
                if avail < 4 { break }
                payloadLen = (Int(self.wsReceiveBuffer[base + 2]) << 8) | Int(self.wsReceiveBuffer[base + 3])
                headerLen = 4
            } else if payloadLen == 127 {
                if avail < 10 { break }
                var v: UInt64 = 0
                for i in 0 ..< 8 {
                    v = (v << 8) | UInt64(self.wsReceiveBuffer[base + 2 + i])
                }
                if v > UInt64(xtzMaxWsMessageLen) {
                    receivedClose = true
                    break
                }
                payloadLen = Int(v)
                headerLen = 10
            }

            let maskOffset = base + headerLen
            if masked {
                headerLen += 4
            }
            let totalLen = headerLen + payloadLen
            if avail < totalLen {
                break
            }

            let payloadStart = base + headerLen
            let payloadEnd = base + totalLen
            var payloadBytes = Array(self.wsReceiveBuffer[payloadStart ..< payloadEnd])
            if masked {
                let m0 = self.wsReceiveBuffer[maskOffset]
                let m1 = self.wsReceiveBuffer[maskOffset + 1]
                let m2 = self.wsReceiveBuffer[maskOffset + 2]
                let m3 = self.wsReceiveBuffer[maskOffset + 3]
                let mask = [m0, m1, m2, m3]
                for i in 0 ..< payloadLen {
                    payloadBytes[i] ^= mask[i & 3]
                }
            }
            self.wsReceiveOffset += totalLen

            if opcode == 0x8 {
                // Echo OP_CLOSE (2-byte close code if present), letting the frame flush before cancel.
                let closePayload = payloadBytes.count >= 2 ? Data(payloadBytes[0 ..< 2]) : Data()
                let closeFrame = Self.buildWsFrame(opcode: 0x8, payload: closePayload)
                if self.upstreamConnection === connection {
                    self.upstreamConnection = nil
                }
                connection.stateUpdateHandler = nil
                connection.viabilityUpdateHandler = nil
                let fallbackCancel = DispatchWorkItem {
                    connection.cancel()
                }
                self.queue.asyncAfter(deadline: .now() + 0.5, execute: fallbackCancel)
                connection.send(content: closeFrame, completion: .contentProcessed({ _ in
                    fallbackCancel.cancel()
                    connection.cancel()
                }))
                receivedClose = true
                break
            } else if opcode == 0x9 {
                // Reply OP_PONG to server-initiated Ping only (never send client-initiated Ping);
                // clamp control frame payload to RFC 6455 max 125 bytes.
                let pong = Self.buildWsFrame(opcode: 0xA, payload: Data(payloadBytes.prefix(125)))
                connection.send(content: pong, completion: .contentProcessed({ _ in }))
            } else if opcode == 0xA {
                continue
            } else if opcode == 0x0 || opcode == 0x1 || opcode == 0x2 {
                let messageBytes: [UInt8]
                if fin && self.wsFragmentBuffer.isEmpty {
                    messageBytes = payloadBytes
                } else {
                    self.wsFragmentBuffer.append(contentsOf: payloadBytes)
                    if self.wsFragmentBuffer.count > xtzMaxWsMessageLen {
                        receivedClose = true
                        break
                    }
                    if !fin {
                        continue
                    }
                    messageBytes = self.wsFragmentBuffer
                    self.wsFragmentBuffer = []
                }
                if !messageBytes.isEmpty, let tDec = self.tgDec, let cEnc = self.cltEnc {
                    let plain = tDec.process(Data(messageBytes))
                    let enc = cEnc.process(plain)
                    if !enc.isEmpty {
                        clientOut.append(enc)
                    }
                }
            }
        }

        // O(1) amortized compaction of receive buffer.
        if self.wsReceiveOffset > 0 {
            if self.wsReceiveOffset >= self.wsReceiveBuffer.count {
                self.wsReceiveBuffer.removeAll(keepingCapacity: true)
                self.wsReceiveOffset = 0
            } else if self.wsReceiveOffset >= 8192 && self.wsReceiveOffset * 2 >= self.wsReceiveBuffer.count {
                self.wsReceiveBuffer = Array(self.wsReceiveBuffer[self.wsReceiveOffset ..< self.wsReceiveBuffer.count])
                self.wsReceiveOffset = 0
            }
        }

        return XtzWsProcessOutput(data: clientOut, receivedClose: receivedClose)
    }

    private func connectTcpFallback(ip: String) {
        guard !self.isClosed else { return }
        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true
        tcpOptions.connectionTimeout = 4
        tcpOptions.enableKeepalive = true
        tcpOptions.keepaliveIdle = 25
        tcpOptions.keepaliveInterval = 10
        tcpOptions.keepaliveCount = 3

        let params = NWParameters(tls: nil, tcp: tcpOptions)
        params.preferNoProxies = true
        let conn = NWConnection(host: NWEndpoint.Host(ip), port: 443, using: params)
        self.upstreamConnection = conn

        let timeoutWork = DispatchWorkItem { [weak self, weak conn] in
            guard let self = self, let conn = conn, !self.isClosed, !self.isPumpingStarted, self.upstreamConnection === conn else { return }
            self.close()
        }
        self.handshakeTimeoutWorkItem = timeoutWork
        self.queue.asyncAfter(deadline: .now() + 4.0, execute: timeoutWork)

        conn.stateUpdateHandler = { [weak self, weak conn] state in
            guard let self = self, let conn = conn, !self.isClosed, self.upstreamConnection === conn else { return }
            switch state {
            case .ready:
                self.handshakeTimeoutWorkItem?.cancel()
                self.handshakeTimeoutWorkItem = nil
                conn.send(content: self.relayInit, completion: .contentProcessed({ [weak self, weak conn] err in
                    guard let self = self, let conn = conn, !self.isClosed, self.upstreamConnection === conn else { return }
                    if err != nil {
                        self.close()
                        return
                    }
                    self.isPumpingStarted = true
                    self.onTcpFallback()
                    self.pumpClientToTcp(connection: conn)
                    self.pumpTcpToClient(connection: conn)
                }))
            case .failed, .cancelled:
                self.close()
            default:
                break
            }
        }
        conn.viabilityUpdateHandler = { [weak self, weak conn] isViable in
            guard let self = self, let conn = conn, !self.isClosed, self.upstreamConnection === conn else { return }
            self.handleUpstreamViability(isViable: isViable)
        }
        conn.start(queue: self.queue)
    }

    private func pumpClientToTcp(connection: NWConnection) {
        self.clientConnection.receive(minimumIncompleteLength: 1, maximumLength: 32768) { [weak self, weak connection] data, _, isComplete, error in
            guard let self = self, let connection = connection, !self.isClosed, self.upstreamConnection === connection else { return }
            let shouldClose = (error != nil || isComplete)
            if let chunk = data, !chunk.isEmpty, let cDec = self.cltDec, let tEnc = self.tgEnc {
                let plain = cDec.process(chunk)
                let enc = tEnc.process(plain)
                if !enc.isEmpty {
                    connection.send(content: enc, completion: .contentProcessed({ [weak self, weak connection] err in
                        guard let self = self, let connection = connection, !self.isClosed, self.upstreamConnection === connection else { return }
                        if err != nil || shouldClose {
                            self.close()
                            return
                        }
                        self.pumpClientToTcp(connection: connection)
                    }))
                    return
                }
            }
            if shouldClose {
                self.close()
                return
            }
            self.pumpClientToTcp(connection: connection)
        }
    }

    private func pumpTcpToClient(connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 32768) { [weak self, weak connection] data, _, isComplete, error in
            guard let self = self, let connection = connection, !self.isClosed, self.upstreamConnection === connection else { return }
            let shouldClose = (error != nil || isComplete)
            if let chunk = data, !chunk.isEmpty, let tDec = self.tgDec, let cEnc = self.cltEnc {
                let plain = tDec.process(chunk)
                let enc = cEnc.process(plain)
                if !enc.isEmpty {
                    self.clientConnection.send(content: enc, completion: .contentProcessed({ [weak self, weak connection] err in
                        guard let self = self, let connection = connection, !self.isClosed, self.upstreamConnection === connection else { return }
                        if err != nil || shouldClose {
                            self.close()
                            return
                        }
                        self.pumpTcpToClient(connection: connection)
                    }))
                    return
                }
            }
            if shouldClose {
                self.close()
                return
            }
            self.pumpTcpToClient(connection: connection)
        }
    }

    private static func generateRelayInit(protoTagBytes: [UInt8], dcIdx: Int16) -> Data? {
        guard protoTagBytes.count == 4 else {
            return nil
        }
        var rnd = [UInt8](repeating: 0, count: 64)
        while true {
            let _ = SecRandomCopyBytes(kSecRandomDefault, rnd.count, &rnd)
            if rnd[0] == 0xEF { continue }
            let first4 = (UInt32(rnd[0]) << 24) | (UInt32(rnd[1]) << 16) | (UInt32(rnd[2]) << 8) | UInt32(rnd[3])
            if first4 == 0x48454144 || first4 == 0x504F5354 || first4 == 0x47455420
                || first4 == 0xEEEEEEEE || first4 == 0xDDDDDDDD || first4 == 0x16030102 || first4 == 0x4F505449 {
                continue
            }
            if rnd[4] == 0 && rnd[5] == 0 && rnd[6] == 0 && rnd[7] == 0 { continue }
            break
        }

        let rndData = Data(rnd)
        let encKey = rndData.subdata(in: 8 ..< 40)
        let encIv = rndData.subdata(in: 40 ..< 56)
        guard let enc = XtzAesCtrStream(key: encKey, iv: encIv) else {
            return nil
        }
        let encryptedFull = enc.process(rndData)
        guard encryptedFull.count == 64 else {
            return nil
        }
        let encryptedBytes = Array(encryptedFull)

        var pad = [UInt8](repeating: 0, count: 2)
        let _ = SecRandomCopyBytes(kSecRandomDefault, 2, &pad)
        let dcUnsigned = UInt16(bitPattern: dcIdx)
        var tailPlain = [UInt8](repeating: 0, count: 8)
        for i in 0 ..< 4 {
            tailPlain[i] = protoTagBytes[i]
        }
        tailPlain[4] = UInt8(dcUnsigned & 0xFF)
        tailPlain[5] = UInt8((dcUnsigned >> 8) & 0xFF)
        tailPlain[6] = pad[0]
        tailPlain[7] = pad[1]

        for i in 0 ..< 8 {
            let keystream = encryptedBytes[56 + i] ^ rnd[56 + i]
            rnd[56 + i] = tailPlain[i] ^ keystream
        }
        return Data(rnd)
    }

    private static func buildWsFrame(opcode: UInt8, payload: Data) -> Data {
        var mask = [UInt8](repeating: 0, count: 4)
        let _ = SecRandomCopyBytes(kSecRandomDefault, 4, &mask)

        let len = payload.count
        var frame = Data(capacity: 14 + len)
        frame.append(0x80 | (opcode & 0x0F))
        if len < 126 {
            frame.append(0x80 | UInt8(len))
        } else if len < 65536 {
            frame.append(0x80 | 126)
            frame.append(UInt8((len >> 8) & 0xFF))
            frame.append(UInt8(len & 0xFF))
        } else {
            frame.append(0x80 | 127)
            let len64 = UInt64(len)
            for shift in stride(from: 56, through: 0, by: -8) {
                frame.append(UInt8((len64 >> shift) & 0xFF))
            }
        }
        frame.append(contentsOf: mask)
        if len > 0 {
            var masked = [UInt8](repeating: 0, count: len)
            payload.withUnsafeBytes { ptr in
                guard let base = ptr.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                for i in 0 ..< len {
                    masked[i] = base[i] ^ mask[i & 3]
                }
            }
            frame.append(contentsOf: masked)
        }
        return frame
    }
}
