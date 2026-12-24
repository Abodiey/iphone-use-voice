//
//  WireGuardTunnel.swift
//  iPhoneUse
//
//  Free-Apple-ID replacement for the embedded loopback VPN. Free accounts cannot
//  sign the Network Extensions entitlement, so the App Store WireGuard app
//  carries a tunnel whose only peer is a relay in this process. The relay
//  reflects IPv4 TCP/UDP packets between 10.7.1.1 and 10.7.0.1, which is the
//  same route the embedded TunnelProvider creates.
//
//  Relay algorithm from skydive-ios PR #19 (Apache-2.0, cheikhbayeba7), itself
//  based on SideStore's em_proxy idea. Adapted to this app's fixed addresses.
//

import CryptoKit
import Darwin
import Foundation
import Security

// MARK: - WireGuard key material

struct WireGuardKeys: Sendable {
    let relay: Curve25519.KeyAgreement.PrivateKey
    let client: Curve25519.KeyAgreement.PrivateKey

    init() {
        relay = .init()
        client = .init()
    }

    init(rawRepresentation data: Data) throws {
        relay = try .init(rawRepresentation: data.prefix(32))
        client = try .init(rawRepresentation: data.dropFirst(32))
    }

    var rawRepresentation: Data { relay.rawRepresentation + client.rawRepresentation }

    /// Profile to import into the WireGuard app. Routes only this iPhone's
    /// developer-service peer through the local relay.
    func clientConfiguration(port: UInt16 = WireGuardRelay.defaultPort) -> String {
        """
        [Interface]
        PrivateKey = \(client.rawRepresentation.base64EncodedString())
        Address = 10.7.1.1/32

        [Peer]
        PublicKey = \(relay.publicKey.rawRepresentation.base64EncodedString())
        AllowedIPs = 10.7.0.1/32
        Endpoint = 127.0.0.1:\(port)

        """
    }
}

// MARK: - Packet reflection

/// Reflects only TCP/UDP traffic addressed to the developer-service peer.
/// Source/destination exchange preserves IPv4 and TCP/UDP pseudoheader sums.
struct LocalPacketRoute: Sendable {
    private let source: [UInt8] = [10, 7, 1, 1]
    private let destination: [UInt8] = [10, 7, 0, 1]

    func reflect(_ packet: Data) -> Data? {
        var bytes = Array(packet)
        guard bytes.count >= 20, bytes[0] >> 4 == 4 else { return nil }
        let headerLength = Int(bytes[0] & 0x0f) * 4
        let totalLength = Int(bytes[2]) * 256 + Int(bytes[3])
        guard headerLength >= 20, headerLength <= bytes.count,
              totalLength == bytes.count, totalLength >= headerLength,
              bytes[9] == 6 || bytes[9] == 17,
              Array(bytes[12..<16]) == source,
              Array(bytes[16..<20]) == destination else { return nil }
        bytes.replaceSubrange(12..<16, with: destination)
        bytes.replaceSubrange(16..<20, with: source)
        return Data(bytes)
    }
}

// MARK: - WireGuard responder

/// Responder side of WireGuard for one known peer. Each packet is decrypted,
/// reflected with its addresses exchanged, and encrypted back to the sender.
/// Deliberately minimal: it never initiates, routes or reaches another host.
struct WireGuardResponder {
    private struct Session {
        let peerIndex: [UInt8]
        let receive: SymmetricKey
        let send: SymmetricKey
        let created: Date
        var counter: UInt64 = 0
        var window = ReplayWindow()
    }

    private static let label = Array("Noise_IKpsk2_25519_ChaChaPoly_BLAKE2s".utf8)
    private static let identifier = Array("WireGuard v1 zx2c4 Jason@zx2c4.com".utf8)
    private static let macLabel = Array("mac1----".utf8)
    private static let sessionLife: TimeInterval = 180

    private let key: Curve25519.KeyAgreement.PrivateKey
    private let publicKey: [UInt8]
    private let peer: [UInt8]
    private let route = LocalPacketRoute()
    private var lastTimestamp: [UInt8] = []
    private var sessions: [UInt32: Session] = [:]
    private(set) var lastHandshake: Date?

    init(privateKey: Curve25519.KeyAgreement.PrivateKey, peer: Curve25519.KeyAgreement.PublicKey) {
        key = privateKey
        publicKey = Array(privateKey.publicKey.rawRepresentation)
        self.peer = Array(peer.rawRepresentation)
    }

