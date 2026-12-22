import AppKit
import ApplicationServices

/// Identifies the field that owned a user-initiated selection operation.
/// Queries run outside the keyboard tap, so an unresponsive app cannot stall physical input.
struct FocusToken {
    let pid: pid_t
    let element: AXUIElement

    private static let envLock = NSLock()
    private static var cachedFrontmostPID: pid_t?
    private static var cachedSecureInput = false

    static func updateEnvironment(frontmostPID: pid_t?, secureInput: Bool) {
        envLock.lock()
        cachedFrontmostPID = frontmostPID
        cachedSecureInput = secureInput
        envLock.unlock()
    }

    private static func resolveFrontmostPID() -> pid_t? {
        if Thread.isMainThread {
            let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier
            envLock.lock()
            cachedFrontmostPID = pid
            envLock.unlock()
            return pid
        }
        envLock.lock()
        let pid = cachedFrontmostPID
        envLock.unlock()
        return pid
    }

    private static func resolveSecureInput() -> Bool {
        if Thread.isMainThread {
            let enabled = SecureInput.isEnabled
            envLock.lock()
            cachedSecureInput = enabled
            envLock.unlock()
            return enabled
        }
        envLock.lock()
        let enabled = cachedSecureInput
        envLock.unlock()
        return enabled
    }

    static func capture(expectedPID: pid_t? = nil, timeout: Float = 0.15) -> FocusToken? {
        guard !resolveSecureInput(),
              let pid = resolveFrontmostPID(),
              expectedPID == nil || expectedPID == pid else { return nil }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, timeout)
        var focused: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
              let focused, CFGetTypeID(focused) == AXUIElementGetTypeID() else { return nil }
        return FocusToken(pid: pid, element: focused as! AXUIElement)
    }

    /// Chromium and Electron apps (Claude, Slack, VS Code) build their accessibility tree only
    /// for assistive tools: without it the focused field and its caret cannot be read.
    /// AXManualAccessibility asks for the tree without AXEnhancedUserInterface's window side effects.
    @discardableResult
    static func exposeWebContent(pid: pid_t) -> Bool {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.15)
        return AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue) == .success
    }

    /// Excludes system Secure Input and Accessibility fields explicitly marked secure.
    var canReadText: Bool {
        guard !Self.resolveSecureInput() else { return false }
        AXUIElementSetMessagingTimeout(element, 0.04)
        for key in [kAXSubroleAttribute, kAXRoleAttribute] {
            var value: CFTypeRef?
            let result = AXUIElementCopyAttributeValue(element, key as CFString, &value)
            if result == .success {
                if (value as? String)?.localizedCaseInsensitiveContains("secure") == true { return false }
            } else if result != .attributeUnsupported && result != .noValue {
                return false
            }
        }
        return true
    }

    func matchesTextBeforeCaret(_ text: String) -> Bool {
        AXUIElementSetMessagingTimeout(element, 0.04)
        let length = text.utf16.count
        guard length > 0, canReadText, isCurrent(), let caret = selectionRange(),
              caret.length == 0, caret.location >= length else { return false }
        var range = CFRange(location: caret.location - length, length: length)
        guard let value = AXValueCreate(.cfRange, &range) else { return false }
        var preceding: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(element, kAXStringForRangeParameterizedAttribute as CFString,
                                                         value, &preceding) == .success,
              let found = preceding as? String,
              found.utf16.elementsEqual(text.utf16),
              let current = selectionRange(), current.location == caret.location, current.length == 0 else { return false }
        return !Self.resolveSecureInput() && isCurrent()
    }

    /// Reads the exact `length` UTF-16 units immediately preceding an empty insertion point,
    /// used to detect when macOS auto-capitalized the first letter of a freshly typed word.
    func textBeforeCaret(utf16Length length: Int) -> String? {
        AXUIElementSetMessagingTimeout(element, 0.02)
        guard length > 0, canReadText, let caret = selectionRange(),
              caret.length == 0, caret.location >= length else { return nil }
        var range = CFRange(location: caret.location - length, length: length)
        guard let value = AXValueCreate(.cfRange, &range) else { return nil }
        var preceding: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(element, kAXStringForRangeParameterizedAttribute as CFString,
                                                         value, &preceding) == .success,
              let found = preceding as? String, found.utf16.count == length else { return nil }
        return found
    }

    /// True when the caret sits between words: nothing or a space/punctuation before it and
    /// nothing or a space after it (an empty chat field, the end of a line). Nil when unreadable.
    func caretIsAtWordBoundary() -> Bool? {
        AXUIElementSetMessagingTimeout(element, 0.04)
        guard canReadText, let caret = selectionRange(), caret.length == 0, caret.location >= 0 else { return nil }
        var countValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXNumberOfCharactersAttribute as CFString, &countValue) == .success,
              let count = (countValue as? NSNumber)?.intValue, caret.location <= count else { return nil }
        func character(at location: Int) -> Character? {
            var range = CFRange(location: location, length: 1)
            guard let value = AXValueCreate(.cfRange, &range) else { return nil }
            var text: CFTypeRef?
            guard AXUIElementCopyParameterizedAttributeValue(element, kAXStringForRangeParameterizedAttribute as CFString,
                                                             value, &text) == .success else { return nil }
            return (text as? String)?.first
        }
        if caret.location > 0 {
            guard let before = character(at: caret.location - 1) else { return nil }
            if before.isLetter || before.isNumber || before == "'" || before == "-" { return false }
        }
        if caret.location < count {
            guard let after = character(at: caret.location) else { return nil }
            if after.isLetter || after.isNumber || after == "'" || after == "-" { return false }
        }
        return isCurrent()
    }

    /// True when a small window around the caret contains `word` (case-insensitive),
    /// used to re-arm retype-restore after the user clicks next to an auto-replaced word.
    func hasWordNearCaret(_ word: String) -> Bool {
        let needle = word.lowercased()
        guard !needle.isEmpty else { return false }
        AXUIElementSetMessagingTimeout(element, 0.04)
        guard canReadText, let caret = selectionRange(), caret.length >= 0, caret.location >= 0 else { return false }
        var countValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXNumberOfCharactersAttribute as CFString, &countValue) == .success,
              let count = (countValue as? NSNumber)?.intValue, caret.location <= count else { return false }
        let start = max(0, caret.location - 32)
        let end = min(count, caret.location + max(caret.length, 32))
        guard end > start else { return false }
        var range = CFRange(location: start, length: end - start)
        guard let value = AXValueCreate(.cfRange, &range) else { return false }
        var rawText: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(element, kAXStringForRangeParameterizedAttribute as CFString,
                                                         value, &rawText) == .success,
              let window = (rawText as? String)?.lowercased() else { return false }
        return window.contains(needle) && isCurrent()
    }

    private func selectionRange() -> CFRange? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var range = CFRange()
        guard AXValueGetValue(value as! AXValue, .cfRange, &range) else { return nil }
        return range
    }

    func isCurrent() -> Bool {
        guard !Self.resolveSecureInput(), Self.resolveFrontmostPID() == pid else { return false }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.15)
        var focused: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
              let focused, CFGetTypeID(focused) == AXUIElementGetTypeID() else { return false }
        return CFEqual(element, focused)
    }
}
