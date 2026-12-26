//
//  Connection.swift
//  iPhoneUse
//
//  Brings up everything the agent needs, in order: loopback VPN -> CoreDevice
//  tunnel -> developer disk image. The VPN ships in TunnelProvider/, or is the
//  LocalDevVPN app (see VPNMode).
//

import Foundation
import Network
import NetworkExtension
import UIKit

@MainActor
final class Connection: ObservableObject {
    static let shared = Connection()

    enum Step: Equatable {
        case idle
        case working(String)
        case ready
        case failed(String)
    }

    @Published private(set) var step: Step = .idle
    /// The last attempt failed because iOS refuses new connections to the VPN peer while
    /// cellular data is on and no Wi-Fi network is joined (LocalDevVPN issue #31).
    @Published private(set) var blockedByCellular = false
    /// CellularShortcut worked last time: automatic reconnects may run it too, not only a tap on Connect.
    private var usesCellularShortcut: Bool {
        get { UserDefaults.standard.bool(forKey: "usesCellularShortcut") }
        set { UserDefaults.standard.set(newValue, forKey: "usesCellularShortcut") }
    }
    private var connecting: Task<Void, Never>?

    var isReady: Bool { step == .ready }
    var hasPairingFile: Bool { FileManager.default.fileExists(atPath: PairingFileStore.prepareURL().path) }

    /// Connects if needed; concurrent callers share one attempt. `userInitiated` (a tap on
    /// Connect) tries CellularShortcut on cellular data even if it never worked before.
    func connect(force: Bool = false, userInitiated: Bool = false) async {
        if isReady && !force { return }
        if let connecting { return await connecting.value }
        let task = Task { await run(userInitiated: userInitiated) }
        connecting = task
        await task.value
        connecting = nil
    }

    /// Quietly verifies the tunnel is still alive after returning from background,
    /// without flashing the connecting UI unless it actually dropped.
    func ensureAlive() async {
        guard isReady else {
            await connect(force: true)
            return
        }
        if connecting != nil { return }
        let alive = await Task.detached(priority: .userInitiated) {
            let device = DeviceSession.shared
            return device.adapterHandle != nil && (try? device.isDeveloperDiskImageMounted()) == true
        }.value
        if !alive {
            await connect(force: true)
        }
    }

