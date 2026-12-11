import Foundation
@testable import RadWhisperCore

struct AudioTests {
    /// Bruit blanc déterministe (générateur congruentiel), uniforme ±a.
    static func noise(_ n: Int, amplitude a: Float, seed: UInt32 = 1) -> [Float] {
        var s = seed
        return (0..<n).map { _ in
            s = s &* 1_664_525 &+ 1_013_904_223
            return (Float(s >> 8) / Float(1 << 24) * 2 - 1) * a
        }
    }

    static func sine(_ f: Float, _ n: Int, amplitude a: Float = 0.5) -> [Float] {
        (0..<n).map { a * sin(2 * Float.pi * f * Float($0) / 16_000) }
    }

    /// « Voix » synthétique : 4 syllabes harmoniques (f0 140 Hz) séparées de pauses.
    static func voice(_ n: Int) -> (signal: [Float], voiced: [Range<Int>], pauses: [Range<Int>]) {
        var x = [Float](repeating: 0, count: n)
        var voiced: [Range<Int>] = [], pauses: [Range<Int>] = []
        for (i, start) in [8000, 20800, 33600, 46400].enumerated() {
            let len = 9600
            for j in 0..<len where start + j < n {
                let t = Float(j) / 16_000
                let env = sin(Float.pi * Float(j) / Float(len))
                var v: Float = 0
                for h in 1...12 { v += sin(2 * Float.pi * 140 * Float(h) * t) / Float(h) }
                x[start + j] = env * v * 0.15
            }
            voiced.append((start + 1600)..<(start + 8000))
            pauses.append((start - 2000)..<(start - 400))
            _ = i
        }
        return (x, voiced, pauses)
    }

    static func ratio(_ y: [Float], _ a: [Range<Int>], _ b: [Range<Int>]) -> Float {
        func r(_ rs: [Range<Int>]) -> Float {
            var s: Float = 0, c = 0
            for range in rs { for i in range { s += y[i] * y[i]; c += 1 } }
            return (s / Float(max(c, 1))).squareRoot()
        }
        return 20 * log10(r(a) / max(r(b), 1e-9))
    }

    func fftAllerRetour() {
        let fft = FFT(size: 512)
        let x = AudioTests.noise(512, amplitude: 1)
        var re = x, im = [Float](repeating: 0, count: 512)
        fft.forward(&re, &im)
        fft.inverse(&re, &im)
        let err = zip(re, x).map { abs($0 - $1) }.max() ?? 1
        expect(err < 1e-4, "erreur aller-retour \(err)")
        // Une sinusoïde tombe dans son bin
        var s = AudioTests.sine(1000, 512), si = [Float](repeating: 0, count: 512)
        fft.forward(&s, &si)
        let mags = (0..<256).map { s[$0] * s[$0] + si[$0] * si[$0] }
        expect(mags.firstIndex(of: mags.max()!) == 32)   // 1000 Hz × 512 / 16000
    }

    func passeHaut() {
        let n = 16_000
        let low = AudioCleanup.highPass(AudioTests.sine(30, n), cutoff: 100)
        let mid = AudioCleanup.highPass(AudioTests.sine(1000, n), cutoff: 100)
        let tail = 4000..<n
        let lowDb = 20 * log10(AudioCleanup.rms(low[tail]) / AudioCleanup.rms(AudioTests.sine(30, n)[tail]))
        let midDb = 20 * log10(AudioCleanup.rms(mid[tail]) / AudioCleanup.rms(AudioTests.sine(1000, n)[tail]))
        expect(lowDb < -15, "30 Hz : \(lowDb) dB")
        expect(abs(midDb) < 0.5, "1 kHz : \(midDb) dB")
    }

    func reductionBruit() {
        let n = 64_000
        let v = AudioTests.voice(n)
        let noisy = zip(v.signal, AudioTests.noise(n, amplitude: 0.035)).map { $0 + $1 }
        let before = AudioTests.ratio(noisy, v.voiced, v.pauses)
        for strength in [AudioCleanup.Strength.doux, .fort] {
            let out = AudioCleanup.process(noisy, options: .init(highPass: true, noiseReduction: strength, normalize: false))
            expect(out.count == noisy.count)
            expect(out.allSatisfy { $0.isFinite })
            let after = AudioTests.ratio(out, v.voiced, v.pauses)
            expect(after - before > 5, "\(strength) : \(before) → \(after) dB")
            // La voix est conservée (au moins 80 % de son niveau)
            let kept = AudioTests.ratio(out, v.voiced, []) - AudioTests.ratio(v.signal, v.voiced, [])
            expect(kept > -2, "\(strength) : voix \(kept) dB")
        }
    }

    func casLimites() {
        expect(AudioCleanup.process([], options: .init()).isEmpty)
        let zeros = [Float](repeating: 0, count: 16_000)
        expect(AudioCleanup.process(zeros, options: .init()) == zeros)
        let short = AudioTests.noise(300, amplitude: 0.1)
        expect(AudioCleanup.process(short, options: .init()).count == 300)
        let x = AudioTests.noise(8000, amplitude: 0.2)
        expect(AudioCleanup.process(x, options: .off) == x)
    }

    func normalisation() {
        let quiet = AudioTests.voice(64_000).signal.map { $0 * 0.1 }
        let out = AudioCleanup.normalize(quiet)
        let gain = (out.map(abs).max() ?? 0) / (quiet.map(abs).max() ?? 1)
        expect(gain > 3 && gain <= 8.01, "gain \(gain)")
        expect((out.map(abs).max() ?? 0) <= 0.9)
        // Bruit de fond seul (aucune voix) : pas d'amplification
        let hiss = AudioTests.noise(32_000, amplitude: 0.002)
        expect(AudioCleanup.normalize(hiss) == hiss)
    }

    func reglagesAudio() throws {
        let d = AppSettings()
        expect(d.audio.cleanupOptions() == AudioCleanup.Options(highPass: true, noiseReduction: .doux, normalize: true))
        let s = try AppSettings.load(jsonc: #"{ "audio": { "reduction_bruit": "fort", "passe_haut": false } }"#)
        expect(s.audio.cleanupOptions().noiseReduction == .fort && !s.audio.cleanupOptions().highPass)
        expect(s.audio.cleanupOptions(strength: "aucun").noiseReduction == .aucun)
        expect(s.audio.cleanupOptions(strength: "n'importe quoi").noiseReduction == .doux)
    }
}
