import Foundation
@testable import RadWhisperCore

/// Correcteur d'homophones, appris sur les phrases de référence fournies.
struct HomophoneTests {
    static let corrector: HomophoneCorrector = {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Defaults/phrases-radiologie.txt")
        let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        return HomophoneCorrector(texts: HomophoneCorrector.parse(text))
    }()

    func corrige() {
        let h = Self.corrector
        expect(h.vocabularySize > 300, "phrases de référence lues (\(h.vocabularySize) mots)")
        let cases: [(String, String)] = [
            ("Le foie et de taille normale.", "Le foie est de taille normale."),
            ("La rate et homogène.", "La rate est homogène."),
            ("Le rein droit et le siège d'un kyste.", "Le rein droit est le siège d'un kyste."),
            ("Nodule a contrôler dans un an.", "Nodule à contrôler dans un an."),
            ("Pas de dilatation a droite et a gauche.", "Pas de dilatation à droite et à gauche."),
            ("Le patient à bénéficié d'une cholécystectomie.", "Le patient a bénéficié d'une cholécystectomie."),
            ("Ses nodules sont stables.", "Ces nodules sont stables."),
            ("Les voies biliaires ne son pas dilatées.", "Les voies biliaires ne sont pas dilatées."),
            ("L'examen est peut contributif.", "L'examen est peu contributif."),
            ("Les reins on une taille normale.", "Les reins ont une taille normale."),
            ("La lésion ce rehausse après injection.", "La lésion se rehausse après injection."),
            ("Le foie et homogène et de taille normale.", "Le foie est homogène et de taille normale."),
        ]
        for (input, want) in cases {
            let got = h.correct(input)
            expect(got == want, "« \(input) » → « \(got) » (attendu « \(want) »)")
        }
    }

    func neTouchePasAuTexteCorrect() {
        let h = Self.corrector
        let ok = [
            "Le foie et la rate sont normaux.",
            "Le foie est de taille normale et de contours réguliers.",
            "La prostate et le testicule sont normaux.",
            "La thyroïde et la parathyroïde sont normales.",
            "Il existe un épanchement et une adénopathie.",
            "Absence d'épanchement et d'adénopathie.",
            "Le kyste et l'adénopathie ont régressé.",
            "Les reins sont normaux et la vessie est vide.",
            "Hépatite A et B.",
            "On note un nodule.",
            "Il a été réalisé un scanner.",
        ]
        for t in ok { expect(h.correct(t) == t, "« \(t) » → « \(h.correct(t)) »") }
        // Aucune phrase de référence n'est modifiée
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Defaults/phrases-radiologie.txt")
        let refs = HomophoneCorrector.parse((try? String(contentsOf: url, encoding: .utf8)) ?? "")
        let changed = refs.filter { h.correct($0) != $0 }
        expect(changed.isEmpty, "phrases de référence modifiées : \(changed.prefix(3))")
        // Sans apprentissage : rien ne change
        expect(HomophoneCorrector.empty.correct("Le foie et de taille normale.") == "Le foie et de taille normale.")
    }

    func dansLaChaine() {
        var lex = Lexicon.empty
        lex.homophones = Self.corrector
        var settings = AppSettings()
        let p = TextPipeline(lexicon: lex)
        let out = p.process("le foie et de taille normale virgule la rate et homogène point", settings: settings.effective(for: nil))
        expect(out == "Le foie est de taille normale, la rate est homogène.", "« \(out) »")
        settings.postprocess.homophones = false
        let off = p.process("le foie et de taille normale point", settings: settings.effective(for: nil))
        expect(off == "Le foie et de taille normale.", "désactivé : « \(off) »")
    }
}
