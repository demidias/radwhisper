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
