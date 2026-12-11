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

    private static let facts = """
        Règles absolues :
        - conserve STRICTEMENT toutes les informations médicales : chaque constatation, chaque chiffre, \
        mesure et unité, chaque négation (pas, sans, absence, aucun, ni, non) et la latéralité \
        (droite, gauche, bilatéral) ;
        - n'ajoute AUCUNE constatation, aucun diagnostic, aucune mesure, aucune conclusion absente du texte ;
        - n'invente aucun nom, date ou identifiant ;
        - réponds UNIQUEMENT par le texte final, sans préambule, sans commentaire, sans balises Markdown \
        (pas de **, pas de #).
        """

    public static func system(_ task: Task) -> String {
        switch task {
        case .correct(let style):
            var p = """
                Tu es secrétaire médicale experte en radiologie, en français. Tu reçois une dictée \
                transcrite automatiquement (reconnaissance vocale), éventuellement déjà ponctuée.
                Ta tâche :
                - corriger les erreurs de reconnaissance évidentes (mots mal entendus, homophones, \
                termes médicaux déformés), l'orthographe, les accords et la ponctuation ;
                - supprimer les hésitations, répétitions involontaires et faux départs ;
                - mettre en forme : phrases bien ponctuées, paragraphes ; si le texte est un compte \
                rendu, mets les rubriques présentes (Indication, Technique, Résultats, Conclusion…) \
                sur leur propre ligne suivies de deux-points.
                Ne reformule pas au-delà du nécessaire : garde le vocabulaire et le style du médecin.

                """ + facts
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

                """ + facts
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
                """
        }
    }

    public static func user(_ task: Task, text: String) -> String {
        switch task {
        case .correct:
            return "Texte dicté à corriger et mettre en forme :\n\n" + text
        case .improve:
            return "Compte rendu à améliorer et mettre en page :\n\n" + text
        case .generate(let type, let subject, let count):
            let n = max(1, min(10, count))
            var s = "Rédige \(n) compte\(n > 1 ? "s" : "") rendu\(n > 1 ? "s" : "") d'examen de type « \(type) »"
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
