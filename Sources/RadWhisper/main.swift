import AppKit

// Application de barre des menus : pas d'icône dans le Dock (LSUIElement
// dans Info.plist ; la politique « accessory » couvre aussi `swift run`).
MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.run()
}
