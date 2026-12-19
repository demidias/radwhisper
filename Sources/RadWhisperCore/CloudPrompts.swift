import Foundation

/// Consignes envoyées à l'IA externe et lecture de ses réponses (logique pure,
/// testable sans réseau).
public enum CloudPrompts {

    public enum Task: Sendable, Equatable {
        /// Sortie de Whisper (ou sélection) : corriger et mettre en forme, sans rien changer au fond.
        case correct(style: String)
        /// Compte rendu fourni : améliorer la rédaction et la mise en page.
        case improve
        /// Comptes rendus fictifs pour l'entraînement.
        case generate(type: String, subject: String, count: Int)
    }

    public static let reportSeparator = "=====FIN====="

    /// Personnalisation envoyée avec chaque demande : consignes du médecin,
    /// vocabulaire du lexique et comptes rendus modèles (forme uniquement).
    public struct Context: Sendable, Equatable {
        public var instructions: [String]
        public var vocabulary: [String]
        public var examples: [String]
        public init(instructions: [String] = [], vocabulary: [String] = [], examples: [String] = []) {
            self.instructions = instructions
            self.vocabulary = vocabulary
            self.examples = examples
        }
        public static let none = Context()
        public var isEmpty: Bool { instructions.isEmpty && vocabulary.isEmpty && examples.isEmpty }
    }

    /// Limites : le contexte est renvoyé à chaque appel (latence, coût).
    public static let maxVocabulary = 400
    public static let maxExampleCharacters = 3000
    public static let maxExamples = 5

    /// Langue : toujours le français de France.
    private static let french = """
        Langue : le texte est rédigé en FRANÇAIS (France), par un radiologue français, pour des \
        patients et des confrères français. Réponds exclusivement en français, avec l'orthographe, \
        la grammaire, la typographie (virgule décimale) et la terminologie médicale françaises. \
        Ne traduis jamais le texte et ne le passe pas en anglais ; n'emploie un terme anglais que \
        s'il est consacré dans les comptes rendus français (sigles, séquences IRM, classifications : \
        T2 FLAIR, BI-RADS, PET-scan…) ou s'il a été dicté tel quel.
        """

    private static let facts = """
        Règles absolues :
        - le texte et ta réponse sont en français : jamais de traduction ;
        - conserve STRICTEMENT toutes les informations médicales : chaque constatation, chaque chiffre, \
        mesure et unité, chaque négation (pas, sans, absence, aucun, ni, non) et la latéralité \
        (droite, gauche, bilatéral) ;
        - n'ajoute AUCUNE constatation, aucun diagnostic, aucune mesure, aucune conclusion absente du texte ;
        - n'invente aucun nom, date ou identifiant ;
        - réponds UNIQUEMENT par le texte final, sans préambule, sans commentaire, sans balises Markdown \
        (pas de **, pas de #).
        """

    /// Usages d'écriture d'un compte rendu de radiologie français.
    private static let conventions = """
        Usages de radiologie à respecter :
        - nomenclature anatomique française exacte et sémiologie propre à chaque modalité \
        (échogénicité en échographie, densité en scanner, signal en IRM) ;
        - étages vertébraux et disques en majuscules avec trait d'union (L4-L5, L5-S1, C6-C7), \
        segments hépatiques en chiffres romains (segment VII), côtes et arcs selon l'usage ;
        - classifications et scores écrits selon leur forme officielle (BI-RADS 4, ACR 3, \
        TI-RADS 3, PI-RADS 2, LI-RADS, Lung-RADS, Bosniak IIF, Fazekas 2, Fleischner) ;
        - séquences et techniques en notation habituelle (T1, T2, T2 FLAIR, diffusion, \
        ADC, T1 Gado, 3D TOF, PDS, iode, temps portal) ;
        - mesures en chiffres avec unité normalisée et espace (12 mm, 3,5 cm, 45 UH), \
        dimensions séparées par « x » (12 x 8 mm), virgule décimale.
        """

    public static func system(_ task: Task, context: Context = .none) -> String {
        base(task) + personalization(task, context)
    }

    static func personalization(_ task: Task, _ c: Context) -> String {
        var p = ""
        if !c.instructions.isEmpty {
            p += "\n\nConsignes personnelles du médecin (à appliquer, sauf si elles contredisent les règles absolues) :\n"
            p += c.instructions.map { "- " + $0 }.joined(separator: "\n")
        }
        if !c.vocabulary.isEmpty {
            p += "\n\nVocabulaire du médecin (orthographe et casse de référence ; un mot entendu proche "
            p += "désigne très probablement l'un de ces termes) :\n"
            p += c.vocabulary.prefix(maxVocabulary).joined(separator: " ; ")
        }
        if !c.examples.isEmpty {
            switch task {
            case .generate:
                p += "\n\nComptes rendus rédigés par le médecin, à imiter pour le style, la structure, "
                p += "la longueur et la mise en page (invente un contenu différent) :"
            default:
                p += "\n\nComptes rendus rédigés par le médecin : modèles de FORME uniquement (style, "
                p += "titres et ordre des rubriques, ponctuation, majuscules, mise en page). "
                p += "N'en reprends JAMAIS le contenu médical : aucune constatation, mesure ou conclusion "
                p += "des modèles ne doit apparaître dans ta réponse."
            }
            for (i, e) in c.examples.prefix(maxExamples).enumerated() {
                p += "\n\n<modele_\(i + 1)>\n\(e)\n</modele_\(i + 1)>"
            }
        }
        return p
    }

