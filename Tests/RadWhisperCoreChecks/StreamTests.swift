import Foundation
@testable import RadWhisperCore

/// Dictée au fil de l'eau : découpage aux pauses.
struct StreamTests {
    /// Parole synthétique continue (harmoniques de 140 Hz, syllabes de 200 ms).
    static func speech(_ seconds: Double) -> [Float] {
        let n = Int(seconds * 16_000)
        return (0..<n).map { i in
            let t = Float(i) / 16_000
            let syl = 0.6 + 0.4 * abs(sin(Float.pi * t / 0.2))
            var v: Float = 0
            for h in 1...8 { v += sin(2 * Float.pi * 140 * Float(h) * t) / Float(h) }
            return v * 0.08 * syl
        }
    }

    static func withNoise(_ x: [Float], _ a: Float = 0.002) -> [Float] {
        zip(x, AudioTests.noise(x.count, amplitude: a, seed: 7)).map { $0 + $1 }
    }

    static func silence(_ seconds: Double) -> [Float] { [Float](repeating: 0, count: Int(seconds * 16_000)) }

    func coupureALaPause() throws {
        let seg = SpeechSegmenter(pauseMs: 700)
        let a = Self.speech(2), pause = Self.silence(1.2), b = Self.speech(1.5)
        let x = Self.withNoise(a + pause + b)
        let cut = try require(seg.nextCut(x))
        expect(cut > a.count && cut < a.count + pause.count, "coupure \(cut) hors de la pause")
        // Le reste commence par du silence puis la parole b : pas de nouvelle coupure
        expect(seg.nextCut(x[cut...]) == nil)
    }

    func pasDeCoupureSansPauseLongue() {
        let seg = SpeechSegmenter(pauseMs: 700)
        // Pause de 300 ms seulement, et pause finale encore trop courte
        let x = Self.withNoise(Self.speech(2) + Self.silence(0.3) + Self.speech(1) + Self.silence(0.4))
        expect(seg.nextCut(x) == nil)
        // Silence seul (début de dictée) : on attend
        expect(seg.nextCut(Self.withNoise(Self.silence(3))) == nil)
    }

    func coupureForcee() throws {
        let seg = SpeechSegmenter(pauseMs: 700, maxSeconds: 6)
        var x = Self.speech(7)
        // Creux bref (moins que la pause) vers 4,5 s : c'est là qu'on coupe
        for i in 72_000..<75_200 { x[i] *= 0.02 }
        let cut = try require(seg.nextCut(Self.withNoise(x)))
        expect(cut >= 70_000 && cut <= 77_000, "coupure forcée à \(cut)")
        expect(SpeechSegmenter(pauseMs: 700, maxSeconds: 6).nextCut(Self.withNoise(Self.speech(5))) == nil)
    }

    func detectionDeParole() {
        let seg = SpeechSegmenter()
        expect(!seg.hasSpeech(Self.withNoise(Self.silence(2))), "bruit seul")
        expect(!seg.hasSpeech(Self.withNoise(Self.silence(2), 0.003)), "bruit plus fort")
        expect(seg.hasSpeech(Self.withNoise(Self.silence(0.5) + Self.speech(0.6) + Self.silence(0.5))))
    }

    func amorce() {
        expect(SpeechSegmenter.prompt(vocabulary: nil, previous: "") == nil)
        expect(SpeechSegmenter.prompt(vocabulary: "scanner, IRM.", previous: "Le foie\nest normal.")
               == "scanner, IRM. Le foie est normal.")
        let long = String(repeating: "lésion ", count: 60)
        let p = SpeechSegmenter.prompt(vocabulary: nil, previous: long, maxPrevious: 50) ?? ""
        expect(p.count <= 50 && p.hasPrefix("lésion"), "« \(p) »")
    }
}
