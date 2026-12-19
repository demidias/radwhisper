import Foundation

/// Découpage de la dictée « au fil de l'eau » : repère, dans l'audio capturé
/// depuis la dernière coupure, une pause assez longue après de la parole.
/// Chaque morceau est transcrit et inséré pendant que l'on continue à parler.
///
/// Le seuil voix/silence est relatif au morceau (bruit de fond mesuré sur ses
/// trames les plus calmes), avec un plancher absolu : il s'adapte au micro
/// et à la pièce sans réglage.
public struct SpeechSegmenter: Sendable {
    /// Pause (ms) qui termine un morceau.
    public var pauseMs = 700
    /// Parole minimale (ms) avant d'accepter une coupure.
    public var minSpeechMs = 500
    /// Au-delà (s), coupure forcée au moment le plus calme.
    public var maxSeconds = 20.0
    /// Niveau RMS sous lequel une trame est toujours du silence.
    public var minLevel: Float = 0.004

    public static let sampleRate = 16_000
    static let frame = 320   // 20 ms

    public init(pauseMs: Int = 700, maxSeconds: Double = 20, minLevel: Float = 0.004) {
        self.pauseMs = pauseMs
        self.maxSeconds = maxSeconds
        self.minLevel = minLevel
    }

    /// RMS par trame de 20 ms.
    static func frameLevels(_ x: ArraySlice<Float>) -> [Float] {
        let n = x.count / frame
        var out = [Float](repeating: 0, count: n)
        var i = x.startIndex
        for f in 0..<n {
            var s: Float = 0
            for k in i..<(i + frame) { s += x[k] * x[k] }
            out[f] = (s / Float(frame)).squareRoot()
            i += frame
        }
        return out
    }

    /// Seuil voix/silence pour ces trames.
    func threshold(_ levels: [Float]) -> Float {
        guard !levels.isEmpty else { return minLevel }
        let sorted = levels.sorted()
        let floor = sorted[Int(Double(sorted.count - 1) * 0.15)]
        let loud = sorted[Int(Double(sorted.count - 1) * 0.95)]
        // 3× le bruit de fond, sans dépasser le tiers des passages forts
        return max(minLevel, min(floor * 3, loud / 3))
    }

    /// Trames de parole.
    func voiced(_ levels: [Float]) -> [Bool] {
        let thr = threshold(levels)
        return levels.map { $0 > thr }
    }

    /// Vrai si le morceau contient assez de parole pour être transcrit
    /// (Whisper invente du texte sur du silence).
    public func hasSpeech(_ x: ArraySlice<Float>) -> Bool {
        let v = voiced(Self.frameLevels(x))
        return v.filter { $0 }.count * Self.frame * 1000 / Self.sampleRate >= min(minSpeechMs, 250)
    }

    public func hasSpeech(_ x: [Float]) -> Bool { hasSpeech(x[...]) }

    /// Position (en échantillons, depuis le début de `x`) où couper, ou nil
    /// s'il faut attendre la suite.
    public func nextCut(_ x: ArraySlice<Float>) -> Int? {
        let levels = Self.frameLevels(x)
        guard !levels.isEmpty else { return nil }
        let v = voiced(levels)
        let msPerFrame = Self.frame * 1000 / Self.sampleRate
        let pauseFrames = max(1, pauseMs / msPerFrame)
        let minSpeechFrames = max(1, minSpeechMs / msPerFrame)

        var speech = 0
        var silence = 0
        for (f, isVoice) in v.enumerated() {
            if isVoice {
                speech += 1
                silence = 0
            } else {
                silence += 1
                if silence == pauseFrames && speech >= minSpeechFrames {
                    // Milieu de la pause : la fin du mot et le début du suivant restent entiers
                    let cut = f + 1 - pauseFrames / 2
                    return cut * Self.frame
                }
            }
        }

        // Morceau trop long sans pause : coupure au moment le plus calme
        // de sa seconde moitié (lissé sur 100 ms)
        let maxFrames = Int(maxSeconds * 1000) / msPerFrame
        guard levels.count >= maxFrames else { return nil }
        let from = levels.count / 2
        var best = from, bestLevel = Float.greatestFiniteMagnitude
        for f in from..<(levels.count - 2) {
            let lo = max(0, f - 2), hi = min(levels.count, f + 3)
            let m = levels[lo..<hi].reduce(0, +) / Float(hi - lo)
            if m < bestLevel { bestLevel = m; best = f }
        }
        return best * Self.frame
    }

    public func nextCut(_ x: [Float]) -> Int? { nextCut(x[...]) }

    /// Amorce Whisper d'un morceau : vocabulaire, puis fin du texte déjà
    /// dicté (Whisper enchaîne mieux la phrase en cours).
    public static func prompt(vocabulary: String?, previous: String, maxPrevious: Int = 200) -> String? {
        let prev = previous.replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespaces)
        var tail = String(prev.suffix(maxPrevious))
        // Commencer à un début de mot
        if prev.count > maxPrevious, let sp = tail.firstIndex(of: " ") {
            tail = String(tail[tail.index(after: sp)...])
        }
        let parts = [vocabulary, tail.isEmpty ? nil : tail].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }
}

extension SpeechSegmenter {
    /// Découpe un long enregistrement en morceaux de `minSeconds` à
    /// `maxSeconds`, coupés aux pauses (entraînement : 30 s au plus).
    /// Le segmenteur doit avoir `maxSeconds` ≤ celui demandé ici.
    public func split(_ audio: [Float], minSeconds: Double = 8, maxSeconds: Double = 25) -> [Range<Int>] {
        let minLen = Int(minSeconds * 16_000), maxLen = Int(maxSeconds * 16_000)
        guard audio.count > maxLen else { return audio.isEmpty ? [] : [0..<audio.count] }
        var out: [Range<Int>] = []
        var groupStart = 0, pos = 0
        while pos < audio.count {
            let cut = nextCut(audio[pos...]).map { max(1, $0) }
            let next = cut.map { pos + $0 } ?? audio.count
            if next - groupStart > maxLen && pos > groupStart {
                // Le morceau suivant ferait dépasser : on ferme le groupe avant lui
                out.append(groupStart..<pos)
                groupStart = pos
            }
            pos = next
            if pos - groupStart >= minLen || pos >= audio.count {
                out.append(groupStart..<pos)
                groupStart = pos
            }
        }
        return out
    }
}
