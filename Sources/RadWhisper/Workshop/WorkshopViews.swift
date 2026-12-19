import RadWhisperCore
import RadWhisperEngine
import SwiftUI

struct WorkshopView: View {
    @ObservedObject var model: WorkshopModel

    var body: some View {
        VStack(spacing: 0) {
            TabView(selection: $model.tab) {
                CorpusTab(model: model).tabItem { Text("Comptes rendus") }.tag(WorkshopModel.Tab.corpus)
                ReadingTab(model: model).tabItem { Text("Lecture guidée") }.tag(WorkshopModel.Tab.reading)
                DictationTab(model: model).tabItem { Text("Dictée et correction") }.tag(WorkshopModel.Tab.dictation)
                DataTab(model: model).tabItem { Text("Données") }.tag(WorkshopModel.Tab.data)
                TrainingTab(model: model, runner: model.training).tabItem { Text("Entraînement") }
                    .tag(WorkshopModel.Tab.training)
            }
            .padding(12)
            Divider()
            HStack {
                Toggle("Je dicte la ponctuation (« virgule », « à la ligne »…)", isOn: $model.dictatePunctuation)
                    .toggleStyle(.checkbox)
                Spacer()
                if let m = model.message {
                    Text(m).foregroundStyle(.secondary).lineLimit(1)
                }
                Text(String(format: "%.1f min enregistrées", model.stats.seconds / 60))
                    .monospacedDigit().foregroundStyle(.secondary)
            }
            .padding(.horizontal, 16).padding(.vertical, 8)
        }
        .frame(minWidth: 860, minHeight: 560)
    }
}

// MARK: - Comptes rendus

struct CorpusTab: View {
    @ObservedObject var model: WorkshopModel

    var body: some View {
        HSplitView {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Button("Nouveau") { model.newReport() }
                    Button("Importer…") { model.importFiles() }
                    Button("Générer (IA)…") { model.generateReports() }
                        .disabled(model.aiBusy)
                        .help("Comptes rendus fictifs rédigés par l'IA externe")
                }
                List(selection: $model.selectedReportID) {
                    ForEach(model.corpus) { r in
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 4) {
                                if r.modeleStyle == true {
                                    Image(systemName: "star.fill").font(.caption2).foregroundStyle(Color.yellow)
                                }
                                Text(r.titre).lineLimit(1)
                            }
                            Text("\(r.type) · \(ReadingSegmenter.segments(r.texte).count) passages")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        .tag(r.id)
                    }
                }
                Text("Collez ou importez des comptes rendus **anonymisés** (Word, RTF, texte).")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .frame(minWidth: 240, maxWidth: 320)

            if let id = model.selectedReportID, model.corpus.contains(where: { $0.id == id }) {
                ReportEditor(model: model, id: id).id(id)
            } else {
                Text("Ajoutez un compte rendu pour commencer.").foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }
}

// Pas de @State : avec les seuls outils en ligne de commande (sans Xcode),
// les macros de SwiftUI ne sont pas disponibles. On édite directement le modèle.
struct ReportEditor: View {
    @ObservedObject var model: WorkshopModel
    let id: UUID

    private var binding: Binding<CorpusReport> {
        Binding(
            get: { model.corpus.first { $0.id == id } ?? CorpusReport(id: id, titre: "", type: "Autre", texte: "") },
            set: { model.updateReport($0) })
    }

    var body: some View {
        let report = binding.wrappedValue
        let b = binding
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                TextField("Titre", text: b.titre).textFieldStyle(.roundedBorder)
                Picker("", selection: b.type) {
                    ForEach(CorpusReport.types, id: \.self) { Text($0).tag($0) }
                }
                .frame(width: 160)
            }
            Toggle(isOn: Binding(get: { report.modeleStyle == true },
                                 set: { model.setStyleModel(report.id, $0) })) {
                Text("Modèle de style pour l'IA (mise en page à imiter)")
            }
            .help("Les comptes rendus cochés (★) servent d'exemples de forme à l'IA externe : rubriques, ponctuation, mise en page. Leur contenu médical n'est jamais repris. Cochez vos propres comptes rendus, pas ceux générés par l'IA.")
            TextEditor(text: b.texte)
                .font(.system(size: 13))
                .border(Color.secondary.opacity(0.3))
            HStack {
                Button("Supprimer", role: .destructive) { model.deleteReport(report.id) }
                Button("Améliorer et mettre en page (IA)") { model.improveReport(report.id) }
                    .disabled(model.aiBusy || report.texte.trimmingCharacters(in: .whitespaces).isEmpty)
                    .help("Envoie ce compte rendu à l'IA externe")
                if model.originals[report.id] != nil {
                    Button("Revenir à l'original") { model.restoreOriginal(report.id) }
                }
                if model.aiBusy { ProgressView().controlSize(.small) }
                Spacer()
                Button("Lire ce compte rendu") {
                    model.readingReportID = report.id
                    model.readingIndex = 0
                    model.tab = .reading
                }
                .disabled(report.texte.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(.leading, 8)
    }
}

// MARK: - Bouton d'enregistrement

struct RecordControls: View {
    @ObservedObject var model: WorkshopModel
    /// Espace = enregistrer (désactivé quand un champ de texte est éditable)
    var spaceShortcut = true

