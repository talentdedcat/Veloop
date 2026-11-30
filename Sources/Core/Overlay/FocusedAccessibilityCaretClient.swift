import ApplicationServices
import Foundation

protocol AccessibilityCaretQuerying: AnyObject {
    func query(target: CaretTarget) -> AccessibilityCaretQueryResult
    func queryWithFocusedFrame(
        target: CaretTarget
    ) -> (result: AccessibilityCaretQueryResult, focusedElementFrame: CGRect?)
}

extension AccessibilityCaretQuerying {
    func queryWithFocusedFrame(
        target: CaretTarget
    ) -> (result: AccessibilityCaretQueryResult, focusedElementFrame: CGRect?) {
        let result = query(target: target)
        if case let .located(_, _, frame) = result {
            return (result, frame)
        }
        return (result, nil)
    }
}

final class FocusedAccessibilityCaretClient: AccessibilityCaretQuerying {
    private static let manualAccessibilityAttribute = "AXManualAccessibility" as CFString
    private let isTrusted: () -> Bool
    private let readFocusedElement: (pid_t) -> FocusedAccessibilityReadResult

    init(
        isTrusted: @escaping () -> Bool = { AXIsProcessTrusted() },
        readFocusedElement: @escaping (pid_t) -> FocusedAccessibilityReadResult = {
            FocusedAccessibilityCaretClient.readFocusedElement(processIdentifier: $0)
        }
    ) {
        self.isTrusted = isTrusted
        self.readFocusedElement = readFocusedElement
    }

    func query(target: CaretTarget) -> AccessibilityCaretQueryResult {
        queryWithFocusedFrame(target: target).result
    }

    func queryWithFocusedFrame(
        target: CaretTarget
    ) -> (result: AccessibilityCaretQueryResult, focusedElementFrame: CGRect?) {
        guard isTrusted() else { return (.failed(.untrusted), nil) }
        guard case let .element(
            processIdentifier,
            role,
            isEditable,
            valueIsEmpty,
            isValueEmpty,
            frame,
            textMarkerBounds,
            selectedRange,
            boundsForRange
        ) = readFocusedElement(target.processIdentifier) else {
            return (.failed(.missingFocusedElement), nil)
        }
        guard processIdentifier == target.processIdentifier else {
            return (.failed(.processMismatch), nil)
        }
        if let selectedRange, selectedRange.length != 0 {
            guard Self.isEditableTextControl(role: role, isEditable: isEditable) else {
                return (.failed(.selectionNotCollapsed), frame)
            }
            if let textMarkerBounds,
               Self.isUsableCaret(textMarkerBounds, inside: frame) {
                return (.located(textMarkerBounds, focusedElementFrame: frame), frame)
            }
            let collapsedRange = CFRange(location: selectedRange.location, length: 0)
            if let bounds = boundsForRange(collapsedRange),
               Self.isUsableCaret(bounds, inside: frame) {
                return (.located(bounds, focusedElementFrame: frame), frame)
            }
            if let selectionBounds = boundsForRange(selectedRange),
               let leadingCaret = Self.leadingEdgeCaret(from: selectionBounds, inside: frame) {
                return (.located(leadingCaret, focusedElementFrame: frame), frame)
            }
            return (.failed(.missingBounds), frame)
        }

        if let textMarkerBounds,
           Self.isUsableCaret(textMarkerBounds, inside: frame) {
            return (.located(textMarkerBounds, focusedElementFrame: frame), frame)
        }
        guard let selectedRange else { return (.failed(.missingSelection), frame) }
        if let bounds = boundsForRange(selectedRange),
           Self.isUsableCaret(bounds, inside: frame) {
            return (.located(bounds, focusedElementFrame: frame), frame)
        }
        if let estimatedBounds = Self.emptyTextControlCaret(
            role: role,
            valueIsEmpty: valueIsEmpty ?? isValueEmpty?(),
            selectedRange: selectedRange,
            frame: frame
        ) {
            return (
                .located(
                    estimatedBounds,
                    source: .accessibilityEmptyTextControl,
                    focusedElementFrame: frame
                ),
                frame
            )
        }
        return (.failed(.missingBounds), frame)
    }

    private static func isEditableTextControl(role: String?, isEditable: Bool?) -> Bool {
        if isEditable == true {
            return true
        }
        guard let role else { return false }
        return role == kAXTextFieldRole as String
            || role == kAXTextAreaRole as String
            || role == kAXComboBoxRole as String
            || role == "AXSearchField"
    }

