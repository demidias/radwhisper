import AppKit
import RadWhisperCore
import RadWhisperEngine
import UniformTypeIdentifiers

/// Comptes rendus dictés avec RadWhisper puis corrigés dans un autre
/// logiciel (traitement de texte, RIS) : chaque morceau dicté est associé au
/// passage corrigé correspondant, ce qui donne des exemples d'entraînement
/// (votre voix + le texte que vous avez validé).
extension WorkshopModel {

    struct ImportProposal: Identifiable {
        let id = UUID()
        let dictationID: UUID
        let audio: [Float]
        /// Texte inséré lors de la dictée (ou retranscrit pour un long enregistrement)
        let heard: String
        let raw: String
        /// Passage du compte rendu corrigé
        let corrected: String
        let similarity: Double
        let critical: [CriticalErrors.Erreur]
        let identical: Bool
        var include: Bool
        var seconds: Double { Double(audio.count) / 16_000 }
    }

    func refreshArchive() {
        archivedDictations = store.archivedDictations()
    }

    /// Compte rendu corrigé copié dans le presse-papiers.
    func importCorrectedFromClipboard() {
        guard let t = NSPasteboard.general.string(forType: .string),
              !t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            message = "Le presse-papiers ne contient pas de texte : copiez le compte rendu corrigé (Cmd+A, Cmd+C)."
            return
        }
        importCorrected([t])
    }

    /// Comptes rendus corrigés enregistrés en fichiers (Word, RTF, texte…).
    func importCorrectedFiles() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.plainText, .rtf, .rtfd, .text]
            + ["docx", "doc", "odt", "md"].compactMap { UTType(filenameExtension: $0) }
        panel.message = "Comptes rendus corrigés (dictés avec RadWhisper ces derniers jours)"
        guard panel.runModal() == .OK else { return }
        let texts = panel.urls.compactMap { Self.readDocument($0) }
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard !texts.isEmpty else { message = "Aucun texte lisible dans ces fichiers."; return }
        importCorrected(texts)
    }

    /// Associe les dictées gardées aux comptes rendus corrigés.
    func importCorrected(_ texts: [String]) {
        guard !importRunning else { return }
        refreshArchive()
        let dictations = archivedDictations
        guard !dictations.isEmpty else {
            message = keepDictations
                ? "Aucune dictée gardée : dictez vos comptes rendus avec RadWhisper, corrigez-les, puis importez-les ici."
                : "Activez d'abord « Garder l'audio de mes dictées » : seules les dictées faites ensuite pourront être associées."
            return
        }
        guard controller.beginExclusive() else {
            message = "Le moteur est occupé (dictée en cours ou modèle en chargement) : réessayez dans un instant."
            return
        }
        importRunning = true
        importStatus = "Recherche des dictées correspondantes…"
        importProposals = []
        importTexts = texts
        let store = self.store
        let options = cleanupOptions
        Task {
            defer {
                controller.endExclusive()
                importRunning = false
            }
            var found: [ImportProposal] = []
            let segmenter = SpeechSegmenter(pauseMs: 400, maxSeconds: 20)
            for (k, d) in dictations.enumerated() {
                importStatus = "Dictée \(k + 1)/\(dictations.count)…"
                // Cette dictée appartient-elle à l'un de ces comptes rendus ?
                guard texts.contains(where: { CorrectedTextMatcher.locate(d.text, in: $0, minSimilarity: 0.3) != nil }),
                      let audio = await Task.detached(priority: .userInitiated, operation: { store.archivedAudio(d.id) }).value
                else { continue }
                for seg in d.segments {
                    let lo = max(0, min(seg.debut, audio.count)), hi = max(lo, min(seg.fin, audio.count))
                    let piece = Array(audio[lo..<hi])
                    guard piece.count >= 8_000 else { continue }
                    var parts: [(audio: [Float], heard: String)] = []
                    if seg.seconds <= 29.5 {
                        parts = [(piece, seg.texte)]
                    } else {
                        // Long enregistrement : découpé aux pauses, chaque morceau retranscrit
                        for r in segmenter.split(piece) where r.count >= 8_000 {
                            let part = Array(piece[r])
                            guard segmenter.hasSpeech(part) else { continue }
                            let cleaned = await Task.detached(priority: .userInitiated) {
                                Self.clean(part, options: options, deepFilter: nil)
                            }.value
                            let heard = (try? await controller.transcribeForComparison(cleaned)) ?? ""
                            if !heard.isEmpty { parts.append((part, heard)) }
                        }
                    }
                    for p in parts {
                        let matches = texts.compactMap { CorrectedTextMatcher.locate(p.heard, in: $0) }
                        guard let m = matches.max(by: { $0.similarity < $1.similarity }) else { continue }
                        found.append(ImportProposal(
                            dictationID: d.id, audio: p.audio, heard: p.heard, raw: seg.brut, corrected: m.text,
                            similarity: m.similarity, critical: m.criticalChanges, identical: m.identical,
                            include: m.criticalChanges.isEmpty && m.similarity >= 0.75))
                    }
                }
            }
            // Un même passage trouvé deux fois (dictée refaite) : la plus ressemblante
            var best: [String: ImportProposal] = [:]
            for p in found where (best[p.corrected]?.similarity ?? -1) < p.similarity { best[p.corrected] = p }
            importProposals = found.filter { best[$0.corrected]?.id == $0.id }
            let n = importProposals.count
            importStatus = n == 0
                ? "Aucune dictée gardée ne correspond à ce compte rendu (dicté avec RadWhisper, il y a moins de \(keepDictationDays) jours ?)."
                : "\(n) passage(s) retrouvé(s) : vérifiez puis ajoutez-les."
        }
    }

    /// Enregistre les passages cochés comme exemples d'entraînement.
    func acceptImport(addToCorpus: Bool) {
        let chosen = importProposals.filter(\.include)
        for p in chosen {
            let sample = TrainingSample(
                source: "dictee", texteEcrit: p.corrected,
                texteCible: SpokenForm.make(p.corrected, dictatePunctuation: dictatePunctuation),
                texteEntendu: p.raw, duree: p.seconds,
                wer: TextMetrics.wordErrorRate(reference: p.corrected, hypothesis: p.heard))
            save(sample, audio: p.audio)
        }
        // Les dictées retrouvées ont servi : leur audio n'est plus gardé
        for id in Set(importProposals.map(\.dictationID)) { store.deleteArchivedDictation(id) }
        if addToCorpus {
            let existing = Set(corpus.map { $0.texte.normalizedForMatching })
            for t in importTexts where !existing.contains(t.normalizedForMatching) {
                let title = "Corrigé le " + Date().formatted(date: .abbreviated, time: .shortened)
                corpus.insert(CorpusReport(titre: title, type: CorpusReport.guessType(title: "", text: t), texte: t), at: 0)
            }
            saveCorpus()
        }
        message = "\(chosen.count) exemple(s) ajouté(s) à l'entraînement\(addToCorpus ? ", compte rendu ajouté au corpus" : "")."
        importProposals = []
        importTexts = []
        importStatus = ""
        refreshArchive()
    }

    func setProposal(_ id: UUID, include: Bool) {
        guard let i = importProposals.firstIndex(where: { $0.id == id }) else { return }
        importProposals[i].include = include
    }

    func cancelImport() {
        importProposals = []
        importTexts = []
        importStatus = ""
    }

    func playProposal(_ p: ImportProposal) {
        play(data: WAVFile.encode(p.audio))
    }

    func deleteArchivedDictations() {
        store.purgeArchivedDictations(olderThanDays: 0)
        refreshArchive()
    }
}
