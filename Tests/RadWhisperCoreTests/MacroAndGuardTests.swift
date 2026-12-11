import Foundation
import Testing
@testable import RadWhisperCore

private let defaultsDir = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("Defaults")

@Suite("Modèles")
struct MacroTests {
    let lib = MacroLibrary.load(directory: defaultsDir.appendingPathComponent("macros"))

    @Test func chargement() {
        #expect(lib.macros.count >= 3)
        let echo = lib.macros.first { $0.name == "echographie abdominale normale" }
        #expect(echo?.aliases.contains("écho abdo normale") == true)
        #expect(echo?.body.hasPrefix("ÉCHOGRAPHIE ABDOMINALE") == true)
    }

    @Test(arguments: [
        "Insérer modèle écho abdo normale.",
        "insérer le modèle échographie abdominale normale",
        "Modèle, écho abdominale normale !",
        "insère la macro echo abdo normal",
    ])
    func declenchement(phrase: String) {
        guard case .macro(let m)? = lib.match(phrase) else {
            Issue.record("pas de modèle pour « \(phrase) »")
            return
        }
        #expect(m.name == "echographie abdominale normale")
    }

    @Test func modeleInconnu() {
        #expect(lib.match("insérer modèle scanner du genou") == .notFound(query: "scanner du genou"))
    }

    @Test func dicteeOrdinaire() {
        #expect(lib.match("le foie est normal") == nil)
        #expect(lib.match("aspect normal du modèle") == nil)
    }

    @Test func aliasEnTete() {
        let m = MacroLibrary.parse(name: "x", contents: "# alias: a, b\n# commentaire\nCorps\n\n")
        #expect(m.aliases == ["a", "b"])
        #expect(m.body == "Corps")
    }
}

@Suite("Champs [...]")
struct FieldTests {
    let text = "Indication : [indication]\nFoie [...] cm. Rate [...] cm.\nConclusion : [conclusion]"

    @Test func suivantEtBouclage() throws {
        let f = TemplateFields.fields(in: text)
        #expect(f.count == 4)
        let first = try #require(TemplateFields.next(in: text, selection: NSRange(location: 0, length: 0), forward: true))
        #expect((text as NSString).substring(with: first) == "[indication]")
        let second = try #require(TemplateFields.next(in: text, selection: first, forward: true))
        #expect(second == f[1])
        let wrap = TemplateFields.next(in: text, selection: f[3], forward: true)
        #expect(wrap == f[0])
    }

    @Test func precedent() {
        #expect(TemplateFields.next(in: text, selection: TemplateFields.fields(in: text)[2], forward: false)
                == TemplateFields.fields(in: text)[1])
        #expect(TemplateFields.next(in: text, selection: NSRange(location: 0, length: 0), forward: false)
                == TemplateFields.fields(in: text)[3])
    }

    @Test func limiteAuModeleInsere() {
        let full = "[ancien] texte " + text
        let lim = NSRange(location: 15, length: (text as NSString).length)
        let r = TemplateFields.next(in: full, selection: NSRange(location: 0, length: 0), forward: true, limitTo: lim)
        #expect(r.map { (full as NSString).substring(with: $0) } == "[indication]")
    }

    @Test func positionsUTF16() {
        let t = "😀 é [champ]"
        let r = TemplateFields.fields(in: t)[0]
        #expect(r.location == 5)  // l'émoji compte pour 2 unités UTF-16
    }
}

@Suite("Garde-fous du LLM")
struct GuardTests {
    let original = "Euh le foie est euh normal, pas de lésion focale. Nodule du rein droit de 12 mm."

    @Test func accepteNettoyage() {
        let v = LLMGuard.validate(original: original,
                                  candidate: "Le foie est normal, pas de lésion focale. Nodule du rein droit de 12 mm.")
        #expect(v.accepted)
    }

    @Test func rejetteChiffre() {
        #expect(!LLMGuard.validate(original: original,
                                   candidate: "Le foie est normal, pas de lésion focale. Nodule du rein droit de 21 mm.").accepted)
    }

    @Test func rejetteLateralite() {
        #expect(!LLMGuard.validate(original: original,
                                   candidate: "Le foie est normal, pas de lésion focale. Nodule du rein gauche de 12 mm.").accepted)
    }

    @Test func rejetteNegation() {
        #expect(!LLMGuard.validate(original: original,
                                   candidate: "Le foie est normal, lésion focale. Nodule du rein droit de 12 mm.").accepted)
    }

    @Test func rejetteAjout() {
        let v = LLMGuard.validate(original: original, candidate: original + " Conclusion : examen rassurant, contrôle conseillé par échographie dans six mois chez ce patient.")
        #expect(!v.accepted)
    }

    @Test func nettoyageSortie() {
        #expect(LLMGuard.cleanOutput("Texte corrigé : « Foie normal. »") == "Foie normal.")
        #expect(LLMGuard.cleanOutput("```\nFoie normal.\n```") == "Foie normal.")
    }
}

@Suite("Configuration")
struct SettingsTests {
    @Test func fichierParDefaut() throws {
        let s = try AppSettings.load(jsonc: String(contentsOf: defaultsDir.appendingPathComponent("config.json"), encoding: .utf8))
        #expect(s.stt.modele == "large-v3-v20240930_turbo")
        #expect(s.raccourcis.dicter == "alt_droite")
        #expect(s.profils["com.apple.mail"]?.style == "courrier")
    }

    @Test func clesManquantesEtProfils() throws {
        let s = try AppSettings.load(jsonc: """
        // commentaire
        { "postprocess": { "majuscules": false },
          "profils": { "com.x": { "llm_actif": true, "espace_ponctuation_haute": "normale" } } }
        """)
        #expect(s.postprocess.majuscules == false)
        #expect(s.postprocess.commandesVocales == true)
        #expect(s.llm.timeoutS == 8.0)
        let e = s.effective(for: "com.x")
        #expect(e.llmEnabled && e.highSpace == " " && !e.post.majuscules)
        #expect(s.effective(for: "autre").llmEnabled == false)
    }

    @Test func erreurLisible() {
        #expect(throws: AppSettings.LoadError.self) { try AppSettings.load(jsonc: "{ oups") }
    }

    @Test func historique() {
        var h = DictationHistory(capacity: 2)
        for i in 1...3 { h.add(.init(text: "\(i)", appName: nil, inserted: true)) }
        #expect(h.entries.map(\.text) == ["3", "2"])
    }
}
