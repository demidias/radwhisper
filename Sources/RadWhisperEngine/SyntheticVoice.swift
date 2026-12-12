import Foundation
import RadWhisperCore

/// Exemples de synthèse : des passages du corpus lus par les voix françaises
/// du Mac (`say`, hors ligne). Ils n'entraînent que le décodeur de Whisper
/// (le vocabulaire et les tournures), jamais la partie « voix ».
public enum SyntheticVoice {

    public struct Passage: Sendable {
        public var written: String
        public var rapportId: UUID?
        public var segment: Int?
        public init(written: String, rapportId: UUID? = nil, segment: Int? = nil) {
            self.written = written
            self.rapportId = rapportId
            self.segment = segment
        }
    }

    /// Voix françaises installées (au plus `limit`, voix « améliorées » d'abord).
    public static func frenchVoices(limit: Int = 4) -> [String] {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        p.arguments = ["-v", "?"]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return [] }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        let rx = Rx("^(.+?)\\s+(fr_[A-Z]{2})\\s+#")
        let text = String(decoding: data, as: UTF8.self)
        var voices: [(String, Bool)] = []
        for line in text.split(separator: "\n") {
            let ns = String(line) as NSString
            guard let m = rx.firstMatch(String(line)), let raw = m.group(1, in: ns) else { continue }
            let name = raw.trimmingCharacters(in: .whitespaces)
            let enhanced = name.contains("(Enhanced)") || name.contains("(Premium)")
                || name.contains("(amélioré") || name.contains("(premium")
            voices.append((name, enhanced))
        }
        // Voix améliorées d'abord, puis les classiques (Thomas, Amélie…)
        let ordered = voices.filter(\.1).map(\.0) + voices.filter { !$0.1 }.map(\.0)
        var seen = Set<String>()
        return Array(ordered.filter { seen.insert($0).inserted }.prefix(limit))
    }

    /// Lit `text` avec `voice` dans un WAV 16 kHz mono 16 bits.
    public static func speak(_ text: String, voice: String, to url: URL) throws {
        let input = FileManager.default.temporaryDirectory
            .appendingPathComponent("rw-synthese-\(UUID().uuidString).txt")
        try text.write(to: input, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: input) }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        p.arguments = ["-v", voice, "-f", input.path, "-o", url.path,
                       "--file-format=WAVE", "--data-format=LEI16@16000"]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        p.waitUntilExit()
        guard p.terminationStatus == 0, FileManager.default.fileExists(atPath: url.path) else {
            throw NSError(domain: "RadWhisper", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "La voix « \(voice) » n'a pas pu lire le passage."])
        }
    }

    /// Crée les exemples de synthèse manquants (un passage = une voix, en
    /// alternance) et retire ceux qui ne correspondent plus. Renvoie le
    /// nombre d'exemples disponibles.
    @discardableResult
    public static func prepare(_ passages: [Passage], store: TrainingStore, dictatePunctuation: Bool,
                               voices: [String], progress: (Int, Int) -> Void = { _, _ in },
                               isCancelled: () -> Bool = { false }) -> Int {
        guard !voices.isEmpty else { return 0 }
        try? FileManager.default.createDirectory(at: store.syntheticDirectory, withIntermediateDirectories: true)
        let existing = store.syntheticKeys()
        var wanted: [(String, String, String, Passage)] = []   // clé, texte dit, voix, passage
        for (i, p) in passages.enumerated() {
            let spoken = SpokenForm.make(p.written, dictatePunctuation: dictatePunctuation)
            guard spoken.count >= 8 else { continue }
            let voice = voices[i % voices.count]
            wanted.append((TrainingStore.syntheticKey(spoken: spoken, voice: voice), spoken, voice, p))
        }
        store.pruneSynthetic(keeping: Set(wanted.map(\.0)))
        let todo = wanted.filter { !existing.contains($0.0) }
        var made = 0
        for (k, item) in todo.enumerated() {
            if isCancelled() { break }
            progress(k, todo.count)
            let (key, spoken, voice, p) = item
            let wav = store.syntheticDirectory.appendingPathComponent("\(key).wav")
            do {
                try speak(spoken, voice: voice, to: wav)
                try store.saveSynthetic(.init(texteEcrit: p.written, texteCible: spoken, voix: voice,
                                              rapportId: p.rapportId, segment: p.segment), key: key)
                made += 1
            } catch {
                try? FileManager.default.removeItem(at: wav)
            }
        }
        progress(todo.count, todo.count)
        return wanted.count - todo.count + made
    }
}
