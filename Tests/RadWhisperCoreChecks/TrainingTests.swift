import Foundation
@testable import RadWhisperCore

private let NB = "\u{00A0}"
private let pipeline = TextPipeline()

struct TrainingTests {
    func formeDitePonctuation() {
        let t = "Indication : contrôle.\nRésultats :\n- Foie normal, rate de 11,5 cm (normale).\n\nConclusion : normal."
        let spoken = SpokenForm.make(t, dictatePunctuation: true)
        expect(spoken == "Indication deux-points contrôle point à la ligne Résultats deux-points à la ligne tiret Foie normal virgule rate de 11,5 cm ouvrez la parenthèse normale fermez la parenthèse point nouveau paragraphe Conclusion deux-points normal point")
    }

    func formeDiteAllerRetour() {
        // Ce que l'on apprend à Whisper, repassé dans le post-traitement, redonne le texte écrit
        let t = "Indication\(NB): contrôle.\nRésultats\(NB):\n- Foie normal, rate de 11,5 cm (normale).\n\nConclusion\(NB): normal."
        let back = pipeline.process(SpokenForm.make(t, dictatePunctuation: true), settings: EffectiveSettings())
        expect(back == "Indication\(NB): contrôle.\nRésultats\(NB):\n- Foie normal, rate de 11,5 cm (normale).\n\nConclusion\(NB): normal.")
    }

    func formeDiteNaturelle() {
        expect(SpokenForm.make("Résultats :\n- Foie normal.\n- Rate normale.", dictatePunctuation: false)
               == "Résultats : Foie normal. Rate normale.")
    }

    func decoupage() {
        let text = "Indication : douleur.\nRésultats : le foie est de taille normale. La vésicule est alithiasique. Le pancréas est normal. Les reins sont normaux. La rate est homogène et de taille normale.\nConclusion : examen normal."
        let segs = ReadingSegmenter.segments(text, maxCharacters: 120)
        expect(segs.count >= 2)
        expect(segs.allSatisfy { $0.count <= 160 })
        expect(segs.first?.hasPrefix("Indication : douleur.\nRésultats") == true)
        expect(segs.joined(separator: " ").replacingOccurrences(of: "\n", with: " ").contains("Conclusion : examen normal."))
    }

    func tauxErreur() {
        expect(TextMetrics.wordErrorRate(reference: "Le foie est normal.", hypothesis: "le foie est normal") == 0)
        expect(TextMetrics.wordErrorRate(reference: "le foie est normal", hypothesis: "le foi est normal") == 0.25)
    }

    func correctionsDetectees() {
        let c = TextMetrics.corrections(original: "Lésion hypo échogène de la rate, contrôle par irm.",
                                        corrected: "Lésion hypoéchogène de la rate, contrôle par IRM.")
        expect(c == [.init(from: "hypo échogène", to: "hypoéchogène"), .init(from: "irm", to: "IRM")])
        expect(TextMetrics.corrections(original: "identique", corrected: "identique").isEmpty)
    }

    func wav() {
        let s: [Float] = [0, 0.5, -0.5, 1, -1]
        let back = WAVFile.decode(WAVFile.encode(s))!
        expect(back.count == 5 && abs(back[1] - 0.5) < 0.001 && abs(back[4] + 1) < 0.001)
        expect(WAVFile.encode(s).count == 44 + 10)
    }

    func stockage() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("rw-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = TrainingStore(root: dir)
        try store.saveCorpus([CorpusReport(titre: "Écho", type: "Échographie", texte: "Foie normal.")])
        expect(store.loadCorpus().first?.titre == "Écho")
        let sample = TrainingSample(source: "lecture", texteEcrit: "Foie normal.", texteCible: "Foie normal point",
                                    texteEntendu: "Foie normal.", duree: 1.5, wer: 0)
        try store.addSample(sample, audio: [Float](repeating: 0.1, count: 24_000))
        expect(store.samples().count == 1)
        expect(TrainingStore.stats(store.samples()).readingSeconds == 1.5)
        store.delete(sample.id)
        expect(store.samples().isEmpty)
    }

    func typeDevine() {
        expect(CorpusReport.guessType(title: "CR TDM thorax", text: "") == "Scanner")
        expect(CorpusReport.guessType(title: "compte rendu", text: "ÉCHOGRAPHIE ABDOMINALE") == "Échographie")
        expect(CorpusReport.guessType(title: "irm genou", text: "") == "IRM")
        expect(CorpusReport.guessType(title: "x", text: "Radiographie du thorax de face") == "Radiographie")
    }
}