    private func run(userInitiated: Bool) async {
        guard hasPairingFile else {
            step = .failed("Import a pairing file in Settings.")
            return
        }
        blockedByCellular = false
        do {
            var notice = ""
            if VPNMode.current == .wireGuard {
                step = .working("Starting local relay…")
                _ = try WireGuardTunnel.shared.start()
            }
            if VPNMode.current == .builtIn {
                step = .working("Starting VPN…")
                do {
                    try await LoopbackVPN.start()
                } catch let error as NSError where error.domain == NEVPNErrorDomain {
                    // No Network Extension entitlement (BUILTIN_VPN=NO build) or the VPN prompt was refused.
                    VPNMode.current = .wireGuard
                    notice = "Built-in VPN unavailable (\(error.localizedDescription)), switched to WireGuard.\n"
                }
            }

            step = .working("Connecting to this iPhone…")
            Self.debugLog("connect: begin (wireGuard relay: \(VPNMode.current == .wireGuard ? WireGuardTunnel.shared.diagnostics : "n/a"))")
            // Keep a tunnel that still answers: on cellular only, iOS refuses new
            // connections to the VPN peer but leaves established ones alone.
            let alive = await Task.detached(priority: .userInitiated) {
                let device = DeviceSession.shared
                return device.adapterHandle != nil && (try? device.isDeveloperDiskImageMounted()) != nil
            }.value
            if !alive {
                let cellularOnly = await CellularShortcut.isCellularOnly()
                // WireGuard's On-Demand tunnel works on cellular; the LocalDevVPN era
                // workaround of turning cellular data off would only break it.
                let needsCellularWorkaround = cellularOnly && VPNMode.current != .wireGuard
                if needsCellularWorkaround {
                    var turnedOff = false
                    if usesCellularShortcut || userInitiated {
                        step = .working("Turning cellular data off…")
                        turnedOff = await CellularShortcut.turnOff()
                        usesCellularShortcut = turnedOff
                    }
                    guard turnedOff else {
                        step = .failed("On cellular data: turn it off to connect, or join Wi-Fi.")
                        blockedByCellular = true
                        return
                    }
                    step = .working("Connecting to this iPhone…")
                }
                defer { if needsCellularWorkaround { CellularShortcut.turnOn() } }
                var tunnelError: Error?
                let attempts = VPNMode.current == .wireGuard ? 4 : 1
                for attempt in 1...attempts {
                    do {
                        if attempt > 1 {
                            step = .working("Connecting to this iPhone (retry \(attempt)/\(attempts))…")
                        }
                        try await Task.detached(priority: .userInitiated) { try DeviceSession.shared.startTunnel() }.value
                        tunnelError = nil
                        Self.debugLog("connect: startTunnel attempt \(attempt) ok")
                        break
                    } catch {
                        tunnelError = error
                        Self.debugLog("connect: startTunnel attempt \(attempt) failed: \(error.localizedDescription)")
                        if attempt < attempts, VPNMode.current == .wireGuard {
                            // The App Store WireGuard tunnel only handshakes when it sees
                            // traffic and retries every ~5 s; the first SYN can be dropped
                            // while the loopback relay is coming up. Give it another try.
                            try? await Task.sleep(for: .seconds(Double(attempt)))
                        }
                    }
                }
                if let tunnelError {
                    let error = tunnelError as NSError
                    if VPNMode.current == .wireGuard && error.code != -9 {
                        throw NSError(domain: "iPhoneUse", code: -21, userInfo: [
                            NSLocalizedDescriptionKey: notice + "Can't reach this iPhone over WireGuard. Install WireGuard (free, App Store), import the profile from Phone Connection, turn the \"iPhone Use\" tunnel on, then Reconnect.",
                        ])
                    } else if VPNMode.current == .localDevVPN && error.code != -9 {
                        throw NSError(domain: "iPhoneUse", code: -21, userInfo: [
                            NSLocalizedDescriptionKey: notice + "Can't reach this iPhone. LocalDevVPN has been removed from the App Store; switch Phone Connection to WireGuard, then Reconnect.",
                        ])
                    } else {
                        throw tunnelError
                    }
                }
            }

            if !DeveloperDiskImageService.filesAreReady {
                step = .working("Downloading developer disk image…")
                Self.debugLog("ddi: downloading missing files")
                try await DeveloperDiskImageService.shared.downloadMissingFiles()
                Self.debugLog("ddi: download complete")
            }
            step = .working("Mounting developer disk image…")
            try await Task.detached(priority: .userInitiated) { try Self.mountDDIIfNeeded() }.value

            step = .ready
            Self.debugLog("connect: ready")
        } catch {
            let nsError = error as NSError
            let message: String
            if nsError.code == -9 && VPNMode.current == .wireGuard {
                message = "Can't reach this iPhone. Make sure WireGuard's tunnel is on, then Reconnect. If it is on, the pairing file may be invalid or expired."
            } else if nsError.code == -9 {
                message = "The pairing file is invalid or expired. Import a new one in Settings."
            } else {
                message = "\(error.localizedDescription)\nTarget: \(RemotePairingPortResolver.lastAttemptDescription)"
            }
            appLog.error("Connection failed: \(message, privacy: .public)")
            step = .failed(message)
        }
    }

    /// Called when an agent task hits a broken CoreDevice channel. Drops the stale
    /// tunnel, reconnects, and lets the caller retry once.
    func recoverAfterTunnelLoss() async {
        Self.debugLog("connect: tunnel lost; resetting and reconnecting")
        DeviceSession.shared.resetTunnel()
        step = .idle
        await connect(force: true)
        if isReady {
            DeviceSession.shared.startHeartbeat()
            Self.debugLog("connect: recovered")
        }
    }

