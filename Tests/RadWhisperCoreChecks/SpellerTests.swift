import Foundation
@testable import RadWhisperCore

/// Orthographe médicale.
struct SpellerTests {
    static let terms = ["spondylolisthésis", "hypoéchogène", "cholécystite", "adénopathie", "pneumatose",
                        "artériel", "hépatique", "Doppler", "côlon", "côte", "cote", "parenchymateuse",
                        "rehaussé", "rehaussée", "BI-RADS"]

    func accentsEtDoublesLettres() {
        let s = MedicalSpeller(terms: Self.terms)
        expect(s.correction(of: "spondylolisthesis") == "spondylolisthésis")
        expect(s.correction(of: "hypoechogene") == "hypoéchogène")
        expect(s.correction(of: "hypoechogenes") == "hypoéchogènes", "pluriel")
        expect(s.correction(of: "Cholecystite") == "Cholécystite", "majuscule initiale")
        expect(s.correction(of: "adenopathies") == "adénopathies")
        expect(s.correction(of: "parenchymatteuse") == "parenchymateuse", "lettre doublée")
        expect(s.correction(of: "dopler") == "Doppler")
        expect(s.correction(of: "pneumathose") == "pneumatose", "th/t")
    }

    func uneLettreSurLesMotsLongs() {
        let s = MedicalSpeller(terms: Self.terms)
        expect(s.correction(of: "spondylolistésis") == "spondylolisthésis", "lettre manquante")
        expect(s.correction(of: "adénopatie") == "adénopathie")
        // Mot court : pas de recherche approchée
        expect(s.correction(of: "hépatiqe") == nil || s.correction(of: "hépatiqe") == "hépatique")
    }

    func pasDeFaussesCorrections() {
        var s = MedicalSpeller(terms: Self.terms)
        expect(s.correction(of: "hépatique") == nil, "déjà correct")
        expect(s.correction(of: "hépatiques") == nil, "pluriel correct")
        expect(s.correction(of: "artérielle") == nil, "féminin en -elle")
        expect(s.correction(of: "rehausse") == nil, "ambigu (rehaussé / rehaussée)")
        expect(s.correction(of: "BIRADS") == nil, "capitales")
        expect(s.correction(of: "colon") == "côlon")
        // Mot courant connu du correcteur du système : jamais touché
        s.isCommonWord = { $0 == "colon" }
        expect(s.correction(of: "colon") == nil)
        let text = "Pas d'adenopathie, l'aspect hypoechogene du colon droit ; 12 mm."
        let out = MedicalSpeller(terms: Self.terms).correct(text)
        expect(out == "Pas d'adénopathie, l'aspect hypoéchogène du côlon droit ; 12 mm.", out)
    }

    func dansLaChaine() {
        var lex = Lexicon.empty
        lex.speller = MedicalSpeller(terms: Self.terms)
        let p = TextPipeline(lexicon: lex)
        let out = p.process("spondylolisthesis sans cholecystite point", settings: EffectiveSettings())
        expect(out.contains("Spondylolisthésis") && out.contains("cholécystite"), out)
        var eff = EffectiveSettings()
        eff.post.orthographeMedicale = false
        expect(p.process("spondylolisthesis", settings: eff).lowercased().hasPrefix("spondylolisthesis"))
    }

    func fichier() {
        let t = MedicalSpeller.parse("# commentaire\nhépatique\n\n  rénal # fin de ligne\nprise en charge\n")
        expect(t == ["hépatique", "rénal", "prise en charge"], "\(t)")
        expect(MedicalSpeller(terms: t).count == 2, "expressions ignorées")
    }
}
