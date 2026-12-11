import Foundation

/// Nettoyage de l'audio dicté (mono 16 kHz) avant Whisper :
///
/// 1. **Passe-haut** 100 Hz : souffle de ventilation, vibrations du bureau,
///    chocs sur le micro, composante continue.
/// 2. **Réduction de bruit** spectrale : le bruit de fond stationnaire
///    (ordinateur, climatisation, brouhaha lointain) est estimé sur les
///    passages les plus calmes de l'enregistrement, puis atténué bande par
///    bande. L'atténuation est plafonnée (12 dB en « doux ») : un débruitage
///    agressif abîme la voix et fait plus d'erreurs de reconnaissance qu'il
///    n'en évite.
/// 3. **Normalisation** : une voix faible ou éloignée du micro est ramenée à un
///    niveau régulier (gain plafonné, pour ne pas amplifier un enregistrement
///    vide).
///
/// Pur Swift, sans dépendance : testable partout, ~10 ms pour 10 s d'audio.
public enum AudioCleanup {

    public enum Strength: String, Codable, Sendable, CaseIterable {
        case aucun, doux, fort
        /// Réseau de neurones DeepFilterNet 3 (appliqué par RadWhisperEngine,
        /// pendant la capture ; ici, seuls passe-haut et normalisation)
        case deepfilter

        /// (sur-soustraction, gain plancher en amplitude)
        var parameters: (alpha: Float, floor: Float)? {
            switch self {
            case .aucun: return nil
            case .doux: return (1.5, 0.25)    // −12 dB au plus
            case .fort: return (2.2, 0.12)    // −18 dB au plus
            case .deepfilter: return nil
            }
        }

        public var label: String {
            switch self {
            case .aucun: return "Aucune"
            case .doux: return "Douce (conseillée)"
            case .fort: return "Forte (environnement bruyant)"
            case .deepfilter: return "IA — DeepFilterNet"
            }
        }
    }

    public struct Options: Sendable, Equatable {
        public var highPass: Bool
        public var noiseReduction: Strength
        public var normalize: Bool
        public init(highPass: Bool = true, noiseReduction: Strength = .doux, normalize: Bool = true) {
            self.highPass = highPass
            self.noiseReduction = noiseReduction
            self.normalize = normalize
        }
        public static let off = Options(highPass: false, noiseReduction: .aucun, normalize: false)
        public var isOff: Bool { !highPass && noiseReduction == .aucun && !normalize }
    }

    public static let sampleRate: Float = 16_000

    public static func process(_ input: [Float], options: Options) -> [Float] {
        guard !input.isEmpty, !options.isOff else { return input }
        var x = input
        if options.highPass { x = highPass(x, cutoff: 100) }
        if let p = options.noiseReduction.parameters, x.count >= frameSize * 4 {
            x = spectralDenoise(x, alpha: p.alpha, floor: p.floor)
        }
        if options.normalize { x = normalize(x) }
        return x
    }

    // MARK: - Passe-haut (Butterworth 2e ordre, biquad RBJ)

    public static func highPass(_ x: [Float], cutoff: Float) -> [Float] {
        let w0 = 2 * Float.pi * cutoff / sampleRate
        let q: Float = 0.7071
        let alpha = sin(w0) / (2 * q)
        let cw = cos(w0)
        let a0 = 1 + alpha
        let b0 = (1 + cw) / 2 / a0, b1 = -(1 + cw) / a0, b2 = (1 + cw) / 2 / a0
        let a1 = -2 * cw / a0, a2 = (1 - alpha) / a0
        var y = [Float](repeating: 0, count: x.count)
        // Démarrage sans « clic » : état initial calé sur le premier échantillon
        var x1 = x[0], x2 = x[0], y1: Float = 0, y2: Float = 0
        for i in 0..<x.count {
            let v = b0 * x[i] + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2
            x2 = x1; x1 = x[i]; y2 = y1; y1 = v
            y[i] = v
        }
        return y
    }

    // MARK: - Réduction de bruit spectrale

    static let frameSize = 512   // 32 ms
    static let hop = 256         // 50 % de recouvrement

