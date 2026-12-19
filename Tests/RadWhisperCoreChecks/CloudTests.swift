import Foundation
@testable import RadWhisperCore

struct CloudTests {
    func decoupageGeneration() {
        let r = """
        Scanner thoracique injecté
        Indication : dyspnée.
        Résultats : pas d'embolie pulmonaire. Nodule de 6 mm du lobe supérieur droit.
        Conclusion : pas d'embolie pulmonaire.
        =====FIN=====
        **IRM du genou gauche**
        Indication : douleur.
        Résultats : fissure horizontale de la corne postérieure du ménisque médial.
        Conclusion : lésion méniscale médiale.
        =====FIN=====
        """
        let g = CloudPrompts.parseGenerated(r)
        expect(g.count == 2)
        expect(g.first?.title == "Scanner thoracique injecté")
        expect(g.first?.text.hasPrefix("Indication") == true)
        expect(g.last?.title == "IRM du genou gauche")
    }

    func gardeFousFaits() {
        let o = "le foie est normal pas de lésion nodule du rein droit de 12 mm"
        expect(LLMGuard.validateFacts(original: o, candidate: "Résultats :\nLe foie est normal, pas de lésion. Nodule du rein droit de 12 mm.").accepted)
        expect(!LLMGuard.validateFacts(original: o, candidate: "Le foie est normal, pas de lésion. Nodule du rein gauche de 12 mm.").accepted)
        expect(!LLMGuard.validateFacts(original: o, candidate: "Le foie est normal, lésion. Nodule du rein droit de 12 mm.").accepted)
        expect(!LLMGuard.validateFacts(original: o, candidate: "Le foie est normal, pas de lésion. Nodule du rein droit de 1 mm.").accepted)
    }

    func reglages() throws {
        let s = try AppSettings.load(jsonc: """
        { "ia_externe": { "correction_dictee": true },
          "profils": { "com.apple.mail": { "ia_externe_dictee": false } } }
        """)
        expect(s.iaExterne.actif && s.iaExterne.modele == "claude-haiku-5-5")
        expect(s.effective(for: nil).cloudEnabled)
        expect(!s.effective(for: "com.apple.mail").cloudEnabled)
        expect(s.raccourcis.corrigerSelection == "ctrl+alt+c")
        let off = try AppSettings.load(jsonc: #"{ "ia_externe": { "actif": false, "correction_dictee": true } }"#)
        expect(!off.effective(for: nil).cloudEnabled)
        // Par défaut, rien n'est envoyé
        expect(!AppSettings().effective(for: nil).cloudEnabled)
    }

    func consignes() {
        expect(CloudPrompts.user(.generate(type: "IRM", subject: "", count: 3), text: "").contains("3 comptes rendus"))
        expect(CloudPrompts.parameters(.correct(style: "neutre"), inputLength: 100).thinking == false)
        expect(CloudPrompts.system(.generate(type: "IRM", subject: "", count: 1)).contains(CloudPrompts.reportSeparator))
    }
}

struct CloudContextTests {
    func consignesPersonnelles() {
        let txt = """
        # commentaire
        - Écrire TDM et non scanner.

        • Conclusion en liste numérotée
        Pas de majuscules aux rubriques
        """
        expect(CloudPrompts.parseInstructions(txt) == [
            "Écrire TDM et non scanner.", "Conclusion en liste numérotée", "Pas de majuscules aux rubriques",
        ])
        expect(CloudPrompts.parseInstructions("# rien\n\n").isEmpty)
    }

