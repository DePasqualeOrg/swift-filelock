//
//  FileLockTests.swift
//  swift-filelock
//

import Foundation
import Testing

@testable import FileLock

@Suite("FileLock Tests")
struct FileLockTests {
    let tempDir: URL

    init() throws {
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    // MARK: - Basic Locking

    @Test("Basic lock acquisition and release")
    func basicLockAcquisition() async throws {
        // Reference: Python's test_simple
        // https://github.com/tox-dev/filelock/blob/main/tests/test_filelock.py#L32-57
        let lockPath = tempDir.appendingPathComponent("test.lock")
        let lock = await FileLock(lockPath: lockPath)

        var executed = false
        try await lock.withLock {
            executed = true
        }

        #expect(executed)
        #expect(FileManager.default.fileExists(atPath: lockPath.path), "Lock file should exist after release")
    }

    @Test("Lock blocks other acquirers")
    func lockBlocksOtherAcquirers() async throws {
        // Reference: Python's test_timeout
        // https://github.com/tox-dev/filelock/blob/main/tests/test_filelock.py#L297-317
        //
        // Python test:
        //   lock_1.acquire()
        //   assert lock_1.is_locked
        //   assert not lock_2.is_locked
        //   with pytest.raises(Timeout): lock_2.acquire(timeout=0.1)
        //   assert not lock_2.is_locked
        //   lock_1.release()
        let lockPath = tempDir.appendingPathComponent("blocks.lock")

        let lock1 = await FileLock(lockPath: lockPath)
        let lock2 = await FileLock(lockPath: lockPath, maxRetries: 2, retryDelay: 0.05)

        // Acquire lock1 in background and hold it
        let lock1Acquired = Expectation()
        let lock1CanRelease = Expectation()

        Task {
            try await lock1.withLock {
                lock1Acquired.fulfill()
                await lock1CanRelease.wait(timeout: 5)
            }
        }

        await lock1Acquired.wait(timeout: 5)

        // lock2 should fail to acquire (lock1 holds it)
        var lock2Failed = false
        do {
            _ = try await lock2.withLock {
                Issue.record("lock2 should not have acquired while lock1 holds")
            }
        } catch is FileLockError {
            lock2Failed = true
        }

        #expect(lock2Failed, "lock2 should have failed to acquire")

        // Release lock1
        lock1CanRelease.fulfill()

        // Give lock1 time to release
        try await Task.sleep(for: .milliseconds(100))

        // Now lock2 should succeed
        let lock2Again = await FileLock(lockPath: lockPath, maxRetries: 5, retryDelay: 0.1)
        var lock2Acquired = false
        try await lock2Again.withLock {
            lock2Acquired = true
        }

        #expect(lock2Acquired, "lock2 should acquire after lock1 released")
    }

    @Test("Lock protects critical section")
    func lockProtectsCriticalSection() async throws {
        let lockPath = tempDir.appendingPathComponent("counter.lock")
        let counterFile = tempDir.appendingPathComponent("counter.txt")

        try "0".write(to: counterFile, atomically: true, encoding: .utf8)

        // Run multiple concurrent tasks that increment a counter
        let iterations = 100
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<iterations {
                group.addTask {
                    // With 100 concurrent tasks, each may need to wait for all others.
                    // 500 retries * 0.01s = 5 seconds max wait, plenty of headroom.
                    let lock = await FileLock(lockPath: lockPath, maxRetries: 500, retryDelay: 0.01)
                    try await lock.withLock {
                        let current = Int(try String(contentsOf: counterFile, encoding: .utf8)) ?? 0
                        try String(current + 1).write(to: counterFile, atomically: true, encoding: .utf8)
                    }
                }
            }
            try await group.waitForAll()
        }

        let finalValue = Int(try String(contentsOf: counterFile, encoding: .utf8)) ?? 0
        #expect(finalValue == iterations, "Counter should be \(iterations) but was \(finalValue)")
    }

    // MARK: - Reentrant Locking