    var body: some View {
        HStack(spacing: 12) {
            Button {
                model.toggleRecording()
            } label: {
                Label(model.phase == .recording ? "Arrêter" : "Enregistrer",
                      systemImage: model.phase == .recording ? "stop.circle.fill" : "record.circle")
                    .frame(minWidth: 110)
            }
            .controlSize(.large)
            .keyboardShortcut(spaceShortcut ? .space : .init("r"), modifiers: spaceShortcut ? [] : .command)
            .disabled(model.phase == .transcribing)

            switch model.phase {
            case .recording:
                LevelBars(level: model.level)
                Text(spaceShortcut ? "Écoute… (Espace, ou relâcher Option droite)" : "Écoute… (⌘R, ou relâcher Option droite)")
                    .foregroundStyle(.secondary)
            case .transcribing:
                ProgressView().controlSize(.small)
                Text("Transcription…").foregroundStyle(.secondary)
            default:
                Text(spaceShortcut ? "Espace, ou maintenir Option droite" : "⌘R, ou maintenir Option droite")
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
    }
}

// MARK: - Lecture guidée

struct ReadingTab: View {
    @ObservedObject var model: WorkshopModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Picker("Compte rendu :", selection: $model.readingReportID) {
                    Text("Tous").tag(UUID?.none)
                    ForEach(model.corpus) { Text($0.titre).tag(UUID?.some($0.id)) }
                }
                .frame(maxWidth: 420)
                Toggle("Lecture ciblée", isOn: $model.targetedReading)
                    .toggleStyle(.switch)
                    .disabled(model.weakWords?.mots.isEmpty ?? true)
                    .help("Seulement les passages contenant les mots ratés lors de la dernière mesure du banc d'essai")
                Spacer()
                Text("\(model.pendingPassages.count) passage(s) restant(s)").foregroundStyle(.secondary)
            }
            if model.targetedReading, let w = model.weakWords {
                Text("Lecture ciblée : passages contenant les \(w.mots.count) mots ratés par « \(w.modele) » lors de la mesure du \(w.date.formatted(date: .abbreviated, time: .shortened)).")
                    .font(.caption).foregroundStyle(.secondary)
                let missing = model.weakWordsWithoutPassage
                if !missing.isEmpty {
                    Text("Sans passage à lire : \(missing.prefix(12).joined(separator: ", "))\(missing.count > 12 ? "…" : "") — ajoutez des comptes rendus qui les contiennent.")
                        .font(.caption).foregroundStyle(.orange).lineLimit(2)
                }
            } else if model.weakWords == nil {
                Text("Lecture ciblée : mesurez d'abord le modèle sur le banc d'essai (onglet Données) pour repérer les mots qu'il rate.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            if let p = model.currentPassage {
                Text("\(p.reportTitle) — passage \(p.index + 1)/\(p.count)").font(.caption).foregroundStyle(.secondary)
                if !p.targets.isEmpty {
                    Text("Mots ciblés : " + p.targets.joined(separator: ", "))
                        .font(.callout.bold()).foregroundStyle(.orange)
                }
                ScrollView {
                    Text(p.text)
                        .font(.system(size: 22, weight: .regular))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                }
                .frame(minHeight: 120)
                if model.dictatePunctuation {
                    Text("À prononcer : " + SpokenForm.make(p.text, dictatePunctuation: true))
                        .font(.callout).foregroundStyle(.secondary)
                }
                RecordControls(model: model)

                if model.phase == .review {
                    GroupBox("Entendu par le modèle actuel") {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(model.heardText).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                            if let w = model.heardWER {
                                Text(String(format: "Précision : %.0f %%", max(0, 1 - w) * 100))
                                    .font(.caption).foregroundStyle(w < 0.05 ? .green : (w < 0.15 ? .orange : .red))
                            }
                        }
                    }
                    HStack {
                        Button("Réécouter") { model.playLastTake() }
                        Button("Recommencer") { model.resetTake() }
                        Spacer()
                        Button("Passer") { model.skipPassage() }
                        Button("Valider et suivant") { model.validateReading() }
                            .keyboardShortcut(.return, modifiers: [])
                            .buttonStyle(.borderedProminent)
                    }
                } else {
                    HStack { Spacer(); Button("Passer") { model.skipPassage() } }
                }
            } else {
                Text(model.corpus.isEmpty
                     ? "Ajoutez des comptes rendus dans l'onglet « Comptes rendus »."
                     : model.targetedReading
                     ? "Plus aucun passage restant ne contient les mots ratés. Ajoutez des comptes rendus qui les contiennent (ou générez-en avec l'IA), entraînez puis mesurez à nouveau."
                     : "Tous les passages ont été lus. Ajoutez d'autres comptes rendus ou passez à la dictée.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Spacer(minLength: 0)
        }
    }
}

// MARK: - Dictée et correction

struct DictationTab: View {
    @ObservedObject var model: WorkshopModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            CorrectedImportBox(model: model)
            Text("Ou ici : dictez comme d'habitude, corrigez le texte, puis validez. L'exemple servira à l'entraînement, et vos corrections récurrentes peuvent rejoindre le lexique immédiatement.")
                .foregroundStyle(.secondary)
            RecordControls(model: model, spaceShortcut: false)
            TextEditor(text: $model.editedText)
                .font(.system(size: 15))
                .border(Color.secondary.opacity(0.3))
                .disabled(model.phase != .review)
            HStack {
                Button("Réécouter") { model.playLastTake() }.disabled(model.phase != .review)
                Button("Abandonner") {
                    model.resetTake()
                    model.editedText = ""
                }
                .disabled(model.phase != .review)
                Spacer()
                Button("Valider la correction") { model.validateDictation() }
                    .keyboardShortcut(.return, modifiers: .command)
                    .buttonStyle(.borderedProminent)
                    .disabled(model.phase != .review)
            }
            if !model.suggestions.isEmpty {
                GroupBox("Corrections détectées — ajouter au lexique ?") {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(model.suggestions, id: \.self) { c in
                            HStack {
                                Text("« \(c.from) » → « \(c.to) »")
                                Spacer()
                                Button("Ajouter") { model.addSuggestionToLexicon(c) }
                            }
                        }
                    }
                }
            }
        }
    }
}

