import Foundation
import Network
import Security
import Postbox
import MtProtoKit
import SwiftSignalKit

/// Native in-process Telegram MTProxy-to-WebSocket bridge (Flowseal/tg-ws-proxy protocol).
/// Listens on 127.0.0.1:<port> with a local dd-secret, parses the 64-byte obfuscated2 handshake,
/// splits MTProto transport frames, and tunnels over TLS WebSocket to wss://kws{dc}[-1].web.telegram.org/apiws
/// with automatic direct TCP fallback.
public final class XtzWsProxy {
    public static let shared = XtzWsProxy()

    private let queue = DispatchQueue(label: "tech.xtzhub.xtzgram.wsproxy", qos: .userInitiated)
    private let stateLock = NSLock()
    private var listener: NWListener?
    private var sessions: [ObjectIdentifier: XtzWsSession] = [:]
    private var _isRunning = false
    private var _boundPort: UInt16 = 0
    private var _activeCount: Int = 0
    private var _wsCount: Int = 0
    private var activeSecret: Data = Data()

    private init() {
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
        self.stateLock.lock()
        let running = self._isRunning
        let port = self._boundPort
        let active = self._activeCount
        let ws = self._wsCount
        self.stateLock.unlock()
        if !running || port == 0 {
            return "Stopped"
        }
        return "127.0.0.1:\(port) • active: \(active) • WS: \(ws)"
    }

    public func syncWithConfig(accountManager: AccountManager<TelegramAccountManagerTypes>) {
        if XtzConfig.wsProxyEnabled {
            self.start(accountManager: accountManager)
        } else {
            self.stop(accountManager: accountManager)
        }
    }

    public func restart(accountManager: AccountManager<TelegramAccountManagerTypes>) {
        self.queue.async {
            self.stopLocked()
            if XtzConfig.wsProxyEnabled {
                self.startLocked(accountManager: accountManager)
            }
        }
    }

    public func start(accountManager: AccountManager<TelegramAccountManagerTypes>) {
        self.queue.async {
            self.startLocked(accountManager: accountManager)
        }
    }

    public func stop(accountManager: AccountManager<TelegramAccountManagerTypes>) {
        self.queue.async {
            let previousSecret = self.activeSecret
            self.stopLocked()
            self.disableOurTelegramProxy(accountManager: accountManager, secret: previousSecret)
        }
    }

    private func startLocked(accountManager: AccountManager<TelegramAccountManagerTypes>, forceAnyPort: Bool = false) {
        if self.listener != nil && self.isRunning {
            let port = self.boundPort
            if port > 0 {
                self.applyTelegramProxy(accountManager: accountManager, port: Int32(port), secret: self.activeSecret)
            }
            return
        }

        let secret = XtzConfig.getOrCreateWsProxySecret()
        self.activeSecret = secret
        let preferredPort: UInt16 = forceAnyPort ? 0 : UInt16(clamping: max(1024, min(65000, Int(XtzConfig.wsProxyPort))))

        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true
        let params = NWParameters(tls: nil, tcp: tcpOptions)
        params.allowLocalEndpointReuse = true
        let endpointPort: NWEndpoint.Port = (preferredPort > 0 ? NWEndpoint.Port(rawValue: preferredPort) : nil) ?? .any
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: endpointPort)

        var createdListener: NWListener?
        if let candidate = try? NWListener(using: params) {
            createdListener = candidate
        } else {
            let fallbackParams = NWParameters(tls: nil, tcp: tcpOptions)
            fallbackParams.allowLocalEndpointReuse = true
            fallbackParams.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
            createdListener = try? NWListener(using: fallbackParams)
        }

        guard let listener = createdListener else {
            return
        }

