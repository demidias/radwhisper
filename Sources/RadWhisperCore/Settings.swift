import Foundation

/// Configuration complète. Chaque valeur a un défaut : le fichier utilisateur
/// est fusionné récursivement par-dessus (`AppSettings.load`), donc une clé
/// absente ne casse jamais le chargement.
public struct AppSettings: Codable, Sendable, Equatable {
    public var general = General()
    public var stt = STT()
    public var audio = Audio()
    public var raccourcis = Raccourcis()
    public var injection = Injection()
    public var postprocess = PostProcess()
    public var llm = LLM()
    public var iaExterne = IAExterne()
    public var hid = HID()
    public var dicteeContinue = DicteeContinue()
    public var profils: [String: Profile] = [:]

    public init() {}

    enum CodingKeys: String, CodingKey {
        case general, stt, audio, raccourcis, injection, postprocess, llm, hid, profils
        case iaExterne = "ia_externe", dicteeContinue = "dictee_continue"
    }

    public struct General: Codable, Sendable, Equatable {
        public var journaliserTexte = false
        public var sons = true
        public var tailleHistorique = 10
        enum CodingKeys: String, CodingKey {
            case journaliserTexte = "journaliser_texte", sons, tailleHistorique = "taille_historique"
        }
    }

    public struct STT: Codable, Sendable, Equatable {
        public var modele = "large-v3-v20240930_turbo"
        public var langue = "fr"
        public var horsLigne = false
        public var vocabulaireCommePrompt = true
        public var dureeMin = 0.35
        public var seuilSilence = 0.004
        /// Longueur maximale (caractères) du vocabulaire donné à Whisper ; 0 = aucun
        public var promptMaxCaracteres = 600
        /// "neural" (moteur neuronal) ou "gpu" (processeur graphique)
        public var calculEncodeur = "neural"
        public var calculDecodeur = "neural"
        enum CodingKeys: String, CodingKey {
            case modele, langue, horsLigne = "hors_ligne", vocabulaireCommePrompt = "vocabulaire_comme_prompt"
            case dureeMin = "duree_min", seuilSilence = "seuil_silence"
            case promptMaxCaracteres = "prompt_max_caracteres"
            case calculEncodeur = "calcul_encodeur", calculDecodeur = "calcul_decodeur"
        }

        /// Réglage de vitesse effectif (config.json, sauf réglage optimisé choisi dans l'atelier).
        public func speed(override: SpeedChoice?) -> SpeedChoice {
            override ?? SpeedChoice(promptMax: vocabulaireCommePrompt ? promptMaxCaracteres : 0,
                                    encodeur: calculEncodeur, decodeur: calculDecodeur)
        }
    }

    /// Réglages qui influent sur la vitesse de reconnaissance.
    public struct SpeedChoice: Codable, Sendable, Equatable, Hashable {
        /// Vocabulaire donné à Whisper (caractères ; 0 = aucun)
        public var promptMax: Int
        /// "neural" ou "gpu"
        public var encodeur: String
        public var decodeur: String

        public init(promptMax: Int, encodeur: String, decodeur: String) {
            self.promptMax = promptMax
            self.encodeur = encodeur
            self.decodeur = decodeur
        }

        public var label: String {
            let p = promptMax == 0 ? "sans vocabulaire" : "vocabulaire \(promptMax) car."
            func u(_ s: String) -> String { s == "gpu" ? "GPU" : "moteur neuronal" }
            return "\(p) · encodeur \(u(encodeur)) · décodeur \(u(decodeur))"
        }
    }

    public struct Audio: Codable, Sendable, Equatable {
        public var peripherique = ""
        public var toujoursOuvert = false
        public var prerollMs = 300
        /// "aucun", "doux" ou "fort"
        public var reductionBruit = "doux"
        public var passeHaut = true
        public var normaliser = true
        enum CodingKeys: String, CodingKey {
            case peripherique, toujoursOuvert = "toujours_ouvert", prerollMs = "preroll_ms"
            case reductionBruit = "reduction_bruit", passeHaut = "passe_haut", normaliser
        }

        /// Options de nettoyage ; `strength` remplace reduction_bruit (choix du menu).
        public func cleanupOptions(strength: String? = nil) -> AudioCleanup.Options {
            AudioCleanup.Options(highPass: passeHaut,
                                 noiseReduction: AudioCleanup.Strength(rawValue: strength ?? reductionBruit) ?? .doux,
                                 normalize: normaliser)
        }
    }

