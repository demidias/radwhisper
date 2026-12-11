import AVFoundation
import AudioToolbox
import CoreAudio
import Foundation
import RadWhisperCore
import RadWhisperEngine

/// Capture micro → mono 16 kHz Float32 (format attendu par Whisper).
///
/// Lecture directe du périphérique choisi par une unité audio HAL (CoreAudio),
/// sans AVAudioEngine : celui-ci, quand le micro n'est pas aussi la sortie
/// audio, passe par un agrégat caché (« CADefaultDeviceAggregate ») qui peut
/// ne rien laisser passer avec un micro USB à une autre fréquence (SpeechMike).
///
/// - Choix du périphérique par sous-chaîne de son nom (« SpeechMike »…).
/// - Mode « toujours ouvert » : capture continue et tampon circulaire de
///   pré-enregistrement, pour ne jamais couper le début du premier mot.
final class AudioRecorder {
    private let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
    private let input = HALInput()
    /// Conversion de fréquence (fil `queue` uniquement).
    private var converter: AVAudioConverter?
    private var sourceFormat: AVAudioFormat?
    private let queue = DispatchQueue(label: "fr.radwhisper.audio", qos: .userInteractive)
    private let lock = NSLock()
    private var samples: [Float] = []
    private var preroll: [Float] = []
    private var recording = false
    private var running = false
    private var selectedDevice: AudioDeviceID?

    private(set) var alwaysOn = false
    private var prerollCount = 4_800
    /// Niveau RMS récent (0…1), lu par le HUD.
    private(set) var level: Float = 0

    var deviceName: String?
    /// Nettoyage appliqué à l'audio rendu par end() (dictée et atelier).
    var cleanup = AudioCleanup.Options() {
        didSet { if cleanup.noiseReduction == .deepfilter { prepareDeepFilter() } }
    }

    /// DeepFilterNet : utilisé uniquement sur le fil `queue`.
    private var deepFilter: DeepFilter?
    private var deepFilterActive = false

    /// Charge le modèle à l'avance (≈ 0,5 s), hors du fil principal.
    func prepareDeepFilter() {
        guard DeepFilter.isAvailable else { return }
        queue.async { [weak self] in
            guard let self, self.deepFilter == nil else { return }
            self.deepFilter = DeepFilter()
            if self.deepFilter == nil { Log.app.error("DeepFilterNet : chargement du modèle impossible") }
        }
    }

    /// Diagnostic de la dernière capture.
    struct Stats {
        var device = ""
        var sampleRate: Double = 0
        var channels = 0
        /// Crête par canal (0…1) avant mixage
        var channelPeaks: [Float] = []
        var seconds: Double = 0
        var isSilent: Bool { (channelPeaks.max() ?? 0) < 0.000_5 }
    }
    private(set) var lastStats = Stats()
    /// Audio brut (16 kHz, avant nettoyage) de la dernière capture.
    private(set) var lastRaw: [Float] = []
    /// Audio de la dernière capture tel que lu par liveAudio : débruité par
    /// DeepFilterNet s'il était actif, sinon brut.
    private(set) var lastStream: [Float] = []
    /// DeepFilterNet actif pour la capture en cours / la dernière capture.
    private(set) var streamIsDeepFiltered = false

    func configure(deviceSubstring: String, alwaysOn: Bool, prerollMs: Int) {
        stopEngine()
        self.alwaysOn = alwaysOn
        prerollCount = max(0, prerollMs) * 16
        deviceName = nil
        selectedDevice = nil
        if !deviceSubstring.isEmpty {
            if let (id, name) = Self.findInputDevice(containing: deviceSubstring) {
                selectedDevice = id
                deviceName = name
            } else {
                Log.app.error("Micro « \(deviceSubstring, privacy: .public) » introuvable : micro par défaut utilisé")
            }
        }
        if alwaysOn { try? startEngine() }
    }

    // MARK: - Enregistrement

    func begin() throws {
        let useDeepFilter = cleanup.noiseReduction == .deepfilter
        // Sur le fil de capture : l'ordre avec les tampons entrants est garanti
        queue.sync {
            lock.lock()
            samples = alwaysOn ? preroll : []
            recording = true
            let start = samples
            lock.unlock()
            deepFilterActive = useDeepFilter && deepFilter != nil
            streamIsDeepFiltered = deepFilterActive
            if deepFilterActive, let df = deepFilter {
                df.reset()
                df.feed(start)
            }
        }
        input.resetPeaks()
        if !running { try startEngine() }
    }