        self.listener = listener
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            guard let self = self, let listener = listener else {
                return
            }
            switch state {
            case .ready:
                let actualPort = listener.port?.rawValue ?? preferredPort
                self.stateLock.lock()
                self._isRunning = true
                self._boundPort = actualPort
                self.stateLock.unlock()
                XtzConfig.wsProxyPort = Int32(actualPort)
                self.applyTelegramProxy(accountManager: accountManager, port: Int32(actualPort), secret: secret)
                XtzConfig.notifyChanged()
            case .failed:
                self.stateLock.lock()
                self._isRunning = false
                self._boundPort = 0
                self.stateLock.unlock()
                if self.listener === listener {
                    self.listener = nil
                    if preferredPort != 0 && XtzConfig.wsProxyEnabled {
                        self.startLocked(accountManager: accountManager, forceAnyPort: true)
                        return
                    }
                }
                XtzConfig.notifyChanged()
            case .cancelled:
                self.stateLock.lock()
                self._isRunning = false
                self._boundPort = 0
                self.stateLock.unlock()
                XtzConfig.notifyChanged()
            default:
                break
            }
        }

        listener.newConnectionHandler = { [weak self] connection in
            guard let self = self else {
                connection.cancel()
                return
            }
            let session = XtzWsSession(
                clientConnection: connection,
                secret: secret,
                queue: self.queue,
                onWsConnected: { [weak self] in
                    guard let self = self else { return }
                    self.stateLock.lock()
                    self._wsCount += 1
                    self.stateLock.unlock()
                },
                onClose: { [weak self] finished in
                    guard let self = self else { return }
                    let key = ObjectIdentifier(finished)
                    if self.sessions.removeValue(forKey: key) != nil {
                        self.stateLock.lock()
                        self._activeCount = max(0, self._activeCount - 1)
                        self.stateLock.unlock()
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

        listener.start(queue: self.queue)
    }

    private func stopLocked() {
        self.listener?.cancel()
        self.listener = nil
        let activeSessions = Array(self.sessions.values)
        self.sessions.removeAll()
        for session in activeSessions {
            session.cancel()
        }
        self.stateLock.lock()
        self._isRunning = false
        self._boundPort = 0
        self._activeCount = 0
        self.stateLock.unlock()
        XtzConfig.notifyChanged()
    }

    private func applyTelegramProxy(accountManager: AccountManager<TelegramAccountManagerTypes>, port: Int32, secret: Data) {
        var ddSecret = Data([0xDD])
        ddSecret.append(secret)
        let targetServer = ProxyServerSettings(host: "127.0.0.1", port: port, connection: .mtp(secret: ddSecret))

        let _ = updateProxySettingsInteractively(accountManager: accountManager, { current in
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

private let xtzProtoAbridged: UInt32 = 0xEFEFEFEF
private let xtzProtoIntermediate: UInt32 = 0xEEEEEEEE
private let xtzProtoPaddedIntermediate: UInt32 = 0xDDDDDDDD

private let xtzDcWsIps: [Int: String] = [
    2: "149.154.167.220",
    4: "149.154.167.220",
    203: "149.154.167.220"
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

private final class XtzAesCtrStream {
    private let key: Data
    private var iv: [UInt8]
    private var keystream = [UInt8](repeating: 0, count: 16)
    private var offset: Int = 16

    init?(key: Data, iv: Data) {
        guard key.count == 32, iv.count == 16 else {
            return nil
        }
        self.key = key
        self.iv = Array(iv)
    }

    private func addToCounter(_ blocks: UInt64) {
        var carry = blocks
        var i = 15
        while carry > 0 && i >= 0 {
            let sum = UInt64(self.iv[i]) + (carry & 0xFF)
            self.iv[i] = UInt8(sum & 0xFF)
            carry = (carry >> 8) + (sum >> 8)
            i -= 1
        }
    }

    func process(_ input: Data) -> Data {
        if input.isEmpty {
            return Data()
        }
        let inBytes = Array(input)
        var outBytes = [UInt8](repeating: 0, count: inBytes.count)
        var pos = 0
        let total = inBytes.count

        // Consume leftover bytes from the current 16-byte keystream block
        while pos < total && self.offset < 16 {
            outBytes[pos] = inBytes[pos] ^ self.keystream[self.offset]
            pos += 1
            self.offset += 1
        }

        // Process whole 16-byte blocks in one hardware-accelerated MTAesCtrDecrypt call
        let remaining = total - pos
        let fullBytes = (remaining / 16) * 16
        if fullBytes > 0 {
            let slice = Data(inBytes[pos ..< (pos + fullBytes)])
            if let transformed = MTAesCtrDecrypt(slice, self.key, Data(self.iv)), transformed.count == fullBytes {
                transformed.withUnsafeBytes { ptr in
                    if let base = ptr.baseAddress?.assumingMemoryBound(to: UInt8.self) {
                        for i in 0 ..< fullBytes {
                            outBytes[pos + i] = base[i]
                        }
                    }
                }
            }
            self.addToCounter(UInt64(fullBytes / 16))
            pos += fullBytes
        }

        // Process trailing < 16 bytes
        if pos < total {
            if let block = MTAesCtrDecrypt(Data(count: 16), self.key, Data(self.iv)), block.count == 16 {
                self.keystream = Array(block)
            } else {
                self.keystream = [UInt8](repeating: 0, count: 16)
            }
            self.addToCounter(1)
            self.offset = 0
            while pos < total {
                outBytes[pos] = inBytes[pos] ^ self.keystream[self.offset]
                pos += 1
                self.offset += 1
            }
        }

        return Data(outBytes)
    }
}

private final class XtzMsgSplitter {
    private let proto: UInt32
    private var cipherBuf: [UInt8] = []
    private var plainBuf: [UInt8] = []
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
        var offset = 0
        let total = min(self.cipherBuf.count, self.plainBuf.count)
        while offset < total {
            guard let pktLen = self.nextPacketLen(offset: offset, avail: total - offset) else {
                break
            }
            if pktLen <= 0 {
                result.append(Data(self.cipherBuf[offset ..< total]))
                offset = total
                self.disabled = true
                break
            }
            result.append(Data(self.cipherBuf[offset ..< (offset + pktLen)]))
            offset += pktLen
        }
        if offset > 0 {
            self.cipherBuf.removeFirst(min(offset, self.cipherBuf.count))
            self.plainBuf.removeFirst(min(offset, self.plainBuf.count))
        }
        return result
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
            if payloadLen <= 0 { return 0 }
            let packetLen = headerLen + payloadLen
            return avail >= packetLen ? packetLen : nil
        } else if self.proto == xtzProtoIntermediate || self.proto == xtzProtoPaddedIntermediate {
            if avail < 4 { return nil }
            let b0 = UInt32(self.plainBuf[offset])
            let b1 = UInt32(self.plainBuf[offset + 1])
            let b2 = UInt32(self.plainBuf[offset + 2])
            let b3 = UInt32(self.plainBuf[offset + 3])
            let payloadLen = Int((b0 | (b1 << 8) | (b2 << 16) | (b3 << 24)) & 0x7FFFFFFF)
            if payloadLen <= 0 || payloadLen > 16 * 1024 * 1024 { return 0 }
            let packetLen = 4 + payloadLen
            return avail >= packetLen ? packetLen : nil
        }
        return 0
    }
}

private struct XtzWsCandidate {
    let connectHost: String
    let domain: String
    let path: String
}

private final class XtzWsSession {
    private let clientConnection: NWConnection
    private let secret: Data
    private let queue: DispatchQueue
    private let onWsConnected: () -> Void
    private let onClose: (XtzWsSession) -> Void

    private var upstreamConnection: NWConnection?
    private var isClosed = false
    private var isWebSocketMode = false

    private var cltDec: XtzAesCtrStream?
    private var cltEnc: XtzAesCtrStream?
    private var tgEnc: XtzAesCtrStream?
    private var tgDec: XtzAesCtrStream?
    private var splitter: XtzMsgSplitter?
    private var relayInit = Data()

    private var wsReceiveBuffer: [UInt8] = []
    private var wsFragmentBuffer: [UInt8] = []
    private var wsHandshakeBuffer: [UInt8] = []
    private var wsCandidates: [XtzWsCandidate] = []
    private var fallbackIp: String?

    init(
        clientConnection: NWConnection,
        secret: Data,
        queue: DispatchQueue,
        onWsConnected: @escaping () -> Void,
        onClose: @escaping (XtzWsSession) -> Void
    ) {
        self.clientConnection = clientConnection
        self.secret = secret
        self.queue = queue
        self.onWsConnected = onWsConnected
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
        self.close()
    }

    private func close() {
        if self.isClosed {
            return
        }
        self.isClosed = true
        self.clientConnection.stateUpdateHandler = nil
        self.clientConnection.cancel()
        self.upstreamConnection?.stateUpdateHandler = nil
        self.upstreamConnection?.cancel()
        self.upstreamConnection = nil
        self.onClose(self)
    }

    private func readClientHandshake() {
        self.clientConnection.receive(minimumIncompleteLength: 64, maximumLength: 64) { [weak self] data, _, _, error in
            guard let self = self, !self.isClosed else { return }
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

        let tag = (UInt32(decrypted[56]) << 24)
            | (UInt32(decrypted[57]) << 16)
            | (UInt32(decrypted[58]) << 8)
            | UInt32(decrypted[59])
        guard tag == xtzProtoAbridged || tag == xtzProtoIntermediate || tag == xtzProtoPaddedIntermediate else {
            self.close()
            return
        }

        let dcRaw = UInt16(decrypted[60]) | (UInt16(decrypted[61]) << 8)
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

        let protoTag = decrypted.subdata(in: 56 ..< 60)
        let dcIdx = Int16(isMedia ? -dc : dc)
        guard let generatedInit = Self.generateRelayInit(protoTag: protoTag, dcIdx: dcIdx) else {
            self.close()
            return
        }
        self.relayInit = generatedInit

        // Build client and relay AES-256-CTR ciphers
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
        _ = cDec.process(zero64)
        _ = tEnc.process(zero64)

        self.cltDec = cDec
        self.cltEnc = cEnc
        self.tgEnc = tEnc
        self.tgDec = tDec
        self.splitter = XtzMsgSplitter(proto: tag)

        let mappedDc = (dc == 203) ? 2 : dc
        let path = isTest ? "/apiws_test" : "/apiws"
        var domains: [String] = []
        if isMedia {
            domains.append("kws\(mappedDc)-1.web.telegram.org")
        }
        domains.append("kws\(mappedDc).web.telegram.org")

        let pinnedIp = isTest ? nil : xtzDcWsIps[dc]
        var candidates: [XtzWsCandidate] = []
        for domain in domains {
            if let pinned = pinnedIp {
                candidates.append(XtzWsCandidate(connectHost: pinned, domain: domain, path: path))
            }
            candidates.append(XtzWsCandidate(connectHost: domain, domain: domain, path: path))
        }
        self.wsCandidates = candidates
        self.fallbackIp = isTest ? xtzDcTestIps[dc] : xtzDcFallbackIps[dc]

        self.tryNextCandidate()
    }

    private func tryNextCandidate() {
        guard !self.isClosed else { return }
        if !self.wsCandidates.isEmpty {
            let candidate = self.wsCandidates.removeFirst()
            self.connectWebSocket(candidate: candidate)
        } else if let ip = self.fallbackIp {
            self.fallbackIp = nil
            self.connectTcpFallback(ip: ip)
        } else {
            self.close()
        }
    }

    private func connectWebSocket(candidate: XtzWsCandidate) {
        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true
        tcpOptions.connectionTimeout = 8

        let tlsOptions = NWProtocolTLS.Options()
        sec_protocol_options_set_tls_server_name(tlsOptions.securityProtocolOptions, candidate.domain)

        let params = NWParameters(tls: tlsOptions, tcp: tcpOptions)
        let conn = NWConnection(host: NWEndpoint.Host(candidate.connectHost), port: 443, using: params)
        self.upstreamConnection = conn
        self.wsHandshakeBuffer = []

        conn.stateUpdateHandler = { [weak self, weak conn] state in
            guard let self = self, let conn = conn, !self.isClosed else { return }
            switch state {
            case .ready:
                self.sendWsUpgrade(connection: conn, candidate: candidate)
            case .failed, .cancelled:
                if self.upstreamConnection === conn && !self.isWebSocketMode {
                    self.upstreamConnection = nil
                    self.tryNextCandidate()
                } else {
                    self.close()
                }
            default:
                break
            }
        }
        conn.start(queue: self.queue)
    }

    private func sendWsUpgrade(connection: NWConnection, candidate: XtzWsCandidate) {
        var keyBytes = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, keyBytes.count, &keyBytes)
        let wsKey = Data(keyBytes).base64EncodedString()

        let request = "GET \(candidate.path) HTTP/1.1\r\n"
            + "Host: \(candidate.domain)\r\n"
            + "Upgrade: websocket\r\n"
            + "Connection: Upgrade\r\n"
            + "Sec-WebSocket-Key: \(wsKey)\r\n"
            + "Sec-WebSocket-Version: 13\r\n"
            + "Sec-WebSocket-Protocol: binary\r\n\r\n"

        guard let requestData = request.data(using: .utf8) else {
            connection.cancel()
            self.tryNextCandidate()
            return
        }

        connection.send(content: requestData, completion: .contentProcessed({ [weak self, weak connection] error in
            guard let self = self, let connection = connection, !self.isClosed else { return }
            if error != nil {
                connection.cancel()
                self.tryNextCandidate()
                return
            }
            self.readWsUpgradeResponse(connection: connection)
        }))
    }

    private func readWsUpgradeResponse(connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self, weak connection] data, _, isComplete, error in
            guard let self = self, let connection = connection, !self.isClosed else { return }
            if error != nil || (isComplete && (data == nil || data?.isEmpty == true)) {
                connection.cancel()
                self.tryNextCandidate()
                return
            }
            if let chunk = data {
                self.wsHandshakeBuffer.append(contentsOf: chunk)
            }
            let handshakeData = Data(self.wsHandshakeBuffer)
            let delimiter = Data([0x0D, 0x0A, 0x0D, 0x0A])
            if let range = handshakeData.range(of: delimiter) {
                let headerData = handshakeData.subdata(in: 0 ..< range.lowerBound)
                let leftover = Array(self.wsHandshakeBuffer[range.upperBound ..< self.wsHandshakeBuffer.count])
                let headerText = String(data: headerData, encoding: .utf8) ?? ""
                let firstLine = headerText.components(separatedBy: "\r\n").first ?? ""
                if firstLine.contains(" 101") {
                    self.isWebSocketMode = true
                    self.onWsConnected()
                    self.wsReceiveBuffer = leftover
                    let initFrame = Self.buildWsFrame(opcode: 0x2, payload: self.relayInit)
                    connection.send(content: initFrame, completion: .contentProcessed({ [weak self, weak connection] sendErr in
                        guard let self = self, let connection = connection, !self.isClosed else { return }
                        if sendErr != nil {
                            self.close()
                            return
                        }
                        self.processWsBuffer(connection: connection)
                        self.pumpUpstreamWs(connection: connection)
                        self.pumpClientToWs(connection: connection)
                    }))
                } else {
                    connection.cancel()
                    self.tryNextCandidate()
                }
            } else if self.wsHandshakeBuffer.count > 16384 {
                connection.cancel()
                self.tryNextCandidate()
            } else {
                self.readWsUpgradeResponse(connection: connection)
            }
        }
    }

    private func pumpClientToWs(connection: NWConnection) {
        self.clientConnection.receive(minimumIncompleteLength: 1, maximumLength: 32768) { [weak self, weak connection] data, _, isComplete, error in
            guard let self = self, let connection = connection, !self.isClosed else { return }
            if let chunk = data, !chunk.isEmpty,
               let cDec = self.cltDec, let tEnc = self.tgEnc, let splitter = self.splitter {
                let plain = cDec.process(chunk)
                let tgCipher = tEnc.process(plain)
                let packets = splitter.split(cipher: tgCipher, plain: plain)
                if !packets.isEmpty {
                    var combined = Data()
                    for pkt in packets {
                        combined.append(Self.buildWsFrame(opcode: 0x2, payload: pkt))
                    }
                    connection.send(content: combined, completion: .contentProcessed({ [weak self] sendErr in
                        guard let self = self else { return }
                        if sendErr != nil {
                            self.close()
                        }
                    }))
                }
            }
            if error != nil || isComplete {
                self.close()
                return
            }
            self.pumpClientToWs(connection: connection)
        }
    }

    private func pumpUpstreamWs(connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self, weak connection] data, _, isComplete, error in
            guard let self = self, let connection = connection, !self.isClosed else { return }
            if let chunk = data, !chunk.isEmpty {
                self.wsReceiveBuffer.append(contentsOf: chunk)
                self.processWsBuffer(connection: connection)
            }
            if error != nil || isComplete {
                self.close()
                return
            }
            self.pumpUpstreamWs(connection: connection)
        }
    }

    private func processWsBuffer(connection: NWConnection) {
        while !self.isClosed {
            let count = self.wsReceiveBuffer.count
            if count < 2 {
                return
            }
            let b0 = self.wsReceiveBuffer[0]
            let b1 = self.wsReceiveBuffer[1]
            let fin = (b0 & 0x80) != 0
            let opcode = b0 & 0x0F
            let masked = (b1 & 0x80) != 0
            var payloadLen = Int(b1 & 0x7F)
            var headerLen = 2

            if payloadLen == 126 {
                if count < 4 { return }
                payloadLen = (Int(self.wsReceiveBuffer[2]) << 8) | Int(self.wsReceiveBuffer[3])
                headerLen = 4
            } else if payloadLen == 127 {
                if count < 10 { return }
                var v: UInt64 = 0
                for i in 0 ..< 8 {
                    v = (v << 8) | UInt64(self.wsReceiveBuffer[2 + i])
                }
                if v > 16 * 1024 * 1024 {
                    self.close()
                    return
                }
                payloadLen = Int(v)
                headerLen = 10
            }

            let maskOffset = headerLen
            if masked {
                headerLen += 4
            }
            let totalLen = headerLen + payloadLen
            if count < totalLen {
                return
            }

            var payloadBytes = Array(self.wsReceiveBuffer[headerLen ..< totalLen])
            if masked {
                let mask = Array(self.wsReceiveBuffer[maskOffset ..< (maskOffset + 4)])
                for i in 0 ..< payloadLen {
                    payloadBytes[i] ^= mask[i & 3]
                }
            }
            self.wsReceiveBuffer.removeFirst(totalLen)

            if opcode == 0x8 {
                self.close()
                return
            } else if opcode == 0x9 {
                let pong = Self.buildWsFrame(opcode: 0xA, payload: Data(payloadBytes))
                connection.send(content: pong, completion: .contentProcessed({ _ in }))
            } else if opcode == 0xA {
                continue
            } else if opcode == 0x0 || opcode == 0x1 || opcode == 0x2 {
                let messageBytes: [UInt8]
                if fin && self.wsFragmentBuffer.isEmpty {
                    messageBytes = payloadBytes
                } else {
                    self.wsFragmentBuffer.append(contentsOf: payloadBytes)
                    if self.wsFragmentBuffer.count > 16 * 1024 * 1024 {
                        self.close()
                        return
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
                        self.clientConnection.send(content: enc, completion: .contentProcessed({ [weak self] sendErr in
                            if sendErr != nil {
                                self?.close()
                            }
                        }))
                    }
                }
            }
        }
    }

    private func connectTcpFallback(ip: String) {
        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true
        tcpOptions.connectionTimeout = 8
        let params = NWParameters(tls: nil, tcp: tcpOptions)
        let conn = NWConnection(host: NWEndpoint.Host(ip), port: 443, using: params)
        self.upstreamConnection = conn

        conn.stateUpdateHandler = { [weak self, weak conn] state in
            guard let self = self, let conn = conn, !self.isClosed else { return }
            switch state {
            case .ready:
                conn.send(content: self.relayInit, completion: .contentProcessed({ [weak self, weak conn] err in
                    guard let self = self, let conn = conn, !self.isClosed else { return }
                    if err != nil {
                        self.close()
                        return
                    }
                    self.pumpClientToTcp(connection: conn)
                    self.pumpTcpToClient(connection: conn)
                }))
            case .failed, .cancelled:
                self.close()
            default:
                break
            }
        }
        conn.start(queue: self.queue)
    }

    private func pumpClientToTcp(connection: NWConnection) {
        self.clientConnection.receive(minimumIncompleteLength: 1, maximumLength: 32768) { [weak self, weak connection] data, _, isComplete, error in
            guard let self = self, let connection = connection, !self.isClosed else { return }
            if let chunk = data, !chunk.isEmpty, let cDec = self.cltDec, let tEnc = self.tgEnc {
                let plain = cDec.process(chunk)
                let enc = tEnc.process(plain)
                if !enc.isEmpty {
                    connection.send(content: enc, completion: .contentProcessed({ [weak self] err in
                        if err != nil { self?.close() }
                    }))
                }
            }
            if error != nil || isComplete {
                self.close()
                return
            }
            self.pumpClientToTcp(connection: connection)
        }
    }

    private func pumpTcpToClient(connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 32768) { [weak self, weak connection] data, _, isComplete, error in
            guard let self = self, let connection = connection, !self.isClosed else { return }
            if let chunk = data, !chunk.isEmpty, let tDec = self.tgDec, let cEnc = self.cltEnc {
                let plain = tDec.process(chunk)
                let enc = cEnc.process(plain)
                if !enc.isEmpty {
                    self.clientConnection.send(content: enc, completion: .contentProcessed({ [weak self] err in
                        if err != nil { self?.close() }
                    }))
                }
            }
            if error != nil || isComplete {
                self.close()
                return
            }
            self.pumpTcpToClient(connection: connection)
        }
    }

    private static func generateRelayInit(protoTag: Data, dcIdx: Int16) -> Data? {
        var rnd = [UInt8](repeating: 0, count: 64)
        while true {
            _ = SecRandomCopyBytes(kSecRandomDefault, rnd.count, &rnd)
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

        var pad = [UInt8](repeating: 0, count: 2)
        _ = SecRandomCopyBytes(kSecRandomDefault, 2, &pad)
        let dcUnsigned = UInt16(bitPattern: dcIdx)
        var tailPlain = [UInt8](repeating: 0, count: 8)
        for i in 0 ..< 4 {
            tailPlain[i] = protoTag[i]
        }
        tailPlain[4] = UInt8(dcUnsigned & 0xFF)
        tailPlain[5] = UInt8((dcUnsigned >> 8) & 0xFF)
        tailPlain[6] = pad[0]
        tailPlain[7] = pad[1]

        for i in 0 ..< 8 {
            let keystream = encryptedFull[56 + i] ^ rnd[56 + i]
            rnd[56 + i] = tailPlain[i] ^ keystream
        }
        return Data(rnd)
    }

    private static func buildWsFrame(opcode: UInt8, payload: Data) -> Data {
        var mask = [UInt8](repeating: 0, count: 4)
        _ = SecRandomCopyBytes(kSecRandomDefault, 4, &mask)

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
