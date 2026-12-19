import Foundation
import RadWhisperCore
#if canImport(RadWhisperEngine)
import RadWhisperEngine
#endif

// Outil de test et de diagnostic, sans micro ni interface.
//
//   radwhisper-cli texte "le foie est normal virgule la rate aussi point" [--app com.apple.mail] [--avant "texte"]
//   radwhisper-cli fichier dictee.wav [--repeter 3]       (macOS)
//   radwhisper-cli telecharger [modele]                   (macOS)
//   radwhisper-cli llm "texte"                            (macOS, serveur LLM local requis)
//   radwhisper-cli echantillon audio.wav "texte écrit"    (macOS, ajoute un exemple d'entraînement)
//   radwhisper-cli modeles                                (macOS, modèles personnalisés)

func usage() -> Never {
    print("""
    Usage :
      radwhisper-cli texte "<phrase dictée>" [--app <bundle-id>] [--avant "<texte avant le curseur>"]
      radwhisper-cli fichier <audio> [--repeter N] [--app <bundle-id>] [--modele <nom>] [--bruit aucun|doux|fort|deepfilter] [--continu [--pause ms]] [--vocabulaire N]   (macOS)
      radwhisper-cli echantillon <audio> "<texte écrit>" [--sans-ponctuation]          (macOS)
      radwhisper-cli synthese <fichier texte> [--sans-ponctuation]   exemples de synthèse, voix du Mac (macOS)
      radwhisper-cli modeles                                                          (macOS)
      radwhisper-cli ia corriger|ameliorer "<texte>"                                  (macOS, IA externe)
      radwhisper-cli ia generer <type> ["<thème>"] [nombre]                           (macOS, IA externe)
      radwhisper-cli ia contexte "<texte>"     consignes envoyées à l'IA (sans appel réseau)
      radwhisper-cli telecharger [modèle]                                (macOS)
      radwhisper-cli llm "<texte>"                                       (macOS)
    """)
    exit(2)
}

func option(_ name: String, in args: [String]) -> String? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    return args[i + 1]
}

struct Context {
    var settings: AppSettings
    var lexicon: Lexicon
    var macros: MacroLibrary
}

func loadContext() -> Context {
    #if canImport(RadWhisperEngine)
    let c = ConfigStore.load()
    for w in c.warnings { FileHandle.standardError.write(Data("⚠︎ \(w)\n".utf8)) }
    return Context(settings: c.settings, lexicon: c.lexicon, macros: c.macros)
    #else
    let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Defaults")
    let settings = (try? String(contentsOf: repo.appendingPathComponent("config.json"), encoding: .utf8))
        .flatMap { try? AppSettings.load(jsonc: $0) } ?? AppSettings()
    var lexicon = (try? Data(contentsOf: repo.appendingPathComponent("lexique.json")))
        .flatMap { try? Lexicon(jsonData: $0) } ?? .empty
    if let t = try? String(contentsOf: repo.appendingPathComponent("dictionnaire-radiologie.txt"), encoding: .utf8) {
        lexicon.speller = MedicalSpeller(terms: MedicalSpeller.parse(t) + lexicon.terms)
    }
    if let t = try? String(contentsOf: repo.appendingPathComponent("phrases-radiologie.txt"), encoding: .utf8) {
        lexicon.homophones = HomophoneCorrector(texts: HomophoneCorrector.parse(t))
    }
    return Context(settings: settings, lexicon: lexicon,
                   macros: MacroLibrary.load(directory: repo.appendingPathComponent("macros")))
    #endif
}

func show(_ s: String) -> String {
    s.replacingOccurrences(of: "\n", with: "⏎\n").replacingOccurrences(of: "\u{00A0}", with: "·")
        .replacingOccurrences(of: "\u{202F}", with: "‧")
}

/// Traitement complet d'une transcription brute (macro ou niveau 1).
func process(_ raw: String, ctx: Context, app: String?, before: String?) -> String {
    if let m = ctx.macros.match(raw) {
        switch m {
        case .macro(let macro): return "[modèle « \(macro.name) »]\n" + macro.body
        case .notFound(let q): return "[modèle introuvable : « \(q) »]"
        }
    }
    let eff = ctx.settings.effective(for: app)
    let pipeline = TextPipeline(lexicon: ctx.lexicon)
    let t = pipeline.process(raw, settings: eff)
    return pipeline.adaptToCursor(t, before: before, settings: eff)
}

// Sortie ligne par ligne, même redirigée (diagnostic en cas d'arrêt brutal)
setvbuf(stdout, nil, _IOLBF, 0)