    @Test("Reentrant locking with same path")
    func reentrantLocking() async throws {
        let lockPath = tempDir.appendingPathComponent("reentrant.lock")

        var innerExecuted = false
        let lock1 = await FileLock(lockPath: lockPath)

        try await lock1.withLock {
            // Create another FileLock instance with the same path
            let lock2 = await FileLock(lockPath: lockPath)

            // This should succeed due to reentrant locking (lock counter)
            try await lock2.withLock {
                innerExecuted = true
            }
        }

        #expect(innerExecuted, "Inner lock should have executed (reentrant)")
    }

    @Test("Nested locking with same lock object")
    func nestedLockingSameObject() async throws {
        // Reference: Python's test_nested_context_manager
        // https://github.com/tox-dev/filelock/blob/main/tests/test_filelock.py#L143-L163
        //
        // Python test uses the SAME lock object for nested acquisition:
        //   with lock as lock_1:
        //       with lock as lock_2:
        //           with lock as lock_3:
        //               assert lock.is_locked
        //           assert lock.is_locked
        //       assert lock.is_locked
        //   assert not lock.is_locked
        let lockPath = tempDir.appendingPathComponent("nested-same.lock")
        let lock = await FileLock(lockPath: lockPath)

        var level1Executed = false
        var level2Executed = false
        var level3Executed = false

        try await lock.withLock {
            level1Executed = true

            try await lock.withLock {
                level2Executed = true

                try await lock.withLock {
                    level3Executed = true
                }

                #expect(level3Executed, "Level 3 should have executed")
            }

            #expect(level2Executed, "Level 2 should have executed")
        }

        #expect(level1Executed, "Level 1 should have executed")
    }

    @Test("Deeply nested reentrant locking with separate instances")
    func deeplyNestedReentrantLocking() async throws {
        // This tests reentrant locking where each level creates a NEW FileLock instance
        // pointing to the same path. This works because our implementation shares context
        // across instances (singleton pattern).
        let lockPath = tempDir.appendingPathComponent("deep.lock")
        var depth = 0
        var maxDepth = 0

        func recursiveLock(remaining: Int) async throws {
            if remaining == 0 { return }

            let lock = await FileLock(lockPath: lockPath)
            try await lock.withLock {
                depth += 1
                maxDepth = max(maxDepth, depth)
                try await recursiveLock(remaining: remaining - 1)
                depth -= 1
            }
        }

        try await recursiveLock(remaining: 5)
        #expect(maxDepth == 5, "Should have reached depth 5")
        #expect(depth == 0, "Depth should return to 0")
    }

    // MARK: - Exception Handling

    @Test("Lock released on exception")
    func lockReleasedOnException() async throws {
        // Reference: Python's test_context_release_on_exc
        // https://github.com/tox-dev/filelock/blob/main/tests/test_filelock.py#L422-L433
        let lockPath = tempDir.appendingPathComponent("exception.lock")
        let lock1 = await FileLock(lockPath: lockPath)

        struct TestError: Error {}

        // Acquire lock and throw - lock should be released
        do {
            try await lock1.withLock {
                throw TestError()
            }
        } catch is TestError {
            // Expected
        }

        // Another lock instance should be able to acquire immediately
        let lock2 = await FileLock(lockPath: lockPath, maxRetries: 1, retryDelay: 0.01)
        var acquired = false
        try await lock2.withLock {
            acquired = true
        }

        #expect(acquired, "Lock should have been released after exception")
    }

    // MARK: - Concurrent Access

