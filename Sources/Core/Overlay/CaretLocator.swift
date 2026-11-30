import AppKit
import CoreFoundation
import Foundation

protocol PaletteCaretQuerying: AnyObject {
    func query(target: CaretTarget) -> PaletteCaretResponse?
}

final class PaletteCaretClient: PaletteCaretQuerying {
    static let portName = "com.veloop.palette.caret-location"
    private static let maximumMessageBytes = 4_096

    private let sendTimeout: CFTimeInterval
    private let receiveTimeout: CFTimeInterval
    private let onPortUnavailable: (() -> Void)?

    init(
        sendTimeout: CFTimeInterval = 0.02,
        receiveTimeout: CFTimeInterval = 0.08,
        onPortUnavailable: (() -> Void)? = nil
    ) {
        self.sendTimeout = sendTimeout
        self.receiveTimeout = receiveTimeout
        self.onPortUnavailable = onPortUnavailable
    }

    func query(target: CaretTarget) -> PaletteCaretResponse? {
        guard let port = CFMessagePortCreateRemote(nil, Self.portName as CFString) else {
            onPortUnavailable?()
            return nil
        }
        guard let request = try? PropertyListSerialization.data(
                fromPropertyList: [
                    "bundleIdentifier": target.bundleIdentifier,
                    "processIdentifier": Int(target.processIdentifier),
                ],
                format: .binary,
                options: 0
              ) else {
            return nil
        }

        var unmanagedResponse: Unmanaged<CFData>?
        let status = CFMessagePortSendRequest(
            port,
            1,
            request as CFData,
            sendTimeout,
            receiveTimeout,
            CFRunLoopMode.defaultMode.rawValue,
            &unmanagedResponse
        )
        guard status == kCFMessagePortSuccess,
              let responseData = unmanagedResponse?.takeRetainedValue() as Data?,
              responseData.count <= Self.maximumMessageBytes,
              let response = try? PropertyListSerialization.propertyList(
                from: responseData,
                options: [],
                format: nil
              ) as? [String: Any],
              response["bundleIdentifier"] as? String == target.bundleIdentifier,
              let responseProcessIdentifier = (response["processIdentifier"] as? NSNumber)?.int32Value,
              responseProcessIdentifier == target.processIdentifier,
              let x = response["x"] as? NSNumber,
              let y = response["y"] as? NSNumber,
              let width = response["width"] as? NSNumber,
              let height = response["height"] as? NSNumber,
              let sourceValue = response["source"] as? String,
              let source = CaretSource(rawValue: sourceValue),
              source == .paletteLineRectangle || source == .paletteRangeRectangle else {
            return nil
        }

        return PaletteCaretResponse(
            appKitRect: CGRect(
                x: x.doubleValue,
                y: y.doubleValue,
                width: width.doubleValue,
                height: height.doubleValue
            ),
            source: source,
            processIdentifier: responseProcessIdentifier
        )
    }
}

final class CaretLocator {
    static let shared = CaretLocator()

    private let query: PaletteCaretQuerying
    private let accessibilityQuery: AccessibilityCaretQuerying
    private let targetProvider: () -> CaretTarget?
    private let screensProvider: () -> [PaletteScreenGeometry]
    private let diagnosticState = CaretDiagnosticState()
    private let contextLock = NSLock()
    private var primedContext: (target: CaretTarget?, screens: [PaletteScreenGeometry])?

    init(
        query: PaletteCaretQuerying = PaletteCaretClient(),
        accessibilityQuery: AccessibilityCaretQuerying = FocusedAccessibilityCaretClient(),
        targetProvider: @escaping () -> CaretTarget? = {
            guard let application = NSWorkspace.shared.frontmostApplication,
                  let bundleIdentifier = application.bundleIdentifier else {
                return nil
            }
            return CaretTarget(
                processIdentifier: application.processIdentifier,
                bundleIdentifier: bundleIdentifier
            )
        },
        screensProvider: @escaping () -> [PaletteScreenGeometry] = {
            NSScreen.screens.compactMap { screen in
                guard let number = screen.deviceDescription[
                    NSDeviceDescriptionKey("NSScreenNumber")
                ] as? NSNumber else {
                    return nil
                }
                return PaletteScreenGeometry(
                    appKitFrame: screen.frame,
                    cgDisplayBounds: CGDisplayBounds(CGDirectDisplayID(number.uint32Value))
                )
            }
        }
    ) {
        self.query = query
        self.accessibilityQuery = accessibilityQuery
        self.targetProvider = targetProvider
        self.screensProvider = screensProvider
    }