    /// Arrête l'enregistrement et renvoie l'audio capturé (nettoyé).
    func end() -> [Float] {
        if !alwaysOn { stopEngine() }
        // Laisser passer les derniers tampons en cours de conversion
        var denoised: [Float]?
        queue.sync {
            if deepFilterActive, let df = deepFilter { denoised = df.finish() }
            deepFilterActive = false
        }
        lock.lock()
        recording = false
        let out = samples
        samples = []
        lock.unlock()
        var st = Stats()
        st.device = input.deviceLabel
        st.sampleRate = input.sampleRate
        st.channels = input.channels
        st.channelPeaks = input.peaks
        st.seconds = Double(out.count) / 16_000
        lastStats = st
        lastRaw = out
        lastStream = (denoised?.isEmpty == false) ? denoised! : out
        if st.isSilent && !out.isEmpty {
            Log.app.error("Capture silencieuse : \(st.device, privacy: .public), \(st.sampleRate, privacy: .public) Hz, \(st.channels, privacy: .public) canaux")
        }
        if let denoised, !denoised.isEmpty, !st.isSilent {
            // DeepFilterNet appliqué : il reste passe-haut et normalisation
            var o = cleanup
            o.noiseReduction = .aucun
            return AudioCleanup.process(denoised, options: o)
        }
        var o = cleanup
        if o.noiseReduction == .deepfilter { o.noiseReduction = .doux }   // modèle indisponible
        return AudioCleanup.process(out, options: o)
    }

    func cancel() { _ = end() }

    /// Audio capturé depuis l'échantillon `index`, pendant l'enregistrement
    /// (dictée au fil de l'eau) : débruité par DeepFilterNet s'il est actif,
    /// sinon brut. À nettoyer avec `cleanSegment`.
    func liveAudio(from index: Int) -> [Float] {
        queue.sync {
            if deepFilterActive, let df = deepFilter { return df.output(from: index) }
            lock.lock()
            defer { lock.unlock() }
            return index < samples.count ? Array(samples[index...]) : []
        }
    }

    /// Nettoyage d'un morceau lu par liveAudio / lastStream.
    func cleanSegment(_ x: [Float]) -> [Float] {
        var o = cleanup
        if streamIsDeepFiltered { o.noiseReduction = .aucun }
        else if o.noiseReduction == .deepfilter { o.noiseReduction = .doux }
        return AudioCleanup.process(x, options: o)
    }

    // MARK: - Capture

    private func startEngine() throws {
        // Micro par défaut relu à chaque démarrage (il peut avoir changé)
        guard let device = selectedDevice ?? Self.defaultInputDevice() else {
            throw NSError(domain: "RadWhisper", code: 1, userInfo: [NSLocalizedDescriptionKey: "Aucun micro disponible."])
        }
        input.onSamples = { [weak self] mono, rate in
            self?.queue.async { self?.handle(mono, rate: rate) }
        }
        do {
            try input.start(device: device, label: deviceName ?? Self.name(of: device) ?? "micro")
        } catch {
            throw NSError(domain: "RadWhisper", code: 2, userInfo: [NSLocalizedDescriptionKey:
                "Impossible de démarrer le micro \(deviceName ?? "") : \(error.localizedDescription)"])
        }
        Log.app.info("Micro : \(self.input.deviceLabel, privacy: .public), \(self.input.sampleRate, privacy: .public) Hz, \(self.input.channels, privacy: .public) canal(aux)")
        running = true
    }

    private func stopEngine() {
        guard running else { return }
        input.stop()
        running = false
        level = 0
    }

