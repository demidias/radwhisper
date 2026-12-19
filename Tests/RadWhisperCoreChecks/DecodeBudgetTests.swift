import Foundation
@testable import RadWhisperCore

/// Lecture longue tronquée : budget de texte de Whisper et découpage.
struct DecodeBudgetTests {
    func budget() {
        expect(DecodeBudget.textTokens(promptTokens: 0) == 219)
        expect(DecodeBudget.textTokens(promptTokens: 500) == 107, "amorce plafonnée à 111 jetons")
        let s = DecodeBudget.maxSeconds(textTokens: 107)
        expect(s >= 15 && s <= 20, "morceau \(s) s")
        expect(DecodeBudget.looksTruncated(producedTokens: 106, textTokens: 107))
        expect(!DecodeBudget.looksTruncated(producedTokens: 60, textTokens: 107))
    }

    func decoupageLectureLongue() {
        // 40 s de lecture avec des pauses de 0,6 s toutes les 4 s
        var x: [Float] = []
        for _ in 0..<10 { x += StreamTests.speech(3.4) + StreamTests.silence(0.6) }
        x = StreamTests.withNoise(x)
        let chunks = SpeechSegmenter.decodeChunks(x, textTokens: 107)
        let maxLen = Int(DecodeBudget.maxSeconds(textTokens: 107) * 16_000)
        expect(chunks.count >= 3, "\(chunks.count) morceaux")
        expect(chunks.allSatisfy { $0.count <= maxLen }, "morceau trop long")
        expect(chunks.first?.lowerBound == 0 && chunks.last?.upperBound == x.count, "audio incomplet")
        for (a, b) in zip(chunks, chunks.dropFirst()) { expect(a.upperBound == b.lowerBound, "trou entre morceaux") }
        // Court : un seul morceau
        expect(SpeechSegmenter.decodeChunks(StreamTests.speech(8), textTokens: 107).count == 1)
    }

    func coupureAuCalme() {
        let x = StreamTests.withNoise(StreamTests.speech(4) + StreamTests.silence(0.5) + StreamTests.speech(4))
        let cut = SpeechSegmenter.quietestCut(x[...])
        expect(cut > 4 * 16_000 && cut < Int(4.5 * 16_000), "coupure \(cut)")
    }
}
