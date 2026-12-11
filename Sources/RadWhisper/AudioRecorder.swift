import AVFoundation
import CoreAudio
import Foundation
import RadWhisperCore

/// Capture micro → mono 16 kHz Float32 (format attendu par Whisper).
///
/// - Choix du périphérique par sous-chaîne de son nom (« SpeechMike »…).
/// - Mode « toujours ouvert » : le moteur tourne en continu et garde un
///   tampon circulaire de pré-enregistrement, pour ne jamais couper le début
///   du premier mot.
final class AudioRecorder {
    /// Recréé à chaque changement de micro : un moteur déjà utilisé garde
    /// souvent le format de l'ancien périphérique.
    private var engine = AVAudioEngine()
    private var selectedDevice: AudioDeviceID?
    private var configObserver: NSObjectProtocol?
    private let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
    private var converter: AVAudioConverter?
    private let lock = NSLock()
    private var samples: [Float] = []
    private var preroll: [Float] = []
    private var recording = false
    private var running = false

    private(set) var alwaysOn = false
    private var prerollCount = 4_800
    /// Niveau RMS récent (0…1), lu par le HUD.
    private(set) var level: Float = 0

    var deviceName: String?
    /// Nettoyage appliqué à l'audio rendu par end() (dictée et atelier).
    var cleanup = AudioCleanup.Options()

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
        if selectedDevice == nil { selectedDevice = Self.defaultInputDevice() }
        rebuildEngine()
        if alwaysOn { try? startEngine() }
    }

    /// Nouveau moteur branché sur le micro choisi.
    private func rebuildEngine() {
        if let o = configObserver { NotificationCenter.default.removeObserver(o) }
        engine = AVAudioEngine()
        if let id = selectedDevice { setInputDevice(id) }
        // Micro débranché, changement de format… : on repart sur un moteur neuf
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            Log.app.info("Configuration audio modifiée : moteur reconstruit")
            let wasRunning = self.running
            self.stopEngine()
            self.rebuildEngine()
            if wasRunning { try? self.startEngine() }
        }
    }

    // MARK: - Enregistrement

    func begin() throws {
        lock.lock()
        samples = alwaysOn ? preroll : []
        recording = true
        lock.unlock()
        if !running { try startEngine() }
    }

    /// Arrête l'enregistrement et renvoie l'audio capturé.
    func end() -> [Float] {
        lock.lock()
        recording = false
        let out = samples
        samples = []
        lock.unlock()
        if !alwaysOn { stopEngine() }
        return AudioCleanup.process(out, options: cleanup)
    }

    func cancel() { _ = end() }

    // MARK: - Moteur

    private func startEngine() throws {
        var input = engine.inputNode
        // Format réel du micro (fréquence et canaux) : un tap dont la fréquence
        // diffère de celle du matériel fait planter l'application.
        var hw = input.inputFormat(forBus: 0)
        if hw.sampleRate <= 0 || hw.channelCount == 0 {
            rebuildEngine()
            input = engine.inputNode
            hw = input.inputFormat(forBus: 0)
        }
        guard hw.sampleRate > 0, hw.channelCount > 0,
              let tapFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: hw.sampleRate,
                                            channels: hw.channelCount, interleaved: false) else {
            throw NSError(domain: "RadWhisper", code: 1, userInfo: [NSLocalizedDescriptionKey:
                "Micro inutilisable (\(deviceName ?? "micro par défaut")) : choisissez-en un autre dans le menu Micro."])
        }
        Log.app.info("Micro : \(hw.sampleRate, privacy: .public) Hz, \(hw.channelCount, privacy: .public) canal(aux)")
        converter = AVAudioConverter(from: tapFormat, to: target)
        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 1024, format: tapFormat) { [weak self] buffer, _ in
            self?.handle(buffer)
        }
        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            throw NSError(domain: "RadWhisper", code: 2, userInfo: [NSLocalizedDescriptionKey:
                "Impossible de démarrer le micro \(deviceName ?? "") : \(error.localizedDescription)"])
        }
        running = true
    }

    private func stopEngine() {
        guard running else { return }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        running = false
        level = 0
    }

    private func handle(_ buffer: AVAudioPCMBuffer) {
        if converter?.inputFormat != buffer.format {
            converter = AVAudioConverter(from: buffer.format, to: target)
        }
        guard let converter else { return }
        let ratio = target.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio + 32)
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
        } else if alwaysOn && prerollCount > 0 {
            preroll += chunk
            if preroll.count > prerollCount { preroll.removeFirst(preroll.count - prerollCount) }
        }
        lock.unlock()
    }

    // MARK: - Périphériques CoreAudio

    private func setInputDevice(_ id: AudioDeviceID) {
        guard let unit = engine.inputNode.audioUnit else { return }
        var dev = id
        let status = AudioUnitSetProperty(
            unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
            &dev, UInt32(MemoryLayout<AudioDeviceID>.size))
        if status != noErr { Log.app.error("Sélection du micro impossible (\(status))") }
    }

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

    static func findInputDevice(containing s: String) -> (AudioDeviceID, String)? {
        inputDevices().first { $0.1.localizedCaseInsensitiveContains(s) }
    }
}