    @Test("Concurrent tasks with separate lock instances")
    func concurrentTasksWithSeparateLockInstances() async throws {
        // Reference: Python's test_thrashing_with_thread_pool_lock_recreated_in_each_thread
        // https://github.com/tox-dev/filelock/blob/main/tests/test_filelock.py#L650-L663
        //
        // Python test: 100 threads, each creates lock, does 3 write/read cycles
        // Swift test: 50 tasks, each creates lock, does 3 write/read cycles
        let lockPath = tempDir.appendingPathComponent("thrash.lock")
        let dataFile = tempDir.appendingPathComponent("thrash.txt")

        let taskCount = 50
        let iterationsPerTask = 3 // Match Python's _check_file_read_write which does 3 iterations

        try await withThrowingTaskGroup(of: Void.self) { group in
            for taskIndex in 0..<taskCount {
                group.addTask {
                    // Each task creates its own FileLock instance (like Python test)
                    let lock = await FileLock(lockPath: lockPath, maxRetries: 500, retryDelay: 0.01)
                    try await lock.withLock {
                        // Do multiple write/read cycles like Python's _check_file_read_write
                        for iteration in 0..<iterationsPerTask {
                            let uuid = UUID().uuidString
                            try uuid.write(to: dataFile, atomically: true, encoding: .utf8)
                            let readBack = try String(contentsOf: dataFile, encoding: .utf8)
                            guard readBack == uuid else {
                                throw FileLockTestError.dataMismatch(
                                    expected: uuid,
                                    got: readBack,
                                    iteration: taskIndex * iterationsPerTask + iteration
                                )
                            }
                        }
                    }
                }
            }
            try await group.waitForAll()
        }
    }

    // MARK: - File Permissions

    @Test("Lock file has correct permissions")
    func lockFilePermissions() async throws {
        // Reference: Python's test_lock_mode
        // https://github.com/tox-dev/filelock/blob/main/tests/test_filelock.py#L514-L530
        let lockPath = tempDir.appendingPathComponent("mode.lock")
        let lock = await FileLock(lockPath: lockPath, mode: 0o666)

        try await lock.withLock {
            // Lock file should exist with correct permissions
            let attributes = try FileManager.default.attributesOfItem(atPath: lockPath.path)
            let permissions = (attributes[.posixPermissions] as? Int) ?? 0

            // On Unix, fchmod sets exact permissions (not affected by umask)
            // We expect 0o666 (rw-rw-rw-)
            #expect(permissions == 0o666, "Lock file should have mode 0o666, got \(String(permissions, radix: 8))")
        }
    }

    @Test("Default lock file permissions")
    func defaultLockFilePermissions() async throws {
        let lockPath = tempDir.appendingPathComponent("default-mode.lock")
        let lock = await FileLock(lockPath: lockPath) // default mode is 0o644

        try await lock.withLock {
            let attributes = try FileManager.default.attributesOfItem(atPath: lockPath.path)
            let permissions = (attributes[.posixPermissions] as? Int) ?? 0

            #expect(permissions == 0o644, "Lock file should have default mode 0o644, got \(String(permissions, radix: 8))")
        }
    }

    // MARK: - Context Sharing

    @Test("Multiple locks share context for same path")
    func multipleLocksShareContext() async throws {
        // Reference: Python's singleton pattern ensures locks to same path share state
        // https://github.com/tox-dev/filelock/blob/main/tests/test_filelock.py#L729-L734
        //
        // This test verifies that multiple FileLock instances pointing to the same path
        // correctly share state (which enables reentrant locking).
        let lockPath = tempDir.appendingPathComponent("shared.lock")

        // Initially no context should exist
        let hasContextInitially = await FileLock._hasContext(for: lockPath.path)
        #expect(!hasContextInitially, "Context should not exist initially")

        // Create first lock - context is created
        let lock1 = await FileLock(lockPath: lockPath)
        try await lock1.withLock {
            let hasContextNow = await FileLock._hasContext(for: lockPath.path)
            #expect(hasContextNow, "Context should exist after first lock created")

            // Create second lock to same path - should share context (not deadlock)
            let lock2 = await FileLock(lockPath: lockPath)
            var innerExecuted = false
            try await lock2.withLock {
                innerExecuted = true
            }
            #expect(innerExecuted, "Second lock should work (shared context enables reentrancy)")
        }
    }