    /// Returns the reply datagram, or nil when the message is ignored.
    mutating func handle(_ message: [UInt8], now: Date = Date()) -> [UInt8]? {
        guard message.count >= 32, message[1...3].allSatisfy({ $0 == 0 }) else { return nil }
        switch message[0] {
        case 1: return try? respond(to: message, now: now)
        case 4: return try? relay(message, now: now)
        default: return nil
        }
    }

    private mutating func respond(to m: [UInt8], now: Date) throws -> [UInt8]? {
        guard m.count == 148,
              Blake2s.hash(Array(m[0..<116]), key: Blake2s.hash(Self.macLabel, publicKey), size: 16)
                == Array(m[116..<132]) else { return nil }
        let ephemeral = Array(m[8..<40]), sealedStatic = Array(m[40..<88]), sealedTime = Array(m[88..<116])
        var chain = Blake2s.hash(Self.label)
        var hash = Blake2s.hash(Blake2s.hash(chain, Self.identifier), publicKey)
        chain = Blake2s.kdf(chain, ephemeral, count: 1)[0]
        hash = Blake2s.hash(hash, ephemeral)
        var keys = Blake2s.kdf(chain, try Self.agree(key, ephemeral), count: 2)
        let identity = try Self.open(SymmetricKey(data: keys[1]), 0, sealedStatic, hash)
        guard identity == peer else { return nil }
        hash = Blake2s.hash(hash, sealedStatic)
        keys = Blake2s.kdf(keys[0], try Self.agree(key, peer), count: 2)
        let timestamp = try Self.open(SymmetricKey(data: keys[1]), 0, sealedTime, hash)
        // Strictly increasing TAI64N timestamps reject a replayed initiation.
        guard lastTimestamp.isEmpty || lastTimestamp.lexicographicallyPrecedes(timestamp) else { return nil }
        hash = Blake2s.hash(hash, sealedTime)
        chain = keys[0]

        let own = Curve25519.KeyAgreement.PrivateKey()
        let ownPublic = Array(own.publicKey.rawRepresentation)
        chain = Blake2s.kdf(chain, ownPublic, count: 1)[0]
        hash = Blake2s.hash(hash, ownPublic)
        chain = Blake2s.kdf(chain, try Self.agree(own, ephemeral), count: 1)[0]
        chain = Blake2s.kdf(chain, try Self.agree(own, peer), count: 1)[0]
        keys = Blake2s.kdf(chain, [UInt8](repeating: 0, count: 32), count: 3)
        hash = Blake2s.hash(hash, keys[1])
        let empty = try Self.seal(SymmetricKey(data: keys[2]), 0, [], hash)
        let transport = Blake2s.kdf(keys[0], [], count: 2)

        sessions = sessions.filter { now.timeIntervalSince($0.value.created) < Self.sessionLife }
        while sessions.count > 2, let oldest = sessions.min(by: { $0.value.created < $1.value.created }) {
            sessions[oldest.key] = nil
        }
        var index = UInt32.random(in: .min ... .max)
        while sessions[index] != nil { index = UInt32.random(in: .min ... .max) }
        let sender = Array(m[4..<8])
        lastTimestamp = timestamp
        lastHandshake = now
        sessions[index] = Session(peerIndex: sender, receive: SymmetricKey(data: transport[0]),
                                  send: SymmetricKey(data: transport[1]), created: now)
        var reply: [UInt8] = [2, 0, 0, 0] + Self.bytes(index) + sender + ownPublic + empty
        reply += Blake2s.hash(reply, key: Blake2s.hash(Self.macLabel, peer), size: 16)
        return reply + [UInt8](repeating: 0, count: 16)
    }

    private mutating func relay(_ m: [UInt8], now: Date) throws -> [UInt8]? {
        let index = UInt32(truncatingIfNeeded: Self.integer(m[4..<8])), counter = Self.integer(m[8..<16])
        guard var session = sessions[index],
              now.timeIntervalSince(session.created) < Self.sessionLife,
              session.window.allows(counter) else { return nil }
        let packet = try Self.open(session.receive, counter, Array(m[16...]), [])
        session.window.record(counter)
        defer { sessions[index] = session }
        guard packet.count >= 20 else { return nil } // Empty keepalive.
        let length = Int(packet[2]) << 8 | Int(packet[3])
        guard length <= packet.count, let reflected = route.reflect(Data(packet[0..<length])) else { return nil }
        let padded = Array(reflected) + [UInt8](repeating: 0, count: (16 - reflected.count % 16) % 16)
        let sealed = try Self.seal(session.send, session.counter, padded, [])
        let reply = [4, 0, 0, 0] + session.peerIndex + Self.bytes(session.counter) + sealed
        session.counter += 1
        return reply
    }

