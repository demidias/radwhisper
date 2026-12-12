import AppKit
import RadWhisperCore
import RadWhisperEngine

/// Lance training/run.sh (Python : LoRA + conversion CoreML) et suit sa
/// progression. Tout s'exécute sur ce Mac.
@MainActor
final class TrainingRunner: ObservableObject {
    enum State: Equatable { case idle, running, finished, failed(String), cancelled }

    struct Step {
        let code: String
        let title: String
        let weight: Double
    }

    /// Étapes, dans l'ordre, avec leur part approximative de la durée totale.
    static let steps: [Step] = [
        Step(code: "environnement", title: "Préparation de l'environnement", weight: 0.04),
        Step(code: "preparation", title: "Lecture des échantillons", weight: 0.01),
        Step(code: "modele", title: "Chargement du modèle de départ", weight: 0.04),
        Step(code: "evaluation_initiale", title: "Mesure du modèle actuel", weight: 0.06),
        Step(code: "entrainement", title: "Entraînement", weight: 0.58),
        Step(code: "evaluation_finale", title: "Mesure du nouveau modèle", weight: 0.06),
        Step(code: "fusion", title: "Fusion des poids", weight: 0.03),
        Step(code: "conversion", title: "Conversion CoreML", weight: 0.16),
        Step(code: "installation", title: "Installation", weight: 0.02),
    ]

    static let minimumSamples = 30

    @Published private(set) var state: State = .idle
    @Published private(set) var stepIndex = 0
    @Published private(set) var stepProgress = 0.0
    @Published private(set) var message = ""
    @Published private(set) var log: [String] = []
    @Published private(set) var result: TrainingReport?
    @Published private(set) var startedAt: Date?

    private var process: Process?
    private var activity: NSObjectProtocol?
    private var cancelRequested = false
    private var lastError: String?

    var isRunning: Bool { state == .running }

    /// Un modèle entraîné attend sa conversion (échec précédent) : elle peut
    /// être relancée sans réentraîner.
    static var conversionPending: Bool {
        let fusion = AppPaths.supportDirectory.appendingPathComponent("outils-entrainement/travail/fusion")
        return FileManager.default.fileExists(atPath: fusion.appendingPathComponent("tokenizer.json").path)
    }

    var overallProgress: Double {
        if state == .finished { return 1 }
        let done = Self.steps.prefix(stepIndex).reduce(0) { $0 + $1.weight }
        let total = Self.steps.reduce(0) { $0 + $1.weight }
        return min(1, (done + Self.steps[stepIndex].weight * stepProgress) / total)
    }

    var stepTitle: String { Self.steps[stepIndex].title }

