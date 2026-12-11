import Foundation
import RadWhisperCore

public enum AppPaths {
    /// ~/Library/Application Support/RadWhisper (surchargeable : RADWHISPER_DIR)
    public static var supportDirectory: URL {
        if let env = ProcessInfo.processInfo.environment["RADWHISPER_DIR"], !env.isEmpty {
            return URL(fileURLWithPath: (env as NSString).expandingTildeInPath, isDirectory: true)
        }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("RadWhisper", isDirectory: true)
    }

    /// Fichiers par défaut : dans le bundle .app (Contents/Resources/Defaults) ou,
    /// en développement (`swift run`), dans le dossier Defaults du dépôt.
    public static var defaultsDirectory: URL? {
        let fm = FileManager.default
        var candidates: [URL] = []
        if let env = ProcessInfo.processInfo.environment["RADWHISPER_DEFAULTS"] {
            candidates.append(URL(fileURLWithPath: env))
        }
        if let res = Bundle.main.resourceURL { candidates.append(res.appendingPathComponent("Defaults")) }
        // Sources/RadWhisperEngine/ConfigStore.swift → racine du dépôt
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        candidates.append(repo.appendingPathComponent("Defaults"))
        return candidates.first { fm.fileExists(atPath: $0.appendingPathComponent("config.json").path) }
    }
}

/// Configuration utilisateur : config.json, lexique.json, macros/.
public struct LoadedConfig: Sendable {
    public let settings: AppSettings
    public let lexicon: Lexicon
    public let macros: MacroLibrary
    public let warnings: [String]
}

public enum ConfigStore {
    public static var directory: URL { AppPaths.supportDirectory }
    public static var macrosDirectory: URL { directory.appendingPathComponent("macros", isDirectory: true) }

    /// Copie les fichiers par défaut manquants (sans jamais écraser ceux de l'utilisateur).
    public static func installDefaultsIfNeeded() {
        let fm = FileManager.default
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
        guard let src = AppPaths.defaultsDirectory else { return }
        for name in ["config.json", "lexique.json"] {
            let dst = directory.appendingPathComponent(name)
            if !fm.fileExists(atPath: dst.path) {
                try? fm.copyItem(at: src.appendingPathComponent(name), to: dst)
            }
        }
        if !fm.fileExists(atPath: macrosDirectory.path) {
            try? fm.copyItem(at: src.appendingPathComponent("macros"), to: macrosDirectory)
        }
    }

    public static func load() -> LoadedConfig {
        installDefaultsIfNeeded()
        var warnings: [String] = []

        var settings = AppSettings()
        if let s = try? String(contentsOf: directory.appendingPathComponent("config.json"), encoding: .utf8) {
            do { settings = try AppSettings.load(jsonc: s) } catch { warnings.append("\(error)") }
        }

        var lexicon = Lexicon.empty
        if let d = try? Data(contentsOf: directory.appendingPathComponent("lexique.json")) {
            do { lexicon = try Lexicon(jsonData: d) } catch { warnings.append("lexique.json invalide : \(error)") }
        }

        let macros = MacroLibrary.load(directory: macrosDirectory)
        return LoadedConfig(settings: settings, lexicon: lexicon, macros: macros, warnings: warnings)
    }

    public static var trainingDirectory: URL {
        directory.appendingPathComponent("entrainement", isDirectory: true)
    }

    /// Ajoute (ou remplace) une entrée « remplacements » de lexique.json.
    public static func addReplacement(from: String, to: String) throws {
        installDefaultsIfNeeded()
        let url = directory.appendingPathComponent("lexique.json")
        var obj: [String: Any] = [:]
        if let d = try? Data(contentsOf: url),
           let o = try JSONSerialization.jsonObject(with: d) as? [String: Any] { obj = o }
        var repl = obj["remplacements"] as? [String: String] ?? [:]
        repl[from.lowercased()] = to
        obj["remplacements"] = repl
        let data = try JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        try data.write(to: url, options: .atomic)
    }
}
