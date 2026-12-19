import Foundation
@testable import RadWhisperCore

/// Comptes rendus corrigés dans un autre logiciel.
struct ImportTests {
    static let report = """
        ÉCHOGRAPHIE ABDOMINALE

        Le foie est de taille normale, d'échostructure homogène, sans lésion focale.
        La vésicule biliaire est alithiasique. Les voies biliaires ne sont pas dilatées.
        Le rein droit est le siège d'un kyste simple de 12 mm.

        CONCLUSION : kyste rénal droit simple.
        """

    func retrouveLePassage() {
        let m = CorrectedTextMatcher.locate(
            "Le foie et de taille normale, d'échostructure homogène, sans lésion focale.", in: Self.report)
        expect(m?.text == "Le foie est de taille normale, d'échostructure homogène, sans lésion focale.", "\(String(describing: m?.text))")
        expect(m?.criticalChanges.isEmpty == true && m?.identical == false)

        let two = CorrectedTextMatcher.locate(
            "La vésicule biliaire est alithiasique, les voies biliaires ne son pas dilatées.", in: Self.report)
        expect(two?.text == "La vésicule biliaire est alithiasique. Les voies biliaires ne sont pas dilatées.", "\(String(describing: two?.text))")

        // Chiffre changé : signalé (erreur de reconnaissance ou changement d'avis)
        let num = CorrectedTextMatcher.locate("Le rein droit est le siège d'un kyste simple de 13 mm.", in: Self.report)
        expect(num?.text == "Le rein droit est le siège d'un kyste simple de 12 mm.")
        expect(num?.criticalChanges.first?.categorie == .chiffre, "\(String(describing: num?.criticalChanges))")

        // Casse et ponctuation différentes : identique
        let concl = CorrectedTextMatcher.locate("Conclusion, kyste rénal droit simple.", in: Self.report)
        expect(concl?.text == "CONCLUSION : kyste rénal droit simple." && concl?.identical == true, "\(String(describing: concl))")

        // Phrase absente du compte rendu
        expect(CorrectedTextMatcher.locate("La rate est homogène et de taille normale.", in: Self.report) == nil)
        expect(CorrectedTextMatcher.locate("Le pancréas est normal.", in: Self.report) == nil)
    }

    func archive() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("rw-dictees-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = TrainingStore(root: dir)
        let old = ArchivedDictation(date: Date().addingTimeInterval(-10 * 86_400), duree: 1, application: "Word",
                                    segments: [.init(debut: 0, fin: 16_000, brut: "a", texte: "A.")])
        let recent = ArchivedDictation(duree: 1, application: "Word",
                                       segments: [.init(debut: 0, fin: 16_000, brut: "le foie", texte: "Le foie.")])
        try store.archiveDictation(old, audio: [Float](repeating: 0.1, count: 16_000))
        try store.archiveDictation(recent, audio: [Float](repeating: 0.1, count: 16_000))
        expect(store.archivedDictations().map(\.id) == [recent.id, old.id])
        expect(store.archivedAudio(recent.id)?.count == 16_000)
        store.purgeArchivedDictations(olderThanDays: 7)
        expect(store.archivedDictations().map(\.id) == [recent.id], "dictée ancienne effacée")
        store.purgeArchivedDictations(olderThanDays: 0)
        expect(store.archivedDictations().isEmpty)
        // Ce ne sont pas des exemples d'entraînement
        expect(store.samples().isEmpty)
    }

    func decoupeLongEnregistrement() {
        // 60 s : 2 s de « parole », 0,6 s de silence, en boucle
        var audio: [Float] = []
        for _ in 0..<23 {
            audio += (0..<32_000).map { i in Float(sin(Double(i) * 0.3)) * 0.3 }
            audio += [Float](repeating: 0, count: 9_600)
        }
        let seg = SpeechSegmenter(pauseMs: 400, maxSeconds: 20)
        let parts = seg.split(audio)
        expect(parts.count >= 3, "\(parts.count) morceaux")
        expect(parts.first?.lowerBound == 0 && parts.last?.upperBound == audio.count, "tout l'audio est couvert")
        expect(zip(parts, parts.dropFirst()).allSatisfy { $0.upperBound == $1.lowerBound }, "morceaux contigus")
        expect(parts.allSatisfy { $0.count <= 25 * 16_000 }, "≤ 25 s")
        expect(parts.dropLast().allSatisfy { $0.count >= 8 * 16_000 }, "≥ 8 s (sauf le dernier)")
        // Court : un seul morceau
        expect(seg.split([Float](repeating: 0.1, count: 16_000)) == [0..<16_000])
    }
}
