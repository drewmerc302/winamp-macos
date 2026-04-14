import Foundation
import AVFoundation
import Combine
import MediaPlayer
import Accelerate

class AudioPlayer: NSObject, ObservableObject {
    static let shared = AudioPlayer()
    
    @Published var isPlaying = false
    @Published var currentTime: TimeInterval = 0
    @Published var duration: TimeInterval = 0
    @Published var volume: Float = 0.75
    @Published var currentTrack: Track?
    @Published var spectrumData: [Float] = Array(repeating: 0, count: 20)
    @Published var currentLyrics: [LyricLine] = []
    @Published var currentLyricText: String?
    @Published var currentBitrate: Int = 128
    @Published var currentSampleRate: Double = 44100
    @Published var currentChannels: Int = 2
    
    private var audioEngine: AVAudioEngine?
    private var playerNode: AVAudioPlayerNode?
    private var audioFile: AVAudioFile?
    private var eqNode: AVAudioUnitEQ?
    private var timer: Timer?
    private var shouldAutoAdvance = true
    private var scheduleGeneration = 0
    private var seekTimeOffset: TimeInterval = 0
    private let audioQueue = DispatchQueue(label: "com.winamp.audio", qos: .userInteractive)

    // FFT / spectrum analysis
    private var fftSetup: FFTSetup?
    private let fftSize = 1024
    private var hannWindow: [Float] = []
    private var tapInstalled = false
    
    deinit {
        audioEngine?.mainMixerNode.removeTap(onBus: 0)
        if let setup = fftSetup { vDSP_destroy_fftsetup(setup) }
    }

    override init() {
        super.init()
        setupAudioEngine()
        setupRemoteCommands()
    }
    
    private func setupAudioEngine() {
        audioEngine = AVAudioEngine()
        playerNode = AVAudioPlayerNode()
        
        // Setup 10-band equalizer
        eqNode = AVAudioUnitEQ(numberOfBands: 10)
        
        // Configure EQ bands (Winamp-style frequencies)
        let frequencies: [Float] = [60, 170, 310, 600, 1000, 3000, 6000, 12000, 14000, 16000]
        for (index, frequency) in frequencies.enumerated() {
            let band = eqNode!.bands[index]
            band.frequency = frequency
            band.bandwidth = 1.0
            band.bypass = false
            band.filterType = .parametric
            band.gain = 0
        }
        
        guard let engine = audioEngine, let player = playerNode, let eq = eqNode else { return }
        
        engine.attach(player)
        engine.attach(eq)
        
        // Connect nodes: player -> eq -> mainMixer -> output
        engine.connect(player, to: eq, format: nil)
        engine.connect(eq, to: engine.mainMixerNode, format: nil)
        
        do {
            try engine.start()
        } catch {
            // Failed to start audio engine
        }

        setupFFT()
        installAudioTap()
    }
    
    private func setupRemoteCommands() {
        let commandCenter = MPRemoteCommandCenter.shared()
        
        // Play command
        commandCenter.playCommand.isEnabled = true
        commandCenter.playCommand.addTarget { [weak self] _ in
            guard let self = self else { return .commandFailed }
            DispatchQueue.main.async {
                if !self.isPlaying {
                    if self.currentTime > 0 && self.audioFile != nil {
                        self.resume()
                    } else {
                        self.play()
                    }
                }
            }
            return .success
        }
        
        // Pause command
        commandCenter.pauseCommand.isEnabled = true
        commandCenter.pauseCommand.addTarget { [weak self] _ in
            guard let self = self else { return .commandFailed }
            DispatchQueue.main.async {
                if self.isPlaying {
                    self.pause()
                }
            }
            return .success
        }
        
        // Toggle play/pause command
        commandCenter.togglePlayPauseCommand.isEnabled = true
        commandCenter.togglePlayPauseCommand.addTarget { [weak self] _ in
            guard let self = self else { return .commandFailed }
            DispatchQueue.main.async {
                self.togglePlayPause()
            }
            return .success
        }
        
        // Next track command
        commandCenter.nextTrackCommand.isEnabled = true
        commandCenter.nextTrackCommand.addTarget { [weak self] _ in
            guard let self = self else { return .commandFailed }
            DispatchQueue.main.async {
                PlaylistManager.shared.next()
            }
            return .success
        }
        
        // Previous track command
        commandCenter.previousTrackCommand.isEnabled = true
        commandCenter.previousTrackCommand.addTarget { [weak self] _ in
            guard let self = self else { return .commandFailed }
            DispatchQueue.main.async {
                PlaylistManager.shared.previous()
            }
            return .success
        }
    }
    
