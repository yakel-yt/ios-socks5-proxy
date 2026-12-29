//
//  Socks5Server.swift
//  ProxyApp
//
//  A multi-threaded SOCKS5 proxy server (RFC 1928) built on Apple's Network
//  framework. Supports the CONNECT command (TCP) with IPv4, IPv6, and
//  domain-name address types. UDP ASSOCIATE is intentionally NOT implemented
//  in this version -- see README.md for why and what that means in practice
//  (short version: CONNECT alone is enough for normal web browsing, HTTP(S)
//  downloads, and most desktop software, because SOCKS5 CONNECT already lets
//  the proxy resolve domain names itself; only apps that specifically need a
//  raw UDP datagram relay -- e.g. HTTP/3 QUIC, some games, some VoIP -- are
//  affected). A client that requests UDP ASSOCIATE gets a clean
//  "command not supported" reply (0x07) instead of a hang.
//
//  No third-party dependencies. Pure Network.framework + Foundation.
//

import Foundation
import Network
import os.log

private let log = Logger(subsystem: "com.example.proxyapp", category: "socks5")

// MARK: - Public stats model

/// Thread-safe snapshot of server state, published to the UI on the main
/// queue. All mutation happens on `Socks5Server.queue`; reads from SwiftUI
/// happen on main -- we hop via DispatchQueue.main.async in the setters.
final class ProxyStats: ObservableObject {
    @Published var isRunning: Bool = false
    @Published var port: UInt16 = 1080
    @Published var activeConnections: Int = 0
    @Published var bytesUp: UInt64 = 0      // device -> internet
    @Published var bytesDown: UInt64 = 0    // internet -> device
    @Published var lastError: String? = nil
}

// MARK: - Server

final class Socks5Server {

    static let shared = Socks5Server()

    let stats = ProxyStats()

    /// Serializes all mutable state (listener, connection dictionary,
    /// counters). Network.framework callbacks arrive on arbitrary queues,
    /// so every access to shared state funnels through here.
    private let queue = DispatchQueue(label: "com.example.proxyapp.socks5.server")

    private var listener: NWListener?
    private var connections: [ObjectIdentifier: Socks5Connection] = [:]

    private init() {}

    func start(port: UInt16 = 1080) {
        queue.async { [weak self] in
            guard let self = self else { return }
            if self.listener != nil {
                log.info("start() called while already running; ignoring")
                return
            }

            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            // Loopback-only: we never want this reachable from the LAN/USB
            // network side directly -- only via the Windows tunnel, which
            // itself only exists because it forwards 127.0.0.1:1080 over
            // the USB muxer. Binding to loopback keeps the attack surface
            // to "whatever has access to this phone's local sandbox", i.e.
            // effectively nothing but the OS network stack itself.
            guard let nwPort = NWEndpoint.Port(rawValue: port) else {
                self.publishError("Invalid port \(port)")
                return
            }

            let listener: NWListener
            do {
                listener = try NWListener(using: params, on: nwPort)
            } catch {
                self.publishError("Failed to create listener: \(error.localizedDescription)")
                return
            }

            listener.newConnectionHandler = { [weak self] conn in
                self?.accept(conn)
            }

            listener.stateUpdateHandler = { [weak self] state in
                guard let self = self else { return }
                switch state {
                case .ready:
                    log.info("SOCKS5 listener ready on 127.0.0.1:\(port)")
                    DispatchQueue.main.async {
                        self.stats.isRunning = true
                        self.stats.port = port
                        self.stats.lastError = nil
                    }
                case .failed(let error):
                    log.error("Listener failed: \(String(describing: error))")
                    self.publishError("Listener failed: \(error.localizedDescription)")
                    self.stopInternal()
                case .cancelled:
                    DispatchQueue.main.async { self.stats.isRunning = false }
                default:
                    break
                }
            }

            self.listener = listener
            // Bind loopback explicitly where supported.
            listener.parameters.requiredLocalEndpoint = NWEndpoint.hostPort(
                host: .ipv4(.loopback), port: nwPort)
            listener.start(queue: self.queue)
        }
    }

    func stop() {
        queue.async { [weak self] in
            self?.stopInternal()
        }
    }

    private func stopInternal() {
        listener?.cancel()
        listener = nil
        for (_, conn) in connections { conn.close() }
        connections.removeAll()
        DispatchQueue.main.async {
            self.stats.isRunning = false
            self.stats.activeConnections = 0
        }
    }

    private func accept(_ raw: NWConnection) {
        let conn = Socks5Connection(
            raw: raw,
            onBytesUp: { [weak self] n in self?.addBytesUp(n) },
            onBytesDown: { [weak self] n in self?.addBytesDown(n) },
            onClose: { [weak self] id in self?.removeConnection(id) }
        )
        connections[ObjectIdentifier(conn)] = conn
        DispatchQueue.main.async { self.stats.activeConnections = self.connections.count }
        conn.start()
    }

    private func removeConnection(_ id: ObjectIdentifier) {
        queue.async { [weak self] in
            guard let self = self else { return }
            self.connections.removeValue(forKey: id)
            DispatchQueue.main.async { self.stats.activeConnections = self.connections.count }
        }
    }

