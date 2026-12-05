import AVFoundation
import CoreVideo
import Foundation
import Synchronization

nonisolated struct EnhancedPresentationQueueSnapshot: Sendable {
    let frameCount: Int
    let byteUsage: Int
    let byteCapacity: Int
    let frameCapacity: Int
    let capacityWaiterCount: Int
    let nextPresentationSeconds: Double?
    let enqueuedFrames: Int
    let cacheHitGroups: Int
    let intentionallySampledOutFrames: Int
    let dequeueAttempts: Int
    let starvationCount: Int
    let lateInterpolatedDrops: Int
}

nonisolated struct EnhancedPresentationFrameSelection: Sendable {
    let frame: VTFrame
    let droppedInterpolatedFrames: Int
}

nonisolated enum EnhancedPresentationEnqueueResult: Sendable, Equatable {
    case enqueued
    case capacityExceeded
    case rejected
}

nonisolated private struct EnhancedPresentationFrameQueueState: Sendable {
    var frames: [VTFrame] = []
    var startIndex = 0
    var queuedByteUsage = 0
    var generation: UInt64
    var epoch: UInt64 = 0
    var capacityWaiters: [UUID: EnhancedPresentationQueueCapacityWaiter] = [:]
    var enqueuedFrames = 0
    var cacheHitGroups = 0
    var intentionallySampledOutFrames = 0
    var dequeueAttempts = 0
    var starvationCount = 0
    var lateInterpolatedDrops = 0
    var didNotifyPreroll = false
}

nonisolated private struct EnhancedPresentationQueueCapacityWaiter: @unchecked Sendable {
    let generation: UInt64
    let epoch: UInt64
    let requiredBytes: Int
    let requiredFrameCount: Int
    let continuation: CheckedContinuation<Bool, any Error>
}

nonisolated enum EnhancedPresentationQueueWaitError: Error {
    case frameCannotFit
}

