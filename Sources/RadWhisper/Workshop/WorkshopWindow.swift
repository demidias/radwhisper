import AppKit
import SwiftUI

/// Fenêtre de l'atelier. RadWhisper est une app de barre des menus : on
/// devient une app « normale » le temps que la fenêtre est ouverte (pour avoir
/// le focus clavier et une entrée dans Cmd+Tab), puis on redevient discret.
@MainActor
final class WorkshopWindowController: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    private var model: WorkshopModel?
    private let controller: DictationController

    init(controller: DictationController) {
        self.controller = controller
    }

    /// Compte rendu corrigé sélectionné dans un autre logiciel : ouvre
    /// l'atelier et cherche les dictées correspondantes.
    func importCorrected(_ text: String) {
        show(tab: .dictation)
        model?.importCorrected([text])
    }

    /// Arrête un entraînement en cours (à la fermeture de l'application).
    func shutdown() { model?.training.cancel() }

    func show(tab: WorkshopModel.Tab? = nil) {
        if window == nil {
            let m = WorkshopModel(controller: controller)
            let w = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 980, height: 660),
                styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
            w.title = "RadWhisper — Atelier d'entraînement"
            w.contentViewController = NSHostingController(rootView: WorkshopView(model: m))
            w.isReleasedWhenClosed = false
            w.delegate = self
            w.center()
            window = w
            model = m
        }
        model?.reload()
        if let tab { model?.tab = tab }
        controller.workshopHotkey = { [weak self] key in
            guard let self, self.window?.isKeyWindow == true else { return }
            self.model?.handleKey(key)
        }
        installMainMenuIfNeeded()
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        model?.cancelRecording()
        model?.stopPlayback()
        controller.workshopHotkey = nil
        NSApp.setActivationPolicy(.accessory)
    }

    /// Menu principal minimal : indispensable pour Cmd+C / Cmd+V / Cmd+Z
    /// dans les champs de texte de l'atelier.
    private func installMainMenuIfNeeded() {
        guard NSApp.mainMenu == nil || NSApp.mainMenu?.items.isEmpty == true else { return }
        let main = NSMenu()

        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Fermer la fenêtre", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        appMenu.addItem(withTitle: "Quitter RadWhisper", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        main.addItem(appItem)

        let editItem = NSMenuItem()
        let edit = NSMenu(title: "Édition")
        edit.addItem(withTitle: "Annuler", action: Selector(("undo:")), keyEquivalent: "z")
        let redo = edit.addItem(withTitle: "Rétablir", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(.separator())
        edit.addItem(withTitle: "Couper", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copier", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Coller", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Tout sélectionner", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit
        main.addItem(editItem)

        NSApp.mainMenu = main
    }
}
