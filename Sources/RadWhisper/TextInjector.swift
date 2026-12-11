import AppKit
import CoreGraphics

/// Insertion au curseur : sauvegarde du presse-papiers, copie du texte,
/// Cmd+V simulé, puis restauration du presse-papiers d'origine.
///
/// Le contenu temporaire est marqué « transitoire » et « confidentiel »
/// (conventions nspasteboard.org) pour que les gestionnaires d'historique du
/// presse-papiers ne l'enregistrent pas.
final class TextInjector {
    private static let transient = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")
    private static let concealed = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")

    func paste(_ text: String, restoreAfterMs: Int) {
        let pb = NSPasteboard.general
        let saved = snapshot(pb)

        pb.clearContents()
        let item = NSPasteboardItem()
        item.setString(text, forType: .string)
        item.setData(Data(), forType: Self.transient)
        item.setData(Data(), forType: Self.concealed)
        pb.writeObjects([item])
        let ours = pb.changeCount

        postCommandV()

        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(max(50, restoreAfterMs))) {
            // Ne restaure pas si l'utilisateur a copié autre chose entre-temps
            guard pb.changeCount == ours else { return }
            pb.clearContents()
            if !saved.isEmpty { pb.writeObjects(saved) }
        }
    }

    /// Copie durable (depuis l'historique), sans restauration.
    func copy(_ text: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
    }

    private func snapshot(_ pb: NSPasteboard) -> [NSPasteboardItem] {
        (pb.pasteboardItems ?? []).map { item in
            let copy = NSPasteboardItem()
            for type in item.types {
                if let d = item.data(forType: type) { copy.setData(d, forType: type) }
            }
            return copy
        }
    }

    private func postCommandV() {
        let src = CGEventSource(stateID: .privateState)
        let vKey: CGKeyCode = 9  // position physique de « V » (identique en AZERTY et QWERTY)
        for down in [true, false] {
            guard let e = CGEvent(keyboardEventSource: src, virtualKey: vKey, keyDown: down) else { continue }
            e.flags = .maskCommand
            e.setIntegerValueField(.eventSourceUserData, value: HotkeyManager.syntheticMarker)
            e.post(tap: .cghidEventTap)
        }
    }
}
