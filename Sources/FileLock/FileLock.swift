import Foundation

#if canImport(os)
import os
#endif

// MARK: - Cross-platform Logging

#if canImport(os)
private let logger = Logger(subsystem: "FileLock", category: "locking")

private func logInfo(_ message: String) {
    logger.info("\(message)")
}
#else
private func logInfo(_ message: String) {
    // Use fd 2 directly to avoid concurrency warning on `stderr` global variable
    let line = "[FileLock] \(message)\n"
    line.utf8.withContiguousStorageIfAvailable { buffer in
        _ = write(2, buffer.baseAddress, buffer.count)
    }
}
#endif

// MARK: - Cross-platform Weak Value Registry

#if canImport(ObjectiveC)
/// On Apple platforms, use NSMapTable for automatic weak reference cleanup.
/// Uses an actor for thread-safe access without manual locking.
private actor WeakContextRegistry {
    private let contexts = NSMapTable<NSString, FileLockContext>.strongToWeakObjects()

    /// Atomically gets an existing context or creates a new one.
    /// This eliminates the TOCTOU race condition that existed with separate get/set methods.
    func getOrCreate(_ path: String) -> FileLockContext {
        if let existing = contexts.object(forKey: path as NSString) {
            return existing
        }
        let context = FileLockContext(path: path)
        contexts.setObject(context, forKey: path as NSString)
        return context
    }

    func contains(_ path: String) -> Bool {
        contexts.object(forKey: path as NSString) != nil
    }
}
#else
/// On Linux, use a Dictionary with manual weak reference management.
/// Uses an actor for thread-safe access without manual locking.
private actor WeakContextRegistry {
    private final class WeakBox {
        weak var value: FileLockContext?
        init(_ value: FileLockContext) { self.value = value }
    }

    private var contexts: [String: WeakBox] = [:]

    /// Atomically gets an existing context or creates a new one.
    /// This eliminates the TOCTOU race condition that existed with separate get/set methods.
    func getOrCreate(_ path: String) -> FileLockContext {
        // Clean up stale entries when count exceeds threshold. The O(n) filter is
        // negligible (just checking weak ref pointers) compared to file I/O costs.
        if contexts.count > 100 {
            contexts = contexts.filter { $0.value.value != nil }
        }

        if let existing = contexts[path]?.value {
            return existing
        }
        let context = FileLockContext(path: path)
        contexts[path] = WeakBox(context)
        return context
    }

    func contains(_ path: String) -> Bool {
        contexts[path]?.value != nil
    }
}
#endif

private let contextRegistry = WeakContextRegistry()

// MARK: - FileLockContext