    nonisolated private static let connectionLogLock = NSLock()

    nonisolated static func debugLog(_ message: String) {
        let stamp = ISO8601DateFormatter().string(from: Date())
        let line = "\(stamp) \(message)\n"
        connectionLogLock.lock()
        defer { connectionLogLock.unlock() }
        let url = URL.documentsDirectory.appending(path: "connection.log")
        guard let data = line.data(using: .utf8) else { return }
        if let handle = try? FileHandle(forWritingTo: url) {
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
            try? handle.close()
        } else {
            try? data.write(to: url, options: .atomic)
        }
        appLog.notice("\(message, privacy: .public)")
    }

    nonisolated private static func mountDDIIfNeeded() throws {
        let device = DeviceSession.shared
        debugLog("ddi: checking mounted state")
        if try device.isDeveloperDiskImageMounted() {
            debugLog("ddi: already mounted")
            return
        }
        let directory = DeveloperDiskImageService.directoryURL
        debugLog("ddi: installing \(DeveloperDiskImageService.usesCryptexDDI ? "cryptex" : "personalized")")
        if DeveloperDiskImageService.usesCryptexDDI {
            try device.installCryptexDDI(from: directory.path)
        } else {
            try device.mountPersonalDDI(
                withImagePath: directory.appendingPathComponent("Image.dmg").path,
                trustcachePath: directory.appendingPathComponent("Image.dmg.trustcache").path,
                manifestPath: directory.appendingPathComponent("BuildManifest.plist").path
            )
        }
        debugLog("ddi: install call returned; refreshing RSD handshake")
        // The RSD handshake opened before the DDI was installed does not know the
        // developer services (screenshots/HID); re-open it after mounting, otherwise
        // the first task after a reboot fails with ServiceNotFound.
        try device.startTunnel()
        debugLog("ddi: tunnel refreshed")
    }
}

/// What routes 10.7.0.1 back to this phone: our TunnelProvider/, the App Store
/// WireGuard app talking to a relay in this app (free Apple ID builds), or the
/// removed LocalDevVPN app (kept only for phones that already have it).
enum VPNMode: String, CaseIterable {
    case wireGuard, builtIn, localDevVPN

    static let key = "vpnMode"
    static let localDevVPNURL = URL(string: "https://apps.apple.com/app/localdevvpn/id6755608044")!

    static var current: VPNMode {
        get { UserDefaults.standard.string(forKey: key).flatMap(VPNMode.init) ?? .wireGuard }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: key) }
    }
}

/// Configures and starts the packet tunnel in TunnelProvider/. The first start
/// shows iOS's one-time "Add VPN Configuration" prompt.
enum LoopbackVPN {
    private static let providerID = "blog.eliot.iphoneuse.TunnelProvider"

    static func start() async throws {
        let manager = try await loadManager()
        let connection = manager.connection
        if connection.status == .connected { return }
        try connection.startVPNTunnel()
        for _ in 0..<50 {
            if connection.status == .connected { return }
            try await Task.sleep(for: .milliseconds(200))
        }
        throw NSError(domain: "iPhoneUse", code: -20, userInfo: [
            NSLocalizedDescriptionKey: "The loopback VPN did not connect (status \(connection.status.rawValue)). Is Wi-Fi on? If it keeps failing, restart the iPhone: iOS's VPN service can get stuck.",
        ])
    }

    private static func loadManager() async throws -> NETunnelProviderManager {
        let managers = try await NETunnelProviderManager.loadAllFromPreferences()
        let manager = managers.first {
            ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == providerID
        } ?? NETunnelProviderManager()
        if manager.protocolConfiguration == nil || !manager.isEnabled {
            let proto = NETunnelProviderProtocol()
            proto.providerBundleIdentifier = providerID
            proto.serverAddress = "This iPhone"
            manager.protocolConfiguration = proto
            manager.localizedDescription = "iphone-use-app"
            manager.isEnabled = true
            try await manager.saveToPreferences()
            try await manager.loadFromPreferences()
        }
        return manager
    }
}

