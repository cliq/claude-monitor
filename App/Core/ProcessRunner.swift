import Foundation

/// Runs a short-lived helper process (e.g. `/usr/bin/security`) to completion
/// with both pipes drained concurrently and one hard deadline covering the
/// child's exit and its output.
///
/// Both matter for the usage poller, which runs accounts one after another
/// and never starts a new cycle while one is in flight: a child that blocks
/// forever wedges usage refreshes for every provider until the app restarts.
/// Waiting for exit before reading deadlocks as soon as the child writes more
/// than the pipe buffer (16 KB on macOS) — the child sits in `write()`, we sit
/// in `waitUntilExit()`. The deadline covers everything else (a keychain
/// prompt nobody answers, a stuck `securityd`, a child that closes its pipes
/// but never exits, a descendant that keeps a pipe open).
///
/// Nothing here blocks in `read()` or `waitUntilExit()`: output arrives through
/// `readabilityHandler` and exit through `terminationHandler`, so on timeout
/// the handlers are detached and the read ends closed — no thread is left
/// parked on a pipe some surviving descendant still holds.
enum ProcessRunner {
    struct Output {
        var status: Int32
        var stdout: Data
        var stderr: Data
    }

    struct TimedOut: LocalizedError {
        var command: String
        var timeout: TimeInterval
        var errorDescription: String? {
            "\(command) timed out after \(String(format: "%g", timeout))s"
        }
    }

    static func run(_ executable: String, _ arguments: [String],
                    timeout: TimeInterval) throws -> Output {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        let stdout = Collector()
        let stderr = Collector()
        let done = DispatchGroup()
        let exited = DispatchSemaphore(value: 0)
        done.enter()
        process.terminationHandler = { _ in
            exited.signal()
            done.leave()
        }
        stdout.attach(to: stdoutPipe.fileHandleForReading, group: done)
        stderr.attach(to: stderrPipe.fileHandleForReading, group: done)

        do {
            try process.run()
        } catch {
            stdout.detach()
            stderr.detach()
            done.leave() // the termination handler never fires for a launch failure
            throw error
        }
        // `Process` closes our copies of the write ends after launch, so the
        // reads see EOF once the child (and any descendant) lets go.

        guard done.wait(timeout: .now() + timeout) == .timedOut else {
            return Output(status: process.terminationStatus, stdout: stdout.data, stderr: stderr.data)
        }

        stdout.detach()
        stderr.detach()
        if process.isRunning {
            process.terminate()
            // Escalate only if SIGTERM didn't take; the termination handler
            // fires after Foundation reaps the child, so until it does the
            // pid can't have been recycled.
            if exited.wait(timeout: .now() + 1) == .timedOut {
                kill(process.processIdentifier, SIGKILL)
            }
        }
        throw TimedOut(command: (executable as NSString).lastPathComponent
                                + (arguments.first.map { " \($0)" } ?? ""),
                       timeout: timeout)
    }

    /// Accumulates one pipe's output from `readabilityHandler` callbacks and
    /// leaves the group once, at EOF or on `detach()`.
    private final class Collector: @unchecked Sendable {
        private let lock = NSLock()
        private var buffer = Data()
        private var handle: FileHandle?
        private var group: DispatchGroup?

        var data: Data {
            lock.lock(); defer { lock.unlock() }
            return buffer
        }

        func attach(to handle: FileHandle, group: DispatchGroup) {
            self.handle = handle
            self.group = group
            group.enter()
            handle.readabilityHandler = { [weak self] h in
                let chunk = h.availableData
                guard let self else { return }
                if chunk.isEmpty {
                    self.finish()
                } else {
                    self.lock.lock(); self.buffer.append(chunk); self.lock.unlock()
                }
            }
        }

        /// Stops reading and closes the read end (timeout/launch-failure
        /// path). Still leaves the group: libdispatch traps when a group is
        /// deallocated with an unbalanced `enter()`.
        func detach() {
            finish()
        }

        /// Idempotent: only the first call (EOF or detach) closes the handle
        /// and leaves the group.
        private func finish() {
            lock.lock()
            let h = handle
            let g = group
            handle = nil
            group = nil
            lock.unlock()
            guard let h else { return }
            h.readabilityHandler = nil
            try? h.close()
            g?.leave()
        }
    }
}
