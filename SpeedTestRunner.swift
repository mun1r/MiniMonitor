import Darwin
import Foundation

/// One `networkQuality -c` child process and its pipe lifecycle.
///
/// Stdout and stderr are drained concurrently from launch (never after
/// waiting for exit), each retaining only a bounded prefix while excess
/// output is discarded, so a noisy child can neither deadlock on a full
/// pipe nor grow memory without bound. Completion is delivered once, on
/// the main queue, after the process has exited and both pipes reached
/// EOF (or a short post-exit drain deadline passes, in case a descendant
/// keeps a pipe open). Stop requests terminate the child and escalate to
/// SIGKILL after a grace period; the first stop reason wins.
final class NetworkQualityRun {
    enum StopReason {
        case user
        case timeout
        case closed
    }

    struct Outcome {
        let stopReason: StopReason?
        let terminationStatus: Int32
        let terminatedBySignal: Bool
        let stdout: Data
        let stdoutTruncated: Bool
        let stderr: Data
        let stderrTruncated: Bool
    }

    private struct State {
        var stopReason: StopReason?
        var processExited = false
        var terminationStatus: Int32 = 0
        var terminatedBySignal = false
        var stdout = Data()
        var stdoutTruncated = false
        var stdoutEOF = false
        var stderr = Data()
        var stderrTruncated = false
        var stderrEOF = false
        var outcome: Outcome?
        var finishHandlers: [(Outcome) -> Void] = []
        var stopHandlers: [(StopReason) -> Void] = []
    }

    // The JSON summary is normally a few tens of KB (latency arrays
    // included); 1 MB is generous headroom, not an expected size.
    private static let stdoutCap = 1_048_576
    private static let stderrCap = 65_536
    private static let killGraceSeconds: TimeInterval = 5
    private static let drainDeadlineSeconds: TimeInterval = 2

    private let process: Process
    private let stdoutPipe: Pipe
    private let stderrPipe: Pipe
    private let startedAt = Date()
    // NSLock rather than OSAllocatedUnfairLock: the state holds handler
    // closures, which are not Sendable.
    private let stateLock = NSLock()
    private var state = State()

    private func withState<T>(_ body: (inout State) -> T) -> T {
        stateLock.lock()
        defer { stateLock.unlock() }
        return body(&state)
    }

    init(process: Process, stdoutPipe: Pipe, stderrPipe: Pipe) {
        self.process = process
        self.stdoutPipe = stdoutPipe
        self.stderrPipe = stderrPipe
    }

    var currentStopReason: StopReason? {
        withState { $0.stopReason }
    }

    /// Age since creation, so an adopted run inherits the original
    /// timeout deadline instead of restarting the 120 s clock.
    var ageSeconds: TimeInterval {
        Date().timeIntervalSince(startedAt)
    }

    func addFinishHandler(_ handler: @escaping (Outcome) -> Void) {
        let outcome = withState { state -> Outcome? in
            if let outcome = state.outcome { return outcome }
            state.finishHandlers.append(handler)
            return nil
        }
        if let outcome {
            DispatchQueue.main.async { handler(outcome) }
        }
    }

    func addStopHandler(_ handler: @escaping (StopReason) -> Void) {
        let reason = withState { state -> StopReason? in
            if let reason = state.stopReason { return reason }
            state.stopHandlers.append(handler)
            return nil
        }
        if let reason {
            DispatchQueue.main.async { handler(reason) }
        }
    }

    func launch() throws {
        stdoutPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            self?.readAvailable(from: handle, isStdout: true)
        }
        stderrPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            self?.readAvailable(from: handle, isStdout: false)
        }
        process.terminationHandler = { [weak self] proc in
            self?.processDidExit(status: proc.terminationStatus,
                                 bySignal: proc.terminationReason == .uncaughtSignal)
        }
        do {
            try process.run()
        } catch {
            clearHandlers()
            throw error
        }
    }

    /// First stop request wins. A process that already exited naturally
    /// keeps its own outcome even if its pipes are still draining.
    func requestStop(_ reason: StopReason) {
        let handlers = withState { state -> [(StopReason) -> Void]? in
            guard state.stopReason == nil, !state.processExited,
                  state.outcome == nil else { return nil }
            state.stopReason = reason
            return state.stopHandlers
        }
        guard let handlers else { return }
        if process.isRunning {
            process.terminate()
        }
        DispatchQueue.global(qos: .utility).asyncAfter(
            deadline: .now() + Self.killGraceSeconds) { [weak self] in
            self?.forceKill()
        }
        if !handlers.isEmpty {
            DispatchQueue.main.async {
                handlers.forEach { $0(reason) }
            }
        }
    }

    func forceKill() {
        if process.isRunning {
            kill(process.processIdentifier, SIGKILL)
        }
    }

    private func readAvailable(from handle: FileHandle, isStdout: Bool) {
        let data = handle.availableData
        if data.isEmpty {
            handle.readabilityHandler = nil
            withState { state in
                if isStdout { state.stdoutEOF = true } else { state.stderrEOF = true }
            }
            maybeFinish()
            return
        }
        withState { state in
            if isStdout {
                if state.stdout.count >= Self.stdoutCap {
                    state.stdoutTruncated = true
                } else {
                    let kept = data.prefix(Self.stdoutCap - state.stdout.count)
                    state.stdout.append(kept)
                    if kept.count < data.count { state.stdoutTruncated = true }
                }
            } else {
                if state.stderr.count >= Self.stderrCap {
                    state.stderrTruncated = true
                } else {
                    let kept = data.prefix(Self.stderrCap - state.stderr.count)
                    state.stderr.append(kept)
                    if kept.count < data.count { state.stderrTruncated = true }
                }
            }
        }
    }

    private func processDidExit(status: Int32, bySignal: Bool) {
        withState { state in
            state.processExited = true
            state.terminationStatus = status
            state.terminatedBySignal = bySignal
        }
        // EOF normally follows immediately; the deadline only guards a
        // descendant inheriting (and holding open) a pipe.
        DispatchQueue.global(qos: .utility).asyncAfter(
            deadline: .now() + Self.drainDeadlineSeconds) { [weak self] in
            self?.maybeFinish(force: true)
        }
        maybeFinish()
    }

    private func maybeFinish(force: Bool = false) {
        let delivery = withState { state -> (Outcome, [(Outcome) -> Void])? in
            guard state.outcome == nil, state.processExited,
                  force || (state.stdoutEOF && state.stderrEOF) else { return nil }
            let outcome = Outcome(stopReason: state.stopReason,
                                  terminationStatus: state.terminationStatus,
                                  terminatedBySignal: state.terminatedBySignal,
                                  stdout: state.stdout,
                                  stdoutTruncated: state.stdoutTruncated,
                                  stderr: state.stderr,
                                  stderrTruncated: state.stderrTruncated)
            state.outcome = outcome
            let handlers = state.finishHandlers
            state.finishHandlers = []
            state.stopHandlers = []
            return (outcome, handlers)
        }
        guard let (outcome, handlers) = delivery else { return }
        clearHandlers()
        DispatchQueue.main.async {
            handlers.forEach { $0(outcome) }
        }
    }

    private func clearHandlers() {
        stdoutPipe.fileHandleForReading.readabilityHandler = nil
        stderrPipe.fileHandleForReading.readabilityHandler = nil
        process.terminationHandler = nil
    }
}