    private static func agree(_ key: Curve25519.KeyAgreement.PrivateKey, _ other: [UInt8]) throws -> [UInt8] {
        let secret = try key.sharedSecretFromKeyAgreement(with: .init(rawRepresentation: other))
        return secret.withUnsafeBytes { Array($0) }
    }

    private static func nonce(_ counter: UInt64) throws -> ChaChaPoly.Nonce {
        try ChaChaPoly.Nonce(data: [0, 0, 0, 0] + bytes(counter))
    }

    private static func open(_ key: SymmetricKey, _ counter: UInt64, _ data: [UInt8], _ aad: [UInt8]) throws -> [UInt8] {
        let box = try ChaChaPoly.SealedBox(nonce: nonce(counter), ciphertext: data.dropLast(16), tag: data.suffix(16))
        return Array(try ChaChaPoly.open(box, using: key, authenticating: aad))
    }

    private static func seal(_ key: SymmetricKey, _ counter: UInt64, _ data: [UInt8], _ aad: [UInt8]) throws -> [UInt8] {
        let box = try ChaChaPoly.seal(data, using: key, nonce: nonce(counter), authenticating: aad)
        return Array(box.ciphertext) + Array(box.tag)
    }

    private static func bytes<T: FixedWidthInteger>(_ value: T) -> [UInt8] {
        withUnsafeBytes(of: value.littleEndian) { Array($0) }
    }

    private static func integer(_ bytes: ArraySlice<UInt8>) -> UInt64 {
        bytes.reversed().reduce(0) { $0 << 8 | UInt64($1) }
    }
}

/// Replay window that tolerates reordering within the last 1024 counters.
struct ReplayWindow {
    private static let size: UInt64 = 1024
    private var next: UInt64 = 0
    private var slots = [UInt64](repeating: .max, count: Int(size))

    func allows(_ counter: UInt64) -> Bool {
        guard counter < .max - Self.size, counter >= next || next - counter <= Self.size else { return false }
        return slots[Int(counter % Self.size)] != counter
    }

    mutating func record(_ counter: UInt64) {
        slots[Int(counter % Self.size)] = counter
        next = max(next, counter + 1)
    }
}

// MARK: - Local relay

/// UDP relay bound to 127.0.0.1, so it is unreachable from the network.
/// All mutable state is confined to `queue`.
final class WireGuardRelay: @unchecked Sendable {
    static let defaultPort: UInt16 = 51820
    private let queue = DispatchQueue(label: "blog.eliot.iphoneuse.wireguard-relay", qos: .userInteractive)
    private let port: UInt16
    private var responder: WireGuardResponder
    private var source: DispatchSourceRead?
    private var restarting = false

    init(keys: WireGuardKeys, port: UInt16 = WireGuardRelay.defaultPort) {
        self.port = port
        responder = WireGuardResponder(privateKey: keys.relay, peer: keys.client.publicKey)
    }

    /// Opens or reopens the socket, which iOS can invalidate while the app is suspended.
    func restart() {
        queue.async {
            guard !self.restarting else { return }
            if let source = self.source {
                self.restarting = true
                self.source = nil
                source.cancel() // The cancel handler closes, then reopens.
            } else { self.open() }
        }
    }