    private static func leadingEdgeCaret(from selectionBounds: CGRect, inside frame: CGRect?) -> CGRect? {
        guard selectionBounds.origin.x.isFinite,
              selectionBounds.origin.y.isFinite,
              selectionBounds.size.width.isFinite,
              selectionBounds.size.height.isFinite,
              selectionBounds.width >= 0,
              selectionBounds.height >= 4,
              selectionBounds.height <= 160 else {
            return nil
        }
        let candidate = CGRect(
            x: selectionBounds.minX,
            y: selectionBounds.minY,
            width: 1,
            height: selectionBounds.height
        )
        return isUsableCaret(candidate, inside: frame) ? candidate : nil
    }

    private static func isCaretShaped(_ bounds: CGRect) -> Bool {
        bounds.origin.x.isFinite
            && bounds.origin.y.isFinite
            && bounds.size.width.isFinite
            && bounds.size.height.isFinite
            && bounds.height >= 4
            && bounds.height <= 160
            && bounds.width >= 0
            && bounds.width <= GlobalCaretGeometry.maximumCaretWidth(forHeight: bounds.height)
    }

    private static func isUsableCaret(_ bounds: CGRect, inside frame: CGRect?) -> Bool {
        guard isCaretShaped(bounds) else { return false }
        guard let frame else { return true }
        guard isUsableControlFrame(frame) else { return false }
        let normalized = CGRect(
            x: bounds.minX,
            y: bounds.minY,
            width: max(bounds.width, 1),
            height: bounds.height
        )
        return frame.insetBy(dx: -1, dy: -1).contains(
            CGPoint(x: normalized.midX, y: normalized.midY)
        )
    }

    private static func emptyTextControlCaret(
        role: String?,
        valueIsEmpty: Bool?,
        selectedRange: CFRange,
        frame: CGRect?
    ) -> CGRect? {
        guard valueIsEmpty == true,
              selectedRange.location == 0,
              let role,
              role == kAXTextFieldRole as String
                || role == kAXTextAreaRole as String
                || role == kAXComboBoxRole as String
                || role == "AXSearchField",
              let frame,
              isUsableControlFrame(frame) else {
            return nil
        }

        let inset = min(max(frame.height * 0.2, 6), 14)
        let height = min(max(frame.height * 0.4, 14), 24)
        let y = role == kAXTextAreaRole as String
            ? frame.minY + inset
            : frame.midY - height / 2
        return CGRect(
            x: frame.minX + inset,
            y: y,
            width: 1,
            height: height
        )
    }

    private static func isUsableControlFrame(_ frame: CGRect) -> Bool {
        frame.origin.x.isFinite
            && frame.origin.y.isFinite
            && frame.size.width.isFinite
            && frame.size.height.isFinite
            && frame.width >= 8
            && frame.height >= 8
    }

