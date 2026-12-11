import Foundation

/// Niveau 2 — invites système du LLM et garde-fous appliqués à sa sortie.
///
/// Le LLM ne doit que *nettoyer* (hésitations, répétitions, faux départs).
/// Comme il peut se tromper, sa sortie est rejetée — et le texte du niveau 1
/// conservé — dès qu'elle modifie une information sensible.
public enum LLMGuard {

    public static func systemPrompt(style: String) -> String {
        let base = """
        Tu es un correcteur de dictée médicale en français. Tu reçois la transcription d'une dictée vocale.
        Ta seule tâche :
        - supprimer les hésitations (euh, hum…), les répétitions involontaires et les faux départs ;
        - corriger les fautes d'accord et d'orthographe évidentes.
        Règles absolues :
        - conserve STRICTEMENT le sens, l'ordre des informations, tous les chiffres, mesures et unités, \
        toutes les négations (pas, sans, absence, aucun, ni, non) et la latéralité (droite, gauche) ;
        - n'ajoute AUCUNE information, aucun commentaire, aucune conclusion, aucun titre ;
        - ne reformule pas, ne résume pas, ne traduis pas ;
        - conserve les retours à la ligne et la ponctuation existante ;
        - réponds UNIQUEMENT par le texte corrigé, sans guillemets ni préambule.
        """
        switch style {
        case "compte_rendu":
            return base + "\nContexte : compte rendu d'imagerie médicale ; style télégraphique accepté, ne le transforme pas en phrases complètes."
        case "courrier":
            return base + "\nContexte : courrier à un confrère ; le style est rédigé, garde les formules de politesse telles quelles."
        default:
            return base
        }
    }

    /// Nettoie les artefacts fréquents de sortie (guillemets, préambule, balises).
    public static func cleanOutput(_ s: String) -> String {
        var t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        t = Rx("^```[a-z]*\\n?|\\n?```$").replace(t, "")
        t = Rx("^(?:texte corrigé|voici le texte corrigé|correction)\\s*:\\s*", caseInsensitive: true).replace(t, "")
        if t.count >= 2, let f = t.first, let l = t.last,
           (f == "\"" && l == "\"") || (f == "«" && l == "»") || (f == "“" && l == "”") {
            t = String(t.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
        }
        return t.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public struct Verdict: Equatable, Sendable {
        public let accepted: Bool
        public let reason: String?
    }

    static let numberRx = Rx("\\d+(?:[.,]\\d+)?")
    static let lateralityRx = Rx("(?<![\\w])(?:droite?s?|gauches?|bilatérale?s?|homolatérale?s?|controlatérale?s?)(?![\\w])", caseInsensitive: true)
    static let negationRx = Rx("(?<![\\w])(?:pas|sans|absence|aucune?|ni|non|jamais|négati(?:f|ve)s?|nul(?:le)?s?)(?![\\w])", caseInsensitive: true)
    static let wordRx = Rx("[\\p{L}\\d]+")

    static func tokens(_ rx: Rx, _ s: String) -> [String] {
        let ns = s as NSString
        return rx.matches(s).map { ns.substring(with: $0.range).lowercased().replacingOccurrences(of: ",", with: ".") }.sorted()
    }

    /// Compare la sortie du LLM au texte d'entrée.
    public static func validate(original: String, candidate: String) -> Verdict {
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
        let cleanedOriginal = VoiceCommands.removeHesitations(original)
        let n0 = max(wordRx.matches(cleanedOriginal).count, 1)
        let n1 = wordRx.matches(candidate).count
        let ratio = Double(n1) / Double(n0)
        if n0 >= 6 && (ratio < 0.6 || ratio > 1.15) {
            return Verdict(accepted: false, reason: String(format: "longueur suspecte (×%.2f)", ratio))
        }
        if n0 < 6 && n1 > n0 + 2 {
            return Verdict(accepted: false, reason: "ajout de mots")
        }
        return Verdict(accepted: true, reason: nil)
    }
}
