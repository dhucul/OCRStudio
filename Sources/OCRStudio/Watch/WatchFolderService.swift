import Foundation

/// Reports new or changed file versions after identity, size and timestamps
/// remain stable across two polls. Processing validates the version again before
/// acknowledgment; the app handler also processes an immutable source copy. All mutable state is actor-isolated. The handler
/// acknowledges success so failed work is retried rather than silently discarded;
/// retries use exponential backoff, so a file that never succeeds stays eligible
/// without re-running the pipeline on every poll.
actor WatchFolderService {

    typealias FileHandler = @MainActor @Sendable (URL) async -> Bool

    typealias InventoryHandler = @Sendable (Set<URL>) async -> Void
    private var onInventory: InventoryHandler?
    private var previousInventory: Set<URL>?
    private var onFile: FileHandler?
    private var pollTask: Task<Void, Never>?
    private var folder: URL?
    private var generation = UUID()
    private var lastSeen: [URL: FileVersion] = [:]
    private var processed: [URL: FileVersion] = [:]
    /// Per-file retry schedule. Failed work stays eligible forever — a transient
    /// problem (locked file, full disk, output folder temporarily unmounted) must
    /// eventually clear — but the interval doubles after each failure so a file
    /// that can *never* succeed costs a couple of attempts an hour instead of one
    /// full OCR pass on every poll.
    private var retries: [URL: RetryState] = [:]
    private var pollInterval: TimeInterval = 2.0

    private let clock = ContinuousClock()

    /// Ceiling on the backoff interval. Monotonic, so a wall-clock jump (NTP,
    /// waking from sleep) can't strand a file for hours.
    private static let maxRetryDelay: Duration = .seconds(30 * 60)

    private struct RetryState {
        var attempts: Int
        var readyAt: ContinuousClock.Instant
    }

    private static let skippedExtensions: Set<String> = [
        "tmp", "part", "crdownload", "download", "ds_store"
    ]

    func setHandler(onInventory: InventoryHandler? = nil, _ handler: FileHandler?) {
        self.onInventory = onInventory
        onFile = handler
    }

    func start(folder: URL, pollInterval: TimeInterval = 2.0) throws {
        guard pollInterval.isFinite, pollInterval >= 1e-9, pollInterval <= 3_600 else {
            throw CocoaError(.validationMissingMandatoryProperty, userInfo: [
                NSLocalizedDescriptionKey: "The watch interval must be at least one nanosecond and at most one hour."
            ])
        }
        let values = try folder.resourceValues(forKeys: [.isDirectoryKey, .isReadableKey])
        guard values.isDirectory == true, values.isReadable != false else {
            throw CocoaError(.fileReadNoPermission, userInfo: [
                NSFilePathErrorKey: folder.path
            ])
        }

        stop()
        self.folder = folder
        self.pollInterval = pollInterval
        lastSeen.removeAll()
        processed.removeAll()
        retries.removeAll()
        try seedExisting(folder)

        let currentGeneration = generation
        pollTask = Task { [weak self] in
            let interval = UInt64((pollInterval * 1_000_000_000).rounded())
            while !Task.isCancelled {
                do {
                    try await Task.sleep(nanoseconds: interval)
                } catch {
                    break
                }
                guard !Task.isCancelled else { break }
                guard let self else { break }
                await self.poll(expectedGeneration: currentGeneration)
            }
        }
    }

    deinit { pollTask?.cancel() }

    func stop() {
        previousInventory = nil
        generation = UUID()
        pollTask?.cancel()
        pollTask = nil
        folder = nil
        lastSeen.removeAll()
        processed.removeAll()
        retries.removeAll()
    }

    /// Delay before the *n*-th retry: doubles each time, capped.
    private func retryDelay(afterAttempts attempts: Int) -> Duration {
        let base = max(pollInterval, 0.05) * 2
        // Clamp the exponent before it can overflow the multiplication.
        let factor = pow(2.0, Double(min(attempts - 1, 24)))
        let seconds = min(base * factor, Double(Self.maxRetryDelay.components.seconds))
        return .seconds(seconds)
    }

    private func seedExisting(_ folder: URL) throws {
        for url in try contents(of: folder) {
            if let stamp = stamp(for: url) {
                lastSeen[url] = stamp
                processed[url] = stamp // ignore this pre-existing version
            }
        }
    }

    private func poll(expectedGeneration: UUID) async {
        guard generation == expectedGeneration, let folder else { return }

        let current: [URL]
        do {
            current = try contents(of: folder)
        } catch {
            return // a transient folder error is retried on the next poll
        }
        let currentSet = Set(current)
        if previousInventory != currentSet {
            previousInventory = currentSet
            await onInventory?(currentSet)
            guard generation == expectedGeneration, !Task.isCancelled else { return }
        }

        // Drop bookkeeping for files that disappeared. If the same path is created
        // again later, it is a new arrival and must be processed again.
        lastSeen = lastSeen.filter { currentSet.contains($0.key) }
        processed = processed.filter { currentSet.contains($0.key) }
        retries = retries.filter { currentSet.contains($0.key) }

        for url in current {
            guard generation == expectedGeneration, !Task.isCancelled else { return }
            guard let currentStamp = stamp(for: url) else { continue }
            guard processed[url] != currentStamp else { continue }
            processed[url] = nil

            guard let previous = lastSeen[url], previous == currentStamp else {
                lastSeen[url] = currentStamp
                // The bytes changed, so this is effectively a fresh arrival —
                // don't make an edited file serve out the old file's backoff.
                retries[url] = nil
                continue
            }

            // Stable across two polls, but a previous failure may still be
            // serving its backoff interval.
            if let retry = retries[url], clock.now < retry.readyAt { continue }

            // Await downstream completion before acknowledging it; failures
            // remain eligible for retry.
            guard let handler = onFile else { continue }
            let succeeded = await handler(url)
            guard generation == expectedGeneration, !Task.isCancelled else { return }
            guard let finishedStamp = stamp(for: url), finishedStamp == currentStamp else {
                lastSeen[url] = stamp(for: url)
                retries[url] = nil
                continue
            }
            if succeeded {
                processed[url] = currentStamp
                retries[url] = nil
            } else {
                let attempts = (retries[url]?.attempts ?? 0) + 1
                retries[url] = RetryState(
                    attempts: attempts,
                    readyAt: clock.now.advanced(by: retryDelay(afterAttempts: attempts))
                )
            }
        }
    }

    private func contents(of folder: URL) throws -> [URL] {
        let keys: Set<URLResourceKey> = [
            .isRegularFileKey, .fileSizeKey, .contentModificationDateKey
        ]
        let urls = try FileManager.default.contentsOfDirectory(
            at: folder,
            includingPropertiesForKeys: Array(keys),
            options: [.skipsHiddenFiles]
        )
        return urls.filter { url in
            let ext = url.pathExtension.lowercased()
            guard !Self.skippedExtensions.contains(ext),
                  FileIngestor.supportedExtensions.contains(ext),
                  !(ext == "pdf" && JobManager.isGeneratedPDFName(url)),
                  let values = try? url.resourceValues(forKeys: keys),
                  values.isRegularFile == true
            else { return false }
            return true
        }
    }

    private func stamp(for url: URL) -> FileVersion? {
        try? FileVersion.read(url)
    }
}