    @Test("Lock works after previous lock deallocated")
    func lockWorksAfterPreviousDeallocated() async throws {
        // This tests the functional behavior that matters: after a lock is released
        // and deallocated, a new lock to the same path works correctly.
        // (The exact timing of weak reference cleanup is implementation-specific)
        let lockPath = tempDir.appendingPathComponent("reuse.lock")

        // Use a lock in a scope
        do {
            let lock = await FileLock(lockPath: lockPath)
            var executed = false
            try await lock.withLock {
                executed = true
            }
            #expect(executed)
        }
        // Lock is now out of scope

        // Create a new lock to same path - should work without issues
        let newLock = await FileLock(lockPath: lockPath, maxRetries: 1, retryDelay: 0.01)
        var newExecuted = false
        try await newLock.withLock {
            newExecuted = true
        }

        #expect(newExecuted, "New lock should work after previous lock deallocated")
    }

    // MARK: - Non-blocking Mode

    @Test("Non-blocking mode fails immediately when lock is held")
    func nonBlockingMode() async throws {
        let lockPath = tempDir.appendingPathComponent("nonblocking.lock")

        let lock1 = await FileLock(lockPath: lockPath)
        let holdingLock = Expectation()

        // Hold lock in background
        Task {
            try await lock1.withLock {
                holdingLock.fulfill()
                try await Task.sleep(for: .seconds(2))
            }
        }

        await holdingLock.wait(timeout: 5)

        // Try non-blocking acquire - should fail immediately
        let lock2 = await FileLock(lockPath: lockPath, blocking: false)

        let startTime = ContinuousClock.now
        var didFail = false
        do {
            _ = try await lock2.withLock {
                Issue.record("Non-blocking lock should have failed")
            }
        } catch is FileLockError {
            didFail = true
        }

        let elapsed = ContinuousClock.now - startTime
        #expect(didFail, "Non-blocking lock should fail when lock is held")
        #expect(elapsed < .milliseconds(100), "Non-blocking should fail immediately, took \(elapsed)")
    }

    @Test("Non-blocking mode succeeds when lock is available")
    func nonBlockingModeSuccess() async throws {
        let lockPath = tempDir.appendingPathComponent("nonblocking-success.lock")

        let lock = await FileLock(lockPath: lockPath, blocking: false)

        var executed = false
        try await lock.withLock {
            executed = true
        }

        #expect(executed, "Non-blocking lock should succeed when available")
    }

    @Test("Blocking parameter override on withLock")
    func blockingOverride() async throws {
        let lockPath = tempDir.appendingPathComponent("blocking-override.lock")

        let lock1 = await FileLock(lockPath: lockPath)
        let holdingLock = Expectation()

        // Hold lock in background
        Task {
            try await lock1.withLock {
                holdingLock.fulfill()
                try await Task.sleep(for: .seconds(2))
            }
        }

        await holdingLock.wait(timeout: 5)

        // Use blocking: true instance but override with blocking: false
        let lock2 = await FileLock(lockPath: lockPath, blocking: true)

        var didFail = false
        do {
            _ = try await lock2.withLock(blocking: false) {
                Issue.record("Should have failed with blocking override")
            }
        } catch is FileLockError {
            didFail = true
        }

        #expect(didFail, "blocking: false override should cause immediate failure")
    }

    // MARK: - Error Handling