/// Comptes rendus dictés avec RadWhisper puis corrigés dans un autre logiciel.
struct CorrectedImportBox: View {
    @ObservedObject var model: WorkshopModel

    static func criticalText(_ errors: [CriticalErrors.Erreur]) -> String {
        let parts: [String] = errors.map { e in
            let from = e.obtenu.isEmpty ? "∅" : e.obtenu
            let to = e.attendu.isEmpty ? "∅" : e.attendu
            return "« \(from) » → « \(to) » (\(e.categorie.label))"
        }
        return "À vérifier : " + parts.joined(separator: ", ")
            + " — erreur de reconnaissance, ou changement d'avis ? Réécoutez avant de cocher."
    }

    var body: some View {
        GroupBox("Comptes rendus corrigés dans un autre logiciel (Word, RIS…)") {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Toggle("Garder l'audio de mes dictées", isOn: $model.keepDictations)
                    Stepper("\(model.keepDictationDays) jour(s)", value: $model.keepDictationDays, in: 1...30)
                        .disabled(!model.keepDictations)
                        .fixedSize()
                    Spacer()
                    if !model.archivedDictations.isEmpty {
                        Text("\(model.archivedDictations.count) dictée(s) gardée(s)").font(.caption).foregroundStyle(.secondary)
                        Button("Supprimer") { model.deleteArchivedDictations() }.font(.caption)
                    }
                }
                Text(model.keepDictations
                     ? "Dictez et corrigez vos comptes rendus où vous voulez. Ensuite, sélectionnez le compte rendu corrigé puis menu ▸ « Ajouter le compte rendu corrigé sélectionné à l'entraînement », ou importez-le ici : chaque phrase dictée est associée au texte que vous avez validé. L'audio reste sur ce Mac et est effacé après \(model.keepDictationDays) jour(s) ou dès l'import."
                     : "Activez pour que vos dictées de tous les jours servent à l'entraînement : l'audio de chaque dictée est gardé quelques jours sur ce Mac, puis associé au compte rendu une fois corrigé.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("Importer depuis le presse-papiers") { model.importCorrectedFromClipboard() }
                    Button("Importer des fichiers…") { model.importCorrectedFiles() }
                    if model.importRunning { ProgressView().controlSize(.small) }
                    Text(model.importStatus).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
                .disabled(model.importRunning)
                if !model.importProposals.isEmpty {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(model.importProposals) { p in
                                HStack(alignment: .top, spacing: 8) {
                                    Toggle("", isOn: Binding(get: { p.include }, set: { model.setProposal(p.id, include: $0) }))
                                        .labelsHidden()
                                    Button { model.playProposal(p) } label: { Image(systemName: "play.fill") }
                                        .buttonStyle(.borderless)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("Corrigé : \(p.corrected)").font(.callout)
                                        if !p.identical {
                                            Text("Dicté : \(p.heard)").font(.caption).foregroundStyle(.secondary)
                                        }
                                        if !p.critical.isEmpty {
                                            Text(Self.criticalText(p.critical))
                                                .font(.caption).foregroundStyle(.orange)
                                        } else if p.similarity < 0.75 {
                                            Text("Texte très remanié : cochez seulement si l'audio correspond au texte corrigé.")
                                                .font(.caption).foregroundStyle(.orange)
                                        }
                                    }
                                    Spacer()
                                    Text(String(format: "%.0f s", p.seconds)).font(.caption).monospacedDigit().foregroundStyle(.secondary)
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 220)
                    HStack {
                        Toggle("Ajouter aussi le compte rendu au corpus", isOn: $model.importAddToCorpus)
                        Spacer()
                        Button("Abandonner") { model.cancelImport() }
                        Button("Ajouter \(model.importProposals.filter(\.include).count) exemple(s)") {
                            model.acceptImport(addToCorpus: model.importAddToCorpus)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(!model.importProposals.contains(where: \.include))
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

// MARK: - Données

struct DataTab: View {
    @ObservedObject var model: WorkshopModel

    var body: some View {
        let s = model.stats
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 28) {
                stat("Exemples", "\(s.count)")
                stat("Lecture", String(format: "%.1f min", s.readingSeconds / 60))
                stat("Dictée", String(format: "%.1f min", s.dictationSeconds / 60))
                stat("Précision du modèle actuel", s.meanWER.map { String(format: "%.0f %%", max(0, 1 - $0) * 100) } ?? "—")
            }
            GroupBox("Entraînement") {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Objectif : 30 à 60 min pour un premier gain, 2 à 5 h pour un gain net.")
                    ProgressView(value: min(1, s.seconds / 3600)) { Text("Vers 1 h d'enregistrements") }
                    Button("Aller à l'entraînement…") { model.tab = .training }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            BenchBox(model: model)
            NoiseComparisonBox(model: model)
            Table(model.samples) {
                TableColumn("Date") { Text($0.date.formatted(date: .abbreviated, time: .shortened)) }.width(130)
                TableColumn("Source") { Text($0.source == "lecture" ? "Lecture" : "Dictée") }.width(60)
                TableColumn("Durée") { Text(String(format: "%.1f s", $0.duree)) }.width(50)
                TableColumn("Texte") { Text($0.texteEcrit).lineLimit(1) }
                TableColumn("Banc") { sample in
                    Toggle("", isOn: Binding(get: { sample.isBench }, set: { model.setBench(sample, $0) }))
                        .labelsHidden()
                        .help("Réservé au banc d'essai : sert à mesurer, jamais à entraîner")
                }
                .width(40)
                TableColumn("") { sample in
                    HStack {
                        Button { model.play(sample) } label: { Image(systemName: "play.fill") }.buttonStyle(.borderless)
                        Button { model.delete(sample) } label: { Image(systemName: "trash") }.buttonStyle(.borderless)
                    }
                }
                .width(50)
            }
            HStack {
                Button("Ouvrir le dossier") { model.openFolder() }
                Spacer()
                Button("Tout supprimer…", role: .destructive) { model.deleteAll() }.disabled(model.samples.isEmpty)
            }
            Text("Les enregistrements restent sur ce Mac (exclus des sauvegardes Time Machine).")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func stat(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading) {
            Text(value).font(.title2.monospacedDigit())
            Text(title).font(.caption).foregroundStyle(.secondary)
        }
    }
}

struct BenchBox: View {
    @ObservedObject var model: WorkshopModel

    var body: some View {
        let bench = model.benchSamples.count
        GroupBox("Banc d'essai : mesurer chaque modèle sur les mêmes phrases") {
            VStack(alignment: .leading, spacing: 6) {
                Text(bench >= 5
                     ? "\(bench) exemples réservés : jamais utilisés pour entraîner. La mesure utilise la chaîne complète de la dictée (réduction du bruit, vocabulaire, post-traitement)."
                     : "Réservez une partie de vos exemples (un quart conseillé) pour mesurer de façon fiable chaque modèle, d'un entraînement à l'autre.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                HStack {
                    if model.benchRunning {
                        ProgressView(value: model.benchProgress).frame(width: 220)
                        Text(model.benchStatus).font(.caption).foregroundStyle(.secondary)
                        Button("Arrêter") { model.cancelBench() }
                    } else {
                        if bench < 5 {
                            Button("Créer le banc d'essai (\(TrainingStore.benchSize(for: model.samples.count)) exemples)") {
                                model.createBench()
                            }
                            .disabled(model.samples.count < 10)
                        } else {
                            Button("Mesurer le modèle actuel (\(model.controller.activeModel))") { model.measureBench() }
                            Button("Choisir de nouveaux exemples réservés…") { model.renewBench() }
                                .help("Remplace les exemples du banc par un nouveau tirage, de préférence des exemples récents qu'aucun modèle n'a vus")
                        }
                        if !model.benchStatus.isEmpty {
                            Text(model.benchStatus).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                if !model.benchResults.isEmpty {
                    Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 2) {
                        GridRow {
                            Text("Date"); Text("Modèle"); Text("Bruit"); Text("Mots erronés"); Text("Erreurs graves")
                        }
                        .font(.caption.bold())
                        ForEach(model.benchResults.suffix(6).reversed()) { r in
                            let other = r.banc.map { $0 != model.benchSignature } ?? false
                            GridRow {
                                Text(r.date.formatted(date: .abbreviated, time: .shortened))
                                Text(r.modele).lineLimit(1)
                                Text(AudioCleanup.Strength(rawValue: r.reductionBruit)?.label ?? r.reductionBruit).lineLimit(1)
                                Text(String(format: "%.1f %%", r.wer * 100)).monospacedDigit()
                                Text("\(r.graves.erreurs.count) / \(r.graves.motsCritiques) mots critiques").monospacedDigit()
                                    .foregroundStyle(r.graves.erreurs.isEmpty ? Color.green : Color.primary)
                                if other { Text("ancien banc").foregroundStyle(.secondary) }
                            }
                            .font(.caption)
                            .opacity(other ? 0.5 : 1)
                        }
                    }
                    if let last = model.benchResults.last, !last.graves.erreurs.isEmpty {
                        DisclosureGroup("Erreurs graves de la dernière mesure (\(last.graves.erreurs.count))") {
                            CriticalErrorList(errors: last.graves.erreurs)
                        }
                        .font(.caption)
                    }
                    if let w = model.weakWords, !w.mots.isEmpty {
                        HStack(alignment: .firstTextBaseline) {
                            Text("Mots ratés : " + w.ranked.prefix(10).map { (m: (String, Int)) -> String in m.1 > 1 ? "\(m.0) (×\(m.1))" : m.0 }.joined(separator: ", "))
                                .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                            Spacer()
                            Button("Lecture ciblée…") {
                                model.targetedReading = true
                                model.tab = .reading
                            }
                            .font(.caption)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

struct SpeedBox: View {
    @ObservedObject var model: WorkshopModel

    var body: some View {
        GroupBox("Vitesse de reconnaissance : optimiser sans perte de qualité") {
            VStack(alignment: .leading, spacing: 6) {
                Text("Réglage actuel : \(model.currentSpeed.label). L'optimisation retranscrit le banc d'essai avec plusieurs réglages (longueur du vocabulaire donné à Whisper, moteur neuronal ou GPU) et retient le plus rapide qui ne fait ni plus d'erreurs ni plus d'erreurs graves. Durée : 5 à 15 min ; la dictée est indisponible pendant ce temps.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                HStack {
                    if model.speedRunning {
                        ProgressView(value: model.speedProgress).frame(width: 220)
                        Text(model.speedStatus).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        Button("Arrêter") { model.cancelSpeedOptimization() }
                    } else {
                        Button("Optimiser la vitesse") { model.optimizeSpeed() }
                            .disabled(model.benchSamples.count < 5)
                        if model.benchSamples.count < 5 {
                            Text("Créez d'abord le banc d'essai.").font(.caption).foregroundStyle(.secondary)
                        } else if !model.speedStatus.isEmpty {
                            Text(model.speedStatus).font(.caption).foregroundStyle(.secondary)
                        }
                        if model.controller.speedOverride != nil {
                            Button("Revenir au réglage par défaut") { model.applySpeed(nil) }
                        }
                    }
                }
                if !model.speedResults.isEmpty {
                    Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 2) {
                        GridRow {
                            Text("Réglage"); Text("Temps / exemple"); Text("Mots erronés"); Text("Erreurs graves"); Text("")
                        }
                        .font(.caption.bold())
                        ForEach(model.speedResults) { r in
                            GridRow {
                                Text(r.id.label + (r.isCurrent ? " (actuel)" : "")).lineLimit(1)
                                Text(String(format: "%.0f ms", r.seconds * 1000)).monospacedDigit()
                                Text(String(format: "%.1f %%", r.wer * 100)).monospacedDigit()
                                Text("\(r.graves)").monospacedDigit()
                                Text(r.acceptable ? (model.bestSpeed?.id == r.id ? "★ le plus rapide sans perte" : "") : "qualité moindre")
                                    .foregroundStyle(r.acceptable ? Color.green : Color.orange)
                            }
                            .font(.caption)
                        }
                    }
                    if let b = model.bestSpeed, !model.speedRunning, b.id != model.currentSpeed {
                        Button("Utiliser le réglage le plus rapide (\(b.id.label))") { model.applySpeed(b.id) }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// « côté : droit → gauche », « chiffre : 12 → (omis) »…
struct CriticalErrorList: View {
    let errors: [CriticalErrors.Erreur]

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            ForEach(Array(errors.prefix(20).enumerated()), id: \.offset) { _, e in
                Text("\(e.categorie.label) : \(e.attendu.isEmpty ? "(ajouté)" : e.attendu) → \(e.obtenu.isEmpty ? "(omis)" : e.obtenu)")
                    .font(.caption.monospaced())
            }
        }
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct NoiseComparisonBox: View {
    @ObservedObject var model: WorkshopModel

    var body: some View {
        GroupBox("Réduction du bruit : quel réglage vous convient le mieux ?") {
            VStack(alignment: .leading, spacing: 6) {
                Text("Retranscrit vos \(min(model.samples.count, WorkshopModel.comparisonSampleLimit)) derniers exemples avec chaque réglage et compare les erreurs de reconnaissance.")
                    .font(.caption).foregroundStyle(.secondary)
                HStack {
                    if model.noiseComparing {
                        ProgressView(value: model.noiseProgress).frame(width: 220)
                        Text(model.noiseStatus).font(.caption).foregroundStyle(.secondary)
                        Button("Arrêter") { model.cancelNoiseComparison() }
                    } else {
                        Button("Comparer les réductions de bruit") { model.compareNoiseReduction() }
                            .disabled(model.samples.count < 3)
                        if !model.noiseStatus.isEmpty {
                            Text(model.noiseStatus).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                ForEach(model.noiseResults) { r in
                    NoiseResultRow(model: model, result: r)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

struct NoiseResultRow: View {
    @ObservedObject var model: WorkshopModel
    let result: WorkshopModel.NoiseResult

    var body: some View {
        let best = model.bestNoiseMode == result.id
        let current = model.currentNoiseMode == result.id
        HStack {
            Image(systemName: best ? "star.fill" : "circle").foregroundStyle(best ? Color.yellow : Color.secondary)
            Text(result.id.label).frame(width: 220, alignment: .leading)
            Text(String(format: "%.1f %% d'erreurs", result.wer * 100)).monospacedDigit().frame(width: 130, alignment: .leading)
            Text(String(format: "%.0f ms", result.seconds * 1000)).font(.caption).foregroundStyle(.secondary)
                .frame(width: 60, alignment: .leading)
            if current {
                Text("réglage actuel").font(.caption).foregroundStyle(.secondary)
            } else {
                Button("Utiliser") { model.useNoiseMode(result.id) }
            }
        }
    }
}

// MARK: - Entraînement

struct TrainingTab: View {
    @ObservedObject var model: WorkshopModel
    @ObservedObject var runner: TrainingRunner

    var body: some View {
        let count = model.samples.count
        let missing = max(0, TrainingRunner.minimumSamples - count)
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text("Adapter Whisper à votre voix et à votre vocabulaire").font(.headline)
                Text("""
                    Le modèle apprend à partir de vos lectures et dictées corrigées. L'entraînement se fait \
                    entièrement sur ce Mac (GPU Apple) et dure de 20 min à 1 h. Un modèle n'est installé \
                    que s'il fait moins d'erreurs que le modèle actuel, et pas plus d'erreurs graves \
                    (côté, chiffres, négations, termes du lexique), sur le banc d'essai.
                    """)
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)

                HStack(spacing: 28) {
                    stat("\(count)", "exemples")
                    stat(String(format: "%.0f min", model.stats.seconds / 60), "d'enregistrements")
                    ProgressView(value: min(1, model.stats.seconds / 3600)) {
                        Text("Conseillé : 30 à 60 min pour un premier gain")
                    }
                    .frame(maxWidth: 320)
                }

                if model.preparingAudio {
                    ProgressView(value: model.preparingProgress) {
                        Text(model.message ?? "Préparation du son comme en dictée…")
                    }
                    .frame(maxWidth: 420)
                } else if runner.isRunning {
                    running
                } else {
                    HStack(spacing: 12) {
                        Button("Entraîner") { model.startTraining() }
                            .keyboardShortcut(.defaultAction)
                            .disabled(missing > 0)
                        if missing > 0 {
                            Text("Encore \(missing) exemples nécessaires (lecture guidée ou dictée).")
                                .foregroundStyle(.secondary)
                        } else {
                            Text("1re fois : ~4 Go à télécharger (outils Python et modèle public, aucune donnée envoyée).")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    outcome
                }

                models

                SpeedBox(model: model)

                DisclosureGroup("Journal technique") {
                    ScrollView {
                        Text(runner.log.suffix(200).joined(separator: "\n"))
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(height: 160)
                }
            }
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var running: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                ProgressView(value: runner.overallProgress) {
                    Text(runner.stepTitle).font(.headline)
                } currentValueLabel: {
                    Text(runner.message).lineLimit(2)
                }
                HStack(alignment: .top, spacing: 18) {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(Array(TrainingRunner.steps.enumerated()), id: \.offset) { i, step in
                            HStack(spacing: 6) {
                                Image(systemName: i < runner.stepIndex ? "checkmark.circle.fill"
                                      : i == runner.stepIndex ? "circle.dotted" : "circle")
                                    .foregroundStyle(i < runner.stepIndex ? Color.green : Color.secondary)
                                Text(step.title).foregroundStyle(i == runner.stepIndex ? Color.primary : Color.secondary)
                            }
                            .font(.callout)
                        }
                    }
                    Spacer()
                    VStack(alignment: .trailing, spacing: 8) {
                        if let start = runner.startedAt {
                            TimelineView(.periodic(from: start, by: 1)) { ctx in
                                Text(Self.elapsed(ctx.date.timeIntervalSince(start))).monospacedDigit()
                            }
                        }
                        Button("Annuler", role: .destructive) { runner.cancel() }
                    }
                }
                Text("Vous pouvez fermer cette fenêtre : l'entraînement continue. La dictée reste possible mais plus lente.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder private var outcome: some View {
        switch runner.state {
        case .failed(let m):
            Label(m, systemImage: "exclamationmark.triangle").foregroundStyle(.red)
            if TrainingRunner.conversionPending {
                conversionRetry
            }
        case .cancelled:
            Label("Entraînement annulé.", systemImage: "xmark.circle").foregroundStyle(.secondary)
        case .finished:
            if let r = runner.result {
                GroupBox {
                    VStack(alignment: .leading, spacing: 8) {
                        Label(r.installe ? "Nouveau modèle « \(r.nom) » : \(r.summary)"
                                         : "Pas d'amélioration (\(r.summary)) : modèle non installé.",
                              systemImage: r.installe ? "checkmark.seal.fill" : "info.circle")
                            .font(.headline)
                            .foregroundStyle(r.installe ? Color.green : Color.primary)
                        if r.installe {
                            if model.controller.activeModel == r.nom {
                                Text("Ce modèle est utilisé pour la dictée.").foregroundStyle(.secondary)
                            } else {
                                Button("Utiliser ce modèle pour la dictée") { model.useModel(r.nom) }
                            }
                        } else {
                            Text("Ajoutez des exemples (surtout des dictées corrigées) puis réessayez.")
                                .foregroundStyle(.secondary)
                        }
                        Text(([r.bancEssai == true ? "Mesuré sur le banc d'essai" : "Mesuré sur un tirage de contrôle (créez un banc d'essai pour une mesure stable)",
                              (r.audioNettoye ?? 0) > 0 ? "son nettoyé comme en dictée" : nil,
                              r.amorce == true ? "avec l'amorce de dictée" : nil,
                              r.passeRetenue.map { "passe \($0) retenue sur \(r.validation?.count ?? $0)" },
                              (r.echantillonsSynthese ?? 0) > 0 ? "\(r.echantillonsSynthese!) exemples de synthèse" : nil,
                              r.augmentation == true ? "variations du son" : nil] as [String?])
                                .compactMap { $0 }.joined(separator: " · "))
                            .font(.caption).foregroundStyle(.secondary)
                        if let g = r.erreursGraves, !g.isEmpty {
                            DisclosureGroup("Erreurs graves restantes (\(r.gravesApres ?? g.count) sur \(r.motsCritiques ?? 0) mots critiques)") {
                                CriticalErrorList(errors: g)
                            }
                            .font(.caption)
                        }
                        if r.installe {
                            Text("Mesurez-le aussi dans Données ▸ Banc d'essai : c'est la mesure avec la vraie chaîne de dictée.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        if let ex = r.exemples, !ex.isEmpty {
                            Divider()
                            Text("Exemples de contrôle (jamais vus pendant l'entraînement)").font(.caption.bold())
                            ForEach(Array(ex.prefix(4).enumerated()), id: \.offset) { _, e in
                                VStack(alignment: .leading, spacing: 1) {
                                    Text("Attendu : \(e.attendu)")
                                    Text("Avant : \(e.avant)").foregroundStyle(.secondary)
                                    Text("Après : \(e.apres)").foregroundStyle(.secondary)
                                }
                                .font(.caption).textSelection(.enabled)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        default:
            if TrainingRunner.conversionPending {
                conversionRetry
            }
        }
    }

    private var conversionRetry: some View {
        HStack {
            Button("Relancer la conversion") { runner.start(resumeConversion: true) }
            Text("Le dernier modèle entraîné n'a pas été converti : la conversion seule prend 15 à 20 min, sans réentraîner.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var models: some View {
        let configured = model.controller.settings.stt.modele
        let active = model.controller.activeModel
        return GroupBox("Modèles disponibles") {
            VStack(alignment: .leading, spacing: 6) {
                modelRow(name: "Modèle de base", detail: configured, isActive: active == configured,
                         use: { model.useModel(nil) }, delete: nil)
                ForEach(ModelCatalog.personalModels()) { p in
                    modelRow(name: p.name, detail: Self.detail(p.report),
                             isActive: active == p.name,
                             use: { model.useModel(p.name) },
                             delete: { model.deleteModel(p.name) })
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func modelRow(name: String, detail: String, isActive: Bool,
                          use: @escaping () -> Void, delete: (() -> Void)?) -> some View {
        HStack {
            Image(systemName: isActive ? "largecircle.fill.circle" : "circle")
                .foregroundStyle(isActive ? Color.accentColor : Color.secondary)
            VStack(alignment: .leading, spacing: 1) {
                Text(name)
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if !isActive { Button("Utiliser", action: use) }
            if let delete {
                Button(action: delete) { Image(systemName: "trash") }
                    .buttonStyle(.borderless).disabled(isActive)
            }
        }
    }

    private func stat(_ value: String, _ title: String) -> some View {
        VStack(alignment: .leading) {
            Text(value).font(.title2.monospacedDigit())
            Text(title).font(.caption).foregroundStyle(.secondary)
        }
    }

    static func detail(_ r: TrainingReport?) -> String {
        guard let r else { return "" }
        let n = r.echantillonsEntrainement ?? 0
        return r.summary + " · \(n) exemples"
    }

    static func elapsed(_ s: TimeInterval) -> String {
        let t = Int(s)
        return t >= 3600 ? String(format: "%d h %02d min", t / 3600, (t % 3600) / 60)
                         : String(format: "%d min %02d s", t / 60, t % 60)
    }
}