    func choixModeles() {
        let old = Date(timeIntervalSince1970: 0)
        let reports = [
            CorpusReport(titre: "IRM genou", type: "IRM", texte: "IRM du genou droit.\nRésultats : normal.", dateAjout: Date(), modeleStyle: true),
            CorpusReport(titre: "Scanner TAP", type: "Scanner", texte: "Scanner thoraco-abdomino-pelvien.\nConclusion : normal.", dateAjout: old, modeleStyle: true),
            CorpusReport(titre: "Non coché", type: "Scanner", texte: "Scanner cérébral.", dateAjout: Date()),
            CorpusReport(titre: "Vide", type: "Scanner", texte: "  ", modeleStyle: true),
        ]
        let ex = CloudPrompts.selectExamples(from: reports, for: "scanner abdominal le foie est normal", count: 3)
        expect(ex.count == 2)
        expect(ex.first?.hasPrefix("Scanner TAP") == true)       // même type en priorité, titre ajouté
        expect(CloudPrompts.selectExamples(from: reports, for: "x", count: 0).isEmpty)
        expect(CloudPrompts.selectExamples(from: reports, for: "x", count: 9).count == 2)
        let long = String(repeating: "ligne de compte rendu\n", count: 400)
        expect(CloudPrompts.truncate(long, to: CloudPrompts.maxExampleCharacters).count <= CloudPrompts.maxExampleCharacters)
    }

    func consignesSysteme() {
        let ctx = CloudPrompts.Context(instructions: ["Écrire TDM"], vocabulary: ["BI-RADS", "hépatomégalie"],
                                       examples: ["Scanner\nRésultats : RAS."])
        let sys = CloudPrompts.system(.correct(style: "compte_rendu"), context: ctx)
        expect(sys.contains("- Écrire TDM"))
        expect(sys.contains("BI-RADS ; hépatomégalie"))
        expect(sys.contains("<modele_1>") && sys.contains("N'en reprends JAMAIS le contenu"))
        expect(sys.hasPrefix(CloudPrompts.system(.correct(style: "compte_rendu"))))
        // Correction en radiologue, sans toucher au fond
        let c = CloudPrompts.system(.correct(style: "compte_rendu"))
        expect(c.hasPrefix("Tu es radiologue senior"))
        expect(c.contains("Ne corrige jamais le fond") && c.contains("chaque négation"))
        expect(c.contains("L4-L5") && c.contains("BI-RADS 4"))
        expect(CloudPrompts.system(.improve).contains("Usages de radiologie"))
        // Toujours en français, sans traduction
        for t: CloudPrompts.Task in [.correct(style: "compte_rendu"), .improve, .generate(type: "IRM", subject: "", count: 1)] {
            expect(CloudPrompts.system(t).contains("rédigé en FRANÇAIS"), "langue absente : \(t)")
            expect(CloudPrompts.user(t, text: "x").contains("en français"), "langue absente (demande) : \(t)")
        }
        expect(CloudPrompts.system(.improve) == CloudPrompts.system(.improve, context: .none))
        expect(CloudPrompts.system(.generate(type: "IRM", subject: "", count: 1), context: ctx).contains("invente un contenu différent"))
    }

    func lexiqueTermes() throws {
        let lex = try Lexicon(jsonData: Data(#"{"vocabulaire":["BI-RADS","Doppler"],"remplacements":{"bi rads":"BI-RADS","per os":"per os"}}"#.utf8))
        expect(lex.terms == ["BI-RADS", "Doppler", "per os"])
    }

    func reglagesPersonnalisation() throws {
        let d = AppSettings()
        expect(d.iaExterne.envoyerLexique && d.iaExterne.exemplesStyle == 3)
        let s = try AppSettings.load(jsonc: #"{ "ia_externe": { "envoyer_lexique": false, "exemples_style": 0 } }"#)
        expect(!s.iaExterne.envoyerLexique && s.iaExterne.exemplesStyle == 0)
        // Compte rendu existant (sans le champ) : se relit sans erreur
        let json = #"[{"id":"9B1DEB4D-3B7D-4BAD-9BDD-2B0D7B3DCB6D","titre":"a","type":"IRM","texte":"b","dateAjout":0}]"#
        let r = try JSONDecoder().decode([CorpusReport].self, from: Data(json.utf8))
        expect(r.first?.modeleStyle == nil)
    }
}
