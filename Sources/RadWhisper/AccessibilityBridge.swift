import AppKit
import ApplicationServices
import RadWhisperCore

/// Accès à l'élément de texte actif via l'API d'accessibilité :
/// texte avant le curseur, sélection, navigation entre champs [...].
///
/// Fonctionne avec les champs Cocoa (TextEdit, Mail, Notes, Pages), la plupart
/// des navigateurs et Microsoft Word ; certaines applications (Java, Citrix,
/// certains logiciels métier) n'exposent pas leur texte : on se rabat alors
/// sur un comportement sans contexte.
enum AccessibilityBridge {
    private static var enabledPIDs = Set<pid_t>()

    static func focusedElement() -> AXUIElement? {
        // Les apps Electron / Chromium n'exposent l'accessibilité qu'à la demande
        if let app = NSWorkspace.shared.frontmostApplication, !enabledPIDs.contains(app.processIdentifier) {
            let appEl = AXUIElementCreateApplication(app.processIdentifier)
            AXUIElementSetAttributeValue(appEl, "AXManualAccessibility" as CFString, kCFBooleanTrue)
            AXUIElementSetAttributeValue(appEl, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
            enabledPIDs.insert(app.processIdentifier)
        }
        let system = AXUIElementCreateSystemWide()
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(system, kAXFocusedUIElementAttribute as CFString, &value) == .success,
              let v = value, CFGetTypeID(v) == AXUIElementGetTypeID()
        else { return nil }
        return (v as! AXUIElement)
    }

    static func selectedRange(_ el: AXUIElement) -> NSRange? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXSelectedTextRangeAttribute as CFString, &value) == .success,
              let v = value, CFGetTypeID(v) == AXValueGetTypeID()
        else { return nil }
        var r = CFRange()
        guard AXValueGetValue(v as! AXValue, .cfRange, &r) else { return nil }
        return NSRange(location: r.location, length: r.length)
    }

    @discardableResult
    static func setSelectedRange(_ el: AXUIElement, _ range: NSRange) -> Bool {
        var r = CFRange(location: range.location, length: range.length)
        guard let v = AXValueCreate(.cfRange, &r) else { return false }
        return AXUIElementSetAttributeValue(el, kAXSelectedTextRangeAttribute as CFString, v) == .success
    }

    static func value(_ el: AXUIElement) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXValueAttribute as CFString, &value) == .success else { return nil }
        return value as? String
    }

    static func string(_ el: AXUIElement, range: NSRange) -> String? {
        var r = CFRange(location: range.location, length: range.length)
        guard let param = AXValueCreate(.cfRange, &r) else { return nil }
        var value: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(
            el, kAXStringForRangeParameterizedAttribute as CFString, param, &value) == .success
        else { return nil }
        return value as? String
    }

    /// Jusqu'à `maxLength` caractères (UTF-16) avant le curseur.
    /// `""` = curseur en début de champ ; `nil` = inconnu.
    static func textBeforeCursor(maxLength: Int = 120) -> String? {
        guard let el = focusedElement(), let sel = selectedRange(el) else { return nil }
        if sel.location == 0 { return "" }
        let start = max(0, sel.location - maxLength)
        let range = NSRange(location: start, length: sel.location - start)
        if let s = string(el, range: range) { return s }
        guard let full = value(el) as NSString?, NSMaxRange(range) <= full.length else { return nil }
        return full.substring(with: range)
    }

    /// Texte sélectionné dans le champ actif (nil si inaccessible).
    static func selectedText() -> String? {
        guard let el = focusedElement() else { return nil }
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXSelectedTextAttribute as CFString, &value) == .success
        else { return nil }
        return value as? String
    }

    /// Position du curseur dans le champ actif (pour retrouver un modèle inséré).
    static func cursorLocation() -> Int? {
        guard let el = focusedElement() else { return nil }
        return selectedRange(el)?.location
    }

    /// Sélectionne le champ [...] suivant ou précédent. Faux si impossible.
    @discardableResult
    static func selectField(forward: Bool, limitTo: NSRange? = nil) -> Bool {
        guard let el = focusedElement(), let text = value(el), let sel = selectedRange(el),
              let target = TemplateFields.next(in: text, selection: sel, forward: forward, limitTo: limitTo)
        else { return false }
        return setSelectedRange(el, target)
    }
}