/// Manages per-path lock state including file descriptor and ownership tracking.
///
/// This design mirrors Python's `filelock` library which uses a `FileLockContext` dataclass
/// to track lock state. However, unlike Python's thread-local approach, we use Swift's
/// `@TaskLocal` to track ownership across async task hierarchies.
///
/// Uses an actor to ensure thread-safe access to mutable state without explicit locking.
/// All state mutations are automatically serialized by the actor.
///
/// Reference: https://github.com/tox-dev/filelock/blob/main/src/filelock/_api.py#L51-L75
private actor FileLockContext {
    /// Returns a shared context for the given path, creating one if it doesn't exist.
    /// The operation is atomic, eliminating the TOCTOU race condition.
    static func shared(for path: String) async -> FileLockContext {
        await contextRegistry.getOrCreate(path)
    }

    /// Returns true if a context exists for the given path.
    /// This is intended for testing purposes only.
    static func hasContext(for path: String) async -> Bool {
        await contextRegistry.contains(path)
    }

    let path: String

    /// The file descriptor for the lock file, or `nil` if not currently holding the lock.
    /// Using raw `Int32` instead of `FileHandle` for thread safety - `Int32` is `Sendable`
    /// and safe to pass across actor boundaries.
    ///
    /// Reference: Python's filelock uses `os.open()` returning an `int`, not a file object.
    /// https://github.com/tox-dev/filelock/blob/main/src/filelock/_unix.py#L47-L58
    private var _fileDescriptor: Int32?

    /// The unique identifier of the task that owns the lock.
    /// This enables reentrant locking only within the same task hierarchy.
    ///
    /// In Python, this is achieved via `threading.local` (ThreadLocalFileContext).
    /// In Swift async, we use `@TaskLocal` combined with this owner ID to track
    /// which task chain owns the lock.
    ///
    /// Reference: https://github.com/tox-dev/filelock/blob/main/src/filelock/_api.py#L77-L78
    private var _ownerID: UInt64?

    /// Lock counter for reentrant locking within the same owner.
    /// Incremented on each acquire, decremented on release.
    /// The underlying lock is only released when this counter reaches zero.
    ///
    /// Reference: https://github.com/tox-dev/filelock/blob/main/src/filelock/_api.py#L74
    private var _lockCounter: Int = 0

    init(path: String) {
        self.path = path
    }

    deinit {
        // Force release on deallocation to prevent leaked file descriptors.
        // This mirrors Python's __del__ behavior.
        // Reference: https://github.com/tox-dev/filelock/blob/main/src/filelock/_api.py#L239-L248
        if let fd = _fileDescriptor {
            flock(fd, LOCK_UN)
            close(fd)
        }
    }

    // MARK: - Atomic Operations

    /// Attempts a reentrant lock acquisition.
    ///
    /// If the current owner matches the provided ownerID, increments the lock counter
    /// and returns true. Otherwise returns false without modifying state.
    ///
    /// This is atomic: the ownership check and counter increment happen together.
    ///
    /// Reference: https://github.com/tox-dev/filelock/blob/main/src/filelock/_api.py#L330-L335
    func tryReentrantAcquire(ownerID: UInt64) -> Bool {
        if _ownerID == ownerID {
            _lockCounter += 1
            return true
        }
        return false
    }

    /// Records a successful lock acquisition.
    ///
    /// Sets the file descriptor, owner ID, and initializes the lock counter to 1.
    /// This should only be called after successfully acquiring the underlying flock.
    ///
    /// Reference: https://github.com/tox-dev/filelock/blob/main/src/filelock/_unix.py#L58
    func recordAcquisition(fd: Int32, owner: UInt64) {
        _fileDescriptor = fd
        _ownerID = owner
        _lockCounter = 1
    }

    /// Decrements the lock counter for reentrant release.
    ///
    /// Reference: https://github.com/tox-dev/filelock/blob/main/src/filelock/_api.py#L346
    func decrementCounter() {
        _lockCounter = max(0, _lockCounter - 1)
    }

    /// Attempts to release the lock.
    ///
    /// Decrements the lock counter and, if it reaches zero (or force is true),
    /// clears all state and returns the file descriptor for closing.
    ///
    /// This is atomic: the counter decrement, check, and state clear happen together,
    /// preventing TOCTOU race conditions.
    ///
    /// - Parameter force: If true, releases regardless of counter value.
    /// - Returns: The file descriptor to close, or nil if lock should be retained.
    ///
    /// Reference: https://github.com/tox-dev/filelock/blob/main/src/filelock/_api.py#L350-L367
    func releaseIfReady(force: Bool) -> Int32? {
        guard _fileDescriptor != nil else { return nil }

        _lockCounter -= 1

        if _lockCounter <= 0 || force {
            let fd = _fileDescriptor
            _fileDescriptor = nil
            _ownerID = nil
            _lockCounter = 0
            return fd
        }
        return nil
    }

    // MARK: - Read-only Accessors

    /// Returns true if the lock is currently held.
    var isLocked: Bool {
        _fileDescriptor != nil
    }

    /// Returns the current lock counter value.
    var lockCounter: Int {
        _lockCounter
    }
}

// MARK: - FileLock