    static func spectralDenoise(_ x: [Float], alpha: Float, floor: Float) -> [Float] {
        let n = frameSize, h = hop, bins = n / 2 + 1
        // Fenêtre de Hann périodique : à 50 % de recouvrement, la somme vaut 1
        let window = (0..<n).map { 0.5 - 0.5 * cos(2 * Float.pi * Float($0) / Float(n)) }
        // Complément pour couvrir le début et la fin en entier
        let padded = [Float](repeating: 0, count: h) + x + [Float](repeating: 0, count: n)
        let frames = (padded.count - n) / h + 1
        let fft = FFT(size: n)

        var spectra: [([Float], [Float])] = []
        spectra.reserveCapacity(frames)
        var power = [[Float]]()
        power.reserveCapacity(frames)
        var energy = [Float]()
        energy.reserveCapacity(frames)
        for f in 0..<frames {
            var re = [Float](repeating: 0, count: n), im = [Float](repeating: 0, count: n)
            for i in 0..<n { re[i] = padded[f * h + i] * window[i] }
            fft.forward(&re, &im)
            var p = [Float](repeating: 0, count: bins)
            var e: Float = 0
            for k in 0..<bins { p[k] = re[k] * re[k] + im[k] * im[k]; e += p[k] }
            spectra.append((re, im))
            power.append(p)
            energy.append(e)
        }

        // Bruit = moyenne des 15 % de trames les plus calmes (au moins 4)
        let quietCount = max(4, frames * 15 / 100)
        let quiet = energy.indices.sorted { energy[$0] < energy[$1] }.prefix(quietCount)
        var noise = [Float](repeating: 0, count: bins)
        for f in quiet { for k in 0..<bins { noise[k] += power[f][k] } }
        for k in 0..<bins { noise[k] /= Float(quiet.count) }
        guard noise.reduce(0, +) > 1e-12 else { return x }   // silence numérique

        var out = [Float](repeating: 0, count: padded.count)
        var previous = [Float](repeating: 1, count: bins)
        for f in 0..<frames {
            var (re, im) = spectra[f]
            var gain = [Float](repeating: 1, count: bins)
            for k in 0..<bins {
                let p = power[f][k]
                // Soustraction en puissance, plancher exprimé en amplitude
                let gp = p > 0 ? max(floor * floor, 1 - alpha * noise[k] / p) : floor * floor
                var g = gp.squareRoot()
                g = 0.7 * g + 0.3 * previous[k]          // lissage : pas de « bruit musical »
                gain[k] = max(floor, min(1, g))
            }
            previous = gain
            for k in 0..<bins {
                re[k] *= gain[k]; im[k] *= gain[k]
                if k > 0 && k < n / 2 { re[n - k] *= gain[k]; im[n - k] *= gain[k] }
            }
            fft.inverse(&re, &im)
            for i in 0..<n { out[f * h + i] += re[i] }
        }
        return Array(out[h..<(h + x.count)])
    }

    // MARK: - Normalisation

    /// Ramène les passages de voix (trames de 20 ms au-dessus de −50 dBFS) à
    /// environ −20 dBFS RMS, sans dépasser −1 dBFS en crête ni un gain ×8.
    public static func normalize(_ x: [Float]) -> [Float] {
        let frame = 320
        var voiced: [Float] = []
        var i = 0
        while i + frame <= x.count {
            var s: Float = 0
            for j in i..<(i + frame) { s += x[j] * x[j] }
            let rms = (s / Float(frame)).squareRoot()
            if rms > 0.003 { voiced.append(rms) }
            i += frame
        }
        guard voiced.count >= 3 else { return x }        // rien à normaliser
        voiced.sort()
        let typical = voiced[voiced.count * 3 / 4]        // voix, pas les fins de mots
        let peak = x.reduce(0) { max($0, abs($1)) }
        guard typical > 0, peak > 0 else { return x }
        var g = 0.1 / typical
        g = min(g, 0.89 / peak, 8)
        guard abs(g - 1) > 0.05 else { return x }
        return x.map { $0 * g }
    }

    // MARK: - Mesures (diagnostic, tests)

    public static func rms(_ x: ArraySlice<Float>) -> Float {
        guard !x.isEmpty else { return 0 }
        return (x.reduce(0) { $0 + $1 * $1 } / Float(x.count)).squareRoot()
    }
}

/// FFT radix 2 itérative (taille puissance de 2), sur place.
struct FFT {
    let n: Int
    private let cosTable: [Float]
    private let sinTable: [Float]
    private let bitReverse: [Int]

    init(size: Int) {
        precondition(size > 1 && size & (size - 1) == 0, "taille de FFT : puissance de 2")
        n = size
        cosTable = (0..<size / 2).map { cos(2 * Float.pi * Float($0) / Float(size)) }
        sinTable = (0..<size / 2).map { sin(2 * Float.pi * Float($0) / Float(size)) }
        let bits = size.trailingZeroBitCount
        bitReverse = (0..<size).map { i in
            var r = 0, v = i
            for _ in 0..<bits { r = (r << 1) | (v & 1); v >>= 1 }
            return r
        }
    }

    func forward(_ re: inout [Float], _ im: inout [Float]) { transform(&re, &im, sign: -1) }

    /// Inverse, normalisée (divise par n).
    func inverse(_ re: inout [Float], _ im: inout [Float]) {
        transform(&re, &im, sign: 1)
        let s = 1 / Float(n)
        for i in 0..<n { re[i] *= s; im[i] *= s }
    }

    private func transform(_ re: inout [Float], _ im: inout [Float], sign: Float) {
        for i in 0..<n {
            let j = bitReverse[i]
            if j > i { re.swapAt(i, j); im.swapAt(i, j) }
        }
        var size = 2
        while size <= n {
            let half = size / 2, step = n / size
            var start = 0
            while start < n {
                for k in 0..<half {
                    let c = cosTable[k * step], s = sign * sinTable[k * step]
                    let a = start + k, b = a + half
                    let tr = re[b] * c - im[b] * s
                    let ti = re[b] * s + im[b] * c
                    re[b] = re[a] - tr; im[b] = im[a] - ti
                    re[a] += tr; im[a] += ti
                }
                start += size
            }
            size <<= 1
        }
    }
}