    /// - Parameters:
    ///   - cleanedAudio: dossier de l'audio nettoyé comme en dictée.
    ///   - prompt: fichier de l'amorce donnée à Whisper en dictée (vocabulaire).
    ///   - synthetic: utiliser les exemples de synthèse (décodeur seulement).
    func start(cleanedAudio: URL? = nil, prompt: URL? = nil, synthetic: Bool = true, resumeConversion: Bool = false) {
        guard !isRunning else { return }
        guard let dir = ModelCatalog.trainingScriptsDirectory else {
            state = .failed("Scripts d'entraînement introuvables dans l'application.")
            return
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/bash")
        var args: [String] = [dir.appendingPathComponent("run.sh").path,
                               "--min-echantillons", "\(Self.minimumSamples)"]
        if let c = cleanedAudio { args += ["--audio-nettoye", c.path] }
        if let a = prompt { args += ["--amorce", a.path] }
        if !synthetic { args.append("--sans-synthese") }
        if resumeConversion { args.append("--conversion-seule") }
        p.arguments = args
        var env = ProcessInfo.processInfo.environment
        env["RADWHISPER_DIR"] = AppPaths.supportDirectory.path
        env["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin"
        env["PYTHONUNBUFFERED"] = "1"
        p.environment = env
        p.currentDirectoryURL = dir

        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        let buffer = LineBuffer()
        pipe.fileHandleForReading.readabilityHandler = { [weak self] h in
            let data = h.availableData
            let lines = data.isEmpty ? buffer.flush() : buffer.append(data)
            if data.isEmpty { h.readabilityHandler = nil }
            guard !lines.isEmpty else { return }
            Task { @MainActor in self?.handle(lines) }
        }
        p.terminationHandler = { [weak self] proc in
            let status = proc.terminationStatus
            // Laisse les dernières lignes arriver avant de conclure
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(300)) {
                MainActor.assumeIsolated { self?.finish(status: status) }
            }
        }

        state = .running
        stepIndex = 0
        stepProgress = 0
        message = "Démarrage…"
        log = []
        result = nil
        lastError = nil
        cancelRequested = false
        startedAt = Date()
        do {
            try p.run()
            process = p
            // Empêche la mise en veille pendant l'entraînement (pas l'écran)
            activity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiated, .idleSystemSleepDisabled],
                reason: "Entraînement du modèle RadWhisper")
            Log.app.info("Entraînement lancé")
        } catch {
            state = .failed(error.localizedDescription)
        }
    }

    func cancel() {
        guard let p = process, p.isRunning else { return }
        cancelRequested = true
        message = "Annulation…"
        // Le script lance des sous-processus (uv, Python, conversion) : on les arrête tous.
        for pid in Self.descendants(of: p.processIdentifier).reversed() { kill(pid, SIGTERM) }
        p.terminate()
    }

    private func finish(status: Int32) {
        if let a = activity { ProcessInfo.processInfo.endActivity(a) }
        activity = nil
        process = nil
        if cancelRequested {
            state = .cancelled
            message = "Entraînement annulé"
        } else if status == 0, result != nil {
            state = .finished
        } else {
            state = .failed(lastError ?? "Le script s'est arrêté (code \(status)). Voir le journal.")
        }
        Log.app.info("Entraînement terminé : \(String(describing: self.state), privacy: .public)")
    }

    private func handle(_ lines: [String]) {
        for line in lines {
            if line.hasPrefix("@@RW "), let ev = Self.parse(String(line.dropFirst(5))) {
                apply(ev)
            } else if !line.isEmpty {
                log.append(line)
            }
        }
        if log.count > 400 { log.removeFirst(log.count - 400) }
    }

    private struct Event: Decodable {
        var etape: String
        var progression: Double?
        var message: String?
        var resultat: TrainingReport?
    }

    private static func parse(_ json: String) -> Event? {
        try? JSONDecoder().decode(Event.self, from: Data(json.utf8))
    }

    private func apply(_ ev: Event) {
        if let m = ev.message {
            message = m
            log.append("▸ " + m)
        }
        switch ev.etape {
        case "erreur":
            lastError = ev.message
        case "annule":
            cancelRequested = true
        case "termine":
            result = ev.resultat
            stepIndex = Self.steps.count - 1
            stepProgress = 1
        default:
            if let i = Self.steps.firstIndex(where: { $0.code == ev.etape }) {
                if i != stepIndex { stepIndex = i; stepProgress = 0 }
                if let p = ev.progression { stepProgress = p }
            }
        }
    }

    /// Descendants d'un processus (pgrep -P, récursif).
    private static func descendants(of pid: pid_t) -> [pid_t] {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        p.arguments = ["-P", "\(pid)"]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return [] }
        p.waitUntilExit()
        let children = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .split(whereSeparator: \.isNewline).compactMap { pid_t($0) }
        return children.flatMap { [$0] + descendants(of: $0) }
    }
}

/// Découpe un flux d'octets en lignes (appelé hors du fil principal).
private final class LineBuffer: @unchecked Sendable {
    private var pending = Data()
    private let lock = NSLock()

    func append(_ data: Data) -> [String] {
        lock.lock(); defer { lock.unlock() }
        pending.append(data)
        var lines: [String] = []
        while let nl = pending.firstIndex(of: 0x0A) {
            let lineData = pending[pending.startIndex..<nl]
            lines.append(Self.clean(String(decoding: lineData, as: UTF8.self)))
            pending.removeSubrange(pending.startIndex...nl)
        }
        return lines
    }

    func flush() -> [String] {
        lock.lock(); defer { lock.unlock() }
        guard !pending.isEmpty else { return [] }
        let s = Self.clean(String(decoding: pending, as: UTF8.self))
        pending = Data()
        return [s]
    }

    /// Les barres de progression (\r) ne gardent que leur dernier état.
    private static func clean(_ s: String) -> String {
        (s.split(separator: "\r", omittingEmptySubsequences: true).last.map(String.init) ?? "")
            .trimmingCharacters(in: .whitespaces)
    }
}