    private static func copyFocusedElement(from application: AXUIElement) -> AXUIElement? {
        var focusedValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            application,
            kAXFocusedUIElementAttribute as CFString,
            &focusedValue
        ) == .success,
        let focusedValue,
        CFGetTypeID(focusedValue) == AXUIElementGetTypeID() else {
            return nil
        }
        return unsafeBitCast(focusedValue, to: AXUIElement.self)
    }

    private static func copySelectedTextMarkerRange(from element: AXUIElement) -> CFTypeRef? {
        var markerRangeValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            element,
            kAXSelectedTextMarkerRangeAttribute as CFString,
            &markerRangeValue
        ) == .success else {
            return nil
        }
        return markerRangeValue
    }

    private static func copySelectedTextRange(from element: AXUIElement) -> CFRange? {
        var selectedValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            element,
            kAXSelectedTextRangeAttribute as CFString,
            &selectedValue
        ) == .success,
        let selectedValue,
        CFGetTypeID(selectedValue) == AXValueGetTypeID() else {
            return nil
        }
        let selectedAXValue = unsafeBitCast(selectedValue, to: AXValue.self)
        var decodedRange = CFRange()
        return AXValueGetValue(selectedAXValue, .cfRange, &decodedRange) ? decodedRange : nil
    }

    private static func readFocusedElement(
        processIdentifier: pid_t
    ) -> FocusedAccessibilityReadResult {
        let application = AXUIElementCreateApplication(processIdentifier)
        AXUIElementSetMessagingTimeout(application, 0.1)
        var focused = copyFocusedElement(from: application)
        var markerRangeValue = focused.flatMap(copySelectedTextMarkerRange(from:))
        var selectedRange = focused.flatMap(copySelectedTextRange(from:))
        if focused == nil || (markerRangeValue == nil && selectedRange == nil) {
            if AXUIElementSetAttributeValue(
                application,
                manualAccessibilityAttribute,
                kCFBooleanTrue
            ) == .success,
            let refreshed = copyFocusedElement(from: application) {
                focused = refreshed
                markerRangeValue = copySelectedTextMarkerRange(from: refreshed)
                selectedRange = copySelectedTextRange(from: refreshed)
            }
        }
        guard let focused else {
            return .missingFocusedElement
        }

        var processIdentifier: pid_t = 0
        _ = AXUIElementGetPid(focused, &processIdentifier)

        var roleValue: CFTypeRef?
        let role: String? = if AXUIElementCopyAttributeValue(
            focused,
            kAXRoleAttribute as CFString,
            &roleValue
        ) == .success {
            roleValue as? String
        } else {
            nil
        }

        var valueSettable = DarwinBoolean(false)
        let isEditable: Bool? = if AXUIElementIsAttributeSettable(
            focused,
            kAXValueAttribute as CFString,
            &valueSettable
        ) == .success {
            valueSettable.boolValue
        } else {
            nil
        }

        let isValueEmpty: () -> Bool? = {
            var countValue: CFTypeRef?
            if AXUIElementCopyAttributeValue(
                focused,
                kAXNumberOfCharactersAttribute as CFString,
                &countValue
            ) == .success,
            let count = countValue as? NSNumber {
                return count.intValue == 0
            }
            var value: CFTypeRef?
            if AXUIElementCopyAttributeValue(
                focused,
                kAXValueAttribute as CFString,
                &value
            ) == .success,
            let text = value as? String {
                return text.isEmpty
            }
            return nil
        }

        var position: CGPoint?
        var positionValue: CFTypeRef?
        if AXUIElementCopyAttributeValue(
            focused,
            kAXPositionAttribute as CFString,
            &positionValue
        ) == .success,
        let positionValue,
        CFGetTypeID(positionValue) == AXValueGetTypeID() {
            let positionAXValue = unsafeBitCast(positionValue, to: AXValue.self)
            var decodedPosition = CGPoint.zero
            if AXValueGetValue(positionAXValue, .cgPoint, &decodedPosition) {
                position = decodedPosition
            }
        }

        var size: CGSize?
        var sizeValue: CFTypeRef?
        if AXUIElementCopyAttributeValue(
            focused,
            kAXSizeAttribute as CFString,
            &sizeValue
        ) == .success,
        let sizeValue,
        CFGetTypeID(sizeValue) == AXValueGetTypeID() {
            let sizeAXValue = unsafeBitCast(sizeValue, to: AXValue.self)
            var decodedSize = CGSize.zero
            if AXValueGetValue(sizeAXValue, .cgSize, &decodedSize) {
                size = decodedSize
            }
        }
        let frame = position.flatMap { position in
            size.map { CGRect(origin: position, size: $0) }
        }

        var textMarkerBounds: CGRect?
        if let markerRangeValue {
            var markerBoundsValue: CFTypeRef?
            if AXUIElementCopyParameterizedAttributeValue(
                focused,
                kAXBoundsForTextMarkerRangeParameterizedAttribute as CFString,
                markerRangeValue,
                &markerBoundsValue
            ) == .success,
            let markerBoundsValue,
            CFGetTypeID(markerBoundsValue) == AXValueGetTypeID() {
                let markerBoundsAXValue = unsafeBitCast(markerBoundsValue, to: AXValue.self)
                var decodedBounds = CGRect.zero
                if AXValueGetValue(markerBoundsAXValue, .cgRect, &decodedBounds) {
                    textMarkerBounds = decodedBounds
                }
            }
        }

        return .element(
            processIdentifier: processIdentifier,
            role: role,
            isEditable: isEditable,
            isValueEmpty: isValueEmpty,
            frame: frame,
            textMarkerBounds: textMarkerBounds,
            selectedRange: selectedRange,
            boundsForRange: { range in
                var mutableRange = range
                guard let rangeValue = AXValueCreate(.cfRange, &mutableRange) else {
                    return nil
                }
                var boundsValue: CFTypeRef?
                guard AXUIElementCopyParameterizedAttributeValue(
                    focused,
                    kAXBoundsForRangeParameterizedAttribute as CFString,
                    rangeValue,
                    &boundsValue
                ) == .success,
                let boundsValue,
                CFGetTypeID(boundsValue) == AXValueGetTypeID() else {
                    return nil
                }
                let boundsAXValue = unsafeBitCast(boundsValue, to: AXValue.self)
                var bounds = CGRect.zero
                return AXValueGetValue(boundsAXValue, .cgRect, &bounds) ? bounds : nil
            }
        )
    }
}
