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
    public var lexicon: Lexicon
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
        for name in ["config.json", "lexique.json", "dictionnaire.txt"] {
            let dst = directory.appendingPathComponent(name)
            if !fm.fileExists(atPath: dst.path) {
                try? fm.copyItem(at: src.appendingPathComponent(name), to: dst)
            }
        }
        if !fm.fileExists(atPath: macrosDirectory.path) {
            try? fm.copyItem(at: src.appendingPathComponent("macros"), to: macrosDirectory)
        }
    }

    /// Mot du français courant (correcteur du système, fourni par l'app).
    nonisolated(unsafe) public static var commonWordChecker: (@Sendable (String) -> Bool)?

    /// Dictionnaire de radiologie (fourni avec l'app, mis à jour avec elle),
    /// dictionnaire personnel (dictionnaire.txt) et vocabulaire du lexique.
    public static var userDictionaryURL: URL { directory.appendingPathComponent("dictionnaire.txt") }

    public static func loadSpeller(lexicon: Lexicon) -> MedicalSpeller {
        var terms: [String] = []
        if let src = AppPaths.defaultsDirectory,
           let t = try? String(contentsOf: src.appendingPathComponent("dictionnaire-radiologie.txt"), encoding: .utf8) {
            terms += MedicalSpeller.parse(t)
        }
        if let t = try? String(contentsOf: userDictionaryURL, encoding: .utf8) {
            terms += MedicalSpeller.parse(t)
        }
        terms += lexicon.terms.flatMap { $0.split(separator: " ").map(String.init) }
        var speller = MedicalSpeller(terms: terms)
        speller.isCommonWord = commonWordChecker
        return speller
    }

    /// Correcteur d'homophones : phrases de référence (fournies avec l'app)
    /// et textes validés de l'atelier (comptes rendus, exemples). Vide si
    /// désactivé depuis le menu.
    public static let homophonesDisabledKey = "homophones.desactive"

    public static func loadHomophones() -> HomophoneCorrector {
        if UserDefaults.standard.bool(forKey: homophonesDisabledKey) { return .empty }
        var texts: [String] = []
        if let src = AppPaths.defaultsDirectory,
           let t = try? String(contentsOf: src.appendingPathComponent("phrases-radiologie.txt"), encoding: .utf8) {
            texts += HomophoneCorrector.parse(t)
        }
        let store = TrainingStore(root: trainingDirectory)
        texts += store.loadCorpus().map(\.texte)
        texts += store.samples().map(\.texteEcrit)
        return HomophoneCorrector(texts: texts)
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

        lexicon.speller = loadSpeller(lexicon: lexicon)
        lexicon.homophones = loadHomophones()

        let macros = MacroLibrary.load(directory: macrosDirectory)
        return LoadedConfig(settings: settings, lexicon: lexicon, macros: macros, warnings: warnings)
    }

    public static var trainingDirectory: URL {
        directory.appendingPathComponent("entrainement", isDirectory: true)
    }

    // MARK: IA externe : consignes personnelles et contexte

    public static var instructionsURL: URL { directory.appendingPathComponent("consignes-ia.txt") }

    public static let instructionsTemplate = """
        # Consignes personnelles pour l'IA externe : une par ligne.
        # Les lignes commençant par # sont ignorées. Exemples :
        # Écrire « TDM » et non « scanner ».
        # Conclusion en liste numérotée.
        # Rubriques en majuscules : INDICATION, TECHNIQUE, RÉSULTATS, CONCLUSION.

        """

    public static func loadInstructionsText() -> String {
        (try? String(contentsOf: instructionsURL, encoding: .utf8)) ?? instructionsTemplate
    }

    public static func saveInstructionsText(_ text: String) throws {
        installDefaultsIfNeeded()
        try text.write(to: instructionsURL, atomically: true, encoding: .utf8)
    }

    /// Contexte personnel envoyé à l'IA externe pour un texte donné.
    public static func cloudContext(settings: AppSettings.IAExterne, lexicon: Lexicon, for text: String) -> CloudPrompts.Context {
        let instructions = CloudPrompts.parseInstructions(loadInstructionsText())
        let vocabulary = settings.envoyerLexique ? lexicon.terms : []
        var examples: [String] = []
        if settings.exemplesStyle > 0 {
            let corpus = TrainingStore(root: trainingDirectory).loadCorpus()
            examples = CloudPrompts.selectExamples(from: corpus, for: text, count: settings.exemplesStyle)
        }
        return CloudPrompts.Context(instructions: instructions, vocabulary: vocabulary, examples: examples)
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