// Diagnostic (RADWHISPER_SIGNAUX=1) : adresse de l'instruction fautive en cas de plantage
if ProcessInfo.processInfo.environment["RADWHISPER_SIGNAUX"] != nil {
    var action = sigaction()
    action.__sigaction_u.__sa_sigaction = { sig, _, ctx in
        var pc: UInt64 = 0
        if let ctx {
            let uc = ctx.assumingMemoryBound(to: ucontext_t.self)
            if let mc = uc.pointee.uc_mcontext { pc = mc.pointee.__ss.__pc }
        }
        var info = Dl_info()
        var line = "signal \(sig) pc=0x\(String(pc, radix: 16))"
        if dladdr(UnsafeRawPointer(bitPattern: UInt(pc)), &info) != 0 {
            let image = info.dli_fname.map { String(cString: $0) } ?? "?"
            let base = UInt64(UInt(bitPattern: info.dli_fbase))
            let sym = info.dli_sname.map { String(cString: $0) } ?? "?"
            line += " image=\(image) offset=0x\(String(pc - base, radix: 16)) symbole=\(sym)"
        }
        line += "\n"
        _ = line.withCString { write(2, $0, strlen($0)) }
        for s in Thread.callStackSymbols.prefix(25) { _ = (s + "\n").withCString { write(2, $0, strlen($0)) } }
        _exit(128 + sig)
    }
    action.sa_flags = SA_SIGINFO
    for sig in [SIGILL, SIGSEGV, SIGBUS, SIGTRAP, SIGABRT] { sigaction(sig, &action, nil) }
}
let args = Array(CommandLine.arguments.dropFirst())
guard let command = args.first else { usage() }

