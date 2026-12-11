import AVFoundation
import Foundation

/// Débruitage par réseau de neurones DeepFilterNet 3 (local, licence MIT/Apache).
///
/// La bibliothèque (libdf.dylib, compilée depuis le code Rust officiel) et le
/// modèle sont livrés dans l'application ; ils sont chargés à la demande
/// (dlopen) : sans eux, l'option n'apparaît simplement pas.
///
/// DeepFilterNet travaille à 48 kHz par trames de 10 ms (480 échantillons),
/// avec 30 ms de retard. L'audio 16 kHz est suréchantillonné, traité, puis
/// rééchantillonné à 16 kHz. Le retard est sans effet sur la reconnaissance ;
/// une fin de 100 ms de silence fait sortir les derniers échantillons.
public final class DeepFilter {
    private typealias CreateFn = @convention(c) (UnsafePointer<CChar>, Float, UnsafePointer<CChar>?) -> OpaquePointer?
    private typealias FrameLengthFn = @convention(c) (OpaquePointer?) -> Int
    private typealias ProcessFn = @convention(c) (OpaquePointer?, UnsafeMutablePointer<Float>, UnsafeMutablePointer<Float>) -> Float
    private typealias FreeFn = @convention(c) (OpaquePointer?) -> Void

    private struct Library {
        let create: CreateFn
        let frameLength: FrameLengthFn
        let process: ProcessFn
        let free: FreeFn
        let model: String
    }

    /// Atténuation maximale (dB) : limitée, un débruitage total nuit à la reconnaissance.
    public static let attenuationLimit: Float = 18

    /// Dossiers où chercher libdf.dylib et DeepFilterNet3_onnx.tar.gz.
    static var searchDirectories: [URL] {
        var dirs: [URL] = []
        if let env = ProcessInfo.processInfo.environment["RADWHISPER_DEEPFILTER"], !env.isEmpty {
            dirs.append(URL(fileURLWithPath: env))
        }
        if let f = Bundle.main.privateFrameworksURL { dirs.append(f) }
        if let r = Bundle.main.resourceURL { dirs.append(r.appendingPathComponent("deepfilter")) }
        if let exe = Bundle.main.executableURL?.deletingLastPathComponent() {
            dirs.append(exe.appendingPathComponent("deepfilter"))
        }
        return dirs
    }

    private static func find(_ name: String) -> String? {
        searchDirectories.map { $0.appendingPathComponent(name).path }
            .first { FileManager.default.fileExists(atPath: $0) }
    }

    private static let library: Library? = {
        guard let lib = find("libdf.dylib"), let model = find("DeepFilterNet3_onnx.tar.gz"),
              let h = dlopen(lib, RTLD_NOW | RTLD_LOCAL) else { return nil }
        guard let c = dlsym(h, "df_create"), let l = dlsym(h, "df_get_frame_length"),
              let p = dlsym(h, "df_process_frame"), let f = dlsym(h, "df_free") else { return nil }
        return Library(create: unsafeBitCast(c, to: CreateFn.self),
                       frameLength: unsafeBitCast(l, to: FrameLengthFn.self),
                       process: unsafeBitCast(p, to: ProcessFn.self),
                       free: unsafeBitCast(f, to: FreeFn.self),
                       model: model)
    }()

    /// Traces de diagnostic (outil en ligne de commande).
    nonisolated(unsafe) public static var trace: ((String) -> Void)?

    /// Bibliothèque et modèle présents.
    public static var isAvailable: Bool { library != nil }

    // MARK: - Traitement en continu