    func loadTrack(_ track: Track) {
        
        // Execute on audio queue to ensure serialization
        audioQueue.async { [weak self] in
            guard let self = self else { return }
            
            // CRITICAL: Stop and cleanup everything first
            DispatchQueue.main.async {
                self.stopTimer()
                self.isPlaying = false
            }
            
            // Small delay to ensure timer is stopped
            Thread.sleep(forTimeInterval: 0.02)
            
            // Completely destroy and recreate the player node to ensure clean state
            if let player = self.playerNode, let engine = self.audioEngine, let _ = self.eqNode {
                engine.disconnectNodeOutput(player)
                engine.detach(player)
                player.stop()
                player.reset()
            }
            
            // Create a fresh player node
            self.playerNode = AVAudioPlayerNode()
            
            // Reattach to engine
            if let player = self.playerNode, let engine = self.audioEngine, let eq = self.eqNode {
                engine.attach(player)
                engine.connect(player, to: eq, format: nil)
            }
            
            // Reset state on main thread
            DispatchQueue.main.async {
                self.currentTime = 0
                self.shouldAutoAdvance = false
                self.audioFile = nil
                self.currentTrack = track
                self.currentLyrics = []
                self.currentLyricText = nil
            }
            
            // Load lyrics asynchronously
            if let url = track.url {
                LyricsParser.loadLyrics(for: url, artist: track.artist, title: track.title, duration: track.duration) { [weak self] lyrics in
                    DispatchQueue.main.async {
                        self?.currentLyrics = lyrics ?? []
                    }
                }
            }
            
            guard let url = track.url else { 
                return 
            }
            
            do {
                let newFile = try AVAudioFile(forReading: url)
                let newDuration = Double(newFile.length) / newFile.fileFormat.sampleRate
                let format = newFile.fileFormat
                
                // Extract audio info
                let sampleRate = format.sampleRate
                let channels = Int(format.channelCount)
                // Estimate bitrate (actual bitrate varies, this is an approximation)
                let bitrate = Int((sampleRate * Double(channels) * 16) / 1000) // Approximate for 16-bit audio
                
                DispatchQueue.main.async {
                    self.audioFile = newFile
                    self.duration = newDuration
                    self.currentSampleRate = sampleRate
                    self.currentChannels = channels
                    self.currentBitrate = bitrate
                    self.updateNowPlayingInfo()
                }
            } catch {
                DispatchQueue.main.async {
                    self.audioFile = nil
                }
            }
        }
    }
    
    private func updateNowPlayingInfo() {
        guard let track = currentTrack else {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            return
        }
        
        var nowPlayingInfo = [String: Any]()
        nowPlayingInfo[MPMediaItemPropertyTitle] = track.title
        nowPlayingInfo[MPMediaItemPropertyArtist] = track.artist
        nowPlayingInfo[MPMediaItemPropertyPlaybackDuration] = duration
        nowPlayingInfo[MPNowPlayingInfoPropertyElapsedPlaybackTime] = currentTime
        nowPlayingInfo[MPNowPlayingInfoPropertyPlaybackRate] = isPlaying ? 1.0 : 0.0
        
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nowPlayingInfo
    }
    
    func play() {
        // Execute on audio queue to ensure serialization
        audioQueue.async { [weak self] in
            guard let self = self else { return }
            
            guard let player = self.playerNode,
                  let file = self.audioFile,
                  let engine = self.audioEngine else { 
                return 
            }
            
            // If already playing, don't schedule again
            if self.isPlaying {
                return
            }
            
            // Restart engine if needed
            if !engine.isRunning {
                do {
                    try engine.start()
                } catch {
                    return
                }
            }
            
            // CRITICAL: Ensure player is completely stopped
            player.stop()
            player.reset()
            
            // Re-enable auto-advance
            self.shouldAutoAdvance = true

            // Playing from the beginning — no seek offset
            self.seekTimeOffset = 0

            // Capture generation so stale completions from seek() don't fire
            let generation = self.scheduleGeneration

            // Schedule the entire file
            player.scheduleFile(file, at: nil) { [weak self] in
                DispatchQueue.main.async {
                    guard let self = self, self.scheduleGeneration == generation else { return }
                    self.handleTrackCompletion()
                }
            }
            
            player.volume = self.volume
            player.play()
            
            DispatchQueue.main.async {
                self.isPlaying = true
                self.startTimer()
                self.updateNowPlayingInfo()
            }
        }
    }
    