    static func base(_ task: Task) -> String {
        switch task {
        case .correct(let style):
            var p = """
                Tu es radiologue senior dans un service d'imagerie français. Tu relis ta propre dictée, \
                transcrite automatiquement par reconnaissance vocale (parfois déjà ponctuée), juste \
                avant de signer : tu la corriges avec tes connaissances de radiologue, comme seul un \
                spécialiste peut le faire.
                Ta tâche :
                - rétablir le terme voulu quand la reconnaissance vocale a mal entendu, coupé ou \
                remplacé un mot par un mot courant de sonorité voisine : appuie-toi sur le contexte \
                de l'examen (modalité, région, séquences, sémiologie) pour retrouver le terme \
                anatomique ou radiologique exact (ex. « hypo et cogène » → « hypoéchogène », \
                « les sion » → « lésion », « spondylo listésis » → « spondylolisthésis », \
                « t2 flair » → « T2 FLAIR », « bi rads 3 » → « BI-RADS 3 ») ;
                - quand un mot entendu peut correspondre à plusieurs termes, choisir celui qui est \
                cohérent avec la modalité et l'anatomie décrites ; un terme correctement entendu \
                n'est jamais remplacé par un autre ;
                - corriger l'orthographe, les accords, les homophones (et/est, a/à, ou/où…) et la \
                ponctuation ; supprimer les hésitations, répétitions involontaires et faux départs ;
                - mettre en forme comme un compte rendu de radiologie : phrases nettes et bien \
                ponctuées, rubriques présentes (Indication, Technique, Résultats, \
                Conclusion…) sur leur propre ligne suivies de deux-points.
                Ne reformule pas au-delà du nécessaire : garde le vocabulaire, le style et l'ordre \
                du médecin. En cas de doute entre deux lectures, garde la plus proche du texte \
                dicté. Ne corrige jamais le fond : une incohérence apparente (côté, mesure, \
                conclusion) est laissée telle quelle, c'est au médecin d'en juger.

                """ + french + "\n\n" + conventions + "\n\n" + facts
            if style == "courrier" { p += "\nContexte : courrier à un confrère, garde les formules de politesse." }
            if style == "compte_rendu" { p += "\nContexte : compte rendu d'imagerie ; le style télégraphique est accepté." }
            return p
        case .improve:
            return """
                Tu es radiologue senior et relis un compte rendu d'imagerie en français.
                Ta tâche :
                - améliorer la rédaction : style médical clair et concis, terminologie radiologique \
                exacte, orthographe, accords, ponctuation ;
                - mettre en page de façon classique : titre de l'examen s'il est présent, puis les \
                rubriques (Indication, Technique, Résultats, Conclusion) chacune sur sa ligne suivie \
                de deux-points, une constatation par phrase ou par ligne, une conclusion synthétique \
                reprenant uniquement les éléments déjà décrits.

                """ + french + "\n\n" + conventions + "\n\n" + facts
        case .generate:
            return """
                Tu es radiologue et rédiges des comptes rendus d'imagerie FICTIFS en français, \
                destinés à entraîner un logiciel de reconnaissance vocale.
                - Style réaliste d'un service de radiologie français : rubriques Indication, \
                Technique, Résultats, Conclusion (chacune sur sa ligne suivie de deux-points).
                - Vocabulaire précis et varié, mesures chiffrées avec unités, latéralité, \
                négations (« pas de… », « absence de… »), comme dans de vrais comptes rendus.
                - Aucun nom, date de naissance, identifiant ou lieu réel.
                - Première ligne de chaque compte rendu : son titre (ex. « Scanner thoracique \
                injecté »), sans le mot « Titre ».
                - Sépare les comptes rendus par une ligne contenant exactement \(reportSeparator)
                - Aucun texte avant le premier compte rendu ni après le dernier ; pas de Markdown.

                """ + french
        }
    }