    public struct Raccourcis: Codable, Sendable, Equatable {
        public var mode = "maintenir"
        public var dicter = "alt_droite"
        public var champSuivant = "ctrl+alt+n"
        public var champPrecedent = "ctrl+alt+p"
        public var annuler = "echap"
        public var recoller = "ctrl+alt+v"
        public var corrigerSelection = "ctrl+alt+c"
        enum CodingKeys: String, CodingKey {
            case mode, dicter, champSuivant = "champ_suivant", champPrecedent = "champ_precedent", annuler, recoller
            case corrigerSelection = "corriger_selection"
        }
    }

    public struct Injection: Codable, Sendable, Equatable {
        public var delaiRestaurationMs = 300
        public var bloquerSiAppChangee = true
        public var contexteCurseur = true
        public var selectionnerPremierChamp = true
        enum CodingKeys: String, CodingKey {
            case delaiRestaurationMs = "delai_restauration_ms", bloquerSiAppChangee = "bloquer_si_app_changee"
            case contexteCurseur = "contexte_curseur", selectionnerPremierChamp = "selectionner_premier_champ"
        }
    }

    public struct PostProcess: Codable, Sendable, Equatable {
        public var commandesVocales = true
        public var ponctuationWhisper = "auto"
        public var pointSeul = true
        public var supprimerHesitations = true
        public var majuscules = true
        public var espacePonctuationHaute = "insecable"
        /// Corrige l'orthographe des termes médicaux (dictionnaire de radiologie)
        public var orthographeMedicale = true
        /// Corrige les homophones d'après le contexte (et/est, a/à, ou/où…)
        public var homophones = true
        public init() {}
        enum CodingKeys: String, CodingKey {
            case orthographeMedicale = "orthographe_medicale", homophones
            case commandesVocales = "commandes_vocales", ponctuationWhisper = "ponctuation_whisper"
            case pointSeul = "point_seul", supprimerHesitations = "supprimer_hesitations", majuscules
            case espacePonctuationHaute = "espace_ponctuation_haute"
        }
    }

    public struct LLM: Codable, Sendable, Equatable {
        public var actif = false
        public var url = "http://127.0.0.1:8080/v1/chat/completions"
        public var modele = "mlx-community/Qwen2.5-7B-Instruct-4bit"
        public var timeoutS = 8.0
        public var gardeFous = true
        public var style = "neutre"
        enum CodingKeys: String, CodingKey {
            case actif, url, modele, timeoutS = "timeout_s", gardeFous = "garde_fous", style
        }
    }

    /// IA externe (API Claude d'Anthropic) : génération et amélioration de
    /// comptes rendus, correction de la sortie de Whisper. Rien n'est envoyé
    /// sans clé API ni sans action de votre part ; `actif: false` interdit
    /// toute connexion.
    public struct IAExterne: Codable, Sendable, Equatable {
        public var actif = true
        public var url = "https://api.anthropic.com/v1/messages"
        public var modele = "claude-haiku-5-5"
        public var delaiS = 30.0
        /// Corriger chaque dictée par l'IA externe (aussi réglable dans le menu et par profil)
        public var correctionDictee = false
        public var gardeFous = true
        /// Envoyer le vocabulaire du lexique (termes de référence)
        public var envoyerLexique = true
        /// Nombre de comptes rendus « modèles de style » envoyés (0 à 5)
        public var exemplesStyle = 3
        enum CodingKeys: String, CodingKey {
            case actif, url, modele, delaiS = "delai_s", correctionDictee = "correction_dictee"
            case gardeFous = "garde_fous", envoyerLexique = "envoyer_lexique", exemplesStyle = "exemples_style"
        }
    }

    /// Dictée « au fil de l'eau » : le texte est inséré à chaque pause,
    /// pendant que l'on continue à parler.
    public struct DicteeContinue: Codable, Sendable, Equatable {
        public var actif = false
        /// Pause (ms) après laquelle la phrase en cours est insérée
        public var pauseMs = 700
        /// Morceau sans pause plus long que ceci (s) : coupé au moment le plus calme
        public var dureeMaxS = 20.0
        /// Aperçu du texte en cours de dictée dans l'indicateur
        public var apercu = true
        enum CodingKeys: String, CodingKey {
            case actif, pauseMs = "pause_ms", dureeMaxS = "duree_max_s", apercu
        }
    }

    public struct HID: Codable, Sendable, Equatable {
        public var actif = false
        public var vendorId = 0x0911
        public var productId = 0
        public var exclusif = false
        public var boutons: [String: String] = [:]
        enum CodingKeys: String, CodingKey {
            case actif, vendorId = "vendor_id", productId = "product_id", exclusif, boutons
        }
    }

