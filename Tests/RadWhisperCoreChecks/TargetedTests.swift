import Foundation
@testable import RadWhisperCore

/// Lecture ciblée et exemples de synthèse.
struct TargetedTests {
    func motsRates() {
        let lex = CriticalErrors.lexiconWords(["cholécystite"])
        let m = TargetedReading.missedWords(
            reference: "Pas de cholécystite, épanchement pleural droit de 12 mm.",
            hypothesis: "Pas de colécystite, et panchement pleural gauche de 13 mm.", lexicon: lex)
        expect(m.contains("cholécystite"), "\(m)")
        expect(m.contains("épanchement"), "\(m)")
        expect(m.contains("droit") && m.contains("12"), "\(m)")
        expect(!m.contains("de") && !m.contains("pleural") && !m.contains("pas"), "\(m)")
        // Mot court ordinaire raté : ignoré
        expect(TargetedReading.missedWords(reference: "dans le foie", hypothesis: "en le foie").isEmpty)
    }

    func classement() {
        let weak = ["cholécystite": 3, "épanchement": 1, "droit": 2]
        let passages = [
            "La rate est normale.",                              // 0 : aucun
            "Épanchement pleural modéré.",                       // 1 : 1
            "Pas de cholécystite. Rein droit normal.",           // 2 : 5
            "Cholécystite aiguë.",                               // 3 : 3
        ]
        let r = TargetedReading.rank(passages, weak: weak)
        expect(r.map(\.index) == [2, 3, 1], "\(r)")
        expect(r.first?.words == ["cholécystite", "droit"], "\(r.first?.words ?? [])")
        expect(TargetedReading.rank(passages, weak: [:]).isEmpty)
    }

    func syntheseStockage() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("rw-synth-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = TrainingStore(root: dir)
        let k1 = TrainingStore.syntheticKey(spoken: "le foie point", voice: "Thomas")
        expect(k1 == TrainingStore.syntheticKey(spoken: "le foie point", voice: "Thomas"))
        expect(k1 != TrainingStore.syntheticKey(spoken: "le foie point", voice: "Amélie"))
        try FileManager.default.createDirectory(at: store.syntheticDirectory, withIntermediateDirectories: true)
        try Data().write(to: store.syntheticDirectory.appendingPathComponent("\(k1).wav"))
        try store.saveSynthetic(.init(texteEcrit: "Le foie.", texteCible: "le foie point", voix: "Thomas",
                                      rapportId: nil, segment: 0), key: k1)
        try Data().write(to: store.syntheticDirectory.appendingPathComponent("ancien.wav"))
        expect(store.syntheticKeys() == [k1, "ancien"], "\(store.syntheticKeys())")
        store.pruneSynthetic(keeping: [k1])
        expect(store.syntheticKeys() == [k1])
        try store.saveWeakWords(.init(modele: "base", mots: ["foie": 2]))
        expect(store.loadWeakWords()?.mots == ["foie": 2])
        // Les exemples de synthèse ne sont pas des exemples de l'atelier
        expect(store.samples().isEmpty)
    }
}
