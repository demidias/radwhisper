import Foundation
import RadWhisperCore

/// Rapport écrit par l'entraînement (models/<nom>/rapport.json).
public struct TrainingReport: Codable, Sendable, Equatable {
    public struct Example: Codable, Sendable, Equatable {
        public var attendu: String
        public var avant: String
        public var apres: String
    }
    public var nom: String
    public var base: String?
    public var date: String?
    public var echantillonsEntrainement: Int?
    public var echantillonsControle: Int?
    public var minutesAudio: Double?
    public var passes: Double?
    public var werAvant: Double
    public var werApres: Double
    public var ameliore: Bool
    public var installe: Bool
    public var dureeMin: Double?
    public var message: String?
    public var exemples: [Example]?
    /// Contrôle sur le banc d'essai (et non sur un tirage au hasard)
    public var bancEssai: Bool?
    /// Exemples entraînés sur l'audio nettoyé comme en dictée
    public var audioNettoye: Int?
    public var gravesAvant: Int?
    public var gravesApres: Int?
    public var motsCritiques: Int?
    public var erreursGraves: [CriticalErrors.Erreur]?
    /// Mesure de chaque passe sur la validation (meilleure passe gardée)
    public struct Pass: Codable, Sendable, Equatable {
        public var passe: Int
        public var wer: Double
        public var graves: Int
    }
    public var validation: [Pass]?
    public var passeRetenue: Int?
    public var echantillonsValidation: Int?
    public var echantillonsSynthese: Int?
    /// Entraîné et mesuré avec l'amorce de dictée (vocabulaire)
    public var amorce: Bool?
    public var augmentation: Bool?

    enum CodingKeys: String, CodingKey {
        case validation, amorce, augmentation
        case passeRetenue = "passe_retenue", echantillonsValidation = "echantillons_validation"
        case echantillonsSynthese = "echantillons_synthese"
        case nom, base, date, passes, ameliore, installe, message, exemples
        case bancEssai = "banc_essai", audioNettoye = "audio_nettoye"
        case gravesAvant = "graves_avant", gravesApres = "graves_apres"
        case motsCritiques = "mots_critiques", erreursGraves = "erreurs_graves"
        case echantillonsEntrainement = "echantillons_entrainement"
        case echantillonsControle = "echantillons_controle"
        case minutesAudio = "minutes_audio"
        case werAvant = "wer_avant"
        case werApres = "wer_apres"
        case dureeMin = "duree_min"
    }

    /// « 12,4 % → 7,9 % d'erreurs »
    public var summary: String {
        if werAvant == 0 && werApres == 0 { return "mesure : voir le banc d'essai" }
        var t = String(format: "%.1f %% → %.1f %% de mots erronés", werAvant * 100, werApres * 100)
            .replacingOccurrences(of: ".", with: ",")
        if let a = gravesAvant, let b = gravesApres { t += " · erreurs graves \(a) → \(b)" }
        return t
    }
}

/// Modèles personnalisés produits par l'atelier, et choix du modèle actif.
///
/// Le modèle actif est mémorisé dans les préférences (et non dans
/// config.json, pour ne pas réécrire ce fichier commenté). S'il disparaît,
/// on revient au modèle de config.json.
public enum ModelCatalog {
    public struct PersonalModel: Identifiable, Sendable, Equatable {
        public let name: String
        public let folder: URL
        public let report: TrainingReport?
        public var id: String { name }
    }

    public static let prefix = "perso-"
    private static let activeKey = "modele.actif"

    /// Modèle à charger : le modèle personnalisé choisi s'il existe, sinon celui de config.json.
    public static func activeModel(configured: String) -> String {
        if let s = UserDefaults.standard.string(forKey: activeKey), !s.isEmpty,
           Transcriber.localFolder(for: s) != nil {
            return s
        }
        return configured
    }

    /// nil = revenir au modèle de config.json.
    public static func setActive(_ name: String?) {
        if let name { UserDefaults.standard.set(name, forKey: activeKey) }
        else { UserDefaults.standard.removeObject(forKey: activeKey) }
    }

    public static func personalModels() -> [PersonalModel] {
        let fm = FileManager.default
        let dir = Transcriber.modelsDirectory
        guard let names = try? fm.contentsOfDirectory(atPath: dir.path) else { return [] }
        return names.filter { $0.hasPrefix(prefix) && !$0.hasSuffix(".chemin") }
            .compactMap { name -> PersonalModel? in
                guard let folder = Transcriber.localFolder(for: name).map({ URL(fileURLWithPath: $0) }) else { return nil }
                let report = (try? Data(contentsOf: folder.appendingPathComponent("rapport.json")))
                    .flatMap { try? JSONDecoder().decode(TrainingReport.self, from: $0) }
                return PersonalModel(name: name, folder: folder, report: report)
            }
            .sorted { $0.name > $1.name }
    }

    public static func delete(_ name: String) {
        guard name.hasPrefix(prefix) else { return }
        let fm = FileManager.default
        if let folder = Transcriber.localFolder(for: name) { try? fm.removeItem(atPath: folder) }
        try? fm.removeItem(at: Transcriber.modelsDirectory.appendingPathComponent("\(name).chemin"))
        if UserDefaults.standard.string(forKey: activeKey) == name { setActive(nil) }
    }

    /// Scripts d'entraînement : dans le bundle (Contents/Resources/training)
    /// ou, en développement, dans le dossier training du dépôt.
    public static var trainingScriptsDirectory: URL? {
        let fm = FileManager.default
        var candidates: [URL] = []
        if let res = Bundle.main.resourceURL { candidates.append(res.appendingPathComponent("training")) }
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        candidates.append(repo.appendingPathComponent("training"))
        return candidates.first { fm.fileExists(atPath: $0.appendingPathComponent("run.sh").path) }
    }
}