    private func addBytesUp(_ n: Int) {
        guard n > 0 else { return }
        DispatchQueue.main.async { self.stats.bytesUp += UInt64(n) }
    }

    private func addBytesDown(_ n: Int) {
        guard n > 0 else { return }
        DispatchQueue.main.async { self.stats.bytesDown += UInt64(n) }
    }

    private func publishError(_ message: String) {
        log.error("\(message, privacy: .public)")
        DispatchQueue.main.async { self.stats.lastError = message }
    }
}

// MARK: - Per-client connection: SOCKS5 handshake + relay

/// Handles one client TCP stream end-to-end: greeting, auth, request,
/// connect-to-target, then bidirectional byte pumping until either side
/// closes or errors.
final class Socks5Connection {

    private let client: NWConnection
    private var target: NWConnection?
    private let queue: DispatchQueue
    private let onBytesUp: (Int) -> Void
    private let onBytesDown: (Int) -> Void
    private let onClose: (ObjectIdentifier) -> Void
    private var closed = false

    init(raw: NWConnection,
         onBytesUp: @escaping (Int) -> Void,
         onBytesDown: @escaping (Int) -> Void,
         onClose: @escaping (ObjectIdentifier) -> Void) {
        self.client = raw
        self.queue = DispatchQueue(label: "com.example.proxyapp.socks5.conn.\(UUID().uuidString)")
        self.onBytesUp = onBytesUp
        self.onBytesDown = onBytesDown
        self.onClose = onClose
    }