    /// Surcharge par application : chaque champ nil garde la valeur globale.
    public struct Profile: Codable, Sendable, Equatable {
        public var commandesVocales: Bool?
        public var ponctuationWhisper: String?
        public var pointSeul: Bool?
        public var supprimerHesitations: Bool?
        public var majuscules: Bool?
        public var espacePonctuationHaute: String?
        public var llmActif: Bool?
        public var style: String?
        public var iaExterneDictee: Bool?
        public init() {}
        enum CodingKeys: String, CodingKey {
            case commandesVocales = "commandes_vocales", ponctuationWhisper = "ponctuation_whisper"
            case pointSeul = "point_seul", supprimerHesitations = "supprimer_hesitations", majuscules
            case espacePonctuationHaute = "espace_ponctuation_haute", llmActif = "llm_actif", style
            case iaExterneDictee = "ia_externe_dictee"
        }
    }

    // MARK: - Réglages effectifs

    /// Réglages de traitement pour l'application au premier plan.
    public func effective(for bundleID: String?) -> EffectiveSettings {
        var e = EffectiveSettings(post: postprocess, llmEnabled: llm.actif, style: llm.style)
        e.cloudEnabled = iaExterne.actif && iaExterne.correctionDictee
        guard let id = bundleID, let p = profils[id] else { return e }
        if let v = p.commandesVocales { e.post.commandesVocales = v }
        if let v = p.ponctuationWhisper { e.post.ponctuationWhisper = v }
        if let v = p.pointSeul { e.post.pointSeul = v }
        if let v = p.supprimerHesitations { e.post.supprimerHesitations = v }
        if let v = p.majuscules { e.post.majuscules = v }
        if let v = p.espacePonctuationHaute { e.post.espacePonctuationHaute = v }
        if let v = p.llmActif { e.llmEnabled = v }
        if let v = p.style { e.style = v }
        if let v = p.iaExterneDictee { e.cloudEnabled = iaExterne.actif && v }
        return e
    }

    // MARK: - Chargement

    public enum LoadError: Error, CustomStringConvertible {
        case invalidJSON(String)
        public var description: String {
            switch self { case .invalidJSON(let m): return "config.json invalide : \(m)" }
        }
    }

    /// Décode un JSON « avec commentaires » (lignes `//`) fusionné sur les défauts.
    public static func load(jsonc: String) throws -> AppSettings {
        let userObj: Any
        do {
            userObj = try JSONSerialization.jsonObject(with: Data(stripComments(jsonc).utf8))
        } catch {
            throw LoadError.invalidJSON("\(error.localizedDescription)")
        }
        guard let user = userObj as? [String: Any] else { throw LoadError.invalidJSON("objet racine attendu") }
        let defaultsData = try JSONEncoder().encode(AppSettings())
        let defaults = try JSONSerialization.jsonObject(with: defaultsData) as! [String: Any]
        let merged = deepMerge(defaults, user)
        let data = try JSONSerialization.data(withJSONObject: merged)
        do {
            return try JSONDecoder().decode(AppSettings.self, from: data)
        } catch {
            throw LoadError.invalidJSON("\(error)")
        }
    }

    /// Retire les lignes de commentaire `//` (hors chaînes : seules les lignes
    /// dont le premier caractère non blanc est `//` sont retirées).
    public static func stripComments(_ s: String) -> String {
        s.split(separator: "\n", omittingEmptySubsequences: false)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
    }

    static func deepMerge(_ base: [String: Any], _ over: [String: Any]) -> [String: Any] {
        var out = base
        for (k, v) in over {
            if let bv = out[k] as? [String: Any], let ov = v as? [String: Any] {
                out[k] = deepMerge(bv, ov)
            } else {
                out[k] = v
            }
        }
        return out
    }
}

public struct EffectiveSettings: Sendable, Equatable {
    public var post: AppSettings.PostProcess
    public var llmEnabled: Bool
    public var style: String
    /// Correction de la dictée par l'IA externe
    public var cloudEnabled = false
    public init(post: AppSettings.PostProcess = .init(), llmEnabled: Bool = false, style: String = "neutre") {
        self.post = post
        self.llmEnabled = llmEnabled
        self.style = style
    }

    /// Caractère d'espace placé avant ; : ! ? » et après «
    public var highSpace: String {
        switch post.espacePonctuationHaute {
        case "insecable_fine": return "\u{202F}"
        case "normale": return " "
        case "aucune": return ""
        default: return "\u{00A0}"
        }
    }
}
