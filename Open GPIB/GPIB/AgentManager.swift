//
//  AgentManager.swift
//  Open GPIB
//
//  Registers the gpibd broker as a login-session agent.
//
//  gpibd is the only component that holds
//  com.apple.developer.driverkit.userclient-access, and therefore the only one
//  that can open the driver. This app talks to it exactly the way a Python
//  script does — registering it is the only special relationship they have.
//
//  Registration is a per-user launchd job, so no admin rights are involved.
//

import Foundation
import ServiceManagement
import os.log

@MainActor
final class AgentManager: ObservableObject {

    static let shared = AgentManager()

    /// Must match the plist embedded at Contents/Library/LaunchAgents/.
    private static let plistName = "app.saturno.darwin-gpib.gpibd.plist"

    @Published private(set) var status: SMAppService.Status = .notRegistered
    @Published private(set) var lastError: String?
    /// Set when a re-registration the user asked for failed. Kept apart from
    /// `lastError`, which also records launch-time failures that are not worth
    /// interrupting anyone for.
    @Published var reregisterError: String?

    private var isReregistering = false

    private let service = SMAppService.agent(plistName: AgentManager.plistName)
    private let log = Logger(subsystem: "app.saturno.darwin-gpib", category: "agent")

    private init() {
        status = service.status
    }

    /// Idempotent: registering an already-enabled agent is a no-op, so this is
    /// safe to call on every launch.
    func registerIfNeeded() {
        status = service.status
        // Logged before the early return: an "already enabled" exit is the
        // common case, and silence there is indistinguishable from the call
        // never happening.
        log.info("gpibd agent status: \(self.statusText, privacy: .public)")
        guard status != .enabled else { return }
        do {
            try service.register()
            lastError = nil
            log.info("gpibd agent registered")
        } catch {
            // Not fatal. The broker may already be registered by hand during
            // development (gpibd/install.sh), in which case everything works
            // and only this bookkeeping call failed.
            lastError = error.localizedDescription
            log.error("gpibd agent register failed: \(error.localizedDescription, privacy: .public)")
        }
        status = service.status
        log.info("gpibd agent status after register: \(self.statusText, privacy: .public)")
    }

    /// Drop the registration and make a new one from the gpibd in this bundle.
    ///
    /// macOS records a launch constraint for the agent when it is registered.
    /// With SIP on, a gpibd that no longer satisfies it is killed at launch
    /// with "Launch Constraint Violation" while the status still reads
    /// `.enabled`, so `registerIfNeeded()` sees nothing to do. Registering
    /// again is what refreshes the record.
    ///
    /// This stops a running gpibd, so it belongs on an explicit request only.
    func reregister() async {
        guard !isReregistering else { return }
        isReregistering = true
        defer { isReregistering = false }
        reregisterError = nil

        do {
            // The async form returns once the job is gone; registering while
            // the old one is still being torn down fails.
            try await service.unregister()
            log.info("gpibd agent unregistered")
        } catch {
            // Expected when it was never registered.
            log.info("gpibd agent unregister: \(error.localizedDescription, privacy: .public)")
        }

        // launchd can lag slightly behind the completion above.
        var failure: Error?
        for attempt in 1...3 {
            do {
                try service.register()
                failure = nil
                break
            } catch {
                failure = error
                log.error("gpibd agent register attempt \(attempt) failed: \(error.localizedDescription, privacy: .public)")
                if service.status == .requiresApproval { break }
                if attempt < 3 { try? await Task.sleep(for: .seconds(1)) }
            }
        }

        status = service.status
        log.info("gpibd agent status after re-register: \(self.statusText, privacy: .public)")
        if status == .requiresApproval {
            lastError = failure?.localizedDescription
            reregisterError = "Allow Open GPIB under System Settings → General → Login Items & Extensions. Until then, programs cannot reach the GPIB adapter."
        } else {
            lastError = failure?.localizedDescription
            reregisterError = failure.map {
                "The background service could not be registered, so programs cannot reach the GPIB adapter. \($0.localizedDescription)"
            }
        }
    }

    /// Human-readable state for the UI.
    var statusText: String {
        switch status {
        case .notRegistered:    return "not registered"
        case .enabled:          return "enabled"
        case .requiresApproval: return "awaiting approval in Login Items"
        case .notFound:         return "not found in the app bundle"
        @unknown default:       return "unknown"
        }
    }
}
