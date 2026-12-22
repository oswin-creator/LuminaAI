import Foundation
import AppKit
import ApplicationServices

final class TextSelectionMonitor {
    static let shared = TextSelectionMonitor()

    private var globalMouseMonitor: Any?
    private var localMouseMonitor: Any?
    private var mouseDownLocation: NSPoint?
    private var mouseDownWasIBeam: Bool = false
    private var lastTriggerTime: Date = .distantPast
    private var enabledManualAXPids: Set<pid_t> = []
    private lazy var cachedIBeamTIFF: Data? = NSCursor.iBeam.image.tiffRepresentation
    private lazy var cachedVerticalIBeamTIFF: Data? = NSCursor.iBeamCursorForVerticalLayout.image.tiffRepresentation

    /// (selectedText, screenAnchorPoint, isInAppSelection)
    var onTextSelected: ((String, NSPoint, Bool) -> Void)?
    var onDismissRequested: (() -> Void)?

    private init() {}

    func start() {
        stop()
        // Intentionally omit .leftMouseDragged to avoid 60-120Hz background wakeups while dragging in other apps!
        let mask: NSEvent.EventTypeMask = [.leftMouseDown, .leftMouseUp, .rightMouseDown]
        globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] event in
            self?.handleGlobalMouseEvent(event)
        }
        // Dismiss selection capsule on clicks inside our own windows (except the capsule itself).
        // In-popup text selection is triggered directly by LuminaSelectableTextView right after mouseUp!
        localMouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            if let winID = event.window?.identifier?.rawValue, winID == "LuminaSelectionCapsule" {
                return event
            }
            self?.onDismissRequested?()
            return event
        }
        AppLogger.shared.info("TextSelectionMonitor started (low-power mode)")
    }

    func stop() {
        if let m = globalMouseMonitor {
            NSEvent.removeMonitor(m)
            globalMouseMonitor = nil
        }
        if let m = localMouseMonitor {
            NSEvent.removeMonitor(m)
            localMouseMonitor = nil
        }
    }

    func dismissCapsuleFromInAppInteraction() {
        onDismissRequested?()
    }

    /// Called directly by LuminaSelectableTextView immediately after native AppKit drag/double-click selection finishes.
    func triggerInAppSelection(text: String, at screenPoint: NSPoint) {
        guard SettingsStore.shared.enableTextSelectionPopup else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        lastTriggerTime = Date()
        onTextSelected?(trimmed, screenPoint, true)
    }

    private func isIBeamCursor() -> Bool {
        guard let cur = NSCursor.currentSystem else { return false }
        let ib = NSCursor.iBeam
        if cur.hotSpot == ib.hotSpot && cur.image.size == ib.image.size {
            if let expected = cachedIBeamTIFF, let actual = cur.image.tiffRepresentation {
                return actual == expected
            }
            return true
        }
        let vib = NSCursor.iBeamCursorForVerticalLayout
        if cur.hotSpot == vib.hotSpot && cur.image.size == vib.image.size {
            if let expected = cachedVerticalIBeamTIFF, let actual = cur.image.tiffRepresentation {
                return actual == expected
            }
            return true
        }
        return false
    }

    private func enableManualAccessibilityIfNeeded(for pid: pid_t) {
        guard pid > 0, !enabledManualAXPids.contains(pid) else { return }
        enabledManualAXPids.insert(pid)
        let appElem = AXUIElementCreateApplication(pid)
        AXUIElementSetAttributeValue(appElem, "AXManualAccessibility" as CFString, kCFBooleanTrue)
    }

    private func handleGlobalMouseEvent(_ event: NSEvent) {
        guard SettingsStore.shared.enableTextSelectionPopup else { return }

        switch event.type {
        case .leftMouseDown:
            mouseDownLocation = NSEvent.mouseLocation
            mouseDownWasIBeam = isIBeamCursor()
            onDismissRequested?()

        case .rightMouseDown:
            onDismissRequested?()

        case .leftMouseUp:
            let mouseLoc = NSEvent.mouseLocation
            let dragDist: CGFloat
            if let start = mouseDownLocation {
                dragDist = hypot(mouseLoc.x - start.x, mouseLoc.y - start.y)
            } else {
                dragDist = 0
            }
            let wasTextCursor = mouseDownWasIBeam || isIBeamCursor()
            mouseDownLocation = nil
            mouseDownWasIBeam = false

            // Raise drag threshold to 14px to avoid accidental click-jitter triggering selection checks
            let isDragSelection = (dragDist > 14)
            let isMultiClick = (event.clickCount >= 2 && dragDist <= 14)
            let shouldCheck = isDragSelection || isMultiClick

            guard shouldCheck else { return }
            guard Date().timeIntervalSince(lastTriggerTime) > 0.25 else { return }

            if !AXIsProcessTrusted() {
                PermissionManager.shared.refreshStatus()
                return
            }

            // Slight delay so target app finishes updating its selection state
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
                self?.extractAndTrigger(at: mouseLoc, allowClipboardFallback: shouldCheck && wasTextCursor)
            }

        default:
            break
        }
    }

    /// Paginated document apps whose Accessibility kAXSelectedTextAttribute notoriously truncates cross-page selections
    private static let preferClipboardBundleIDs: Set<String> = [
        "com.microsoft.Word",
        "com.kingsoft.wpsoffice.mac",
        "com.apple.iWork.Pages",
        "com.apple.Preview",
        "com.adobe.Reader",
        "com.adobe.Acrobat.Pro"
    ]

    /// Browsers that reliably expose Accessibility selection: never send blind Cmd+C when no text is selected,
    /// otherwise websites with `oncopy` listeners pop up spurious "Copied!" / "Copy blocked" toasts on normal clicks.
    private static let browserBundleIDs: Set<String> = [
        "com.google.Chrome",
        "com.google.Chrome.canary",
        "com.apple.Safari",
        "com.apple.SafariTechnologyPreview",
        "company.thebrowser.Browser",
        "com.microsoft.edgemac",
        "org.mozilla.firefox",
        "com.brave.Browser",
        "com.operasoftware.Opera",
        "com.vivaldi.Vivaldi",
        "ai.perplexity.comet"
    ]

    /// UI element roles that never represent selectable text (clicking/dragging these should never probe Cmd+C)
    private static let nonTextAXRoles: Set<String> = [
        "AXButton", "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXMenuButton",
        "AXMenuItem", "AXSlider", "AXScrollBar", "AXValueIndicator", "AXTab",
        "AXTabGroup", "AXToolbar", "AXTitleBar", "AXCloseButton", "AXZoomButton",
        "AXMinimizeButton", "AXFullScreenButton", "AXImage", "AXDockItem",
        "AXSplitter", "AXDisclosureTriangle", "AXIncrementor"
    ]

    private enum AccessibilitySelectionResult {
        case text(String)
        case definitelyEmpty
        case unavailable
    }

    private func isPointOnNonTextControl(_ nsPoint: NSPoint) -> Bool {
        guard let primaryScreen = NSScreen.screens.first else { return false }
        let cgPoint = CGPoint(x: nsPoint.x, y: primaryScreen.frame.height - nsPoint.y)
        let systemWide = AXUIElementCreateSystemWide()
        var elem: AXUIElement?
        let err = AXUIElementCopyElementAtPosition(systemWide, Float(cgPoint.x), Float(cgPoint.y), &elem)
        guard err == .success, let hitElem = elem else { return false }
        var roleObj: CFTypeRef?
        if AXUIElementCopyAttributeValue(hitElem, kAXRoleAttribute as CFString, &roleObj) == .success,
           let role = roleObj as? String {
            return Self.nonTextAXRoles.contains(role)
        }
        return false
    }

    private func extractAndTrigger(at screenPoint: NSPoint, allowClipboardFallback: Bool) {
        // Never probe selection or send Cmd+C when clicking/dragging UI controls (buttons, scrollbars, sliders, titlebars, etc.)
        if isPointOnNonTextControl(screenPoint) {
            return
        }

        let frontApp = NSWorkspace.shared.frontmostApplication
        let frontBundleID = frontApp?.bundleIdentifier ?? ""
        var axResult = inspectAccessibilitySelection()

        // If an Electron/Chromium desktop app hasn't enabled its Accessibility tree yet, request AXManualAccessibility
        // so future (and current) text selections are read natively with ZERO Cmd+C!
        if case .unavailable = axResult, let pid = frontApp?.processIdentifier, !enabledManualAXPids.contains(pid) {
            enableManualAccessibilityIfNeeded(for: pid)
            axResult = inspectAccessibilitySelection()
        }

        let shouldPreferClipboard = Self.preferClipboardBundleIDs.contains(frontBundleID)
            && SettingsStore.shared.useClipboardFallbackForSelection

        if shouldPreferClipboard {
            switch axResult {
            case .definitelyEmpty:
                // App explicitly reports 0 characters selected -> do NOT send Cmd+C
                return
            case .text(let axText):
                // Text IS selected in Word/Preview/Pages; use Cmd+C to avoid cross-page AX truncation, with axText as fallback
                readSelectedTextViaClipboardFallback { [weak self] copiedText in
                    guard let self = self else { return }
                    let final = (copiedText?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
                        ?? axText.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !final.isEmpty else { return }
                    self.lastTriggerTime = Date()
                    self.onTextSelected?(final, screenPoint, false)
                }
                return
            case .unavailable:
                if allowClipboardFallback {
                    readSelectedTextViaClipboardFallback { [weak self] copiedText in
                        guard let self = self,
                              let text = copiedText?.trimmingCharacters(in: .whitespacesAndNewlines),
                              !text.isEmpty else { return }
                        self.lastTriggerTime = Date()
                        self.onTextSelected?(text, screenPoint, false)
                    }
                }
                return
            }
        }

        switch axResult {
        case .text(let axText):
            let trimmed = axText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                lastTriggerTime = Date()
                onTextSelected?(trimmed, screenPoint, false)
            }
            return

        case .definitelyEmpty:
            // In browsers, keyboard focus can stay inside an empty bottom <textarea> while the user selects
            // static text elsewhere on the page; if the cursor was genuinely an I-Beam, allow clipboard fallback.
            if Self.browserBundleIDs.contains(frontBundleID),
               allowClipboardFallback,
               SettingsStore.shared.useClipboardFallbackForSelection {
                readSelectedTextViaClipboardFallback { [weak self] text in
                    guard let self = self,
                          let text = text?.trimmingCharacters(in: .whitespacesAndNewlines),
                          !text.isEmpty else { return }
                    self.lastTriggerTime = Date()
                    self.onTextSelected?(text, screenPoint, false)
                }
            }
            return

        case .unavailable:
            // Strictly gated by I-Beam text cursor (allowClipboardFallback == true only when cursor was I-Beam!),
            // so dragging in file managers / netdisks / blank areas (arrow cursor) NEVER sends Cmd+C.
            if allowClipboardFallback && SettingsStore.shared.useClipboardFallbackForSelection {
                readSelectedTextViaClipboardFallback { [weak self] text in
                    guard let self = self,
                          let text = text?.trimmingCharacters(in: .whitespacesAndNewlines),
                          !text.isEmpty else { return }
                    self.lastTriggerTime = Date()
                    self.onTextSelected?(text, screenPoint, false)
                }
            }
        }
    }

    private func inspectAccessibilitySelection() -> AccessibilitySelectionResult {
        let systemWide = AXUIElementCreateSystemWide()
        var focusedObj: CFTypeRef?
        let focusErr = AXUIElementCopyAttributeValue(systemWide, kAXFocusedUIElementAttribute as CFString, &focusedObj)
        guard focusErr == .success, let focused = focusedObj else { return .unavailable }

        let focusedElement = focused as! AXUIElement

        // If focused element is a non-text UI control, nothing is selected
        var roleObj: CFTypeRef?
        if AXUIElementCopyAttributeValue(focusedElement, kAXRoleAttribute as CFString, &roleObj) == .success,
           let role = roleObj as? String,
           Self.nonTextAXRoles.contains(role) {
            return .definitelyEmpty
        }

        // 1. Primary Accessibility attribute: kAXSelectedTextAttribute
        var selectedTextObj: CFTypeRef?
        let textErr = AXUIElementCopyAttributeValue(focusedElement, kAXSelectedTextAttribute as CFString, &selectedTextObj)
        if textErr == .success, let str = selectedTextObj as? String {
            return str.isEmpty ? .definitelyEmpty : .text(str)
        }

        // 2. Secondary Accessibility attribute: kAXSelectedTextRangeAttribute -> stringForRange
        var rangeObj: CFTypeRef?
        let rangeErr = AXUIElementCopyAttributeValue(focusedElement, kAXSelectedTextRangeAttribute as CFString, &rangeObj)
        if rangeErr == .success, let rangeVal = rangeObj {
            var cfRange = CFRange(location: 0, length: 0)
            if CFGetTypeID(rangeVal) == AXValueGetTypeID(),
               AXValueGetValue(rangeVal as! AXValue, .cfRange, &cfRange) {
                if cfRange.length == 0 {
                    return .definitelyEmpty
                }
            }
            var rangedStrObj: CFTypeRef?
            let strErr = AXUIElementCopyParameterizedAttributeValue(
                focusedElement,
                kAXStringForRangeParameterizedAttribute as CFString,
                rangeVal,
                &rangedStrObj
            )
            if strErr == .success, let str = rangedStrObj as? String {
                return str.isEmpty ? .definitelyEmpty : .text(str)
            }
        }

        return .unavailable
    }

    func readSelectedTextViaAccessibility() -> String? {
        if case .text(let str) = inspectAccessibilitySelection() {
            return str
        }
        return nil
    }

    /// Smart Copy: tries native Cmd+C first; if webpage blocks copy (oncopy / preventDefault),
    /// forcibly writes the Accessibility-extracted text straight to the clipboard!
    func performSmartCopy(fallbackText: String, completion: @escaping (Bool) -> Void) {
        let pb = NSPasteboard.general
        let beforeCount = pb.changeCount

        let source = CGEventSource(stateID: .combinedSessionState)
        let cKeyCode: CGKeyCode = 8 // kVK_ANSI_C
        if let keyDown = CGEvent(keyboardEventSource: source, virtualKey: cKeyCode, keyDown: true),
           let keyUp = CGEvent(keyboardEventSource: source, virtualKey: cKeyCode, keyDown: false) {
            keyDown.flags = .maskCommand
            keyUp.flags = .maskCommand
            keyDown.post(tap: .cghidEventTap)
            keyUp.post(tap: .cghidEventTap)
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
            let copiedByDefault = (pb.changeCount != beforeCount) &&
                !(pb.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)

            if copiedByDefault {
                completion(false) // standard Cmd+C succeeded
            } else {
                // Webpage blocked default Cmd+C -> Force-copy via Accessibility text
                let axFresh = self.readSelectedTextViaAccessibility()?.trimmingCharacters(in: .whitespacesAndNewlines)
                let finalText = (axFresh?.isEmpty == false ? axFresh! : fallbackText)
                pb.clearContents()
                pb.setString(finalText, forType: .string)
                completion(true) // force-copy succeeded
            }
        }
    }

    private func readSelectedTextViaClipboardFallback(completion: @escaping (String?) -> Void) {
        // Prevent ClipboardHistoryStore from recording this temporary internal Cmd+C probe
        ClipboardHistoryStore.shared.suppressTemporarily(for: 0.65)

        let pb = NSPasteboard.general
        let previousChangeCount = pb.changeCount
        let previousString = pb.string(forType: .string)

        // Synthesize Cmd+C
        let source = CGEventSource(stateID: .combinedSessionState)
        let cKeyCode: CGKeyCode = 8 // kVK_ANSI_C
        guard let keyDown = CGEvent(keyboardEventSource: source, virtualKey: cKeyCode, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: source, virtualKey: cKeyCode, keyDown: false) else {
            completion(nil)
            return
        }
        keyDown.flags = .maskCommand
        keyUp.flags = .maskCommand
        keyDown.post(tap: .cghidEventTap)
        keyUp.post(tap: .cghidEventTap)

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) {
            let newCount = pb.changeCount
            guard newCount != previousChangeCount else {
                ClipboardHistoryStore.shared.syncChangeCount()
                completion(nil)
                return
            }
            let copied = pb.string(forType: .string)
            // Restore previous string clipboard if there was one
            if let prev = previousString {
                pb.clearContents()
                pb.setString(prev, forType: .string)
            }
            ClipboardHistoryStore.shared.syncChangeCount()
            completion(copied)
        }
    }
}