/// Runs the "[iPhone Use] Toggle Cellular" shortcut: "If Shortcut Input has any value, Set Cellular Data
/// On, Otherwise Off" (iOS only offers "has any value" there), the way SideStore's Cellular Refresh does. Shortcuts' x-callback-url
/// opens iphoneuse://shortcut/done (or /failed) when it ends, which brings the app back.
@MainActor
enum CellularShortcut {
    static let name = "[iPhone Use] Toggle Cellular"
    static let installURL = URL(string: "https://www.icloud.com/shortcuts/3b7bbc4cd1f243968423cfb0e40ed5b6")!

    private static var callback: (id: UUID, continuation: CheckedContinuation<Bool, Never>)?

    /// True when traffic goes over cellular data with no Wi-Fi network joined.
    nonisolated static func isCellularOnly() async -> Bool {
        let path = await currentPath()
        appLog.notice("Cellular check: \(String(describing: path), privacy: .public)")
        return path.status == .satisfied && path.usesInterfaceType(.cellular) && !path.usesInterfaceType(.wifi)
    }

    /// Runs the shortcut with "off", then waits up to 5 s for cellular data to go away.
    static func turnOff() async -> Bool {
        guard await run(input: nil) else { return false }
        for _ in 0..<10 {
            if !(await isCellularOnly()) {
                try? await Task.sleep(for: .seconds(1)) // ponytail: fixed settle time, as SideStore does
                return true
            }
            try? await Task.sleep(for: .milliseconds(500))
        }
        return false
    }

    static func turnOn() { Task { await run(input: "on") } }

    /// Handles Shortcuts' callback URL; false for any other link.
    static func handle(_ url: URL) -> Bool {
        guard url.scheme == "iphoneuse", url.host() == "shortcut" else { return false }
        appLog.notice("Shortcut callback: \(url.absoluteString, privacy: .public)")
        finish(url.path() == "/done")
        return true
    }

    /// True once Shortcuts reports the run succeeded; false on error, cancel, or no callback in 30 s.
    private static func run(input: String?) async -> Bool {
        finish(false) // an earlier run that never called back
        var components = URLComponents(string: "shortcuts://x-callback-url/run-shortcut")!
        components.queryItems = [URLQueryItem(name: "name", value: name)]
        if let input {
            components.queryItems! += [URLQueryItem(name: "input", value: "text"), URLQueryItem(name: "text", value: input)]
        }
        components.queryItems! += [
            URLQueryItem(name: "x-success", value: "iphoneuse://shortcut/done"),
            URLQueryItem(name: "x-error", value: "iphoneuse://shortcut/failed"),
            URLQueryItem(name: "x-cancel", value: "iphoneuse://shortcut/failed"),
        ]
        let url = components.url!
        let id = UUID()
        appLog.notice("Running shortcut: \(url.absoluteString, privacy: .public)")
        return await withCheckedContinuation { continuation in
            callback = (id, continuation)
            UIApplication.shared.open(url) { opened in
                if !opened { finish(false, id: id) }
            }
            Task {
                try? await Task.sleep(for: .seconds(30))
                finish(false, id: id)
            }
        }
    }

    /// Resumes the pending run; with `id`, only if it is still that run.
    private static func finish(_ succeeded: Bool, id: UUID? = nil) {
        guard let pending = callback, id == nil || id == pending.id else { return }
        callback = nil
        pending.continuation.resume(returning: succeeded)
    }

    nonisolated private static func currentPath() async -> Network.NWPath {
        await withCheckedContinuation { continuation in
            let monitor = NWPathMonitor()
            monitor.pathUpdateHandler = { path in
                monitor.pathUpdateHandler = nil
                monitor.cancel()
                continuation.resume(returning: path)
            }
            monitor.start(queue: .global(qos: .userInitiated))
        }
    }
}