    /// Consignes personnelles (consignes-ia.txt) : une par ligne ; lignes vides
    /// et commentaires « # » ignorés, puces « - » / « • » retirées.
    public static func parseInstructions(_ text: String) -> [String] {
        text.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("#") }
            .map { line in
                var l = Substring(line)
                while let f = l.first, "-•*".contains(f) { l = l.dropFirst() }
                return l.trimmingCharacters(in: .whitespaces)
            }
            .filter { !$0.isEmpty }
    }

    /// Choisit les comptes rendus modèles : ceux marqués « modèle de style »,
    /// du même type d'examen que le texte d'abord, puis les plus récents.
    public static func selectExamples(from reports: [CorpusReport], for text: String, count: Int) -> [String] {
        let n = max(0, min(maxExamples, count))
        guard n > 0 else { return [] }
        let type = CorpusReport.guessType(title: "", text: text)
        let candidates = reports.filter {
            $0.modeleStyle == true && !$0.texte.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        let sorted = candidates.sorted { a, b in
            let sa = (type != "Autre" && a.type == type) ? 1 : 0
            let sb = (type != "Autre" && b.type == type) ? 1 : 0
            return sa != sb ? sa > sb : a.dateAjout > b.dateAjout
        }
        return sorted.prefix(n).map { r in
            var body = r.texte.trimmingCharacters(in: .whitespacesAndNewlines)
            if !r.titre.isEmpty, !body.lowercased().hasPrefix(r.titre.lowercased()) { body = r.titre + "\n" + body }
            return truncate(body, to: maxExampleCharacters)
        }
    }

    /// Coupe à la dernière fin de ligne avant la limite.
    static func truncate(_ s: String, to limit: Int) -> String {
        guard s.count > limit else { return s }
        let head = String(s.prefix(limit))
        if let nl = head.lastIndex(of: "\n"), head.distance(from: head.startIndex, to: nl) > limit / 2 {
            return String(head[..<nl])
        }
        return head
    }

    public static func user(_ task: Task, text: String) -> String {
        switch task {
        case .correct:
            return "Texte dicté en français à corriger et mettre en forme (réponds en français) :\n\n" + text
        case .improve:
            return "Compte rendu en français à améliorer et mettre en page (réponds en français) :\n\n" + text
        case .generate(let type, let subject, let count):
            let n = max(1, min(10, count))
            var s = "Rédige en français \(n) compte\(n > 1 ? "s" : "") rendu\(n > 1 ? "s" : "") d'examen de type « \(type) »"
            let subj = subject.trimmingCharacters(in: .whitespacesAndNewlines)
            s += subj.isEmpty
                ? ", avec des indications et des résultats variés (normaux et pathologiques)."
                : ", sur le thème : \(subj). Varie les situations, les résultats et les longueurs."
            return s
        }
    }

    /// Réglages d'appel adaptés à chaque tâche.
    public static func parameters(_ task: Task, inputLength: Int) -> (maxTokens: Int, effort: String, thinking: Bool) {
        switch task {
        case .correct:
            // Latence minimale : pas de réflexion préalable
            return (max(1024, inputLength * 2), "low", false)
        case .improve:
            return (max(4096, inputLength * 3), "medium", true)
        case .generate(_, _, let count):
            return (min(64_000, 3000 * max(1, count) + 2000), "medium", true)
        }
    }

    public struct GeneratedReport: Equatable, Sendable {
        public let title: String
        public let text: String
    }

    /// Découpe la réponse de génération en comptes rendus (titre = 1re ligne).
    public static func parseGenerated(_ response: String) -> [GeneratedReport] {
        let cleaned = LLMGuard.cleanOutput(response)
            .replacingOccurrences(of: "**", with: "")
        return cleaned.components(separatedBy: reportSeparator)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { $0.count > 40 }
            .map { block in
                var lines = block.components(separatedBy: "\n")
                var title = lines.first?.trimmingCharacters(in: .whitespaces) ?? ""
                title = Rx("^(?:#+\\s*|titre\\s*:\\s*)", caseInsensitive: true).replace(title, "")
                if title.count > 90 { title = String(title.prefix(90)) }
                if lines.count > 1 { lines.removeFirst() }
                let body = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                return GeneratedReport(title: title.isEmpty ? "Compte rendu généré" : title,
                                       text: body.isEmpty ? block : body)
            }
    }
}

extension LLMGuard {
    /// Vérifie seulement les informations sensibles (chiffres, latéralité,
    /// négations), pas la longueur : la mise en forme peut ajouter des rubriques.
    public static func validateFacts(original: String, candidate: String) -> Verdict {
        if candidate.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return Verdict(accepted: false, reason: "sortie vide")
        }
        if tokens(numberRx, original) != tokens(numberRx, candidate) {
            return Verdict(accepted: false, reason: "chiffres modifiés")
        }
        if tokens(lateralityRx, original) != tokens(lateralityRx, candidate) {
            return Verdict(accepted: false, reason: "latéralité modifiée")
        }
        if tokens(negationRx, original) != tokens(negationRx, candidate) {
            return Verdict(accepted: false, reason: "négations modifiées")
        }
        let n0 = max(wordRx.matches(original).count, 1)
        let n1 = wordRx.matches(candidate).count
        if n0 >= 8, Double(n1) / Double(n0) < 0.5 || Double(n1) / Double(n0) > 1.8 {
            return Verdict(accepted: false, reason: String(format: "longueur suspecte (×%.2f)", Double(n1) / Double(n0)))
        }
        return Verdict(accepted: true, reason: nil)
    }
}