    /// Fil `queue` : conversion vers 16 kHz et accumulation.
    private func handle(_ mono: [Float], rate: Double) {
        guard !mono.isEmpty, rate > 0 else { return }
        if sourceFormat?.sampleRate != rate {
            sourceFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false)
            converter = sourceFormat.flatMap { AVAudioConverter(from: $0, to: target) }
        }
        guard let fmt = sourceFormat, let converter,
              let buffer = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(mono.count)) else { return }
        buffer.frameLength = AVAudioFrameCount(mono.count)
        mono.withUnsafeBufferPointer { src in
            buffer.floatChannelData![0].update(from: src.baseAddress!, count: mono.count)
        }
        let capacity = AVAudioFrameCount(Double(mono.count) * 16_000 / rate + 64)
        guard let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return }
        var consumed = false
        var error: NSError?
        converter.convert(to: out, error: &error) { _, status in
            if consumed {
                status.pointee = .noDataNow
                return nil
            }
            consumed = true
            status.pointee = .haveData
            return buffer
        }
        guard error == nil, let ch = out.floatChannelData else { return }
        let chunk = Array(UnsafeBufferPointer(start: ch[0], count: Int(out.frameLength)))
        guard !chunk.isEmpty else { return }

        var sum: Float = 0
        for s in chunk { sum += s * s }
        level = min(1, sqrt(sum / Float(chunk.count)) * 8)

        lock.lock()
        if recording {
            samples += chunk
            if deepFilterActive { deepFilter?.feed(chunk) }
        } else if alwaysOn && prerollCount > 0 {
            preroll += chunk
            if preroll.count > prerollCount { preroll.removeFirst(preroll.count - prerollCount) }
        }
        lock.unlock()
    }

    // MARK: - Périphériques CoreAudio

    static func inputDevices() -> [(AudioDeviceID, String)] {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids) == noErr else { return [] }

        return ids.compactMap { id in
            // A-t-il des canaux d'entrée ?
            var streamAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyStreams, mScope: kAudioDevicePropertyScopeInput,
                mElement: kAudioObjectPropertyElementMain)
            var streamSize: UInt32 = 0
            AudioObjectGetPropertyDataSize(id, &streamAddr, 0, nil, &streamSize)
            guard streamSize > 0 else { return nil }

            var nameAddr = AudioObjectPropertyAddress(
                mSelector: kAudioObjectPropertyName, mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain)
            var name: Unmanaged<CFString>?
            var nameSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            guard AudioObjectGetPropertyData(id, &nameAddr, 0, nil, &nameSize, &name) == noErr,
                  let n = name?.takeRetainedValue() else { return nil }
            // Périphériques internes de CoreAudio (agrégats créés par d'autres apps)
            let str = n as String
            if str.hasPrefix("CADefaultDeviceAggregate") || str.hasPrefix("CA") && str.contains("Aggregate") { return nil }
            return (id, str)
        }
    }

    static func defaultInputDevice() -> AudioDeviceID? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var id = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &id) == noErr,
              id != 0 else { return nil }
        return id
    }

    static func name(of id: AudioDeviceID) -> String? {
        inputDevices().first { $0.0 == id }?.1
    }

    static func findInputDevice(containing s: String) -> (AudioDeviceID, String)? {
        inputDevices().first { $0.1.localizedCaseInsensitiveContains(s) }
    }
}

/// Entrée audio directe d'un périphérique CoreAudio (unité AUHAL, entrée seule).
/// Rend du mono à la fréquence du périphérique (moyenne des canaux).
final class HALInput {
    var onSamples: (([Float], Double) -> Void)?
    private(set) var sampleRate: Double = 0
    private(set) var channels = 0
    private(set) var deviceLabel = ""

    private var unit: AudioUnit?
    private var bufferList: UnsafeMutableAudioBufferListPointer?
    private var maxFrames: UInt32 = 4096
    private let peakLock = NSLock()
    private var _peaks: [Float] = []

    var peaks: [Float] { peakLock.lock(); defer { peakLock.unlock() }; return _peaks }
    func resetPeaks() { peakLock.lock(); _peaks = Array(repeating: 0, count: channels); peakLock.unlock() }

    enum HALError: LocalizedError {
        case status(String, OSStatus)
        var errorDescription: String? {
            switch self { case .status(let what, let st): return "\(what) (code \(st))" }
        }
    }

    private func check(_ st: OSStatus, _ what: String) throws {
        if st != noErr { throw HALError.status(what, st) }
    }

