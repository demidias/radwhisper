import CoreML
import Foundation
import RadWhisperCore
import WhisperKit

public enum TranscriberError: LocalizedError {
    case notLoaded
    case modelMissing(String)

    public var errorDescription: String? {
        switch self {
        case .notLoaded: return "Le modèle Whisper n'est pas encore chargé."
        case .modelMissing(let m):
            return "Modèle « \(m) » absent et mode hors ligne actif. Lancez une fois RadWhisper avec \"hors_ligne\": false, ou `radwhisper-cli telecharger`."
        }
    }
}

/// Reconnaissance vocale locale (WhisperKit / CoreML : GPU + Neural Engine).
///
/// Le modèle est chargé une seule fois et « chauffé » (une transcription à
/// vide) pour que la première dictée soit aussi rapide que les suivantes.
/// Après le premier téléchargement, son dossier est mémorisé : les lancements
/// suivants n'accèdent plus du tout au réseau.
public actor Transcriber {
    private var pipe: WhisperKit?
    private var loadedModel: String?
    private var loadedCompute: Compute?

    /// Composants de calcul : "neural" (moteur neuronal) ou "gpu".
    public struct Compute: Equatable, Sendable {
        public var encoder: String
        public var decoder: String
        public init(encoder: String = "neural", decoder: String = "neural") {
            self.encoder = encoder
            self.decoder = decoder
        }
        static func units(_ s: String) -> MLComputeUnits { s == "gpu" ? .cpuAndGPU : .cpuAndNeuralEngine }
        var options: ModelComputeOptions {
            ModelComputeOptions(audioEncoderCompute: Self.units(encoder), textDecoderCompute: Self.units(decoder))
        }
    }

    public init() {}

    public var isReady: Bool { pipe != nil }

    public static var modelsDirectory: URL {
        AppPaths.supportDirectory.appendingPathComponent("models", isDirectory: true)
    }

    private static func markerURL(_ model: String) -> URL {
        modelsDirectory.appendingPathComponent("\(model).chemin")
    }

    /// Dossier local du modèle s'il a déjà été téléchargé.
    public static func localFolder(for model: String) -> String? {
        guard let p = try? String(contentsOf: markerURL(model), encoding: .utf8) else { return nil }
        let path = p.trimmingCharacters(in: .whitespacesAndNewlines)
        return FileManager.default.fileExists(atPath: path) ? path : nil
    }

    /// Étapes affichées pendant le chargement.
    public enum LoadStep: Sendable {
        case downloading(fraction: Double)
        case compiling
        case warmingUp
    }

    public func load(
        model: String, offline: Bool, compute: Compute = Compute(), progress: (@Sendable (LoadStep) -> Void)? = nil
    ) async throws {
        if loadedModel == model, loadedCompute == compute, pipe != nil { return }
        pipe = nil
        let base = Self.modelsDirectory
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)

        var folder = Self.localFolder(for: model)
        if folder == nil && offline { throw TranscriberError.modelMissing(model) }

        // 1. Téléchargement (premier lancement uniquement), avec progression
        if folder == nil {
            progress?(.downloading(fraction: 0))
            let url = try await WhisperKit.download(
                variant: model, downloadBase: base,
                progressCallback: { p in progress?(.downloading(fraction: p.fractionCompleted)) })
            folder = url.path
            try? url.path.write(to: Self.markerURL(model), atomically: true, encoding: .utf8)
        }

        // 2. Chargement : macOS compile le modèle CoreML pour la puce
        //    (long la première fois, mis en cache ensuite)
        progress?(.compiling)
        // Modèle personnalisé : son tokenizer est rangé à côté des modèles CoreML
        let tokenizerFolder = folder.flatMap { f -> URL? in
            let u = URL(fileURLWithPath: f)
            return FileManager.default.fileExists(atPath: u.appendingPathComponent("tokenizer.json").path) ? u : nil
        } ?? base
        let config = WhisperKitConfig(
            model: model,
            downloadBase: base,
            modelFolder: folder,
            tokenizerFolder: tokenizerFolder,
            computeOptions: compute.options,
            verbose: false,
            logLevel: .error,
            prewarm: true,
            load: true,
            download: false
        )
        let p = try await WhisperKit(config)

        // 3. Chauffe : alloue les buffers pour que la 1re dictée soit rapide
        progress?(.warmingUp)
        _ = try? await p.transcribe(
            audioArray: [Float](repeating: 0, count: 16_000),
            decodeOptions: Self.options(language: "fr", prompt: nil, pipe: p))
        pipe = p
        loadedModel = model
        loadedCompute = compute
    }

    static func options(language: String, prompt: String?, pipe: WhisperKit) -> DecodingOptions {
        var o = DecodingOptions(
            verbose: false,
            task: .transcribe,
            language: language,
            temperature: 0,
            temperatureFallbackCount: 2,
            usePrefillPrompt: true,
            detectLanguage: false,
            skipSpecialTokens: true,
            withoutTimestamps: true,
            chunkingStrategy: .vad
        )
        if let prompt, !prompt.isEmpty, let tok = pipe.tokenizer {
            o.promptTokens = tok.encode(text: " " + prompt)
                .filter { $0 < tok.specialTokens.specialTokenBegin }
        }
        return o
    }

    /// - Parameter samples: audio mono 16 kHz, Float32.
    ///
    /// Le texte que Whisper peut produire par fenêtre est limité (voir
    /// `DecodeBudget`) : un long enregistrement est découpé aux pauses, et un
    /// morceau dont la sortie atteint la limite est recoupé en deux.
    public func transcribe(_ samples: [Float], language: String, prompt: String?) async throws -> String {
        guard let p = pipe else { throw TranscriberError.notLoaded }
        let options = Self.options(language: language, prompt: prompt, pipe: p)
        let budget = DecodeBudget.textTokens(promptTokens: options.promptTokens?.count ?? 0)
        let special = p.tokenizer?.specialTokens.specialTokenBegin ?? Int.max
        var parts: [String] = []
        for r in SpeechSegmenter.decodeChunks(samples, textTokens: budget) {
            let t = try await decode(Array(samples[r]), pipe: p, options: options,
                                     budget: budget, special: special, depth: 0)
            if !t.isEmpty { parts.append(t) }
        }
        return parts.joined(separator: " ")
    }

    private func decode(_ audio: [Float], pipe p: WhisperKit, options: DecodingOptions,
                        budget: Int, special: Int, depth: Int) async throws -> String {
        let results = try await p.transcribe(audioArray: audio, decodeOptions: options)
        let text = results.map(\.text).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        // Plus long qu'une fenêtre : WhisperKit l'a déjà découpé lui-même
        guard depth < 3, audio.count >= 4 * 16_000, audio.count <= 30 * 16_000 else { return text }
        let produced = results.reduce(0) { n, r in
            n + r.segments.reduce(0) { $0 + $1.tokens.filter { $0 < special }.count }
        }
        guard DecodeBudget.looksTruncated(producedTokens: produced, textTokens: budget) else { return text }
        let cut = SpeechSegmenter.quietestCut(audio[...])
        let a = try await decode(Array(audio[..<cut]), pipe: p, options: options,
                                 budget: budget, special: special, depth: depth + 1)
        let b = try await decode(Array(audio[cut...]), pipe: p, options: options,
                                 budget: budget, special: special, depth: depth + 1)
        return [a, b].filter { !$0.isEmpty }.joined(separator: " ")
    }

    /// Charge un fichier audio (wav, m4a, aiff…) en mono 16 kHz.
    public static func loadAudioFile(_ path: String) throws -> [Float] {
        try AudioProcessor.loadAudioAsFloatArray(fromPath: path)
    }
}