    @Test("Lock fails on read-only directory")
    func lockFailsOnReadOnlyDirectory() async throws {
        // Reference: Python's test_ro_folder
        // https://github.com/tox-dev/filelock/blob/main/tests/test_filelock.py#L74-L83
        //
        // When the parent directory is read-only, creating a lock file should fail
        // with a permission error.
        let roDir = tempDir.appendingPathComponent("readonly")
        try FileManager.default.createDirectory(at: roDir, withIntermediateDirectories: true)

        // Make directory read-only
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: roDir.path)
        defer {
            // Restore write permission for cleanup
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: roDir.path)
        }

        let lockPath = roDir.appendingPathComponent("test.lock")
        let lock = await FileLock(lockPath: lockPath, maxRetries: 0)

        do {
            _ = try await lock.withLock {
                Issue.record("Should not acquire lock in read-only directory")
            }
        } catch let error as FileLockError {
            // Should fail with openFailed and EACCES (permission denied)
            if case .openFailed(_, let errno) = error {
                #expect(errno == EACCES, "Expected EACCES (permission denied), got errno \(errno)")
            } else {
                Issue.record("Expected openFailed error, got \(error)")
            }
        }
    }

    @Test("Lock fails when path is a directory")
    func lockFailsWhenPathIsDirectory() async throws {
        // Reference: Python's test_bad_lock_file with "." (current directory)
        // https://github.com/tox-dev/filelock/blob/main/tests/test_filelock.py#L108-L141
        //
        // When the lock path points to an existing directory, open() should fail
        // with EISDIR (is a directory).
        let dirPath = tempDir.appendingPathComponent("somedir")
        try FileManager.default.createDirectory(at: dirPath, withIntermediateDirectories: true)

        let lock = await FileLock(lockPath: dirPath, maxRetries: 0)

        do {
            _ = try await lock.withLock {
                Issue.record("Should not acquire lock on a directory")
            }
        } catch let error as FileLockError {
            if case .openFailed(_, let errno) = error {
                #expect(errno == EISDIR, "Expected EISDIR (is a directory), got errno \(errno)")
            } else {
                Issue.record("Expected openFailed error, got \(error)")
            }
        }
    }

    @Test("Lock succeeds with nested non-existent directories")
    func lockSucceedsWithNestedDirectories() async throws {
        // The lock implementation creates parent directories automatically.
        // This verifies that behavior works for deeply nested paths.
        let deepPath =
            tempDir
            .appendingPathComponent("a")
            .appendingPathComponent("b")
            .appendingPathComponent("c")
            .appendingPathComponent("test.lock")

        let lock = await FileLock(lockPath: deepPath)

        var executed = false
        try await lock.withLock {
            executed = true
        }

        #expect(executed, "Lock should succeed after creating parent directories")
        #expect(FileManager.default.fileExists(atPath: deepPath.path), "Lock file should exist")
    }

    @Test("Lock acquisition timeout")
    func lockAcquisitionTimeout() async throws {
        let lockPath = tempDir.appendingPathComponent("timeout.lock")

        // Acquire lock in background and hold it
        let lock1 = await FileLock(lockPath: lockPath)
        let holdingLock = Expectation()
        let canRelease = Expectation()

        Task {
            try await lock1.withLock {
                holdingLock.fulfill()
                // Hold lock for 2 seconds
                try? await Task.sleep(for: .seconds(2))
            }
            canRelease.fulfill()
        }

        // Wait for lock to be held
        await holdingLock.wait(timeout: 5)

        // Try to acquire with very short timeout - should fail
        let lock2 = await FileLock(lockPath: lockPath, maxRetries: 2, retryDelay: 0.1)

        do {
            _ = try await lock2.withLock {
                Issue.record("Should not have acquired lock")
                return ()
            }
        } catch is FileLockError {
            // Expected
        }

        // Wait for first lock to release
        await canRelease.wait(timeout: 5)
    }
}

/// Error type for FileLock tests
enum FileLockTestError: Error, CustomStringConvertible {
    case dataMismatch(expected: String, got: String, iteration: Int)

    var description: String {
        switch self {
        case .dataMismatch(let expected, let got, let iteration):
            return "Data mismatch at iteration \(iteration): expected '\(expected)', got '\(got)'"
        }
    }
}

/// Simple expectation helper for Swift Testing.
/// Uses polling instead of continuations for simplicity and timeout support.
final class Expectation: Sendable {
    private let _fulfilled = Mutex(false)

    var isFulfilled: Bool {
        _fulfilled.withLock { $0 }
    }

    func fulfill() {
        _fulfilled.withLock { $0 = true }
    }

    func wait(timeout: TimeInterval) async {
        let deadline = ContinuousClock.now + .seconds(timeout)
        while !isFulfilled {
            if ContinuousClock.now >= deadline {
                return // Timeout expired
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
    }
}

/// Simple mutex wrapper for Sendable conformance
private final class Mutex<Value>: @unchecked Sendable {
    private var value: Value
    private let lock = NSLock()

    init(_ value: Value) {
        self.value = value
    }

    func withLock<T>(_ body: (inout Value) -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body(&value)
    }
}