    /// True once the UDP socket is bound and, after a restart, the old one is closed.
    func waitUntilReady(timeout: TimeInterval = 2.5) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if queue.sync(execute: { source != nil && !restarting }) { return true }
            usleep(20_000)
        }
        return queue.sync { source != nil }
    }

    func diagnostics() -> String {
        queue.sync {
            let peer = responder.lastHandshake.map { "\(Int(Date().timeIntervalSince($0)))s ago" } ?? "never"
            return "relay \(source == nil ? "closed" : "listening") on 127.0.0.1:\(port), handshake \(peer)"
        }
    }

    private func open() {
        let descriptor = socket(AF_INET, SOCK_DGRAM, 0)
        guard descriptor >= 0 else { return }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var buffer: Int32 = 1 << 20
        setsockopt(descriptor, SOL_SOCKET, SO_RCVBUF, &buffer, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(descriptor, SOL_SOCKET, SO_SNDBUF, &buffer, socklen_t(MemoryLayout<Int32>.size))
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, fcntl(descriptor, F_SETFL, O_NONBLOCK) == 0 else { close(descriptor); return }
        let source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
        source.setEventHandler { [weak self] in self?.drain(descriptor) }
        source.setCancelHandler { [weak self] in
            close(descriptor)
            guard let self, self.restarting else { return }
            self.restarting = false
            self.open()
        }
        self.source = source
        source.resume()
    }

    private func drain(_ descriptor: Int32) {
        guard source != nil else { return }
        var buffer = [UInt8](repeating: 0, count: 65536)
        while true {
            var sender = sockaddr_storage()
            var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let count = withUnsafeMutablePointer(to: &sender) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    recvfrom(descriptor, &buffer, buffer.count, 0, $0, &length)
                }
            }
            if count < 0 {
                if errno == EINTR || errno == ECONNREFUSED { continue }
                // The socket is dead. Stop here; `restart()` reopens it.
                if errno != EAGAIN { source?.cancel(); source = nil }
                return
            }
            guard let reply = responder.handle(Array(buffer[0..<count])) else { continue }
            _ = withUnsafePointer(to: &sender) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(descriptor, reply, reply.count, 0, $0, length)
                }
            }
        }
    }

    deinit { source?.cancel() }
}

// MARK: - App-facing controller

final class WireGuardTunnel {
    static let shared = WireGuardTunnel()
    static let configFileName = "iPhoneUse-WireGuard.conf"

    private var relay: WireGuardRelay?
    private var keys: WireGuardKeys?

    private init() {}

    /// Starts (or reopens) the local relay. Safe to call repeatedly.
    @discardableResult
    func start() throws -> String {
        if relay == nil {
            let keys = try Self.loadKeys()
            self.keys = keys
            relay = WireGuardRelay(keys: keys)
        }
        relay?.restart()
        _ = relay?.waitUntilReady()
        return relay?.diagnostics() ?? "relay starting"
    }

    func diagnostics() -> String {
        relay?.diagnostics() ?? "relay not started"
    }

    func configuration() throws -> String {
        try start()
        guard let keys else {
            throw NSError(domain: "iPhoneUse", code: -30,
                          userInfo: [NSLocalizedDescriptionKey: "Could not read the WireGuard keys from the Keychain."])
        }
        return keys.clientConfiguration()
    }

    /// Writes a profile for the WireGuard app and returns its URL. The file
    /// contains a private key; keep it out of shared folders.
    func writeConfiguration() throws -> URL {
        let text = try configuration()
        let directory = FileManager.default.temporaryDirectory
        let url = directory.appendingPathComponent(Self.configFileName)
        try? FileManager.default.removeItem(at: url)
        try Data(text.utf8).write(to: url, options: [.atomic, .completeFileProtection])
        return url
    }

    var diagnostics: String { relay?.diagnostics() ?? "relay not started" }

    private static func loadKeys() throws -> WireGuardKeys {
        let service = (Bundle.main.bundleIdentifier ?? "blog.eliot.iphoneuse") + ".wireguard"
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: "keys",
        ]
        var item: CFTypeRef?
        let found = SecItemCopyMatching(query.merging([kSecReturnData as String: true]) { $1 } as CFDictionary, &item)
        if found == errSecSuccess, let data = item as? Data {
            return try WireGuardKeys(rawRepresentation: data)
        }
        guard found == errSecItemNotFound else {
            throw NSError(domain: "iPhoneUse", code: -31,
                          userInfo: [NSLocalizedDescriptionKey: "Keychain is locked; unlock the iPhone and retry."])
        }
        let keys = WireGuardKeys()
        let added = SecItemAdd(query.merging([
            kSecValueData as String: keys.rawRepresentation,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]) { $1 } as CFDictionary, nil)
        guard added == errSecSuccess else {
            throw NSError(domain: "iPhoneUse", code: -32,
                          userInfo: [NSLocalizedDescriptionKey: "Could not save the WireGuard keys to the Keychain."])
        }
        return keys
    }
}

// MARK: - BLAKE2s (RFC 7693)

