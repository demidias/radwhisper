import Foundation
@testable import RadWhisperCore

private let NB = "\u{00A0}"

private func settings(_ edit: (inout AppSettings.PostProcess) -> Void = { _ in }) -> EffectiveSettings {
    var p = AppSettings.PostProcess()
    edit(&p)
    return EffectiveSettings(post: p)
}

private let pipeline = TextPipeline(lexicon: Lexicon(
    vocabulary: ["IRM", "TDM", "BI-RADS", "Doppler", "hépatomégalie"],
    replacements: ["bi rads": "BI-RADS", "hypo échogène": "hypoéchogène"],
    regex: [.init(motif: "\\b(\\d+)\\s*(?:millimètres|millimètre)\\b", remplacement: "$1 mm")]
))

// Suite : Commandes vocales
struct CommandTests {
    func virguleEtPoint() {
        expect(pipeline.process("le foie est normal virgule la rate aussi point", settings: settings())
                == "Le foie est normal, la rate aussi.")
    }

    func absorbeLaPonctuationDeWhisper() {
        expect(pipeline.process("Le foie est normal, virgule, la rate aussi. Point.", settings: settings())
                == "Le foie est normal, la rate aussi.")
    }

    func aLaLigneEtParagraphe() {
        let out = pipeline.process("Indication deux points douleur à la ligne résultats nouveau paragraphe conclusion", settings: settings())
        expect(out == "Indication\(NB): douleur\nRésultats\n\nConclusion")
    }

    func pointVirguleEtInterrogation() {
        expect(pipeline.process("pas de lésion point-virgule pas d'épanchement point d'interrogation", settings: settings())
                == "Pas de lésion\(NB); pas d'épanchement\(NB)?")
    }

    func pointNomCommunConserve() {
        let out = pipeline.process("au point de vue clinique le point culminant est net point", settings: settings())
        expect(out == "Au point de vue clinique le point culminant est net.")
    }

    func parenthesesEtGuillemets() {
        let out = pipeline.process("nodule ouvrez la parenthèse 8 mm fermez la parenthèse ouvrez les guillemets suspect fermez les guillemets", settings: settings())
        expect(out == "Nodule (8 mm) «\(NB)suspect\(NB)»")
    }

    func tiretEnPuce() {
        let out = pipeline.process("résultats deux points à la ligne tiret foie normal à la ligne tiret rate normale", settings: settings())
        expect(out == "Résultats\(NB):\n- Foie normal\n- Rate normale")
    }

    func ponctuationAutoConserveeSansCommande() {
        expect(pipeline.process("Le foie est normal. La rate aussi.", settings: settings())
                == "Le foie est normal. La rate aussi.")
    }

    func ponctuationAutoSupprimeeAvecCommande() {
        // Whisper a ajouté un point et une majuscule que l'utilisateur n'a pas dictés
        let out = pipeline.process("Le foie est normal. La rate aussi virgule le pancréas aussi point", settings: settings())
        expect(out == "Le foie est normal la rate aussi, le pancréas aussi.")
    }

    func decimalesProtegees() {
        let out = pipeline.process("Nodule de 2,5 cm, virgule, stable point", settings: settings())
        expect(out == "Nodule de 2,5 cm, stable.")
    }

    func commandesDesactivees() {
        let out = pipeline.process("le mot virgule", settings: settings { $0.commandesVocales = false })
        expect(out == "Le mot virgule")
    }

    func espaceFineOuNormale() {
        let fine = pipeline.process("conclusion deux points normal", settings: settings { $0.espacePonctuationHaute = "insecable_fine" })
        expect(fine == "Conclusion\u{202F}: normal")
        let none = pipeline.process("conclusion deux points normal", settings: settings { $0.espacePonctuationHaute = "aucune" })
        expect(none == "Conclusion: normal")
    }
}

// Suite : Nettoyage
struct CleanupTests {
    func hesitations() {
        expect(pipeline.process("euh le foie euh, est normal", settings: settings()) == "Le foie est normal")
    }