nonisolated final class EnhancedPresentationFrameQueue: @unchecked Sendable {
    private let capacityBytes: Int
    private let capacityFrames: Int
    private let state: Mutex<EnhancedPresentationFrameQueueState>

    init(capacityBytes: Int, capacityFrames: Int, generation: UInt64) {
        self.capacityBytes = capacityBytes
        self.capacityFrames = capacityFrames
        self.state = Mutex(EnhancedPresentationFrameQueueState(generation: generation))
    }

    func reset(generation: UInt64) {
        let invalidatedWaiters = state.withLock { state in
            state.frames.removeAll(keepingCapacity: true)
            state.startIndex = 0
            state.queuedByteUsage = 0
            state.generation = generation
            state.epoch &+= 1
            let waiters = Array(state.capacityWaiters.values)
            state.capacityWaiters.removeAll(keepingCapacity: true)
            state.enqueuedFrames = 0
            state.cacheHitGroups = 0
            state.intentionallySampledOutFrames = 0
            state.dequeueAttempts = 0
            state.starvationCount = 0
            state.lateInterpolatedDrops = 0
            state.didNotifyPreroll = false
            return waiters
        }
        for waiter in invalidatedWaiters {
            waiter.continuation.resume(returning: false)
        }
    }

    func claimPrerollNotification(generation: UInt64, minimumFrameCount: Int) -> Bool {
        state.withLock { state in
            guard state.generation == generation,
                  !state.didNotifyPreroll,
                  state.frames.count - state.startIndex >= max(1, minimumFrameCount) else {
                return false
            }
            state.didNotifyPreroll = true
            return true
        }
    }

    func enqueue(contentsOf frames: [VTFrame], generation: UInt64, epoch: UInt64? = nil) -> Bool {
        enqueueResult(contentsOf: frames, generation: generation, epoch: epoch) == .enqueued
    }

    func currentEpoch() -> UInt64 {
        state.withLock { $0.epoch }
    }

    func waitForCapacity(
        for frame: VTFrame,
        generation: UInt64,
        epoch: UInt64
    ) async throws -> Bool {
        return try await waitForCapacity(
            requiredBytes: CVPixelBufferGetDataSize(frame.buffer),
            requiredFrameCount: 1,
            generation: generation,
            epoch: epoch
        )
    }

    func waitForCapacity(
        for frames: [VTFrame],
        generation: UInt64,
        epoch: UInt64
    ) async throws -> Bool {
        guard !frames.isEmpty else { return true }
        return try await waitForCapacity(
            requiredBytes: totalByteCount(for: frames),
            requiredFrameCount: frames.count,
            generation: generation,
            epoch: epoch
        )
    }

    private func waitForCapacity(
        requiredBytes: Int,
        requiredFrameCount: Int,
        generation: UInt64,
        epoch: UInt64
    ) async throws -> Bool {
        guard capacityFrames > 0,
              requiredFrameCount > 0,
              requiredFrameCount <= capacityFrames,
              requiredBytes <= capacityBytes else {
            throw EnhancedPresentationQueueWaitError.frameCannotFit
        }
        try Task.checkCancellation()

        let waiterID = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Bool, any Error>) in
                let immediateResult = state.withLock { state -> Result<Bool, any Error>? in
                    if Task.isCancelled {
                        return .failure(CancellationError())
                    }
                    guard state.generation == generation, state.epoch == epoch else {
                        return .success(false)
                    }
                    if hasCapacity(
                        requiredBytes: requiredBytes,
                        requiredFrameCount: requiredFrameCount,
                        in: state
                    ) {
                        return .success(true)
                    }
                    state.capacityWaiters[waiterID] = EnhancedPresentationQueueCapacityWaiter(
                        generation: generation,
                        epoch: epoch,
                        requiredBytes: requiredBytes,
                        requiredFrameCount: requiredFrameCount,
                        continuation: continuation
                    )
                    return nil
                }
                if let immediateResult {
                    continuation.resume(with: immediateResult)
                }
            }
        } onCancel: {
            let waiter = self.state.withLock { $0.capacityWaiters.removeValue(forKey: waiterID) }
            waiter?.continuation.resume(throwing: CancellationError())
        }
    }

    func pendingCapacityWaiterCountForTesting() -> Int {
        state.withLock { $0.capacityWaiters.count }
    }

    func enqueue(_ frame: VTFrame, generation: UInt64, epoch: UInt64? = nil) -> EnhancedPresentationEnqueueResult {
        state.withLock { state in
            guard state.generation == generation,
                  epoch == nil || state.epoch == epoch else { return .rejected }
            let byteCount = CVPixelBufferGetDataSize(frame.buffer)
            guard byteCount <= capacityBytes else { return .rejected }
            guard state.queuedByteUsage <= capacityBytes - byteCount,
                  state.frames.count - state.startIndex < capacityFrames else {
                return .capacityExceeded
            }
            if let previous = state.frames.last,
               CMTimeCompare(previous.presentationTimeStamp, frame.presentationTimeStamp) >= 0 {
                return .rejected
            }
            state.frames.append(frame)
            state.queuedByteUsage += byteCount
            state.enqueuedFrames += 1
            return .enqueued
        }
    }

    func enqueueResult(
        contentsOf frames: [VTFrame],
        generation: UInt64,
        epoch: UInt64? = nil
    ) -> EnhancedPresentationEnqueueResult {
        state.withLock { state in
            guard state.generation == generation,
                  epoch == nil || state.epoch == epoch,
                  !frames.isEmpty else { return .rejected }
            let byteCount = totalByteCount(for: frames)
            guard byteCount <= capacityBytes,
                  frames.count <= capacityFrames else { return .rejected }
            guard
                  state.queuedByteUsage <= capacityBytes - byteCount,
                  state.frames.count - state.startIndex <= capacityFrames - frames.count else {
                return .capacityExceeded
            }
            var previousPTS = state.frames.last?.presentationTimeStamp
            for frame in frames {
                if let previousPTS,
                   CMTimeCompare(previousPTS, frame.presentationTimeStamp) >= 0 {
                    return .rejected
                }
                previousPTS = frame.presentationTimeStamp
            }
            state.frames.append(contentsOf: frames)
            state.queuedByteUsage += byteCount
            state.enqueuedFrames += frames.count
            return .enqueued
        }
    }

    func recordCacheHitGroup(generation: UInt64, sampledOutFrames: Int = 0) {
        recordCacheHitGroups(1, generation: generation, sampledOutFrames: sampledOutFrames)
    }

    func recordCacheHitGroups(_ count: Int, generation: UInt64, sampledOutFrames: Int = 0) {
        state.withLock { state in
            guard state.generation == generation else { return }
            state.cacheHitGroups += max(0, count)
            state.intentionallySampledOutFrames += max(0, sampledOutFrames)
        }
    }

    func dequeueNewestDue(
        at presentationSeconds: Double,
        after lastRenderedPTS: CMTime,
        catchesUpInterpolation: Bool
    ) -> EnhancedPresentationFrameSelection? {
        let outcome = state.withLock { state -> (
            selection: EnhancedPresentationFrameSelection?,
            waiters: [(EnhancedPresentationQueueCapacityWaiter, Bool)]
        ) in
            state.dequeueAttempts += 1
            if state.startIndex >= state.frames.count {
                state.starvationCount += 1
            }
            var selected: VTFrame?
            var droppedInterpolatedFrames = 0
            var consumedAnyFrame = false

            func consumeNext() {
                let frame = state.frames[state.startIndex]
                state.queuedByteUsage = max(
                    0,
                    state.queuedByteUsage - CVPixelBufferGetDataSize(frame.buffer)
                )
                state.startIndex += 1
                consumedAnyFrame = true
            }

            while state.startIndex < state.frames.count {
                let candidate = state.frames[state.startIndex]
                if CMTimeCompare(candidate.presentationTimeStamp, lastRenderedPTS) <= 0 {
                    if candidate.isInterpolated {
                        droppedInterpolatedFrames += 1
                    }
                    consumeNext()
                    continue
                }
                let candidateSeconds = CMTimeGetSeconds(candidate.presentationTimeStamp)
                guard candidateSeconds <= presentationSeconds + 0.005 else { break }

                selected = candidate
                consumeNext()
                if !catchesUpInterpolation {
                    break
                }
                if candidate.isInterpolated {
                    droppedInterpolatedFrames += 1
                }
            }

            guard let selected else {
                compactConsumedFrames(&state)
                let waiters = consumedAnyFrame ? takeReadyCapacityWaiters(in: &state) : []
                return (nil, waiters)
            }
            if selected.isInterpolated, droppedInterpolatedFrames > 0 {
                droppedInterpolatedFrames -= 1
            }
            state.lateInterpolatedDrops += droppedInterpolatedFrames
            compactConsumedFrames(&state)
            let selection = EnhancedPresentationFrameSelection(
                frame: selected,
                droppedInterpolatedFrames: droppedInterpolatedFrames
            )
            let waiters = consumedAnyFrame ? takeReadyCapacityWaiters(in: &state) : []
            return (selection, waiters)
        }
        for (waiter, hasCapacity) in outcome.waiters {
            waiter.continuation.resume(returning: hasCapacity)
        }
        return outcome.selection
    }

    func snapshot(consumeActivity: Bool = false) -> EnhancedPresentationQueueSnapshot {
        state.withLock { state in
            let snapshot = EnhancedPresentationQueueSnapshot(
                frameCount: state.frames.count - state.startIndex,
                byteUsage: state.queuedByteUsage,
                byteCapacity: capacityBytes,
                frameCapacity: capacityFrames,
                capacityWaiterCount: state.capacityWaiters.count,
                nextPresentationSeconds: state.startIndex < state.frames.count
                    ? CMTimeGetSeconds(state.frames[state.startIndex].presentationTimeStamp)
                    : nil,
                enqueuedFrames: state.enqueuedFrames,
                cacheHitGroups: state.cacheHitGroups,
                intentionallySampledOutFrames: state.intentionallySampledOutFrames,
                dequeueAttempts: state.dequeueAttempts,
                starvationCount: state.starvationCount,
                lateInterpolatedDrops: state.lateInterpolatedDrops
            )
            if consumeActivity {
                state.enqueuedFrames = 0
                state.cacheHitGroups = 0
                state.intentionallySampledOutFrames = 0
                state.dequeueAttempts = 0
                state.starvationCount = 0
                state.lateInterpolatedDrops = 0
            }
            return snapshot
        }
    }

    private func compactConsumedFrames(_ state: inout EnhancedPresentationFrameQueueState) {
        guard state.startIndex > 0,
              state.startIndex >= 64 || state.startIndex * 2 >= state.frames.count else {
            return
        }
        state.frames.removeFirst(state.startIndex)
        state.startIndex = 0
    }

    private func hasCapacity(
        requiredBytes: Int,
        requiredFrameCount: Int,
        in state: EnhancedPresentationFrameQueueState
    ) -> Bool {
        guard requiredBytes <= capacityBytes,
              requiredFrameCount > 0,
              requiredFrameCount <= capacityFrames else { return false }
        return state.queuedByteUsage <= capacityBytes - requiredBytes &&
            state.frames.count - state.startIndex <= capacityFrames - requiredFrameCount
    }

    private func totalByteCount(for frames: [VTFrame]) -> Int {
        frames.reduce(into: 0) { total, frame in
            let (sum, overflow) = total.addingReportingOverflow(CVPixelBufferGetDataSize(frame.buffer))
            total = overflow ? Int.max : sum
        }
    }

    private func takeReadyCapacityWaiters(
        in state: inout EnhancedPresentationFrameQueueState
    ) -> [(EnhancedPresentationQueueCapacityWaiter, Bool)] {
        let readyIDs = state.capacityWaiters.compactMap { id, waiter in
            let isStale = waiter.generation != state.generation || waiter.epoch != state.epoch
            return isStale || hasCapacity(
                requiredBytes: waiter.requiredBytes,
                requiredFrameCount: waiter.requiredFrameCount,
                in: state
            ) ? id : nil
        }
        return readyIDs.compactMap { id in
            guard let waiter = state.capacityWaiters.removeValue(forKey: id) else { return nil }
            let isCurrent = waiter.generation == state.generation && waiter.epoch == state.epoch
            return (waiter, isCurrent)
        }
    }
}