    func captureMainThreadContext() {
        precondition(Thread.isMainThread)
        let snapshot = (target: targetProvider(), screens: screensProvider())
        contextLock.lock()
        primedContext = snapshot
        contextLock.unlock()
    }

    func currentCaretLocation() -> CaretLocation? {
        contextLock.lock()
        let captured = primedContext
        primedContext = nil
        contextLock.unlock()

        let resolvedTarget = captured != nil ? captured?.target : targetProvider()
        guard let target = resolvedTarget else {
            diagnosticState.record(status: "no-frontmost-target", processIdentifier: nil, location: nil)
            return nil
        }
        let screens = captured?.screens ?? screensProvider()
        let paletteResponse = query.query(target: target)
        let (accessibilityResult, accessibilityFocusedFrame) = accessibilityQuery.queryWithFocusedFrame(
            target: target
        )
        if let response = paletteResponse,
           response.processIdentifier == target.processIdentifier,
           let globalRect = PaletteCaretGeometry.cgCaretRect(
            fromAppKit: response.appKitRect,
            screens: screens
           ) {
            if let focusedElementFrame = accessibilityFocusedFrame,
               !Self.isInsideFocusedElement(globalRect, frame: focusedElementFrame) {
                switch accessibilityResult {
                case let .located(accessibilityBounds, accessibilitySource, _):
                    return publishAccessibilityLocation(
                        bounds: accessibilityBounds,
                        source: accessibilitySource,
                        target: target,
                        screens: screens,
                        status: "located-accessibility-stale-palette"
                    )
                case let .failed(failure):
                    diagnosticState.record(
                        status: "stale-palette-\(failure.rawValue)",
                        processIdentifier: target.processIdentifier,
                        location: nil
                    )
                    return nil
                }
            }
            return publishLocation(
                globalRect: globalRect,
                target: target,
                source: response.source,
                confidence: response.source == .paletteLineRectangle ? 1 : 0.95,
                status: "located-palette"
            )
        }

        switch accessibilityResult {
        case let .failed(failure):
            diagnosticState.record(
                status: failure.rawValue,
                processIdentifier: target.processIdentifier,
                location: nil
            )
            return nil
        case let .located(bounds, source, _):
            return publishAccessibilityLocation(
                bounds: bounds,
                source: source,
                target: target,
                screens: screens
            )
        }
    }

    func diagnosticReport() -> CaretDiagnosticReport {
        diagnosticState.report()
    }

    private func publishLocation(
        globalRect: CGRect,
        target: CaretTarget,
        source: CaretSource,
        confidence: Double,
        status: String
    ) -> CaretLocation {
        let location = CaretLocation(
            globalRect: globalRect,
            anchorPoint: CGPoint(x: globalRect.maxX, y: globalRect.maxY),
            processIdentifier: target.processIdentifier,
            applicationBundleIdentifier: target.bundleIdentifier,
            source: source,
            confidence: confidence,
            isStale: false
        )
        diagnosticState.record(
            status: status,
            processIdentifier: target.processIdentifier,
            location: location
        )
        return location
    }

    private func publishAccessibilityLocation(
        bounds: CGRect,
        source: CaretSource,
        target: CaretTarget,
        screens: [PaletteScreenGeometry],
        status: String? = nil
    ) -> CaretLocation? {
        guard let globalRect = GlobalCaretGeometry.validated(
            bounds,
            displayBounds: screens.map(\.cgDisplayBounds)
        ) else {
            diagnosticState.record(
                status: "invalid-accessibility-geometry",
                processIdentifier: target.processIdentifier,
                location: nil
            )
            return nil
        }
        return publishLocation(
            globalRect: globalRect,
            target: target,
            source: source,
            confidence: source == .accessibilityEmptyTextControl ? 0.7 : 0.9,
            status: status ?? (source == .accessibilityEmptyTextControl
                ? "located-accessibility-empty-control"
                : "located-accessibility")
        )
    }

    private static func isInsideFocusedElement(_ caret: CGRect, frame: CGRect) -> Bool {
        guard frame.origin.x.isFinite,
              frame.origin.y.isFinite,
              frame.size.width.isFinite,
              frame.size.height.isFinite,
              frame.width >= 8,
              frame.height >= 8 else {
            return true
        }
        return frame.insetBy(dx: -2, dy: -2).contains(
            CGPoint(x: caret.midX, y: caret.midY)
        )
    }
}