    func start(device: AudioDeviceID, label: String) throws {
        stop()
        var desc = AudioComponentDescription(
            componentType: kAudioUnitType_Output, componentSubType: kAudioUnitSubType_HALOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
        guard let comp = AudioComponentFindNext(nil, &desc) else { throw HALError.status("Unité audio HAL absente", -1) }
        var u: AudioUnit?
        try check(AudioComponentInstanceNew(comp, &u), "Création de l'unité audio")
        guard let u else { throw HALError.status("Création de l'unité audio", -1) }
        unit = u
        do {
            let size4 = UInt32(MemoryLayout<UInt32>.size)
            var one: UInt32 = 1, zero: UInt32 = 0
            try check(AudioUnitSetProperty(u, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &one, size4),
                      "Activation de l'entrée")
            try check(AudioUnitSetProperty(u, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, &zero, size4),
                      "Désactivation de la sortie")
            var dev = device
            try check(AudioUnitSetProperty(u, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                           &dev, UInt32(MemoryLayout<AudioDeviceID>.size)), "Choix du micro")

            // Format du périphérique, puis même fréquence et canaux en Float32 non entrelacé
            var hw = AudioStreamBasicDescription()
            var asbdSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            try check(AudioUnitGetProperty(u, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 1, &hw, &asbdSize),
                      "Lecture du format du micro")
            guard hw.mSampleRate > 0, hw.mChannelsPerFrame > 0 else { throw HALError.status("Format du micro invalide", -1) }
            var client = AudioStreamBasicDescription(
                mSampleRate: hw.mSampleRate, mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
                mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4,
                mChannelsPerFrame: hw.mChannelsPerFrame, mBitsPerChannel: 32, mReserved: 0)
            try check(AudioUnitSetProperty(u, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1, &client, asbdSize),
                      "Format de capture")
            sampleRate = hw.mSampleRate
            channels = Int(hw.mChannelsPerFrame)
            deviceLabel = label

            var frames: UInt32 = 8192
            _ = AudioUnitSetProperty(u, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, &frames, size4)
            var fs = size4
            if AudioUnitGetProperty(u, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, &frames, &fs) == noErr,
               frames > 0 { maxFrames = max(frames, 512) }
            let list = AudioBufferList.allocate(maximumBuffers: channels)
            for i in 0..<channels {
                let bytes = Int(maxFrames) * 4
                list[i] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(bytes),
                                      mData: UnsafeMutableRawPointer.allocate(byteCount: bytes, alignment: 16))
            }
            bufferList = list
            resetPeaks()

            var cb = AURenderCallbackStruct(inputProc: { refCon, flags, timeStamp, bus, frames, _ in
                let me = Unmanaged<HALInput>.fromOpaque(refCon).takeUnretainedValue()
                return me.render(flags, timeStamp, bus, frames)
            }, inputProcRefCon: Unmanaged.passUnretained(self).toOpaque())
            try check(AudioUnitSetProperty(u, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 0,
                                           &cb, UInt32(MemoryLayout<AURenderCallbackStruct>.size)), "Rappel de capture")
            try check(AudioUnitInitialize(u), "Initialisation de l'unité audio")
            try check(AudioOutputUnitStart(u), "Démarrage du micro")
        } catch {
            stop()
            throw error
        }
    }

    func stop() {
        if let u = unit {
            AudioOutputUnitStop(u)
            AudioUnitUninitialize(u)
            AudioComponentInstanceDispose(u)
        }
        unit = nil
        if let list = bufferList {
            for b in list { b.mData?.deallocate() }
            free(list.unsafeMutablePointer)
        }
        bufferList = nil
    }

    private func render(_ flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
                        _ ts: UnsafePointer<AudioTimeStamp>, _ bus: UInt32, _ frames: UInt32) -> OSStatus {
        guard let u = unit, let list = bufferList, frames <= maxFrames else { return noErr }
        for i in 0..<list.count { list[i].mDataByteSize = frames * 4 }
        let st = AudioUnitRender(u, flags, ts, bus, frames, list.unsafeMutablePointer)
        guard st == noErr else { return st }
        let n = Int(frames), c = list.count
        var mono = [Float](repeating: 0, count: n)
        var framePeaks = [Float](repeating: 0, count: c)
        for ch in 0..<c {
            guard let p = list[ch].mData?.assumingMemoryBound(to: Float.self) else { continue }
            var peak: Float = 0
            for i in 0..<n {
                let v = p[i]
                mono[i] += v
                peak = max(peak, abs(v))
            }
            framePeaks[ch] = peak
        }
        if c > 1 {
            let k = 1 / Float(c)
            for i in 0..<n { mono[i] *= k }
        }
        peakLock.lock()
        if _peaks.count == c { for ch in 0..<c { _peaks[ch] = max(_peaks[ch], framePeaks[ch]) } }
        peakLock.unlock()
        onSamples?(mono, sampleRate)
        return noErr
    }
}