/// A file-based lock for coordinating access to shared resources.
///
/// `FileLock` provides file locking using `flock(2)` to enable safe concurrent access
/// to shared resources from multiple processes. The implementation closely follows Python's
/// `filelock` library (tox-dev/filelock).
///
/// ## Design Decisions
///
/// ### Raw File Descriptors
/// Uses raw `Int32` file descriptors via `open(2)`/`close(2)` instead of `FileHandle`.
/// This matches Python's approach and ensures thread safety since `Int32` is `Sendable`.
///
/// Reference: https://github.com/tox-dev/filelock/blob/main/src/filelock/_unix.py#L39-L67
///
/// ### Reentrant Locking with Task-Local Ownership
/// Supports reentrant locking via a lock counter combined with task-local ownership tracking.
/// The same lock can be acquired multiple times within the same task hierarchy (nested calls),
/// and is only released when all acquisitions are released.
///
/// Unlike Python's `threading.local`, which provides per-thread context, we use Swift's
/// `@TaskLocal` to track ownership across async task hierarchies. This ensures that:
/// - Nested `withLock` calls within the same task chain are reentrant
/// - Independent tasks block until the lock is released
///
/// Reference: https://github.com/tox-dev/filelock/blob/main/src/filelock/_api.py#L74
/// Reference: https://github.com/swiftlang/swift-evolution/blob/main/proposals/0311-task-locals.md
///
/// ### Singleton Pattern with Weak References
/// Multiple `FileLock` instances pointing to the same path share state via `FileLockContext`.
/// Contexts are stored with weak references and automatically cleaned up when no longer used,
/// matching Python's `WeakValueDictionary` behavior.
///
/// Reference: https://github.com/tox-dev/filelock/blob/main/src/filelock/_api.py#L81-L139
/// Reference: https://github.com/tox-dev/filelock/blob/main/src/filelock/_api.py#L145
///
/// ### Lock File Retention
/// Lock files are intentionally not deleted after release to avoid race conditions.
///
/// Reference: https://github.com/tox-dev/filelock/issues/31
///
/// ## Usage
///
/// ```swift
/// let lock = FileLock(lockPath: metadataDir.appending(path: "file.lock"))
/// try await lock.withLock {
///     // Exclusive access to the resource
///     try data.write(to: targetPath)
/// }
/// ```
///
/// The lock is automatically released when the closure completes or throws.
public final class FileLock: Sendable {
    /// Task-local storage for the lock owner ID.
    /// When a task acquires a lock, it sets this value, and child tasks inherit it.
    /// This enables reentrant locking within the same task hierarchy.
    @TaskLocal private static var currentOwnerID: UInt64?

    /// Counter for generating unique owner IDs.
    /// Access is protected by `ownerIDLock`, so `nonisolated(unsafe)` is safe here.
    /// Overflow is not a concern: UInt64 can hold ~18.4 quintillion values, so even at
    /// 1 billion IDs per second, it would take ~584 years to overflow.
    private static let ownerIDLock = NSLock()
    nonisolated(unsafe) private static var _nextOwnerID: UInt64 = 0

    private static func generateOwnerID() -> UInt64 {
        ownerIDLock.lock()
        defer { ownerIDLock.unlock() }
        _nextOwnerID += 1
        return _nextOwnerID
    }

    /// The path to the lock file.
    public let lockPath: URL

    /// Maximum number of lock acquisition attempts, or `nil` for infinite retries.
    ///
    /// Reference: Python's `timeout=-1` means wait forever.
    /// https://github.com/tox-dev/filelock/blob/main/src/filelock/_api.py#L166-L167
    public let maxRetries: Int?

    /// Delay between retry attempts in seconds.
    public let retryDelay: TimeInterval

    /// File permissions for the lock file (default: 0o644).
    ///
    /// Reference: Python's filelock uses mode 0o644 by default.
    /// https://github.com/tox-dev/filelock/blob/main/src/filelock/_api.py#L152-L161
    public let mode: mode_t

    /// Whether the lock acquisition should block and retry, or fail immediately.
    ///
    /// When `false`, `withLock` will try once and throw immediately if the lock
    /// cannot be acquired. When `true`, it will retry up to `maxRetries` times.
    ///
    /// Reference: Python's `blocking` parameter.
    /// https://github.com/tox-dev/filelock/blob/main/src/filelock/_api.py#L159
    public let blocking: Bool

    /// Returns true if the lock is currently held.
    ///
    /// Reference: https://github.com/tox-dev/filelock/blob/main/src/filelock/_api.py#L254-L264
    public var isLocked: Bool {
        get async {
            await context.isLocked
        }
    }

    /// Returns the number of times this lock has been acquired (but not yet released).
    ///
    /// Reference: https://github.com/tox-dev/filelock/blob/main/src/filelock/_api.py#L266-L269
    public var lockCounter: Int {
        get async {
            await context.lockCounter
        }
    }

    /// Interval between log messages while waiting for a lock (in attempts).
    /// With the default 1-second retry delay, this logs every 10 seconds.
    private static let logInterval: Int = 10

    /// The shared context for this lock path, managing file descriptor and lock counter.
    private let context: FileLockContext