    private let lib: Library
    private let state: OpaquePointer
    private let hop: Int
    private let format16 = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
    private let format48 = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false)!
    private var up: AVAudioConverter
    private var down: AVAudioConverter
    private var pending: [Float] = []      // 48 kHz en attente d'une trame complète
    private var output: [Float] = []       // 16 kHz débruité
    private var inBuf: [Float]
    private var outBuf: [Float]
    private var firstFrame = true

    /// Charge le modèle (~0,5 s) : à faire hors du fil principal, une seule fois.
    public init?() {
        guard let lib = Self.library else { return nil }
        Self.trace?("df_create(\(lib.model))")
        let st: OpaquePointer? = lib.model.withCString { lib.create($0, Self.attenuationLimit, nil) }
        guard let st else { return nil }
        Self.trace?("df_get_frame_length")
        let hop = lib.frameLength(st)
        Self.trace?("trame = \(hop)")
        guard hop > 0, let up = AVAudioConverter(from: format16, to: format48),
              let down = AVAudioConverter(from: format48, to: format16) else {
            lib.free(st)
            return nil
        }
        self.lib = lib
        self.state = st
        self.hop = hop
        self.up = up
        self.down = down
        inBuf = [Float](repeating: 0, count: hop)
        outBuf = [Float](repeating: 0, count: hop)
    }

    deinit { lib.free(state) }

    /// Nouvelle dictée : vide les tampons (l'état du réseau, lui, est conservé).
    public func reset() {
        pending = []
        output = []
        up.reset()
        down.reset()
    }

    /// Ajoute de l'audio 16 kHz (au fil de la capture).
    public func feed(_ x16: [Float]) {
        guard !x16.isEmpty else { return }
        pending += Self.convert(x16, with: up, from: format16, to: format48)
        var processed: [Float] = []
        var i = 0
        while i + hop <= pending.count {
            if firstFrame { Self.trace?("df_process_frame (1re trame)") }
            for k in 0..<hop { inBuf[k] = pending[i + k] }
            _ = inBuf.withUnsafeMutableBufferPointer { inp in
                outBuf.withUnsafeMutableBufferPointer { outp in
                    lib.process(state, inp.baseAddress!, outp.baseAddress!)
                }
            }
            if firstFrame { Self.trace?("1re trame traitée"); firstFrame = false }
            processed += outBuf
            i += hop
        }
        pending.removeFirst(i)
        if !processed.isEmpty {
            output += Self.convert(processed, with: down, from: format48, to: format16)
        }
    }

    /// Audio débruité produit jusqu'ici, à partir de l'échantillon `index`
    /// (dictée au fil de l'eau). Légèrement en retard sur l'entrée (~40 ms).
    public func output(from index: Int) -> [Float] {
        index < output.count ? Array(output[index...]) : []
    }

    /// Termine la dictée et renvoie l'audio 16 kHz débruité.
    public func finish() -> [Float] {
        feed([Float](repeating: 0, count: 1600))   // 100 ms : sortie des derniers échantillons
        let out = output
        reset()
        return out
    }

    /// Traitement d'un enregistrement complet (comparatif, outil en ligne de commande).
    public func process(_ x16: [Float]) -> [Float] {
        reset()
        var i = 0
        while i < x16.count {
            feed(Array(x16[i..<min(i + 16_000, x16.count)]))
            i += 16_000
        }
        return finish()
    }

    private static func convert(_ x: [Float], with c: AVAudioConverter, from: AVAudioFormat, to: AVAudioFormat) -> [Float] {
        guard let inBuffer = AVAudioPCMBuffer(pcmFormat: from, frameCapacity: AVAudioFrameCount(x.count)) else { return [] }
        inBuffer.frameLength = AVAudioFrameCount(x.count)
        x.withUnsafeBufferPointer { inBuffer.floatChannelData![0].update(from: $0.baseAddress!, count: x.count) }
        let cap = AVAudioFrameCount(Double(x.count) * to.sampleRate / from.sampleRate + 256)
        guard let out = AVAudioPCMBuffer(pcmFormat: to, frameCapacity: cap) else { return [] }
        var consumed = false
        var error: NSError?
        c.convert(to: out, error: &error) { _, status in
            if consumed { status.pointee = .noDataNow; return nil }
            consumed = true
            status.pointee = .haveData
            return inBuffer
        }
        guard error == nil, let ch = out.floatChannelData else { return [] }
        return Array(UnsafeBufferPointer(start: ch[0], count: Int(out.frameLength)))
    }
}