    func start() {
        client.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled:
                self?.close()
            default:
                break
            }
        }
        client.start(queue: queue)
        readGreeting()
    }

    func close() {
        queue.async { [weak self] in
            guard let self = self, !self.closed else { return }
            self.closed = true
            self.client.cancel()
            self.target?.cancel()
            self.onClose(ObjectIdentifier(self))
        }
    }

    // --- Step 1: client greeting: VER(1)=5, NMETHODS(1), METHODS(NMETHODS) ---

    private func readGreeting() {
        client.receive(minimumIncompleteLength: 2, maximumLength: 2) { [weak self] data, _, _, error in
            guard let self = self else { return }
            guard let data = data, data.count == 2, error == nil else { self.close(); return }
            let ver = data[data.startIndex]
            let nMethods = Int(data[data.startIndex + 1])
            guard ver == 0x05 else { self.close(); return }
            if nMethods == 0 {
                self.sendNoAcceptableMethod()
                return
            }
            self.client.receive(minimumIncompleteLength: nMethods, maximumLength: nMethods) { [weak self] methodsData, _, _, error in
                guard let self = self else { return }
                guard methodsData != nil, error == nil else { self.close(); return }
                // We only support "no authentication required" (0x00); a real
                // deployment on a shared network might want username/password
                // auth (0x02), but this proxy is loopback-only and reached
                // solely through the authenticated USB/usbmuxd pairing on the
                // Windows side, so NOAUTH is an acceptable trust boundary.
                self.sendMethodSelection(method: 0x00)
            }
        }
    }

    private func sendNoAcceptableMethod() {
        let reply = Data([0x05, 0xFF])
        client.send(content: reply, completion: .contentProcessed { [weak self] _ in self?.close() })
    }

    private func sendMethodSelection(method: UInt8) {
        let reply = Data([0x05, method])
        client.send(content: reply, completion: .contentProcessed { [weak self] error in
            guard error == nil else { self?.close(); return }
            self?.readRequest()
        })
    }

    // --- Step 2: client request: VER(1)=5 CMD(1) RSV(1)=0 ATYP(1) DST.ADDR DST.PORT(2) ---

    private func readRequest() {
        client.receive(minimumIncompleteLength: 4, maximumLength: 4) { [weak self] data, _, _, error in
            guard let self = self else { return }
            guard let data = data, data.count == 4, error == nil else { self.close(); return }
            let ver = data[data.startIndex]
            let cmd = data[data.startIndex + 1]
            // data[+2] is reserved
            let atyp = data[data.startIndex + 3]
            guard ver == 0x05 else { self.close(); return }

            guard cmd == 0x01 else {
                // BIND (0x02) and UDP ASSOCIATE (0x03) are not implemented.
                self.sendRequestReply(rep: 0x07, atyp: 0x01, addr: Data([0,0,0,0]), port: 0)
                self.close()
                return
            }

            switch atyp {
            case 0x01: // IPv4
                self.client.receive(minimumIncompleteLength: 6, maximumLength: 6) { [weak self] d, _, _, err in
                    guard let self = self, let d = d, d.count == 6, err == nil else { self?.close(); return }
                    let addrBytes = [UInt8](d.prefix(4))
                    let host = addrBytes.map(String.init).joined(separator: ".")
                    let port = UInt16(d[d.startIndex+4]) << 8 | UInt16(d[d.startIndex+5])
                    self.connectToTarget(host: host, port: port)
                }
            case 0x03: // domain name
                self.client.receive(minimumIncompleteLength: 1, maximumLength: 1) { [weak self] lenData, _, _, err in
                    guard let self = self, let lenData = lenData, lenData.count == 1, err == nil else { self?.close(); return }
                    let len = Int(lenData[lenData.startIndex])
                    self.client.receive(minimumIncompleteLength: len + 2, maximumLength: len + 2) { [weak self] d, _, _, err in
                        guard let self = self, let d = d, d.count == len + 2, err == nil else { self?.close(); return }
                        let nameBytes = d.prefix(len)
                        let host = String(decoding: nameBytes, as: UTF8.self)
                        let portOffset = d.startIndex + len
                        let port = UInt16(d[portOffset]) << 8 | UInt16(d[portOffset+1])
                        self.connectToTarget(host: host, port: port)
                    }
                }
            case 0x04: // IPv6
                self.client.receive(minimumIncompleteLength: 18, maximumLength: 18) { [weak self] d, _, _, err in
                    guard let self = self, let d = d, d.count == 18, err == nil else { self?.close(); return }
                    var groups: [String] = []
                    var i = d.startIndex
                    for _ in 0..<8 {
                        let hi = UInt16(d[i]); let lo = UInt16(d[i+1])
                        groups.append(String(format: "%x", (hi << 8) | lo))
                        i += 2
                    }
                    let host = groups.joined(separator: ":")
                    let port = UInt16(d[i]) << 8 | UInt16(d[i+1])
                    self.connectToTarget(host: host, port: port)
                }
            default:
                self.sendRequestReply(rep: 0x08, atyp: 0x01, addr: Data([0,0,0,0]), port: 0)
                self.close()
            }
        }
    }

    // --- Step 3: connect to the real destination ---

    private func connectToTarget(host: String, port: UInt16) {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            sendRequestReply(rep: 0x01, atyp: 0x01, addr: Data([0,0,0,0]), port: 0)
            close()
            return
        }
        let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(host), port: nwPort)
        let params = NWParameters.tcp
        params.prohibitExpensivePaths = false // cellular IS the point of this app
        let conn = NWConnection(to: endpoint, using: params)
        self.target = conn

        conn.stateUpdateHandler = { [weak self] state in
            guard let self = self else { return }
            switch state {
            case .ready:
                // Report success. We don't track our own bound address/port
                // precisely (Network.framework abstracts it away); SOCKS
                // clients universally ignore BND.ADDR/BND.PORT for CONNECT,
                // so we report 0.0.0.0:0, which is standard practice for
                // minimal SOCKS5 server implementations.
                self.sendRequestReply(rep: 0x00, atyp: 0x01, addr: Data([0,0,0,0]), port: 0, thenRelay: true)
            case .failed(let error):
                log.error("Target connect failed: \(String(describing: error))")
                let rep: UInt8 = Self.socks5ErrorCode(for: error)
                self.sendRequestReply(rep: rep, atyp: 0x01, addr: Data([0,0,0,0]), port: 0)
                self.close()
            case .cancelled:
                self.close()
            default:
                break
            }
        }
        conn.start(queue: queue)
    }

    private static func socks5ErrorCode(for error: NWError) -> UInt8 {
        // Best-effort mapping to RFC 1928 reply codes.
        switch error {
        case .posix(.ECONNREFUSED): return 0x05
        case .posix(.ENETUNREACH):  return 0x03
        case .posix(.EHOSTUNREACH): return 0x04
        case .posix(.ETIMEDOUT):    return 0x06
        default: return 0x01 // general SOCKS server failure
        }
    }

    private func sendRequestReply(rep: UInt8, atyp: UInt8, addr: Data, port: UInt16, thenRelay: Bool = false) {
        var reply = Data([0x05, rep, 0x00, atyp])
        reply.append(addr)
        reply.append(UInt8(port >> 8))
        reply.append(UInt8(port & 0xFF))
        client.send(content: reply, completion: .contentProcessed { [weak self] error in
            guard let self = self else { return }
            guard error == nil else { self.close(); return }
            if thenRelay { self.beginRelay() }
        })
    }

    // --- Step 4: bidirectional relay until EOF/error on either side ---

    private func beginRelay() {
        guard let target = target else { close(); return }
        pump(from: client, to: target, direction: .up)
        pump(from: target, to: client, direction: .down)
    }

    private enum Direction { case up, down }

    private func pump(from src: NWConnection, to dst: NWConnection, direction: Direction) {
        src.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            guard let self = self else { return }
            if let data = data, !data.isEmpty {
                switch direction {
                case .up: self.onBytesUp(data.count)
                case .down: self.onBytesDown(data.count)
                }
                dst.send(content: data, completion: .contentProcessed { [weak self] sendError in
                    guard let self = self else { return }
                    if sendError != nil { self.close(); return }
                    if isComplete {
                        self.close()
                    } else if error == nil {
                        self.pump(from: src, to: dst, direction: direction)
                    } else {
                        self.close()
                    }
                })
            } else if isComplete || error != nil {
                self.close()
            } else {
                self.pump(from: src, to: dst, direction: direction)
            }
        }
    }
}