    func millimetresNeSontPasDesHesitations() {
        expect(pipeline.process("lésion de 5 mm", settings: settings()) == "Lésion de 5 mm")
    }

    func hallucinations() {
        expect(pipeline.process("Sous-titres réalisés par la communauté d'Amara.org", settings: settings()) == "")
        expect(pipeline.process("Merci.", settings: settings()) == "")
        expect(pipeline.process("Foie normal. Merci d'avoir regardé cette vidéo !", settings: settings()) == "Foie normal.")
    }
}

// Suite : Lexique
struct LexiconTests {
    func regexStylePythonEtChiffresProteges() {
        let lex = Lexicon(vocabulary: [], replacements: [:], regex: [
            .init(motif: "\\b(\\d+)\\s*(?:millimètres|mm)\\b", remplacement: "\\1 mm"),
            .init(motif: "\\d+", remplacement: "X"),  // règle dangereuse : ignorée
        ])
        expect(lex.apply("Nodule de 12 millimètres") == "Nodule de 12 mm")
        expect(pipeline.process("Nodule du rein droit de 12 mm.", settings: settings()) == "Nodule du rein droit de 12 mm.")
    }

    func enteteDeuxPointsMalTranscrit() {
        expect(pipeline.process("Indication 2. Contrôle d'un nodule hépatique.", settings: settings())
               == "Indication\(NB): Contrôle d'un nodule hépatique.")
        expect(pipeline.process("Lésion de type 2. Contrôle à 6 mois.", settings: settings())
               == "Lésion de type 2. Contrôle à 6 mois.")
    }

    func remplacements() {
        expect(pipeline.process("classé bi-rads 3, lésion hypo échogène de 7 millimètres", settings: settings())
                == "Classé BI-RADS 3, lésion hypoéchogène de 7 mm")
    }

    func casseDesAcronymes() {
        expect(pipeline.process("irm et tdm sans doppler", settings: settings()) == "IRM et TDM sans Doppler")
    }

    func promptWhisper() {
        expect(pipeline.lexicon.whisperPrompt() == "IRM, TDM, BI-RADS, Doppler, hépatomégalie.")
    }

    func chargementJSON() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Defaults/lexique.json")
        let lex = try Lexicon(jsonData: Data(contentsOf: url))
        expect(lex.apply("scanner thoraco abdomino pelvien") == "scanner thoraco-abdomino-pelvien")
        expect(!lex.vocabulary.isEmpty)
    }
}

// Suite : Contexte du curseur
struct CursorTests {
    let s = settings()

    func debutDeChamp() {
        expect(pipeline.adaptToCursor("Foie normal.", before: "", settings: s) == "Foie normal.")
        expect(pipeline.adaptToCursor("Foie normal.", before: nil, settings: s) == "Foie normal.")
    }

    func milieuDePhrase() {
        expect(pipeline.adaptToCursor("La rate aussi.", before: "Le foie est normal,", settings: s) == " la rate aussi.")
        expect(pipeline.adaptToCursor("La rate aussi.", before: "Le foie est normal, ", settings: s) == "la rate aussi.")
    }

    func apresFinDePhrase() {
        expect(pipeline.adaptToCursor("La rate aussi.", before: "Foie normal.", settings: s) == " La rate aussi.")
        expect(pipeline.adaptToCursor("Normal.", before: "Conclusion\(NB):\(NB)", settings: s) == "Normal.")
    }

    func acronymeProtege() {
        expect(pipeline.adaptToCursor("IRM normale.", before: "contrôle par", settings: s) == " IRM normale.")
    }

    func ponctuationEnTete() {
        expect(pipeline.adaptToCursor(", la rate aussi.", before: "foie normal", settings: s) == ", la rate aussi.")
        expect(pipeline.adaptToCursor(": normal", before: "Conclusion", settings: s) == "\(NB): normal")
    }

    func champSelectionne() {
        // Le champ [indication] est sélectionné : le texte avant le curseur est « Indication : »
        expect(pipeline.adaptToCursor("Douleurs abdominales.", before: "Indication\(NB):\(NB)", settings: s) == "Douleurs abdominales.")
    }
}