    func pause() {
        guard isPlaying else { return }
        playerNode?.pause()
        isPlaying = false
        stopTimer()
        updateNowPlayingInfo()
    }
    
    func resume() {
        guard let player = playerNode, !isPlaying else { return }
        player.play()
        isPlaying = true
        startTimer()
        updateNowPlayingInfo()
    }
    
    func stop() {
        shouldAutoAdvance = false
        playerNode?.stop()
        isPlaying = false
        currentTime = 0
        stopTimer()
        updateNowPlayingInfo()
    }
    
    func togglePlayPause() {
        if isPlaying {
            pause()
        } else {
            // If we have a current time, resume; otherwise start from beginning
            if currentTime > 0 && audioFile != nil {
                resume()
            } else {
                play()
            }
        }
    }
    
    func seek(to time: TimeInterval) {
        guard let file = audioFile,
              let player = playerNode else { return }

        let wasPlaying = isPlaying

        // Increment generation BEFORE stopping so the stale scheduleFile completion
        // handler (queued async on main) sees a mismatched generation and no-ops.
        scheduleGeneration += 1
        let generation = scheduleGeneration

        // Stop the player node directly — avoid calling self.stop() which would
        // wrongly reset shouldAutoAdvance and currentTime.
        player.stop()
        isPlaying = false
        stopTimer()

        let sampleRate = file.fileFormat.sampleRate
        let startFrame = AVAudioFramePosition(time * sampleRate)

        guard startFrame < file.length else { return }

        shouldAutoAdvance = true
        seekTimeOffset = time

        player.scheduleSegment(
            file,
            startingFrame: startFrame,
            frameCount: AVAudioFrameCount(file.length - startFrame),
            at: nil
        ) { [weak self] in
            DispatchQueue.main.async {
                guard let self = self, self.scheduleGeneration == generation else { return }
                self.handleTrackCompletion()
            }
        }

        currentTime = time

        if wasPlaying {
            player.play()
            isPlaying = true
            startTimer()
            updateNowPlayingInfo()
        }
    }
    
    func setVolume(_ newVolume: Float) {
        volume = max(0, min(1, newVolume))
        playerNode?.volume = volume
    }
    
    func setEQBand(_ band: Int, gain: Float) {
        guard let eq = eqNode, band < eq.bands.count else { return }
        eq.bands[band].gain = gain
    }
    
