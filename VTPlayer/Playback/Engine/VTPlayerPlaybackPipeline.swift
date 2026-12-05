import SwiftUI
import AVFoundation
import VideoToolbox
import CoreVideo
import MetalKit
import Synchronization
#if os(iOS)
import MediaPlayer
#endif

nonisolated enum PlaybackWarmupPolicy {
    static func canSkipProcessing(_ configuration: AppliedPipelineConfiguration) -> Bool {
        configuration.superResolutionLevel > 0 &&
            configuration.qualitySuperResolutionScaleFactor == 0 &&
            configuration.frameInterpolationLevel == 0 &&
            configuration.denoiseStrength == 0 &&
            configuration.motionBlurStrength == 0
    }
}

@MainActor
struct PlaybackPipelineSnapshot {
    let generation: UInt64
    let videoURL: URL?
    let player: AVPlayer?

    func matches(
        activeGeneration: UInt64,
        activeVideoURL: URL?,
        activePlayer: AVPlayer?
    ) -> Bool {
        generation == activeGeneration &&
            videoURL == activeVideoURL &&
            player === activePlayer
    }
}

extension VTPlayerViewModel {
    internal func startPlaybackLoopNow() {
        guard coordinatorTeardownTask == nil else {
            startPlaybackLoop()
            return
        }
        let shouldResumePlayback = isPlaying && !isPaused
        let restartAnchorPTS = pipelineRestartAnchorPTS
        let pipelineURL = videoURL
        let pipelinePlayer = player
        pipelineRestartAnchorPTS = nil
        stopEnhancedAudioPlayback()
        #if os(macOS)
        transitionPlayback(to: .prerollingEnhanced)
        nativeFallbackActive = false
        stopDisplayLinkIfNeeded()
        pipelinePresentationReady = false
        renderer.setRenderingActive(true)
        setNativeVideoEnabled(true)
        #endif
        isBuffering = false
        // Mark initialization before the producer task is created. Otherwise
        // the synchronous tail of this method can start a display link before
        // the producer establishes buffering and the full-cache preroll queue.
        isInitializingPipeline = true
        playbackGeneration += 1
        qualityModelRetryTask?.cancel()
        qualityModelRetryTask = nil
        let gen = playbackGeneration
        let pipelineSnapshot = PlaybackPipelineSnapshot(
            generation: gen,
            videoURL: pipelineURL,
            player: pipelinePlayer
        )
        let oldProducer = producerTask
        producerTask?.cancel()
        producerTask = nil
        #if os(macOS)
        fullCacheReaderControl = nil
        fullCachePresentationQueue = nil
        #endif
        consumerTask?.cancel()
        consumerTask = nil
        endActiveCoordinator(after: oldProducer)

        let sourceFPS = self.sourceFrameRate > 0 ? self.sourceFrameRate : 30.0
        // AVAssetReader may begin at the first keyframe after a requested
        // restart time. Decode a short lead-in so the cache always contains
        // a frame at the presentation anchor instead of leaving a gap.
        let decodePreroll = CMTime(seconds: 4, preferredTimescale: 600)
        let pipelineWidth = videoWidth
        let pipelineHeight = videoHeight
        let configuration = appliedPipelineConfiguration
        #if os(macOS)
        if configuration == .disabled {
            preparedEnhancedFrameCacheKey = nil
            preparedEnhancedFrameCacheMode = nil
            enhancedCacheCoveragePercent = 0
        }
        #endif
        let preparedFrameCacheKey = preparedEnhancedFrameCacheKey
        let preparedFrameCacheMode = preparedEnhancedFrameCacheMode
        #if os(macOS)
        let usesPreparedEncodedCache = EnhancedFrameCachePlaybackPolicy.usesPrecomputedVideo(
            cacheMode: preparedFrameCacheMode,
            cacheFormatVersion: preparedFrameCacheKey?.cacheFormatVersion
        )
        #else
        let usesPreparedEncodedCache = false
        #endif
        let diskCache = enhancedFrameDiskCache
        let targetFrameRate = sourceFrameRate * (configuration.frameInterpolationLevel > 0 ? Double(configuration.frameInterpolationLevel) : 1.0)
        #if os(macOS)
        // Request callback headroom for near-60 fps enhanced streams. The
        // renderer still encodes only when a frame is due, and macOS clamps
        // this request to the display's supported cadence.
        renderer.preferredFramesPerSecond = configuration.frameInterpolationLevel > 0 || sourceFrameRate >= 50 ? 120 : 60
        let attachedScreenRate = renderer.schedulingSnapshot().screenMaximumFramesPerSecond
        let screenMaximumFrameRate = attachedScreenRate > 0
            ? attachedScreenRate : (NSScreen.main?.maximumFramesPerSecond ?? 0)
        let usesLiveDedicatedPresentation = preparedFrameCacheMode != .full &&
            MacDedicatedPresentationPolicy.shouldUseLiveQueue(
                sourceFramesPerSecond: sourceFPS,
                frameInterpolationLevel: configuration.frameInterpolationLevel,
                screenMaximumFramesPerSecond: screenMaximumFrameRate
            )
        NSLog(
            "RENDER: live scheduler eligibility sourceFPS=%.3f fi=%d screenMaxHz=%d targetFPS=%.3f dedicated=%@",
            sourceFPS, configuration.frameInterpolationLevel, screenMaximumFrameRate,
            targetFrameRate, usesLiveDedicatedPresentation.description
        )
        if usesLiveDedicatedPresentation {
            fullCachePresentationQueue = EnhancedPresentationFrameQueue(
                capacityBytes: frameCacheMemoryBudget,
                capacityFrames: max(initialPrerollFrameCount * 4, screenMaximumFrameRate),
                generation: gen
            )
            NSLog(
                "RENDER: live dedicated presentation targetFPS=%.3f screenMaxHz=%d",
                targetFrameRate,
                screenMaximumFrameRate
            )
        }
        #endif
        NSLog("PIPELINE: source=\(videoWidth)x\(videoHeight) input=\(pipelineWidth)x\(pipelineHeight) fi=\(configuration.frameInterpolationLevel)x sr=\(configuration.superResolutionLevel)x qsr=\(configuration.qualitySuperResolutionScaleFactor)x sourceFPS=\(String(format: "%.3f", sourceFrameRate)) targetFPS=\(String(format: "%.3f", targetFrameRate))")

        clearProcessedFrameCache()
        let restartStartTime: CMTime?
        if let player {
            var candidate = restartAnchorPTS ?? player.currentTime()
            let currentTime = player.currentTime()
            if currentTime.isValid, currentTime.seconds.isFinite,
               CMTimeCompare(currentTime, candidate) > 0 {
                candidate = currentTime
            }
            if lastRenderedPTS.isValid, lastRenderedPTS.seconds.isFinite,
               CMTimeCompare(lastRenderedPTS, candidate) > 0 {
                candidate = lastRenderedPTS
            }
            restartStartTime = candidate
        } else {
            restartStartTime = restartAnchorPTS
        }
        if let player = player {
            let startTime = restartStartTime ?? player.currentTime()
            let adjusted = CMTimeSubtract(startTime, decodePreroll)
            lastPulledTime = adjusted > .zero ? adjusted : .zero
            lastRenderedPTS = startTime
            resetPresentationClock(at: CMTimeGetSeconds(startTime))
        } else {
            lastPulledTime = .zero
            lastRenderedPTS = .zero
            resetPresentationClock(at: 0)
        }
        audioSyncLatency = 0
        fps = 0
        presentedFramesCount = 0
        #if os(macOS)
        // Presentation handlers complete asynchronously. Clear metrics at
        // the start of every generation so the live gate only evaluates the
        // current pipeline, never stale native or prior-pipeline drawables.
        _ = renderer.consumePerformanceSnapshot()
        resetActualPresentedFrameMetrics()
        #endif
        displayRateSamples.removeAll(keepingCapacity: true)
        displayRate1PercentLow = 0
        fpsTimer = .now()
        displayRateMeasurementStart = .now()

        let srLevel = configuration.superResolutionLevel
        let fiLevel = configuration.frameInterpolationLevel
        let highQuality = self.useHighQualityDownsampling
        let realTime = self.useRealTimePriority
        #if os(macOS)
        // The combined LL SR/FI processor produces visibly softer output
        // than native FI followed by SR on macOS. Prefer the temporal-first
        // sequential path for this quality-sensitive combination.
        let sequentialSRFIFallback = self.useSequentialSRFIFallback ||
            configuration.requiresSequentialSRFIFallback
        #else
        let sequentialSRFIFallback = self.useSequentialSRFIFallback
        #endif
        let qualitySR = configuration.qualitySuperResolutionScaleFactor
        let mbStrength = configuration.motionBlurStrength
        let dnStrength = configuration.denoiseStrength
        let qualPrior = self.qualityPrioritization

        producerTask = Task { @MainActor [weak self] in
            guard let self = self else { return }
            if let preparedFrameCacheKey {
                await diskCache.beginPlayback(for: preparedFrameCacheKey)
            }
            defer {
                if let preparedFrameCacheKey {
                    Task {
                        await diskCache.endPlayback(for: preparedFrameCacheKey)
                    }
                }
            }
            var pausedForInitialization = false
            var consecutiveFrameReadFailures = 0

            @MainActor
            func isCurrentPipeline() -> Bool {
                !Task.isCancelled &&
                    pipelineSnapshot.matches(
                        activeGeneration: self.playbackGeneration,
                        activeVideoURL: self.videoURL,
                        activePlayer: self.player
                    )
            }

            defer {
                // A replacement loop has a newer generation. Never let a
                // cancelled predecessor erase its producer handle.
                if self.playbackGeneration == gen {
                    self.producerTask = nil

                    // Session setup pauses AVPlayer so a new cache can be
                    // primed.  Every successful path below clears this flag.
                    // If setup exits early (for example, because a setting
                    // changed while VideoToolbox was initializing), restore
                    // the player instead of leaving it frozen until a seek.
                    if pausedForInitialization && self.isInitializingPipeline {
                        self.isInitializingPipeline = false
                        if self.isPlaying && !self.isPaused {
                            self.player?.rate = Float(self.playbackSpeed)
                        }
                    }
                }
            }

            guard isCurrentPipeline() else { return }

            // Pause before any capability or model work suspends. A low
            // latency support probe can take long enough for native video to
            // advance before the pipeline restores its captured anchor.
            self.isInitializingPipeline = true
            let wasRate = self.player?.rate ?? 0
            self.player?.pause()
            pausedForInitialization = true

            // Check Quality SR model availability before starting (macOS only)
            var effectiveQualitySR = qualitySR
            var effectiveSRLevel = srLevel
            var qualityModelFailureMessage: String?

            #if os(macOS) || os(iOS) || os(tvOS) || os(visionOS)
            @MainActor func fallBackFromQualitySR(preserveSelection: Bool = false) {
                effectiveQualitySR = 0
                let requestedFallback: Float = qualitySR == 4 ? 4 : 2
                if self.availableSuperResolutionScales.contains(requestedFallback) {
                    effectiveSRLevel = requestedFallback
                } else if self.availableSuperResolutionScales.contains(2) {
                    effectiveSRLevel = 2
                } else {
                    effectiveSRLevel = 0
                }

                // Keep the controls truthful: the visible selection must
                // match the processor that will actually run.
                if !preserveSelection {
                    self.qualitySuperResolutionScaleFactor = 0
                }
                self.superResolutionLevel = effectiveSRLevel
            }

            if qualitySR > 0 && !usesPreparedEncodedCache {
                var qlConfig: VTSuperResolutionScalerConfiguration? = nil
                if #available(macOS 26.0, iOS 26.0, tvOS 26.0, visionOS 26.0, *),
                   VTSuperResolutionScalerConfiguration.isSupported {
                    qlConfig = VTSuperResolutionScalerConfiguration(
                        frameWidth: videoWidth, frameHeight: videoHeight,
                        scaleFactor: qualitySR, inputType: .video,
                        usePrecomputedFlow: false, qualityPrioritization: .normal,
                        revision: .revision1
                    )
                    if qlConfig == nil {
                        self.srInitializationError = "Quality SR unavailable for \(videoWidth)x\(videoHeight)"
                        print("Quality SR not available for \(videoWidth)x\(videoHeight) @ \(qualitySR)x")
                    }
                } else {
                    print("VTSuperResolutionScaler not supported on this system")
                }
                if let checkConfig = qlConfig {
                    self.modelManager.checkStatus(for: checkConfig)
                    switch self.modelManager.status {
                    case .ready:
                        break
                    case .downloadRequired:
                        print("Quality SR model download required, starting download")
                        self.modelManager.downloadModel(for: checkConfig)
                        self.retryAfterQualityModelDownload(generation: gen)
                        fallBackFromQualitySR(preserveSelection: true)
                    case .downloading:
                        self.retryAfterQualityModelDownload(generation: gen)
                        fallBackFromQualitySR(preserveSelection: true)
                    case .failed(let message):
                        qualityModelFailureMessage = "Quality SR model unavailable: \(message)"
                    case .notChecked:
                        qualityModelFailureMessage = "Quality SR model status could not be determined."
                    }
                } else {
                    qualityModelFailureMessage = "Quality SR is unavailable for this video on this device."
                }
            }

            if let qualityModelFailureMessage {
                self.srInitializationError = qualityModelFailureMessage
                #if os(macOS)
                self.restoreNativePresentationAfterPipelineFailure(stage: .capabilities)
                #else
                self.stop()
                #endif
                return
            }

            #if os(macOS)
            if effectiveSRLevel > 0 && !usesPreparedEncodedCache {
                let canStartPipeline = await VTFrameProcessorCoordinator
                    .canStartLowLatencyPipeline(width: pipelineWidth, height: pipelineHeight, scale: effectiveSRLevel)
                guard isCurrentPipeline() else { return }
                if !canStartPipeline {
                    self.srInitializationError = "Low Latency SR does not support \(pipelineWidth)x\(pipelineHeight) on this device; enhancement disabled."
                    effectiveSRLevel = 0
                    print("Low Latency SR session unavailable for \(pipelineWidth)x\(pipelineHeight)")
                }
            }
            #endif
            #endif
            var coordinator = VTFrameProcessorCoordinator(
                superResolutionLevel: effectiveSRLevel,
                frameInterpolationLevel: fiLevel,
                useHighQualityDownsampling: highQuality,
                useRealTimePriority: realTime,
                preferSequentialSRFI: sequentialSRFIFallback,
                qualitySuperResolutionScaleFactor: effectiveQualitySR,
                motionBlurStrength: mbStrength,
                denoiseStrength: dnStrength,
                qualityPrioritization: qualPrior
            )
            guard isCurrentPipeline() else { return }
            if !usesPreparedEncodedCache {
                self.activeCoordinator = coordinator

                do {
                    if (effectiveSRLevel > 0 || effectiveQualitySR > 0 || (srLevel == 0 && qualitySR == 0)),
                       self.srInitializationError == nil {
                        self.srInitializationError = nil
                    }
                    try await coordinator.startSession(width: pipelineWidth, height: pipelineHeight)
                } catch {
                    guard isCurrentPipeline() else {
                        await coordinator.endSession()
                        return
                    }
                    await coordinator.endSession()

                    // The combined processor is capability- and
                    // resolution-dependent. Keep SR enabled when it rejects the
                    // exact pixel-buffer requirements by retrying the established
                    // sequential temporal-first LL SR path.
                    if effectiveSRLevel == 2 && fiLevel == 2 && effectiveQualitySR == 0 && !sequentialSRFIFallback {
                        let message = "Combined 2x SR + 2x FI unavailable at \(pipelineWidth)x\(pipelineHeight); using sequential SR + FI."
                        self.srInitializationError = message
                        print("Failed to initialize combined SR/FI session: \(error.localizedDescription). Retrying sequential SR + FI.")
                        self.useSequentialSRFIFallback = true

                        coordinator = VTFrameProcessorCoordinator(
                            superResolutionLevel: effectiveSRLevel,
                            frameInterpolationLevel: fiLevel,
                            useHighQualityDownsampling: highQuality,
                            useRealTimePriority: realTime,
                            preferSequentialSRFI: true,
                            qualitySuperResolutionScaleFactor: effectiveQualitySR,
                            motionBlurStrength: mbStrength,
                            denoiseStrength: dnStrength,
                            qualityPrioritization: qualPrior
                        )
                        self.activeCoordinator = coordinator
                        do {
                            try await coordinator.startSession(width: pipelineWidth, height: pipelineHeight)
                        } catch {
                            guard isCurrentPipeline() else {
                                await coordinator.endSession()
                                return
                            }
                            self.srInitializationError = "Sequential SR + FI fallback unavailable: \(error.localizedDescription)"
                            print("Failed to initialize sequential SR/FI fallback session: \(error.localizedDescription)")
                            self.activeCoordinator = nil
                            await coordinator.endSession()
                            #if os(macOS)
                            self.restoreNativePresentationAfterPipelineFailure()
                            #else
                            self.stop()
                            #endif
                            return
                        }
                    } else {
                        self.srInitializationError = error.localizedDescription
                        print("Failed to initialize coordinator session: \(error.localizedDescription)")
                        self.activeCoordinator = nil
                        #if os(macOS)
                        self.restoreNativePresentationAfterPipelineFailure()
                        #else
                        self.stop()
                        #endif
                        return
                    }
                }
            }

            guard isCurrentPipeline(), let videoURL = pipelineURL else {
                if self.activeCoordinator === coordinator {
                    self.activeCoordinator = nil
                }
                await coordinator.endSession()
                return
            }

            // Re-sync after coordinator setup, then keep audio and video
            // paused until the entire safe processed-frame cache is ready.
            var waitingForFramePreroll = false
            if let player = pipelinePlayer {
                let resumeTime = restartStartTime ?? player.currentTime()
                if restartStartTime != nil {
                    _ = await player.seek(to: resumeTime, toleranceBefore: .zero, toleranceAfter: .zero)
                }
                guard isCurrentPipeline() else {
                    await coordinator.endSession()
                    return
                }
                let readerStart = CMTimeSubtract(resumeTime, decodePreroll)
                self.lastPulledTime = readerStart > .zero ? readerStart : .zero
                self.lastRenderedPTS = CMTimeSubtract(
                    resumeTime,
                    CMTime(value: 1, timescale: 600)
                )
                self.resetPresentationClock(at: CMTimeGetSeconds(resumeTime))
                let shouldResume = shouldResumePlayback && gen == self.playbackGeneration
                self.isInitializingPipeline = false
                pausedForInitialization = false
                if shouldResume {
                    self.isPlaying = true
                    self.isPaused = false
                    self.isBuffering = true
                    waitingForFramePreroll = true
                    let audioPlayer = EnhancedAudioPlayer()
                    if await audioPlayer.prepare(url: videoURL, initialRate: self.playbackSpeed, referencePlayer: player) {
                        guard isCurrentPipeline() else {
                            audioPlayer.stop()
                            await coordinator.endSession()
                            return
                        }
                        audioPlayer.setVolume(Float(self.volume))
                        self.enhancedAudioPlayer = audioPlayer
                        self.setPrimaryAudioMuted(true)
                    }
                } else {
                    player.pause()
                    if resumeTime <= .zero, let firstFrame = await self.readSingleFrame(from: videoURL, at: .zero) {
                        guard isCurrentPipeline() else {
                            await coordinator.endSession()
                            return
                        }
                        self.renderer.render(pixelBuffer: firstFrame.buffer)
                    }
                    let audioPlayer = EnhancedAudioPlayer()
                    if await audioPlayer.prepare(url: videoURL, initialRate: self.playbackSpeed, referencePlayer: player) {
                        guard isCurrentPipeline() else {
                            audioPlayer.stop()
                            await coordinator.endSession()
                            return
                        }
                        audioPlayer.setVolume(Float(self.volume))
                        audioPlayer.pause()
                        self.enhancedAudioPlayer = audioPlayer
                        self.setPrimaryAudioMuted(true)
                    }
                }
            } else {
                self.isInitializingPipeline = false
                pausedForInitialization = false
            }

            // Create VTFrameSequence to decode frames faster-than-real-time
            var iteratorStartTime = self.lastPulledTime
            let sourcePadding: (right: Int, bottom: Int)
            if usesPreparedEncodedCache {
                sourcePadding = (0, 0)
            } else {
                sourcePadding = await coordinator.sourceFramePadding()
            }
            guard isCurrentPipeline() else {
                await coordinator.endSession()
                return
            }
            let frameSequence = VTFrameSequence(
                url: videoURL,
                startTime: iteratorStartTime,
                outputSize: nil,
                extendedPixelsRight: sourcePadding.right,
                extendedPixelsBottom: sourcePadding.bottom
            )
            var frameIterator = frameSequence.makeAsyncIterator()
            var prefetchedFrameTask: Task<VTFrame?, Error>?
            var sourceFrameOrdinal = 0
            var combinedProcessFallbackAttempted = false
            var pausedPreparationFramesRemaining = shouldResumePlayback ? 0 : self.initialPrerollFrameCount
            var prerollFrameBytes = 0
            var previousProcessEnd: UInt64?
            defer { prefetchedFrameTask?.cancel() }

            @MainActor
            func resumeAfterFramePrerollIfReady(force: Bool = false) {
                guard let player = self.player else { return }
                #if os(macOS)
                let prerollTarget = usesLiveDedicatedPresentation && shouldResumePlayback
                    ? min(self.bufferedFrameLimit, max(1, self.frameCacheMemoryBudget / max(1, prerollFrameBytes)), max(self.initialPrerollFrameCount, Int(ceil(targetFrameRate * 0.5))))
                    : self.initialPrerollFrameCount
                let cachedFrameCount = self.fullCachePresentationQueue?.snapshot().frameCount ??
                    self.lockCache {
                        max(0, self.processedFrameCache.count - self.processedFrameCacheStart)
                    }
                #else
                let prerollTarget = self.initialPrerollFrameCount
                let cachedFrameCount = self.lockCache {
                    max(0, self.processedFrameCache.count - self.processedFrameCacheStart)
                }
                #endif
                guard cachedFrameCount >= prerollTarget || (force && cachedFrameCount > 0) else {
                    return
                }
                if !shouldResumePlayback {
                    self.isBuffering = false
                    self.enhancedCachePreparationState = .ready
                    #if os(macOS)
                    self.transitionPlayback(to: .paused)
                    #endif
                    return
                }
                guard waitingForFramePreroll else { return }
                waitingForFramePreroll = false
                self.isBuffering = false
                self.resetPresentationClock(at: CMTimeGetSeconds(player.currentTime()))
                player.rate = wasRate != 0 ? wasRate : Float(self.playbackSpeed)
                #if os(macOS)
                self.transitionPlayback(to: .playingEnhanced)
                self.enhancedCachePreparationState = .ready
                self.startDisplayLinkIfNeeded()
                #endif
            }

            let sourceSeekGeneration = Mutex(self.seekGeneration)
            @MainActor
            func waitForCacheCapacity(_ byteCount: Int) async -> Bool {
                guard byteCount <= self.frameCacheMemoryBudget else { return false }
                while !Task.isCancelled && gen == self.playbackGeneration &&
                    sourceSeekGeneration.withLock({ $0 }) == self.seekGeneration {
                    let hasRoom = self.lockCache {
                        self.cacheCanAccept(byteCount)
                    }
                    if hasRoom { return true }
                    self.lockCache {
                        self.compactProcessedFrameCacheIfNeeded(force: true)
                    }
                    let hasRoomAfterCompaction = self.lockCache {
                        self.cacheCanAccept(byteCount)
                    }
                    if hasRoomAfterCompaction { return true }
                    guard await self.processedFrameCacheChangeSignal.waitForChange() else {
                        return false
                    }
                }
                return false
            }

            let admitStreamedFrame: @MainActor @Sendable (VTFrame) async -> Bool = { frame in
                let executionStart = DispatchTime.now().uptimeNanoseconds
                defer {
                    self.producerAdmissionExecutionMilliseconds += Double(
                        DispatchTime.now().uptimeNanoseconds - executionStart
                    ) / 1_000_000.0
                }
                guard sourceSeekGeneration.withLock({ $0 }) == self.seekGeneration else { return false }
                if self.lastRenderedPTS.isValid,
                   CMTimeCompare(frame.presentationTimeStamp, self.lastRenderedPTS) <= 0 {
                    return true
                }
                let byteCount = CVPixelBufferGetDataSize(frame.buffer)
                prerollFrameBytes = max(prerollFrameBytes, byteCount)
                guard byteCount <= self.frameCacheMemoryBudget else {
                    self.srInitializationError = "An enhanced frame exceeds the selected frame cache limit."
                    return false
                }
                #if os(macOS)
                if usesLiveDedicatedPresentation,
                   let presentationQueue = self.fullCachePresentationQueue {
                    let queueEpoch = presentationQueue.currentEpoch()
                    let admissionStart = DispatchTime.now()
                    while !Task.isCancelled && gen == self.playbackGeneration &&
                        sourceSeekGeneration.withLock({ $0 }) == self.seekGeneration {
                        switch presentationQueue.enqueue(frame, generation: gen, epoch: queueEpoch) {
                        case .enqueued:
                            let admissionMilliseconds = Double(
                                DispatchTime.now().uptimeNanoseconds - admissionStart.uptimeNanoseconds
                            ) / 1_000_000.0
                            self.recordProducerTiming(
                                cacheAdmissionMilliseconds: admissionMilliseconds
                            )
                            self.producedFramesCount += 1
                            if pausedPreparationFramesRemaining > 0 {
                                pausedPreparationFramesRemaining -= 1
                            }
                            resumeAfterFramePrerollIfReady()
                            return true
                        case .capacityExceeded:
                            guard (try? await presentationQueue.waitForCapacity(
                                for: frame,
                                generation: gen,
                                epoch: queueEpoch
                            )) == true else {
                                return false
                            }
                        case .rejected:
                            guard presentationQueue.currentEpoch() == queueEpoch else { return false }
                            self.srInitializationError = "Enhanced frames arrived out of presentation order."
                            return false
                        }
                    }
                    return false
                }
                #endif
                let admissionStart = DispatchTime.now()
                guard await waitForCacheCapacity(byteCount) else { return false }
                guard sourceSeekGeneration.withLock({ $0 }) == self.seekGeneration else { return false }
                let admissionMilliseconds = Double(
                    DispatchTime.now().uptimeNanoseconds - admissionStart.uptimeNanoseconds
                ) / 1_000_000.0
                let insertionStart = DispatchTime.now()
                guard !Task.isCancelled, gen == self.playbackGeneration else { return false }
                let inserted = self.lockCache {
                    guard gen == self.playbackGeneration else { return false }
                    return self.insertProcessedFrameIntoCache(frame)
                }
                let insertionMilliseconds = Double(
                    DispatchTime.now().uptimeNanoseconds - insertionStart.uptimeNanoseconds
                ) / 1_000_000.0
                self.recordProducerTiming(
                    cacheAdmissionMilliseconds: admissionMilliseconds,
                    cacheInsertionMilliseconds: insertionMilliseconds
                )
                if inserted {
                    self.producedFramesCount += 1
                    if pausedPreparationFramesRemaining > 0 {
                        pausedPreparationFramesRemaining -= 1
                    }
                    resumeAfterFramePrerollIfReady()
                }
                return !Task.isCancelled && gen == self.playbackGeneration
            }

            #if os(macOS)
            if let preparedFrameCacheKey,
               preparedFrameCacheMode == .full,
               preparedFrameCacheKey.cacheFormatVersion >= 2 {
                let screenMaximumFrameRate = renderer.schedulingSnapshot().screenMaximumFramesPerSecond
                let presentationReserveTarget = max(60, screenMaximumFrameRate)
                let maximumPresentationReserveFrames = max(
                    initialPrerollFrameCount * 4,
                    presentationReserveTarget
                )
                let presentationQueue = EnhancedPresentationFrameQueue(
                    capacityBytes: frameCacheMemoryBudget,
                    capacityFrames: maximumPresentationReserveFrames,
                    generation: 1
                )
                let readerControl = EnhancedPresentationReaderControl(
                    startTime: self.lastRenderedPTS,
                    generation: 1,
                    queue: presentationQueue
                )
                self.fullCacheReaderControl = readerControl
                self.fullCachePresentationQueue = presentationQueue
                let prerollFrameCount = initialPrerollFrameCount
                NSLog(
                    "CACHE: playback mode=hevc-chunks targetDisplayHz=%d queueReserve=%d",
                    screenMaximumFrameRate,
                    maximumPresentationReserveFrames
                )

                let readerTask = Task.detached(priority: .userInitiated) {
                    var handledRevision: UInt64?

                    while !Task.isCancelled {
                        let request = readerControl.request()
                        guard handledRevision != request.revision else {
                            _ = try? await readerControl.waitForChange(afterRevision: request.revision)
                            continue
                        }
                        handledRevision = request.revision
                        let requestRevision = request.revision
                        let handledGeneration = request.generation
                        let queueEpoch = request.queueEpoch
                        let startTime = request.presentationTime
                        let chunkIndicesResult = try? await diskCache.encodedChunkIndices(
                            atOrAfter: startTime,
                            for: preparedFrameCacheKey
                        )
                        guard !Task.isCancelled else { break }
                        guard readerControl.request().revision == requestRevision else { continue }
                        guard let chunkIndices = chunkIndicesResult, !chunkIndices.isEmpty else {
                            try? await diskCache.invalidateCache(for: preparedFrameCacheKey)
                            guard !Task.isCancelled,
                                  readerControl.request().revision == requestRevision else { continue }
                            let didFallback = await MainActor.run { [weak self] in
                                guard let self,
                                      self.playbackGeneration == gen,
                                      self.fullCacheReaderControl === readerControl,
                                      readerControl.request().revision == requestRevision else { return false }
                                self.srInitializationError = "The enhanced video cache has no readable chunks."
                                self.preparedEnhancedFrameCacheKey = nil
                                self.preparedEnhancedFrameCacheMode = nil
                                self.enhancedCacheCoveragePercent = 0
                                self.restoreNativePresentationAfterPipelineFailure(stage: .preparation)
                                return true
                            }
                            if didFallback { return }
                            continue
                        }
                        var chunkOffset = 0
                        var decodeFailed = false
                        while !Task.isCancelled {
                            guard readerControl.request().revision == requestRevision else { break }
                            guard chunkIndices.indices.contains(chunkOffset) else { break }

                            let chunkIndex = chunkIndices[chunkOffset]
                            let signpost = MacPresentationSignposts.begin("FullCacheAdmission")
                            let chunkGeneration = handledGeneration
                            let chunkRevision = requestRevision
                            let sourceGroupCount: Int?
                            do {
                                sourceGroupCount = try await diskCache.readEncodedChunkStreaming(
                                    chunkIndex,
                                    for: preparedFrameCacheKey
                                ) { frame in
                                    while !Task.isCancelled {
                                        guard readerControl.request().revision == chunkRevision else {
                                            throw CancellationError()
                                        }
                                        guard CMTimeCompare(
                                            frame.presentationTimeStamp,
                                            startTime
                                        ) >= 0 else {
                                            return
                                        }
                                        switch presentationQueue.enqueue(
                                            frame,
                                            generation: chunkGeneration,
                                            epoch: queueEpoch
                                        ) {
                                        case .enqueued:
                                            if presentationQueue.claimPrerollNotification(
                                                generation: chunkGeneration,
                                                minimumFrameCount: prerollFrameCount
                                            ) {
                                                Task { @MainActor in
                                                    guard self.playbackGeneration == gen,
                                                          self.fullCacheReaderControl === readerControl,
                                                          readerControl.request().revision == chunkRevision else {
                                                        return
                                                    }
                                                    NSLog(
                                                        "CACHE: HEVC playback preroll ready frames=%d chunk=%d startPTS=%.6f",
                                                        presentationQueue.snapshot().frameCount,
                                                        chunkIndex,
                                                        CMTimeGetSeconds(startTime)
                                                    )
                                                    resumeAfterFramePrerollIfReady()
                                                }
                                            }
                                            return
                                        case .capacityExceeded:
                                            guard try await presentationQueue.waitForCapacity(
                                                for: frame,
                                                generation: chunkGeneration,
                                                epoch: queueEpoch
                                            ) else {
                                                throw CancellationError()
                                            }
                                        case .rejected:
                                            throw CancellationError()
                                        }
                                    }
                                    throw CancellationError()
                                }
                            } catch is CancellationError {
                                MacPresentationSignposts.end("FullCacheAdmission", identifier: signpost)
                                break
                            } catch {
                                sourceGroupCount = nil
                            }
                            MacPresentationSignposts.end("FullCacheAdmission", identifier: signpost)
                            guard !Task.isCancelled,
                                  readerControl.request().revision == requestRevision else { break }
                            guard let sourceGroupCount else {
                                decodeFailed = true
                                break
                            }
                            presentationQueue.recordCacheHitGroups(
                                sourceGroupCount,
                                generation: handledGeneration
                            )
                            chunkOffset += 1
                        }
                        if decodeFailed,
                           readerControl.request().revision == requestRevision,
                           !Task.isCancelled {
                            let didFallback = await MainActor.run { [weak self] in
                                guard let self,
                                      self.playbackGeneration == gen,
                                      self.fullCacheReaderControl === readerControl,
                                      readerControl.request().revision == requestRevision else { return false }
                                self.srInitializationError = "An enhanced cache chunk failed integrity or decode validation."
                                self.preparedEnhancedFrameCacheKey = nil
                                self.preparedEnhancedFrameCacheMode = nil
                                self.enhancedCacheCoveragePercent = 0
                                self.restoreNativePresentationAfterPipelineFailure(stage: .preparation)
                                return true
                            }
                            if didFallback { return }
                        }
                    }
                }
                await withTaskCancellationHandler {
                    await readerTask.value
                } onCancel: {
                    readerTask.cancel()
                }
                if self.fullCacheReaderControl === readerControl {
                    self.fullCacheReaderControl = nil
                    self.fullCachePresentationQueue = nil
                }
                resumeAfterFramePrerollIfReady(force: true)
                await coordinator.endSession()
                return
            }
            #endif

            #if os(macOS)
            if let preparedFrameCacheKey, preparedFrameCacheMode == .full {
                #if os(macOS)
                let screenMaximumFrameRate = renderer.schedulingSnapshot().screenMaximumFramesPerSecond
                let maximumCachedFramesPerGroup: Int? = {
                    guard screenMaximumFrameRate > 0, sourceFPS > 0 else { return nil }
                    let count = Int((Double(screenMaximumFrameRate) / sourceFPS).rounded(.down))
                    guard count > 0,
                          fiLevel > count else { return nil }
                    return count
                }()
                NSLog(
                    "CACHE: playback mode=full displayCap=%d groupFrameLimit=%d",
                    screenMaximumFrameRate,
                    maximumCachedFramesPerGroup ?? 0
                )
                #else
                let maximumCachedFramesPerGroup: Int? = nil
                NSLog("CACHE: playback mode=full")
                #endif
                // A full cache is persistent. Keeping the entire title's raw
                // pixel buffers resident only competes with presentation for
                // memory bandwidth and main-actor time. Retain one display
                // second of frames, with enough headroom for startup.
                #if os(macOS)
                let presentationReserveTarget = max(60, screenMaximumFrameRate)
                #else
                let presentationReserveTarget = 60
                #endif
                let maximumPresentationReserveFrames = max(
                    initialPrerollFrameCount * 4,
                    presentationReserveTarget
                )
                let presentationQueue = EnhancedPresentationFrameQueue(
                    capacityBytes: frameCacheMemoryBudget,
                    capacityFrames: maximumPresentationReserveFrames,
                    generation: 1
                )
                let readerControl = EnhancedPresentationReaderControl(
                    startTime: self.lastPulledTime,
                    generation: 1,
                    queue: presentationQueue
                )
                self.fullCacheReaderControl = readerControl
                self.fullCachePresentationQueue = presentationQueue
                let prerollFrameCount = initialPrerollFrameCount

                let readerTask = Task.detached(priority: .userInitiated) {
                    var handledRevision: UInt64?
                    var notifiedPrerollRevision: UInt64?

                    while !Task.isCancelled {
                        let request = readerControl.request()
                        guard handledRevision != request.revision else {
                            _ = try? await readerControl.waitForChange(afterRevision: request.revision)
                            continue
                        }
                        handledRevision = request.revision
                        notifiedPrerollRevision = nil
                        let requestRevision = request.revision
                        let handledGeneration = request.generation
                        let queueEpoch = request.queueEpoch
                        let startTime = request.presentationTime
                        let groupIndexResult = try? await diskCache.groupIndex(
                            atOrAfter: startTime,
                            for: preparedFrameCacheKey
                        )
                        guard !Task.isCancelled else { break }
                        guard readerControl.request().revision == requestRevision else { continue }
                        guard var groupIndex = groupIndexResult else {
                            return
                        }
                        var readTasks: [Int: Task<[VTFrame]?, Never>] = [:]

                        func scheduleRead(_ index: Int) {
                            guard readTasks[index] == nil else { return }
                            readTasks[index] = Task.detached(priority: .userInitiated) {
                                let readSignpost = MacPresentationSignposts.begin("FullCacheDecode")
                                defer {
                                    MacPresentationSignposts.end(
                                        "FullCacheDecode",
                                        identifier: readSignpost
                                    )
                                }
                                guard let url = try? await diskCache.groupFileURL(
                                    index,
                                    for: preparedFrameCacheKey
                                ) else {
                                    return nil
                                }
                                return try? EnhancedFrameDiskCache.readFrames(
                                    at: url,
                                    maximumFrameCount: maximumCachedFramesPerGroup
                                )
                            }
                        }

                        func scheduleReadAhead(from index: Int) {
                            for offset in 0..<3 {
                                scheduleRead(index + offset)
                            }
                        }
                        scheduleReadAhead(from: groupIndex)

                        while !Task.isCancelled {
                            let latestRequest = readerControl.request()
                            guard latestRequest.revision == requestRevision else { break }

                            guard let readTask = readTasks.removeValue(forKey: groupIndex) else {
                                break
                            }
                            let frames = await readTask.value
                            guard !Task.isCancelled,
                                  readerControl.request().revision == requestRevision,
                                  let frames else {
                                break
                            }
                            scheduleReadAhead(from: groupIndex + 1)
                            #if os(macOS)
                            let admissionSignpost = MacPresentationSignposts.begin("FullCacheAdmission")
                            #endif
                            var admitted = false
                            while !Task.isCancelled {
                                switch presentationQueue.enqueueResult(
                                    contentsOf: frames,
                                    generation: handledGeneration,
                                    epoch: queueEpoch
                                ) {
                                case .enqueued:
                                    admitted = true
                                case .capacityExceeded:
                                    let hasCapacity: Bool
                                    do {
                                        hasCapacity = try await presentationQueue.waitForCapacity(
                                            for: frames,
                                            generation: handledGeneration,
                                            epoch: queueEpoch
                                        )
                                    } catch {
                                        break
                                    }
                                    if !hasCapacity {
                                        break
                                    }
                                    continue
                                case .rejected:
                                    break
                                }
                                break
                            }
                            #if os(macOS)
                            MacPresentationSignposts.end(
                                "FullCacheAdmission",
                                identifier: admissionSignpost
                            )
                            #endif
                            guard admitted else { break }
                            guard readerControl.request().revision == requestRevision else { break }
                            presentationQueue.recordCacheHitGroup(
                                generation: handledGeneration,
                                sampledOutFrames: max(0, fiLevel - frames.count)
                            )
                            if notifiedPrerollRevision != requestRevision,
                               presentationQueue.snapshot().frameCount >= prerollFrameCount {
                                notifiedPrerollRevision = requestRevision
                                Task { @MainActor in
                                    guard self.playbackGeneration == gen,
                                          self.fullCacheReaderControl === readerControl,
                                          readerControl.request().revision == requestRevision else {
                                        return
                                    }
                                    resumeAfterFramePrerollIfReady()
                                }
                            }
                            groupIndex += 1
                        }
                        readTasks.values.forEach { $0.cancel() }
                    }
                }
                await withTaskCancellationHandler {
                    await readerTask.value
                } onCancel: {
                    readerTask.cancel()
                }
                if self.fullCacheReaderControl === readerControl {
                    self.fullCacheReaderControl = nil
                    self.fullCachePresentationQueue = nil
                }
                resumeAfterFramePrerollIfReady(force: true)
                await coordinator.endSession()
                return
            }

            #endif
            let sparseCacheStatus: EnhancedFrameCacheStatus?
            if let preparedFrameCacheKey, preparedFrameCacheMode == .sparse {
                sparseCacheStatus = try? await self.enhancedFrameDiskCache.cachedStatus(for: preparedFrameCacheKey)
                let coveragePercent: Int
                if let bitmap = sparseCacheStatus?.coverageBitmap, !bitmap.isEmpty {
                    coveragePercent = Int((Double(bitmap.filter { $0 }.count) / Double(bitmap.count) * 100).rounded())
                } else {
                    coveragePercent = 0
                }
                NSLog("CACHE: playback mode=sparse coverage=%d%%", coveragePercent)
            } else {
                sparseCacheStatus = nil
            }

            while !Task.isCancelled {
                guard gen == self.playbackGeneration else { break }
                sourceSeekGeneration.withLock { $0 = self.seekGeneration }

                if self.isPaused && !self.isBuffering && pausedPreparationFramesRemaining == 0 {
                    previousProcessEnd = nil
                    try? await Task.sleep(nanoseconds: 50_000_000) // 50ms
                    continue
                }

                // Detect seek: if lastPulledTime was changed by seekRelative,
                // recreate the iterator at the new position. Without this, the
                // producer would keep feeding stale frames from the old position.
                if self.lastPulledTime != iteratorStartTime {
                    prefetchedFrameTask?.cancel()
                    prefetchedFrameTask = nil
                    iteratorStartTime = self.lastPulledTime
                    let newSequence = VTFrameSequence(
                        url: videoURL,
                        startTime: iteratorStartTime,
                        outputSize: nil,
                        extendedPixelsRight: sourcePadding.right,
                        extendedPixelsBottom: sourcePadding.bottom
                    )
                    frameIterator = newSequence.makeAsyncIterator()
                    sourceFrameOrdinal = 0
                    continue
                }

                // Keep a modest look-ahead so the consumer can absorb brief
                // processor spikes without retaining an unnecessarily large
                // decoded frame backlog on macOS.
                let count = self.lockCache {
                    max(0, self.processedFrameCache.count - self.processedFrameCacheStart)
                }
                #if os(macOS)
                let liveFrameLimit = min(
                    self.bufferedFrameLimit,
                    max(self.initialPrerollFrameCount, Int(ceil(max(1, targetFrameRate) * 2)))
                )
                #else
                let liveFrameLimit = self.bufferedFrameLimit
                #endif
                if count >= liveFrameLimit {
                    guard await self.processedFrameCacheChangeSignal.waitForChange() else {
                        break
                    }
                    continue
                }

                // Read next decoded frame (hardware decoder, ~1ms per frame)
                let vtFrame: VTFrame
                let decodeWaitStart = DispatchTime.now()
                do {
                    let next: VTFrame?
                    if let prefetchedTask = prefetchedFrameTask {
                        next = try await prefetchedTask.value
                        prefetchedFrameTask = nil
                    } else {
                        next = try await frameIterator.next()
                    }
                    guard sourceSeekGeneration.withLock({ $0 }) == self.seekGeneration else { continue }
                    guard let next else {
                        break  // EOF
                    }
                    vtFrame = next
                    consecutiveFrameReadFailures = 0
                } catch {
                    guard isCurrentPipeline() else { break }
                    consecutiveFrameReadFailures += 1
                    if consecutiveFrameReadFailures >= 3 {
                        self.srInitializationError = "Could not read video frames: \(error.localizedDescription)"
                        #if os(macOS)
                        self.restoreNativePresentationAfterPipelineFailure()
                        #else
                        self.isInitializingPipeline = false
                        self.isBuffering = false
                        #endif
                        break
                    }
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    if Task.isCancelled { break }
                    continue
                }
                let decodeWaitMilliseconds = Double(
                    DispatchTime.now().uptimeNanoseconds - decodeWaitStart.uptimeNanoseconds
                ) / 1_000_000.0

                let iteratorForPrefetch = frameIterator
                prefetchedFrameTask = Task.detached(priority: .userInitiated) {
                    try await iteratorForPrefetch.next()
                }

                if preparedFrameCacheMode == nil,
                   PlaybackWarmupPolicy.canSkipProcessing(configuration),
                   self.lastRenderedPTS.isValid,
                   CMTimeCompare(vtFrame.presentationTimeStamp, self.lastRenderedPTS) <= 0 {
                    continue
                }

                sourceFrameOrdinal += 1
                #if os(macOS)
                let fastFI4Stride = fiLevel == 4 && self.playbackSpeed > 1
                    ? Int(self.playbackSpeed.rounded(.up))
                    : 1
                if fastFI4Stride > 1,
                   (sourceFrameOrdinal - 1) % fastFI4Stride != 0 {
                    continue
                }
                #endif

                if let preparedFrameCacheKey,
                   preparedFrameCacheMode == .sparse,
                   let sparseCacheStatus,
                   let groupIndex = try? await self.enhancedFrameDiskCache.groupIndex(
                       closestTo: vtFrame.presentationTimeStamp,
                       for: preparedFrameCacheKey
                   ),
                   sparseCacheStatus.coverageBitmap.indices.contains(groupIndex),
                   sparseCacheStatus.coverageBitmap[groupIndex] {
                    guard await coordinator.advanceSourceHistory(forCachedGroup: vtFrame),
                          let cachedFrames = try? await self.enhancedFrameDiskCache.readGroup(
                              groupIndex,
                              for: preparedFrameCacheKey
                          ) else {
                        self.srInitializationError = "Enhanced cache could not restore a required frame group."
                        break
                    }
                    for cachedFrame in cachedFrames {
                        guard await admitStreamedFrame(cachedFrame) else { break }
                    }
                    self.enhancedCacheHitGroupCount += 1
                    continue
                }

                if preparedFrameCacheMode == .sparse {
                    self.enhancedCacheMissGroupCount += 1
                }

                // Process through the VideoToolbox pipeline
                let processStart = DispatchTime.now()
                if let previousProcessEnd, processStart.uptimeNanoseconds >= previousProcessEnd {
                    let gap = Double(processStart.uptimeNanoseconds - previousProcessEnd) / 1_000_000
                    self.producerBetweenGroupsMilliseconds += gap
                    self.producerBetweenGroupsMaximumMilliseconds = max(self.producerBetweenGroupsMaximumMilliseconds, gap)
                    self.producerBetweenGroupsSampleCount += 1
                }
                #if os(macOS)
                let liveQueue = usesLiveDedicatedPresentation ? self.fullCachePresentationQueue : nil
                let queueEpoch = liveQueue?.currentEpoch()
                #endif
                do {
                    let streamedFrameCount = Mutex(0)
                    let streamedAdmissionNanoseconds = Mutex<UInt64>(0)
                    #if os(macOS)
                    let renderedBeforeGroup = self.lastRenderedPTS
                    let cacheBudget = self.frameCacheMemoryBudget
                    let directlyEnqueued = Mutex(0)
                    let largestEnqueuedFrame = Mutex(0)
                    #endif
                    let processedFrames = try await coordinator.processFrame(vtFrame) { frame in
                        let admissionStart = DispatchTime.now().uptimeNanoseconds
                        let admitted: Bool
                        #if os(macOS)
                        if let liveQueue, let queueEpoch {
                            if renderedBeforeGroup.isValid &&
                                CMTimeCompare(frame.presentationTimeStamp, renderedBeforeGroup) <= 0 {
                                admitted = true
                            } else if CVPixelBufferGetDataSize(frame.buffer) > cacheBudget {
                                admitted = false
                            } else {
                                var enqueued = false
                                while !Task.isCancelled {
                                    switch liveQueue.enqueue(frame, generation: gen, epoch: queueEpoch) {
                                    case .enqueued:
                                        directlyEnqueued.withLock { $0 += 1 }
                                        largestEnqueuedFrame.withLock {
                                            $0 = max($0, CVPixelBufferGetDataSize(frame.buffer))
                                        }
                                        enqueued = true
                                    case .capacityExceeded:
                                        await MainActor.run {
                                            guard self.playbackGeneration == gen,
                                                  liveQueue.currentEpoch() == queueEpoch else { return }
                                            prerollFrameBytes = max(prerollFrameBytes, CVPixelBufferGetDataSize(frame.buffer))
                                            resumeAfterFramePrerollIfReady(force: true)
                                        }
                                        guard (try? await liveQueue.waitForCapacity(
                                            for: frame,
                                            generation: gen,
                                            epoch: queueEpoch
                                        )) == true else {
                                            break
                                        }
                                        continue
                                    case .rejected:
                                        break
                                    }
                                    break
                                }
                                admitted = enqueued
                            }
                        } else {
                            admitted = await admitStreamedFrame(frame)
                        }
                        #else
                        admitted = await admitStreamedFrame(frame)
                        #endif
                        let admissionEnd = DispatchTime.now().uptimeNanoseconds
                        streamedAdmissionNanoseconds.withLock { $0 += admissionEnd - admissionStart }
                        if admitted {
                            streamedFrameCount.withLock { $0 += 1 }
                        }
                        return admitted
                    }
                    guard sourceSeekGeneration.withLock({ $0 }) == self.seekGeneration else { continue }
                    #if os(macOS)
                    if liveQueue != nil {
                        let count = directlyEnqueued.withLock { $0 }
                        self.producedFramesCount += count
                        pausedPreparationFramesRemaining = max(0, pausedPreparationFramesRemaining - count)
                        prerollFrameBytes = max(prerollFrameBytes, largestEnqueuedFrame.withLock { $0 })
                        if count > 0 { resumeAfterFramePrerollIfReady() }
                    }
                    #endif
                    let admittedStreamedFrameCount = streamedFrameCount.withLock { $0 }
                    let outputFrames = processedFrames.filter { frame in
                        !self.lastRenderedPTS.isValid ||
                            CMTimeCompare(frame.presentationTimeStamp, self.lastRenderedPTS) > 0
                    }
                    let processEnd = DispatchTime.now()
                    previousProcessEnd = processEnd.uptimeNanoseconds

                    guard gen == self.playbackGeneration else { break }

                    let processNanoseconds = processEnd.uptimeNanoseconds - processStart.uptimeNanoseconds
                    let admissionNanoseconds = streamedAdmissionNanoseconds.withLock { $0 }
                    self.producerDeliveryMilliseconds += Double(admissionNanoseconds) / 1_000_000.0
                    let processingMilliseconds = Double(processNanoseconds - min(processNanoseconds, admissionNanoseconds)) / 1_000_000.0
                    self.publishProcessingDiagnostics(processingMilliseconds)
                    let sourceFrameBudgetMilliseconds = sourceFPS > 0 ? 1_000.0 / sourceFPS : 0
                    let outputFrameCount = admittedStreamedFrameCount + outputFrames.count
                    self.recordFIProcessingTiming(
                        milliseconds: processingMilliseconds,
                        budgetMilliseconds: sourceFrameBudgetMilliseconds,
                        outputFrameCount: outputFrameCount,
                        expectsInterpolation: sourceFrameOrdinal > 1
                    )

                    if admittedStreamedFrameCount > 0 {
                        self.recordProducerTiming(decodeWaitMilliseconds: decodeWaitMilliseconds)
                        continue
                    }

                    #if os(macOS)
                    if usesLiveDedicatedPresentation {
                        self.recordProducerTiming(decodeWaitMilliseconds: decodeWaitMilliseconds)
                        var admittedAll = true
                        for frame in outputFrames {
                            guard await admitStreamedFrame(frame) else {
                                admittedAll = false
                                break
                            }
                        }
                        if !admittedAll {
                            if sourceSeekGeneration.withLock({ $0 }) != self.seekGeneration { continue }
                            break
                        }
                        continue
                    }
                    #endif

                    let outputByteCount = outputFrames.reduce(into: 0) { total, frame in
                        total += CVPixelBufferGetDataSize(frame.buffer)
                    }
                    guard outputByteCount <= self.frameCacheMemoryBudget else {
                        self.srInitializationError = "An enhanced frame exceeds the selected frame cache limit."
                        print("⚠️ Enhanced frame requires \(outputByteCount) bytes, exceeding the configured cache limit of \(self.frameCacheMemoryBudget) bytes.")
                        break
                    }
                    let cacheAdmissionStart = DispatchTime.now()
                    guard await waitForCacheCapacity(outputByteCount) else {
                        if sourceSeekGeneration.withLock({ $0 }) != self.seekGeneration { continue }
                        break
                    }
                    guard sourceSeekGeneration.withLock({ $0 }) == self.seekGeneration else { continue }
                    let cacheAdmissionMilliseconds = Double(
                        DispatchTime.now().uptimeNanoseconds - cacheAdmissionStart.uptimeNanoseconds
                    ) / 1_000_000.0
                    let cacheInsertionStart = DispatchTime.now()
                    guard !Task.isCancelled, gen == self.playbackGeneration else { break }
                    let insertedFrameCount = self.lockCache {
                        guard gen == self.playbackGeneration else { return 0 }
                        return outputFrames.reduce(into: 0) { count, frame in
                            if self.insertProcessedFrameIntoCache(frame) {
                                count += 1
                            }
                        }
                    }
                    let cacheInsertionMilliseconds = Double(
                        DispatchTime.now().uptimeNanoseconds - cacheInsertionStart.uptimeNanoseconds
                    ) / 1_000_000.0
                    self.recordProducerTiming(
                        decodeWaitMilliseconds: decodeWaitMilliseconds,
                        cacheAdmissionMilliseconds: cacheAdmissionMilliseconds,
                        cacheInsertionMilliseconds: cacheInsertionMilliseconds
                    )
                    self.producedFramesCount += insertedFrameCount
                    resumeAfterFramePrerollIfReady()

                } catch {
                    guard !Task.isCancelled else { break }
                    guard gen == self.playbackGeneration else { break }
                    guard sourceSeekGeneration.withLock({ $0 }) == self.seekGeneration else { continue }
                    #if os(macOS)
                    if let liveQueue, let queueEpoch, liveQueue.currentEpoch() != queueEpoch { continue }
                    #endif
                    if effectiveSRLevel == 2 && fiLevel == 2 && effectiveQualitySR == 0 &&
                        !self.useSequentialSRFIFallback && !combinedProcessFallbackAttempted {
                        combinedProcessFallbackAttempted = true
                        self.useSequentialSRFIFallback = true
                        self.srInitializationError = "Combined 2x SR + 2x FI failed during processing (\(error.localizedDescription)); using sequential SR + FI."
                        print("⚠️ Combined SR/FI processing failed: \(error.localizedDescription). Restarting with sequential SR + FI.")
                        self.startPlaybackLoop()
                        break
                    }
                    print("⚠️ Pipeline processing error: \(error) — preserving source frame; fi=\(fiLevel) sr=\(effectiveSRLevel) qsr=\(effectiveQualitySR) size=\(pipelineWidth)x\(pipelineHeight)")
                    #if os(macOS)
                    if usesLiveDedicatedPresentation {
                        guard await admitStreamedFrame(vtFrame) else {
                            if sourceSeekGeneration.withLock({ $0 }) != self.seekGeneration { continue }
                            break
                        }
                        self.recordProducerTiming(decodeWaitMilliseconds: decodeWaitMilliseconds)
                        continue
                    }
                    #endif
                    let fallbackByteCount = CVPixelBufferGetDataSize(vtFrame.buffer)
                    guard fallbackByteCount <= self.frameCacheMemoryBudget else {
                        self.srInitializationError = "An enhanced frame exceeds the selected frame cache limit."
                        break
                    }
                    let cacheAdmissionStart = DispatchTime.now()
                    guard await waitForCacheCapacity(fallbackByteCount) else {
                        if sourceSeekGeneration.withLock({ $0 }) != self.seekGeneration { continue }
                        break
                    }
                    guard sourceSeekGeneration.withLock({ $0 }) == self.seekGeneration else { continue }
                    let cacheAdmissionMilliseconds = Double(
                        DispatchTime.now().uptimeNanoseconds - cacheAdmissionStart.uptimeNanoseconds
                    ) / 1_000_000.0
                    let cacheInsertionStart = DispatchTime.now()
                    guard !Task.isCancelled, gen == self.playbackGeneration else { break }
                    let inserted = self.lockCache {
                        guard gen == self.playbackGeneration else { return false }
                        return self.insertProcessedFrameIntoCache(vtFrame)
                    }
                    let cacheInsertionMilliseconds = Double(
                        DispatchTime.now().uptimeNanoseconds - cacheInsertionStart.uptimeNanoseconds
                    ) / 1_000_000.0
                    self.recordProducerTiming(
                        decodeWaitMilliseconds: decodeWaitMilliseconds,
                        cacheAdmissionMilliseconds: cacheAdmissionMilliseconds,
                        cacheInsertionMilliseconds: cacheInsertionMilliseconds
                    )
                    if inserted {
                        self.producedFramesCount += 1
                    }
                    resumeAfterFramePrerollIfReady()
                }
            }

            resumeAfterFramePrerollIfReady(force: true)

            await coordinator.endSession()
            if self.playbackGeneration == gen {
                self.activeCoordinator = nil
                self.producerTask = nil
            }
        }

        guard pipelineSnapshot.matches(
            activeGeneration: playbackGeneration,
            activeVideoURL: videoURL,
            activePlayer: player
        ) else { return }
        #if os(macOS)
        if !isBuffering {
            startDisplayLinkIfNeeded()
        }
        #else
        startDisplayLinkIfNeeded()
        #endif

        audioSyncTask?.cancel()
        audioSyncTask = Task {
            let myGen = gen
            while !Task.isCancelled {
                guard myGen == self.playbackGeneration else { break }
                try? await Task.sleep(nanoseconds: 200_000_000)
                guard !self.isPaused, let audioTime = self.enhancedAudioPlayer?.currentTime else { continue }
                guard !self.isBuffering else { continue }
                let currentSecs = CMTimeGetSeconds(audioTime)
                let lastSecs = CMTimeGetSeconds(self.lastRenderedPTS)
                let latency = currentSecs - lastSecs
                // Keep the audio clock independent from the processed-frame
                // queue. Pausing AVPlayer here can deadlock playback when a
                // restart or a slow FI/SR frame leaves fewer than two frames
                // buffered; the display consumer already performs PTS-aware
                // pacing and late-frame dropping.
                self.isBuffering = false

                // Record desync for diagnostics without interrupting audio.
                if latency.isFinite && abs(latency) > self.audioSyncLatencyThreshold {
                    self.audioSyncLatency = latency
                } else {
                    self.audioSyncLatency = 0
                }

            }
        }
    }

}