    /// Returns true if a context exists for the given path.
    /// This is intended for testing purposes only.
    ///
    /// Reference: Python's `_instances` dict access in tests
    /// https://github.com/tox-dev/filelock/blob/main/tests/test_filelock.py#L774
    static func _hasContext(for path: String) async -> Bool {
        await FileLockContext.hasContext(for: path)
    }

    /// Creates a file lock at the specified lock file path.
    ///
    /// - Parameters:
    ///   - lockPath: The path where the lock file will be created.
    ///   - maxRetries: Maximum number of lock acquisition attempts, or `nil` for infinite.
    ///     Defaults to 60 (1 minute with 1s delay).
    ///   - retryDelay: Delay between retry attempts in seconds. Defaults to 1.0.
    ///   - mode: File permissions for the lock file. Defaults to 0o644.
    ///   - blocking: Whether to block and retry on contention. Defaults to `true`.
    ///     When `false`, acquisition fails immediately if the lock is held.
    ///
    /// For long-running operations, increase `maxRetries` or set it to `nil` for infinite waiting.
    public init(
        lockPath: URL,
        maxRetries: Int? = 60,
        retryDelay: TimeInterval = 1.0,
        mode: mode_t = 0o644,
        blocking: Bool = true
    ) async {
        self.lockPath = lockPath
        self.maxRetries = maxRetries
        self.retryDelay = retryDelay
        self.mode = mode
        self.blocking = blocking
        self.context = await FileLockContext.shared(for: lockPath.path(percentEncoded: false))
    }

    /// Executes the given async closure while holding an exclusive lock.
    ///
    /// This method supports reentrant locking: if called from within a task that
    /// already holds the lock (or a child of such a task), the lock counter is
    /// incremented without blocking.
    ///
    /// - Parameters:
    ///   - blocking: Override the instance's `blocking` setting for this call.
    ///     When `false`, fails immediately if the lock cannot be acquired.
    ///   - body: The async closure to execute while holding the lock.
    /// - Returns: The value returned by the closure.
    /// - Throws: `FileLockError.acquisitionFailed` if the lock cannot be acquired,
    ///           or any error thrown by the closure.
    ///
    /// Reference: https://github.com/tox-dev/filelock/blob/main/src/filelock/_api.py#L271-L348
    public func withLock<T>(
        blocking: Bool? = nil,
        _ body: () async throws -> sending T
    ) async throws -> T {
        // Check if we're already the owner (reentrant case)
        // This is atomic within the actor - ownership check and counter increment happen together
        if let currentOwner = Self.currentOwnerID,
            await context.tryReentrantAcquire(ownerID: currentOwner)
        {
            // Reentrant acquisition succeeded
            // Reference: https://github.com/tox-dev/filelock/blob/main/src/filelock/_api.py#L330-L335
            do {
                let result = try await body()
                await context.decrementCounter()
                return result
            } catch {
                await context.decrementCounter()
                throw error
            }
        }

        // Not reentrant - need to acquire the lock
        let ownerID = Self.generateOwnerID()
        let shouldBlock = blocking ?? self.blocking
        try await acquireLock(ownerID: ownerID, blocking: shouldBlock)

        // Execute body with our owner ID set as the task-local
        // This allows nested calls to recognize they're reentrant
        do {
            let result = try await Self.$currentOwnerID.withValue(ownerID) {
                try await body()
            }
            await releaseLock(force: false)
            return result
        } catch {
            await releaseLock(force: false)
            throw error
        }
    }

    // MARK: - Private Implementation