/// CryptoKit does not provide BLAKE2s; the WireGuard handshake needs it.
enum Blake2s {
    private static let iv: [UInt32] = [0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
                                       0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19]
    private static let sigma: [[Int]] = [
        [0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15], [14,10,4,8,9,15,13,6,1,12,0,2,11,7,5,3],
        [11,8,12,0,5,2,15,13,10,14,3,6,7,1,9,4], [7,9,3,1,13,12,11,14,2,6,5,10,4,0,15,8],
        [9,0,5,7,2,4,10,15,14,1,11,12,6,8,3,13], [2,12,6,10,0,11,8,3,4,13,7,5,15,14,1,9],
        [12,5,1,15,14,13,4,10,0,7,6,3,9,2,8,11], [13,11,7,14,12,1,3,9,5,0,15,4,8,6,2,10],
        [6,15,14,9,11,3,0,8,12,2,13,7,1,4,10,5], [10,2,8,4,7,6,1,5,15,11,9,14,3,12,13,0]]

    static func hash(_ parts: [UInt8]..., key: [UInt8] = [], size: Int = 32) -> [UInt8] {
        precondition(key.count <= 32 && (1...32).contains(size))
        var input = key.isEmpty ? [] : key + [UInt8](repeating: 0, count: 64 - key.count)
        for part in parts { input += part }
        var h = iv
        h[0] ^= 0x01010000 ^ UInt32(key.count) << 8 ^ UInt32(size)
        let blocks = max(1, (input.count + 63) / 64)
        for index in 0..<blocks {
            let start = index * 64, end = min(start + 64, input.count)
            var block = Array(input[start..<end])
            block += [UInt8](repeating: 0, count: 64 - block.count)
            compress(&h, block, UInt64(end), last: index == blocks - 1)
        }
        return Array(h.flatMap { word in (0..<4).map { UInt8(truncatingIfNeeded: word >> (8 * $0)) } }.prefix(size))
    }

    static func hmac(_ key: [UInt8], _ data: [UInt8]) -> [UInt8] {
        let padded = key + [UInt8](repeating: 0, count: 64 - key.count) // Keys are 32 bytes here.
        return hash(padded.map { $0 ^ 0x5c }, hash(padded.map { $0 ^ 0x36 }, data))
    }

    /// WireGuard's KDF: HKDF over HMAC-BLAKE2s.
    static func kdf(_ key: [UInt8], _ input: [UInt8], count: Int) -> [[UInt8]] {
        let secret = hmac(key, input)
        var output: [[UInt8]] = []
        for index in 1...count { output.append(hmac(secret, (output.last ?? []) + [UInt8(index)])) }
        return output
    }

    private static func compress(_ h: inout [UInt32], _ block: [UInt8], _ count: UInt64, last: Bool) {
        var m = [UInt32](repeating: 0, count: 16)
        for i in 0..<16 {
            var word: UInt32 = 0
            for j in 0..<4 {
                word |= UInt32(block[i * 4 + j]) << UInt32(8 * j)
            }
            m[i] = word
        }
        var v = h + iv
        v[12] ^= UInt32(truncatingIfNeeded: count)
        v[13] ^= UInt32(truncatingIfNeeded: count >> 32)
        if last { v[14] = ~v[14] }
        func rotate(_ x: UInt32, _ n: UInt32) -> UInt32 { x >> n | x << (32 - n) }
        func mix(_ a: Int, _ b: Int, _ c: Int, _ d: Int, _ x: UInt32, _ y: UInt32) {
            v[a] = v[a] &+ v[b] &+ x; v[d] = rotate(v[d] ^ v[a], 16)
            v[c] = v[c] &+ v[d]; v[b] = rotate(v[b] ^ v[c], 12)
            v[a] = v[a] &+ v[b] &+ y; v[d] = rotate(v[d] ^ v[a], 8)
            v[c] = v[c] &+ v[d]; v[b] = rotate(v[b] ^ v[c], 7)
        }
        for s in sigma {
            mix(0, 4, 8, 12, m[s[0]], m[s[1]]); mix(1, 5, 9, 13, m[s[2]], m[s[3]])
            mix(2, 6, 10, 14, m[s[4]], m[s[5]]); mix(3, 7, 11, 15, m[s[6]], m[s[7]])
            mix(0, 5, 10, 15, m[s[8]], m[s[9]]); mix(1, 6, 11, 12, m[s[10]], m[s[11]])
            mix(2, 7, 8, 13, m[s[12]], m[s[13]]); mix(3, 4, 9, 14, m[s[14]], m[s[15]])
        }
        for i in 0..<8 { h[i] ^= v[i] ^ v[i + 8] }
    }
}
