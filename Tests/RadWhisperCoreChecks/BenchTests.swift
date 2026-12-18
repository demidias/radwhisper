import Foundation
@testable import RadWhisperCore

/// Banc d'essai et erreurs graves.
struct BenchTests {
    func erreursGraves() {
        let lex = CriticalErrors.lexiconWords(["cholangio-IRM", "spondylolisthésis"])
        let r = CriticalErrors.analyze(
            reference: "Nodule du rein droit de 12 mm, pas de spondylolisthésis.",
            hypothesis: "Nodule du rein gauche de 13 mm, de spondylolisthesis.", lexicon: lex)
        expect(r.motsCritiques == 4, "mots critiques \(r.motsCritiques)")   // droit, 12, pas, spondylolisthésis
        let cats = r.erreurs.map(\.categorie)
        expect(cats.contains(.cote) && cats.contains(.chiffre) && cats.contains(.negation) && cats.contains(.lexique),
               "\(r.erreurs)")
        expect(r.erreurs.contains(CriticalErrors.Erreur(categorie: .negation, attendu: "pas", obtenu: "")))
        expect(r.erreurs.contains(CriticalErrors.Erreur(categorie: .cote, attendu: "droit", obtenu: "gauche")))
        // Mots ordinaires faux : aucune erreur grave
        let ok = CriticalErrors.analyze(reference: "Le foie est normal à droite.", hypothesis: "Les foies sont normaux à droite.")
        expect(ok.erreurs.isEmpty && ok.motsCritiques == 1, "\(ok)")
        // Négation ajoutée à tort
        let added = CriticalErrors.analyze(reference: "épanchement pleural", hypothesis: "pas d'épanchement pleural")
        expect(added.erreurs.first?.categorie == .negation && added.erreurs.first?.obtenu == "pas", "\(added)")
    }

    func choixDuBanc() {
        let samples = (0..<70).map { i in
            TrainingSample(source: i % 2 == 0 ? "lecture" : "dictee", texteEcrit: i == 3 ? "" : "Texte \(i)",
                           texteCible: "texte", texteEntendu: "", duree: 8, wer: nil)
        }
        expect(TrainingStore.benchSize(for: 70) == 18)
        expect(TrainingStore.benchSize(for: 20) == 10)
        expect(TrainingStore.benchSize(for: 400) == 40)
        let a = TrainingStore.pickBench(samples, count: 18)
        expect(a.count == 18 && Set(a).count == 18)
        expect(!a.contains(samples[3].id), "exemple sans texte choisi")
        // Stable : même choix dans un autre ordre, et en ajoutant des exemples on garde le même ordre relatif
        expect(TrainingStore.pickBench(samples.reversed(), count: 18) == a)
        // Nouveau banc : autre tirage, sans les exemples du banc actuel
        let b = TrainingStore.pickBench(samples, count: 18, salt: "2", excluding: Set(a))
        expect(b.count == 18 && Set(b).isDisjoint(with: a), "nouveau banc \(b.count)")
        expect(TrainingStore.pickBench(samples, count: 18, salt: "2") != a, "autre tirage")
        // Plus assez d'exemples hors banc : on prend ce qui reste
        expect(TrainingStore.pickBench(samples, count: 60, excluding: Set(a)).count == 69 - 18)
        // Empreinte indépendante de l'ordre
        expect(TrainingStore.benchSignature(a) == TrainingStore.benchSignature(a.reversed()))
        expect(TrainingStore.benchSignature(a) != TrainingStore.benchSignature(b))
        // Mesures anciennes rattachées à l'ancien banc
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("rw-banc-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = TrainingStore(root: dir)
        try? store.appendBenchResult(BenchResult(modele: "base", reductionBruit: "doux", exemples: 18, wer: 0.1,
                                                 graves: CriticalErrors.Report()))
        store.signUnsignedBenchResults("abc")
        expect(store.loadBenchResults().first?.banc == "abc")
    }
}