    /// Opens the lock file and returns its file descriptor.
    ///
    /// Creates the parent directory and lock file if they don't exist.
    /// Uses flags matching Python's filelock behavior:
    /// - `O_RDWR`: Read/write access
    /// - `O_CREAT`: Create if doesn't exist
    /// - `O_TRUNC`: Truncate existing file
    /// - `O_NOFOLLOW`: Don't follow symlinks (security)
    ///
    /// Reference: https://github.com/tox-dev/filelock/blob/main/src/filelock/_unix.py#L39-L58
    private func openLockFile() throws -> Int32 {
        // Ensure parent directory exists
        // Reference: https://github.com/tox-dev/filelock/blob/main/src/filelock/_util.py
        try FileManager.default.createDirectory(
            at: lockPath.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        // Build open flags based on Python's filelock, with one improvement:
        // Python checks `if not Path(self.lock_file).exists()` before adding O_CREAT,
        // but this has a TOCTOU race condition. We always include O_CREAT since it's
        // safe with existing files (no effect) and avoids the race.
        // Reference: https://github.com/tox-dev/filelock/blob/main/src/filelock/_unix.py#L41-L46
        var openFlags: Int32 = O_RDWR | O_CREAT | O_TRUNC

        // O_NOFOLLOW: Don't follow symlinks (security measure)
        // Reference: https://github.com/tox-dev/filelock/blob/main/src/filelock/_unix.py#L42-L44
        #if !os(Windows)
        openFlags |= O_NOFOLLOW
        #endif

        let pathString = lockPath.path(percentEncoded: false)

        let fd = open(pathString, openFlags, mode)
        guard fd >= 0 else {
            throw FileLockError.openFailed(lockPath, errno: errno)
        }

        // Set file permissions after open (may fail if not owner, that's ok)
        // Reference: https://github.com/tox-dev/filelock/blob/main/src/filelock/_unix.py#L48-L49
        // with suppress(PermissionError): os.fchmod(fd, self._context.mode)
        _ = fchmod(fd, mode)

        return fd
    }

    /// Attempts to acquire an exclusive lock on the file descriptor.
    ///
    /// Uses non-blocking `flock(LOCK_EX | LOCK_NB)` to avoid blocking the thread.
    /// Handles `EINTR` (interrupted system call) by retrying, as `flock` can be
    /// interrupted by signals.
    ///
    /// Reference: https://github.com/tox-dev/filelock/blob/main/src/filelock/_unix.py#L50-L58
    ///
    /// - Returns: `.success` if lock acquired, `.wouldBlock` if busy, `.notSupported` if ENOSYS,
    ///   `.error` for other unexpected errors
    private func tryLock(_ fd: Int32) -> LockResult {
        var result: Int32
        repeat {
            result = flock(fd, LOCK_EX | LOCK_NB)
        } while result == -1 && errno == EINTR

        if result == 0 {
            return .success
        }

        // Python's filelock retries on all errors except ENOSYS. We improve on this by
        // distinguishing retryable errors (EWOULDBLOCK/EAGAIN) from non-retryable ones
        // (EBADF, ENOLCK, etc.) to avoid infinite retry loops on fatal errors.
        switch errno {
        case ENOSYS:
            // Filesystem doesn't support flock
            // Reference: https://github.com/tox-dev/filelock/blob/main/src/filelock/_unix.py#L54-L56
            return .notSupported
        case EWOULDBLOCK:
            // Lock is held by another process - this is the expected "try again" case
            // Note: EAGAIN is the same as EWOULDBLOCK on most systems
            return .wouldBlock
        default:
            // Unexpected error (EBADF, ENOLCK, etc.) - fail immediately rather than retry
            return .error(errno)
        }
    }

    private enum LockResult {
        case success
        case wouldBlock
        case notSupported
        case error(Int32)
    }

    /// Releases the lock on the file descriptor and closes it.
    ///
    /// Lock files are intentionally not deleted to avoid race conditions where
    /// another process might acquire a lock on a file that's about to be deleted.
    ///
    /// Reference: https://github.com/tox-dev/filelock/issues/31
    /// See also: https://stackoverflow.com/questions/17708885/flock-removing-locked-file-without-race-condition
    private func releaseLockOnFd(_ fd: Int32) {
        flock(fd, LOCK_UN)
        close(fd)
    }

    private func acquireLock(ownerID: UInt64, blocking: Bool) async throws {
        // Note: Unlike Python, we do NOT increment the counter before acquiring.
        // In Python, the context is either thread-local (each thread has its own counter)
        // or the same instance is explicitly shared for cross-thread reentrancy.
        // In our Swift implementation, the context is shared globally but we use @TaskLocal
        // for ownership tracking. Non-owning tasks should NOT affect the counter.
        // The counter is set to 1 on successful acquisition via recordAcquisition.
        let fd = try openLockFile()
        let startTime = Date().timeIntervalSinceReferenceDate

        var attempt = 0
        do {
            while true {
                switch tryLock(fd) {
                case .success:
                    // Record acquisition atomically sets fd, owner, and counter
                    // Reference: https://github.com/tox-dev/filelock/blob/main/src/filelock/_unix.py#L58
                    await context.recordAcquisition(fd: fd, owner: ownerID)
                    return
                case .notSupported:
                    throw FileLockError.notSupported(lockPath)
                case .error(let errnum):
                    throw FileLockError.lockFailed(lockPath, errno: errnum)
                case .wouldBlock:
                    // Non-blocking mode: fail immediately
                    // Reference: https://github.com/tox-dev/filelock/blob/main/src/filelock/_api.py#L336-L338
                    if !blocking {
                        throw FileLockError.acquisitionFailed(
                            lockPath,
                            attempts: 1,
                            totalWaitTime: 0
                        )
                    }

                    // Check if we've exceeded max retries (nil means infinite)
                    if let max = maxRetries, attempt >= max {
                        let elapsed = Date().timeIntervalSinceReferenceDate - startTime
                        throw FileLockError.acquisitionFailed(
                            lockPath,
                            attempts: attempt + 1,
                            totalWaitTime: elapsed
                        )
                    }

                    // Log progress periodically
                    if attempt > 0, attempt % Self.logInterval == 0 {
                        let elapsed = Date().timeIntervalSinceReferenceDate - startTime
                        logInfo("Waiting for lock on \(self.lockPath.lastPathComponent) (elapsed: \(String(format: "%.1f", elapsed))s)")
                    }

                    attempt += 1
                    // Task.sleep can throw CancellationError if the task is cancelled
                    try await Task.sleep(for: .seconds(retryDelay))
                }
            }
        } catch {
            // Ensure fd is closed on any error (including CancellationError)
            close(fd)
            throw error
        }
    }

    /// Releases the file lock.
    ///
    /// The lock is only completely released if the lock counter reaches 0.
    /// The lock file itself is not automatically deleted.
    ///
    /// This operation is atomic within the actor - the counter decrement, check,
    /// and state clear all happen together, preventing race conditions.
    ///
    /// - Parameter force: If true, the lock counter is ignored and the lock is released in every case.
    ///
    /// Reference: https://github.com/tox-dev/filelock/blob/main/src/filelock/_api.py#L350-L367
    private func releaseLock(force: Bool) async {
        // Atomically decrement counter and release if ready
        // This prevents TOCTOU race conditions that existed in the previous implementation
        if let fd = await context.releaseIfReady(force: force) {
            releaseLockOnFd(fd)
        }
    }
}

// MARK: - FileLockError

/// Errors that can occur during file locking operations.
public enum FileLockError: Error, LocalizedError {
    /// The lock file could not be opened.
    case openFailed(URL, errno: Int32)