    private func startTimer() {
        timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            self?.updateCurrentTime()
            self?.updateSpectrum()
        }
    }
    
    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }
    
    private func updateCurrentTime() {
        guard let player = playerNode,
              let lastRenderTime = player.lastRenderTime,
              let playerTime = player.playerTime(forNodeTime: lastRenderTime),
              let file = audioFile else { return }
        
        let sampleRate = file.fileFormat.sampleRate
        currentTime = seekTimeOffset + Double(playerTime.sampleTime) / sampleRate
        
        // Update current lyric based on playback time
        updateCurrentLyric()
    }
    
    private func updateCurrentLyric() {
        guard !currentLyrics.isEmpty else {
            if currentLyricText != nil {
                currentLyricText = nil
            }
            return
        }
        
        let newLyric = LyricsParser.getCurrentLyric(lyrics: currentLyrics, currentTime: currentTime)
        if newLyric != currentLyricText {
            currentLyricText = newLyric
        }
    }
    
    private func updateSpectrum() {
        // Real spectrum data is pushed by the audio tap via analyzeBuffer().
        // When not playing, zero the display so bars drop to the baseline.
        if !isPlaying {
            spectrumData = Array(repeating: 0, count: 20)
        }
    }
    
    // MARK: - FFT spectrum analysis

    private func setupFFT() {
        let log2n = vDSP_Length(log2(Float(fftSize)))
        fftSetup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2))
        hannWindow = [Float](repeating: 0, count: fftSize)
        vDSP_hann_window(&hannWindow, vDSP_Length(fftSize), Int32(vDSP_HANN_NORM))
    }

    private func installAudioTap() {
        guard let engine = audioEngine, !tapInstalled else { return }
        let mixerNode = engine.mainMixerNode
        let format = mixerNode.outputFormat(forBus: 0)
        mixerNode.installTap(onBus: 0, bufferSize: AVAudioFrameCount(fftSize), format: format) { [weak self] buffer, _ in
            self?.analyzeBuffer(buffer)
        }
        tapInstalled = true
    }

    private func analyzeBuffer(_ buffer: AVAudioPCMBuffer) {
        guard isPlaying,
              let fftSetup = fftSetup,
              let channelData = buffer.floatChannelData,
              Int(buffer.frameLength) >= fftSize else { return }

        let halfN = fftSize / 2

        // Mix to mono
        var signal = [Float](repeating: 0, count: fftSize)
        if Int(buffer.format.channelCount) >= 2 {
            vDSP_vadd(channelData[0], 1, channelData[1], 1, &signal, 1, vDSP_Length(fftSize))
            var half: Float = 0.5
            vDSP_vsmul(signal, 1, &half, &signal, 1, vDSP_Length(fftSize))
        } else {
            signal = Array(UnsafeBufferPointer(start: channelData[0], count: fftSize))
        }

        // Apply Hann window
        vDSP_vmul(signal, 1, hannWindow, 1, &signal, 1, vDSP_Length(fftSize))

        // Pack real signal into split-complex and run real FFT
        var realPart = [Float](repeating: 0, count: halfN)
        var imagPart = [Float](repeating: 0, count: halfN)
        var magnitudes = [Float](repeating: 0, count: halfN)

        realPart.withUnsafeMutableBufferPointer { realBuf in
            imagPart.withUnsafeMutableBufferPointer { imagBuf in
                var split = DSPSplitComplex(realp: realBuf.baseAddress!, imagp: imagBuf.baseAddress!)
                signal.withUnsafeBytes { rawBytes in
                    vDSP_ctoz(rawBytes.baseAddress!.assumingMemoryBound(to: DSPComplex.self),
                               2, &split, 1, vDSP_Length(halfN))
                }
                let log2n = vDSP_Length(log2(Float(fftSize)))
                vDSP_fft_zrip(fftSetup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
                vDSP_zvmags(&split, 1, &magnitudes, 1, vDSP_Length(halfN))
            }
        }

        // Normalise power: divide by N² so a full-scale signal ≈ 0 dB
        var scale: Float = 1.0 / (Float(fftSize) * Float(fftSize))
        vDSP_vsmul(magnitudes, 1, &scale, &magnitudes, 1, vDSP_Length(halfN))

        // Map FFT bins to 20 log-spaced bands
        // logMin is clamped to the lowest resolvable FFT frequency (bin 1),
        // since sub-bin ranges produce empty bars.
        let sampleRate = Float(buffer.format.sampleRate)
        let freqPerBin = sampleRate / Float(fftSize)
        let logMin = log10(max(Float(20), freqPerBin))
        let logMax = log10(min(Float(20_000), sampleRate / 2))

        var bands = [Float](repeating: 0, count: 20)
        for i in 0..<20 {
            let lowFreq  = pow(10, logMin + (logMax - logMin) * Float(i)     / 20.0)
            let highFreq = pow(10, logMin + (logMax - logMin) * Float(i + 1) / 20.0)
            let lowBin   = max(1, Int(lowFreq  / freqPerBin))
            let highBin  = min(Int(highFreq / freqPerBin), halfN - 1)
            guard lowBin <= highBin else { continue }
            let peak = magnitudes[lowBin...highBin].max() ?? 0
            // Map to 0-1 using a -50 dB floor (with 1/N² normalization, 0 dB = full scale)
            let db = 10.0 * log10(max(peak, 1e-9))
            bands[i] = max(0, min(1, (db + 50.0) / 50.0))
        }

        DispatchQueue.main.async { [weak self] in
            self?.spectrumData = bands
        }
    }

    private func handleTrackCompletion() {
        isPlaying = false
        stopTimer()
        // Only auto-advance if we didn't manually switch tracks
        if shouldAutoAdvance {
            PlaylistManager.shared.next()
        }
    }
}