switch command {
case "texte":
    guard args.count >= 2 else { usage() }
    let ctx = loadContext()
    let out = process(args[1], ctx: ctx, app: option("--app", in: args), before: option("--avant", in: args))
    print(show(out))

#if canImport(RadWhisperEngine)
case "telecharger":
    let ctx = loadContext()
    let model = args.count >= 2 ? args[1] : ctx.settings.stt.modele
    print("Téléchargement / chargement de \(model)…")
    let t0 = Date()
    let tr = Transcriber()
    do {
        try await tr.load(model: model, offline: false) { step in
            switch step {
            case .downloading(let f): print(String(format: "\rTéléchargement : %3.0f %%", f * 100), terminator: "")
            case .compiling: print("\nOptimisation CoreML pour la puce…")
            case .warmingUp: print("Préparation…")
            }
            fflush(stdout)
        }
        print(String(format: "✓ Modèle prêt (%.1f s) : %@", Date().timeIntervalSince(t0),
                     Transcriber.localFolder(for: model) ?? "?"))
    } catch {
        print("✗ \(error.localizedDescription)")
        exit(1)
    }

case "fichier":
    guard args.count >= 2 else { usage() }
    let ctx = loadContext()
    let repeatCount = Int(option("--repeter", in: args) ?? "1") ?? 1
    let tr = Transcriber()
    do {
        let t0 = Date()
        let model = option("--modele", in: args) ?? ModelCatalog.activeModel(configured: ctx.settings.stt.modele)
        try await tr.load(model: model, offline: ctx.settings.stt.horsLigne)
        print(String(format: "Chargement du modèle %@ : %.2f s", model, Date().timeIntervalSince(t0)))
        let rawAudio = try Transcriber.loadAudioFile(args[1])
        // Même nettoyage que l'application (config.json ▸ audio, ou --bruit)
        let cleanup = ctx.settings.audio.cleanupOptions(strength: option("--bruit", in: args))
        let tc = Date()
        let audio: [Float]
        if cleanup.noiseReduction == .deepfilter {
            DeepFilter.trace = { print("  · DeepFilterNet : \($0)") }
            print("DeepFilterNet : bibliothèque \(DeepFilter.isAvailable ? "trouvée" : "absente")")
            guard let df = DeepFilter() else {
                print("✗ DeepFilterNet indisponible (libdf.dylib / modèle introuvables)")
                exit(1)
            }
            var o = cleanup
            o.noiseReduction = .aucun
            audio = AudioCleanup.process(df.process(rawAudio), options: o)
        } else {
            audio = AudioCleanup.process(rawAudio, options: cleanup)
        }
        print(String(format: "Audio : %.2f s, nettoyage (%@) %.1f ms", Double(audio.count) / 16_000,
                     cleanup.noiseReduction.rawValue, Date().timeIntervalSince(tc) * 1000))
        // Vocabulaire donné à Whisper : config.json, ou --vocabulaire <caractères> (0 = aucun)
        let promptMax = Int(option("--vocabulaire", in: args) ?? "")
            ?? (ctx.settings.stt.vocabulaireCommePrompt ? ctx.settings.stt.promptMaxCaracteres : 0)
        let prompt = promptMax > 0 ? ctx.lexicon.whisperPrompt(maxCharacters: promptMax) : nil
        print("Vocabulaire donné à Whisper : \(prompt?.count ?? 0) caractères")
        if args.contains("--continu") {
            // Dictée au fil de l'eau simulée : l'audio arrive par tranches de 250 ms
            let c = ctx.settings.dicteeContinue
            let pauseMs = Int(option("--pause", in: args) ?? "") ?? c.pauseMs
            let seg = SpeechSegmenter(pauseMs: pauseMs, maxSeconds: c.dureeMaxS,
                                      minLevel: Float(ctx.settings.stt.seuilSilence))
            // Même chaîne que l'app : DeepFilterNet sur le flux, puis nettoyage par morceau
            var stream = rawAudio
            var o = cleanup
            if cleanup.noiseReduction == .deepfilter, let df = DeepFilter() {
                stream = df.process(rawAudio)
                o.noiseReduction = .aucun
            }
            var eff = ctx.settings.effective(for: option("--app", in: args))
            let pipeline = TextPipeline(lexicon: ctx.lexicon)
            var text = ""
            var cursor = 0, pos = 0
            var segments: [(Int, Int)] = []
            while pos < stream.count {
                pos = min(stream.count, pos + 4_000)
                if let cut = seg.nextCut(stream[cursor..<pos]) {
                    segments.append((cursor, cursor + cut))
                    cursor += cut
                }
            }
            segments.append((cursor, stream.count))
            print("Pause : \(pauseMs) ms → \(segments.count) morceau(x)")
            for (a, b) in segments {
                let part = Array(stream[a..<b])
                let span = String(format: "%.2f–%.2f s", Double(a) / 16_000, Double(b) / 16_000)
                guard part.count >= 4_800, seg.hasSpeech(part) else {
                    print("  [\(span)] silence"); continue
                }
                let t1 = Date()
                let raw = try await tr.transcribe(AudioCleanup.process(part, options: o), language: ctx.settings.stt.langue,
                                                  prompt: SpeechSegmenter.prompt(vocabulary: prompt, previous: text))
                let ms = Date().timeIntervalSince(t1) * 1000
                if let m = ctx.macros.match(raw), case .macro(let macro) = m {
                    text += macro.body
                    print("  [\(span)] modèle « \(macro.name) » (\(Int(ms)) ms)")
                    continue
                }
                if eff.post.ponctuationWhisper == "auto",
                   VoiceCommands.hasPunctuationCommand(raw, pointAlone: eff.post.pointSeul) {
                    eff.post.ponctuationWhisper = "supprimer"
                }
                var t = pipeline.process(raw, settings: eff)
                if t.trimmingCharacters(in: .whitespaces).isEmpty { continue }
                t = pipeline.adaptToCursor(t, before: text, settings: eff)
                text += t
                print("  [\(span)] \(Int(ms)) ms : « \(raw) » → « \(show(t)) »")
            }
            print("Final  :\n\(show(text))")
            exit(0)
        }
        for i in 1...max(1, repeatCount) {
            let t1 = Date()
            let raw = try await tr.transcribe(audio, language: ctx.settings.stt.langue, prompt: prompt)
            let t2 = Date()
            let out = process(raw, ctx: ctx, app: option("--app", in: args), before: nil)
            let t3 = Date()
            print("── Passe \(i)")
            print("Brut   : \(raw)")
            print("Final  :\n\(show(out))")
            print(String(format: "Latence : transcription %.0f ms, post-traitement %.1f ms",
                         t2.timeIntervalSince(t1) * 1000, t3.timeIntervalSince(t2) * 1000))
        }
    } catch {
        print("✗ \(error.localizedDescription)")
        exit(1)
    }

case "echantillon":
    guard args.count >= 3 else { usage() }
    do {
        let audio = try Transcriber.loadAudioFile(args[1])
        let written = args[2]
        let store = TrainingStore(root: ConfigStore.trainingDirectory)
        let sample = TrainingSample(
            source: "lecture", texteEcrit: written,
            texteCible: SpokenForm.make(written, dictatePunctuation: !args.contains("--sans-ponctuation")),
            texteEntendu: "", duree: Double(audio.count) / 16_000, wer: nil)
        _ = try store.addSample(sample, audio: audio)
        print("✓ \(sample.id.uuidString) (\(String(format: "%.1f", sample.duree)) s) : \(sample.texteCible)")
    } catch {
        print("✗ \(error.localizedDescription)")
        exit(1)
    }

case "synthese":
    // Passages d'un fichier texte lus par les voix françaises du Mac
    // (comme l'atelier avant l'entraînement) : entrainement/synthese/
    guard args.count >= 2, let text = try? String(contentsOfFile: args[1], encoding: .utf8) else { usage() }
    let store = TrainingStore(root: ConfigStore.trainingDirectory)
    let voices = SyntheticVoice.frenchVoices()
    guard !voices.isEmpty else { print("✗ aucune voix française installée"); exit(1) }
    let passages = ReadingSegmenter.segments(text).enumerated().map { SyntheticVoice.Passage(written: $0.element, segment: $0.offset) }
    let n = SyntheticVoice.prepare(passages, store: store, dictatePunctuation: !args.contains("--sans-ponctuation"),
                                   voices: voices)
    print("✓ \(n) exemple(s) de synthèse (voix : \(voices.joined(separator: ", ")))")

case "modeles":
    let ctx = loadContext()
    let active = ModelCatalog.activeModel(configured: ctx.settings.stt.modele)
    print("\(active == ctx.settings.stt.modele ? "●" : "○") \(ctx.settings.stt.modele) (base)")
    for p in ModelCatalog.personalModels() {
        print("\(active == p.name ? "●" : "○") \(p.name)  \(p.report?.summary ?? "")")
    }

case "ia":
    guard args.count >= 3 else { usage() }
    let ctx = loadContext()
    let perso = ConfigStore.cloudContext(settings: ctx.settings.iaExterne, lexicon: ctx.lexicon, for: args[2])
    if args[1] == "contexte" {
        // Affiche, sans rien envoyer, les consignes qui accompagneraient une correction
        print("\(perso.instructions.count) consigne(s) · \(perso.vocabulary.count) terme(s) · \(perso.examples.count) modèle(s) de style\n")
        print(CloudPrompts.system(.correct(style: ctx.settings.llm.style), context: perso))
        exit(0)
    }
    do {
        let client = try CloudAIClient(settings: ctx.settings.iaExterne)
        switch args[1] {
        case "corriger":
            let o = try await client.correct(args[2], style: ctx.settings.llm.style, guarded: ctx.settings.iaExterne.gardeFous,
                                             context: perso)
            print(o.accepted ? "✓ accepté" : "✗ rejeté (\(o.reason ?? "?"))")
            print(String(format: "%.2f s", o.seconds))
            let eff = ctx.settings.effective(for: nil)
            print(show(TextPipeline(lexicon: ctx.lexicon).finalize(o.text, settings: eff)))
        case "ameliorer":
            let r = try await client.run(.improve, text: args[2], context: perso)
            print(String(format: "%.2f s, %d → %d jetons", r.seconds, r.inputTokens, r.outputTokens))
            print(LLMGuard.cleanOutput(r.text))
        case "generer":
            let n = args.count >= 5 ? Int(args[4]) ?? 2 : 2
            let r = try await client.run(.generate(type: args[2], subject: args.count >= 4 ? args[3] : "", count: n),
                                         context: perso)
            let reports = CloudPrompts.parseGenerated(r.text)
            print(String(format: "%d compte(s) rendu(s), %.1f s, %d → %d jetons", reports.count, r.seconds, r.inputTokens, r.outputTokens))
            for g in reports { print("── \(g.title)\n\(g.text)\n") }
        default:
            usage()
        }
    } catch {
        print("✗ \(error.localizedDescription)")
        exit(1)
    }

case "llm":
    guard args.count >= 2 else { usage() }
    let ctx = loadContext()
    do {
        let r = try TextRefiner(urlString: ctx.settings.llm.url, model: ctx.settings.llm.modele,
                                timeout: ctx.settings.llm.timeoutS)
        let o = try await r.refine(args[1], style: option("--style", in: args) ?? ctx.settings.llm.style,
                                   guarded: ctx.settings.llm.gardeFous)
        print(o.accepted ? "✓ accepté" : "✗ rejeté (\(o.reason ?? "?"))")
        print(String(format: "%.2f s", o.seconds))
        print(o.text)
    } catch {
        print("✗ \(error.localizedDescription)")
        exit(1)
    }
#endif

default:
    usage()
}