    /// The lock could not be acquired after the maximum number of retries.
    ///
    /// Includes additional context about the acquisition attempt:
    /// - `attempts`: Number of acquisition attempts made
    /// - `totalWaitTime`: Total time spent waiting for the lock
    case acquisitionFailed(URL, attempts: Int, totalWaitTime: TimeInterval)

    /// The filesystem does not support flock (ENOSYS).
    /// Reference: https://github.com/tox-dev/filelock/blob/main/src/filelock/_unix.py#L54-L56
    case notSupported(URL)

    /// The flock system call failed with an unexpected error.
    /// Unlike Python's filelock which retries on all errors except ENOSYS, we fail
    /// immediately on non-retryable errors to avoid infinite retry loops.
    case lockFailed(URL, errno: Int32)

    public var errorDescription: String? {
        switch self {
        case .openFailed(let url, let errno):
            let errorMessage = String(cString: strerror(errno))
            return "Failed to open lock file at \(url.path(percentEncoded: false)): \(errorMessage)"
        case .acquisitionFailed(let url, let attempts, let totalWaitTime):
            return "Failed to acquire file lock at \(url.path(percentEncoded: false)) after \(attempts) attempt\(attempts == 1 ? "" : "s") (\(String(format: "%.1f", totalWaitTime))s)"
        case .notSupported(let url):
            return "Filesystem does not appear to support flock at: \(url.path(percentEncoded: false)); use a different locking mechanism"
        case .lockFailed(let url, let errno):
            let errorMessage = String(cString: strerror(errno))
            return "Failed to lock file at \(url.path(percentEncoded: false)): \(errorMessage)"
        }
    }
}