nonisolated final class EnhancedPresentationReaderControl: @unchecked Sendable {
    nonisolated struct Request: Sendable {
        var generation: UInt64
        var revision: UInt64
        var presentationTime: CMTime
        var queueEpoch: UInt64
    }

    nonisolated private struct Waiter: @unchecked Sendable {
        let continuation: CheckedContinuation<Request, any Error>
    }

    nonisolated private struct State: @unchecked Sendable {
        var request: Request
        var waiters: [UUID: Waiter] = [:]
    }

    private let queue: EnhancedPresentationFrameQueue
    private let state: Mutex<State>

    init(startTime: CMTime, generation: UInt64, queue: EnhancedPresentationFrameQueue) {
        self.queue = queue
        self.state = Mutex(State(request: Request(
            generation: generation,
            revision: 0,
            presentationTime: Self.normalizedPresentationTime(startTime),
            queueEpoch: queue.currentEpoch()
        )))
    }

    func requestSeek(to time: CMTime) {
        let presentationTime = Self.normalizedPresentationTime(time)
        let (request, waiters) = state.withLock { state -> (Request, [Waiter]) in
            var request = state.request
            request.generation &+= 1
            request.revision &+= 1
            request.presentationTime = presentationTime
            queue.reset(generation: request.generation)
            request.queueEpoch = queue.currentEpoch()
            state.request = request
            let waiters = Array(state.waiters.values)
            state.waiters.removeAll()
            return (request, waiters)
        }
        for waiter in waiters {
            waiter.continuation.resume(returning: request)
        }
    }

    func request() -> Request {
        state.withLock { $0.request }
    }

    func waitForChange(afterRevision revision: UInt64) async throws -> Request {
        try Task.checkCancellation()
        let waiterID = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Request, any Error>) in
                let immediateResult = state.withLock { state -> Result<Request, any Error>? in
                    if Task.isCancelled {
                        return .failure(CancellationError())
                    }
                    guard state.request.revision == revision else {
                        return .success(state.request)
                    }
                    state.waiters[waiterID] = Waiter(continuation: continuation)
                    return nil
                }
                if let immediateResult {
                    continuation.resume(with: immediateResult)
                }
            }
        } onCancel: {
            let waiter = self.state.withLock { $0.waiters.removeValue(forKey: waiterID) }
            waiter?.continuation.resume(throwing: CancellationError())
        }
    }

    func pendingWaiterCountForTesting() -> Int {
        state.withLock { $0.waiters.count }
    }

    private static func normalizedPresentationTime(_ time: CMTime) -> CMTime {
        let seconds = CMTimeGetSeconds(time)
        guard time.isValid, seconds.isFinite, CMTimeCompare(time, .zero) >= 0 else {
            return .zero
        }
        return time
    }
}
