import CoreGraphics

/// Guest pixel size requested for a display view, kept in the same bounds the wire
/// encoder and `SessionDisplays.prepareResize` enforce.
struct GuestResizeTarget: Equatable, Sendable {
    /// Even guest width, matching the complete-set request path (`width & ~1`).
    let width: Int
    let height: Int
}

/// Pure window-to-guest geometry and trigger gating, testable without a SPICE server.
enum GuestResizeGeometry {
    /// Hard limit shared with `SessionDisplays.prepareResize` and `GuestMonitorLayout`.
    static let maxDimension = 16_384

    /// Guest pixel size for one display view.
    ///
    /// - Parameters:
    ///   - viewSize: The display view's size in points (its `bounds`, never the window frame).
    ///   - backingScale: The window's `backingScaleFactor`, used only in Retina mode.
    ///   - retina: `AppSettings.useRetinaResolution`; when `false` one guest pixel is one
    ///     point, matching the established behaviour.
    /// - Returns: An even width and the matching height within the wire limits, or `nil`
    ///   when the view has no usable size (zero, NaN, infinite or out of range).
    static func target(viewSize: CGSize, backingScale: CGFloat, retina: Bool) -> GuestResizeTarget? {
        guard viewSize.width.isFinite, viewSize.height.isFinite,
              viewSize.width > 0, viewSize.height > 0 else { return nil }
        let scale = retina ? backingScale : 1
        guard scale.isFinite, scale > 0 else { return nil }
        let width = viewSize.width * scale, height = viewSize.height * scale
        // Range-check before converting: a huge finite CGFloat would trap in `Int(_:)`.
        guard width.isFinite, height.isFinite,
              width >= 2, width <= CGFloat(maxDimension),
              height >= 1, height <= CGFloat(maxDimension) else { return nil }
        return GuestResizeTarget(width: Int(width) & ~1, height: Int(height))
    }
}

/// Which geometry triggers may ask the guest to resize.
enum GuestResizePolicy {
    /// Window, screen and drawable tracking: needs a connected session, a live guest
    /// agent and the user's "resize guest to window" preference.
    static func allowsAutomatic(isConnected: Bool, agentConnected: Bool, settingEnabled: Bool) -> Bool {
        isConnected && agentConnected && settingEnabled
    }

    /// The Session ▸ Resize Guest to Window fallback is one explicit request: it ignores
    /// the automatic preference, but still requires a connected session and vdagent.
    static func allowsManual(isConnected: Bool, agentConnected: Bool) -> Bool {
        isConnected && agentConnected
    }
}
