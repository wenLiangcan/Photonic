import AppKit
import Foundation
import os

/// Manages the HDR display preference and observes whether macOS currently reports
/// active Extended Dynamic Range headroom on connected displays.
///
/// HDR display is enabled by default. External displays with Auto HDR modes often
/// report SDR headroom (`1.0`) until macOS switches the output to HDR, so HDR
/// decoding and rendering remain controlled by the user preference rather than
/// being locked out when `maximumPotentialExtendedDynamicRangeColorComponentValue`
/// is `1.0`. On displays that stay in SDR, Core Animation tone-maps tagged HDR
/// content cleanly to SDR, while SDR photos remain on the 8-bit fast path.
@MainActor
final class HDRDisplaySettings: ObservableObject {
    static let shared = HDRDisplaySettings()
    nonisolated static let defaultsKey = "HDRDisplayEnabled"
    nonisolated private static let sharedEffectiveStateLock = OSAllocatedUnfairLock(
        initialState: (UserDefaults.standard.object(forKey: defaultsKey) as? Bool) ?? true
    )

    /// Thread-safe snapshot of `HDRDisplaySettings.shared.isEffectivelyEnabled`
    /// for nonisolated background decoders.
    nonisolated static var isSharedEffectivelyEnabled: Bool {
        sharedEffectiveStateLock.withLock { $0 }
    }

    /// Stored user preference. Defaults to `true` when unset.
    @Published private(set) var isPreferredEnabled: Bool
    /// Whether any connected display currently reports EDR headroom > 1.0 in macOS.
    /// External displays with Auto HDR may report `false` until macOS HDR is active.
    @Published private(set) var isDisplayReportingHDR: Bool
    /// Incremented whenever `isEffectivelyEnabled` changes so views reload bitmaps.
    @Published private(set) var revision: UInt64 = 0

    /// Whether HDR decoding and high dynamic range rendering are active.
    var isEffectivelyEnabled: Bool {
        isPreferredEnabled
    }

    private let defaults: UserDefaults
    private let displayHDRStatusProvider: @MainActor () -> Bool
    private let onEffectiveStateChange: (@MainActor (Bool) -> Void)?
    private let effectiveStateLock: OSAllocatedUnfairLock<Bool>
    private var screenObserverToken: ScreenObserverToken?

    /// Thread-safe snapshot of `isEffectivelyEnabled` for background decoders.
    nonisolated var isEffectivelyEnabledSnapshot: Bool {
        effectiveStateLock.withLock { $0 }
    }

    init(
        defaults: UserDefaults = .standard,
        displayHDRStatusProvider: (@MainActor () -> Bool)? = nil,
        observeScreenChanges: Bool = true,
        onEffectiveStateChange: (@MainActor (Bool) -> Void)? = nil
    ) {
        self.defaults = defaults
        let provider = displayHDRStatusProvider ?? Self.liveDisplayReportsHDR
        self.displayHDRStatusProvider = provider
        self.onEffectiveStateChange = onEffectiveStateChange

        let savedPreference = (defaults.object(forKey: Self.defaultsKey) as? Bool) ?? true
        let reportingHDR = provider()
        self.isPreferredEnabled = savedPreference
        self.isDisplayReportingHDR = reportingHDR
        self.effectiveStateLock = OSAllocatedUnfairLock(initialState: savedPreference)
        if defaults === UserDefaults.standard, displayHDRStatusProvider == nil, onEffectiveStateChange == nil {
            Self.sharedEffectiveStateLock.withLock { $0 = savedPreference }
        }

        if observeScreenChanges {
            let token = NotificationCenter.default.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.refreshDisplayHDRStatus()
                }
            }
            self.screenObserverToken = ScreenObserverToken(token)
        }
    }

    func setPreferredEnabled(_ enabled: Bool) {
        let wasEffective = isEffectivelyEnabled
        defaults.set(enabled, forKey: Self.defaultsKey)
        if isPreferredEnabled != enabled {
            isPreferredEnabled = enabled
        }
        applyEffectiveStateChangeIfNeeded(previousEffective: wasEffective)
    }

    func refreshDisplayHDRStatus() {
        let reportingHDR = displayHDRStatusProvider()
        if isDisplayReportingHDR != reportingHDR {
            isDisplayReportingHDR = reportingHDR
        }
    }

    private func applyEffectiveStateChangeIfNeeded(previousEffective: Bool) {
        let nextEffective = isEffectivelyEnabled
        effectiveStateLock.withLock { $0 = nextEffective }
        if self === Self.shared {
            Self.sharedEffectiveStateLock.withLock { $0 = nextEffective }
        }
        guard nextEffective != previousEffective else { return }
        revision &+= 1
        if let onEffectiveStateChange {
            onEffectiveStateChange(nextEffective)
        } else if self === Self.shared {
            ImageCache.shared.clear()
            WaterfallImageLoader.shared.clearThumbnailCache()
            Task { await WaterfallImageLoader.shared.clearMemory() }
        }
    }

    static func liveDisplayReportsHDR() -> Bool {
        // Avoid initializing NSApp inside headless unit tests.
        guard NSApp != nil else { return false }
        return NSScreen.screens.contains {
            $0.maximumPotentialExtendedDynamicRangeColorComponentValue > 1.0
        }
    }
}

private final class ScreenObserverToken: @unchecked Sendable {
    private let token: NSObjectProtocol

    init(_ token: NSObjectProtocol) {
        self.token = token
    }

    deinit {
        NotificationCenter.default.removeObserver(token)
    }
}
