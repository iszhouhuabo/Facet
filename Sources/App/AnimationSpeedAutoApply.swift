// SPDX-License-Identifier: GPL-3.0-only
//
//  AnimationSpeedAutoApply.swift
//  Re-applies the saved App Animation Speed after a respring or reboot.
//
//  The tuning lives in SpringBoard memory only, so it reverts whenever
//  SpringBoard restarts. The desired speeds are persisted; on app launch
//  the current SpringBoard pid and boot time are compared with the ones
//  recorded at the last successful apply. If either changed, SpringBoard
//  is back to stock values and the desired speeds are applied again
//  (previous speeds reset to 1.00x, so the apply stays absolute).
//

import Combine
import Darwin
import Foundation

enum AnimationSpeedAutoApply {
    // Desired values, written by the RemoteCall tool on every Apply.
    static let desiredOpenKey = "animDesiredOpenSpeed"
    static let desiredCloseKey = "animDesiredCloseSpeed"
    static let desiredSyncKey = "animDesiredSyncHome"
    static let enabledKey = "animAutoReapply"
    // Last successful apply, shared with the RemoteCall tool.
    static let previousOpenKey = "animPreviousOpenSpeed"
    static let previousCloseKey = "animPreviousCloseSpeed"
    static let previousHomeKey = "animPreviousHomeSpeed"
    static let previousBootKey = "animPreviousBootStamp"
    static let appliedPIDKey = "animAppliedSpringBoardPID"

    private static var cancellable: AnyCancellable?
    private static var inFlight = false

    /// Serializes every RemoteCall session. Overlapping sessions (auto
    /// re-apply on launch racing a manual Apply or a pid check) can leave
    /// the kernel-side state unrestored, which then blocks all further
    /// remote calls until reboot.
    private static let gate = NSLock()

    static func withGate<T>(_ body: () -> T) -> T {
        gate.lock()
        defer { gate.unlock() }
        return body()
    }

    /// Non-blocking variant for background checks: if a session is
    /// already running (or stuck), skip instead of queueing behind it.
    static func withGateIfFree<T>(_ body: () -> T) -> T? {
        guard gate.try() else { return nil }
        defer { gate.unlock() }
        return body()
    }

    static var bootStamp: Double {
        var tv = timeval()
        var size = MemoryLayout<timeval>.size
        guard sysctlbyname("kern.boottime", &tv, &size, nil, 0) == 0 else {
            return 0
        }
        return Double(tv.tv_sec)
    }

    /// Call when the app becomes active. No-op unless the user saved a
    /// non-stock speed with auto re-apply on.
    static func checkOnLaunch() {
        let defaults = UserDefaults.standard
        guard defaults.bool(forKey: enabledKey) else { return }
        let open = defaults.double(forKey: desiredOpenKey)
        let close = defaults.double(forKey: desiredCloseKey)
        guard open > 0, close > 0 else { return }
        guard !inFlight else { return }
        // Only a fresh boot needs re-applying. Same-boot launches must do
        // nothing at all: initializing Terminus on every app open made
        // the app hang, and auto-applying after a respring quarantined
        // the Duo worker.
        guard defaults.double(forKey: previousBootKey) != bootStamp else {
            return
        }

        let terminus = TerminusController.shared
        if terminus.phase == .ready, terminus.carrierName == "socket" {
            run(open: open, close: close)
            return
        }
        // Wait for Terminus to become ready (initializing it if needed),
        // then run once. Gives up silently if it never becomes ready.
        cancellable?.cancel()
        cancellable = terminus.$phase
            .sink { phase in
                if phase == .ready, terminus.carrierName == "socket" {
                    cancellable?.cancel()
                    cancellable = nil
                    run(open: open, close: close)
                } else if case .failed = phase {
                    cancellable?.cancel()
                    cancellable = nil
                }
            }
        if terminus.canInitialize {
            terminus.initialize()
        }
    }

    private static func run(open: Double, close: Double) {
        guard !inFlight else { return }
        inFlight = true
        let defaults = UserDefaults.standard
        let sync = defaults.object(forKey: desiredSyncKey) as? Bool ?? true
        DispatchQueue.global(qos: .userInitiated).async {
            defer { DispatchQueue.main.async { inFlight = false } }
            // Let SpringBoard finish coming up after boot before the
            // first remote call.
            Thread.sleep(forTimeInterval: 2)
            withGate {
            var pid: pid_t = -1
            var error: NSError?
            let logger: FacetRemoteLogBlock = { _ in }
            guard FacetRemoteCallGetPID(&pid, logger, &error), pid > 0 else {
                return
            }
            let appliedPID = defaults.integer(forKey: appliedPIDKey)
            let appliedBoot = defaults.double(forKey: previousBootKey)
            if appliedBoot == bootStamp {
                // Same boot: either the same SpringBoard (still in effect)
                // or a respring. Auto-applying right after a respring has
                // left the Duo worker quarantined on device (every later
                // remote call then fails until reboot), so resprings are
                // left to a manual Apply; only a fresh boot auto-applies.
                _ = appliedPID
                return
            }
            // SpringBoard restarted: live values are stock again.
            let ok = FacetRemoteCallExecute("animationSpeed", [
                "openSpeed": open,
                "closeSpeed": close,
                "previousOpenSpeed": 1.0,
                "previousCloseSpeed": 1.0,
                "previousHomeSpeed": 1.0,
                "syncHome": sync,
            ], logger, &error)
            if ok {
                defaults.set(open, forKey: previousOpenKey)
                defaults.set(close, forKey: previousCloseKey)
                defaults.set((open + close) / 2, forKey: previousHomeKey)
                defaults.set(bootStamp, forKey: previousBootKey)
                defaults.set(Int(pid), forKey: appliedPIDKey)
            }
            }
        }
    }

    /// Record a manual apply from the RemoteCall tool: desired values for
    /// auto re-apply, plus the SpringBoard pid it was applied to.
    static func recordManualApply(open: Double, close: Double, sync: Bool) {
        let defaults = UserDefaults.standard
        defaults.set(open, forKey: desiredOpenKey)
        defaults.set(close, forKey: desiredCloseKey)
        defaults.set(sync, forKey: desiredSyncKey)
        DispatchQueue.global(qos: .userInitiated).async {
            withGate {
            var pid: pid_t = -1
            var error: NSError?
            let logger: FacetRemoteLogBlock = { _ in }
            if FacetRemoteCallGetPID(&pid, logger, &error), pid > 0 {
                defaults.set(Int(pid), forKey: appliedPIDKey)
            }
            }
        }
    }
}
