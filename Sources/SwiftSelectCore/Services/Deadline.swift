import Foundation

/// Runs an optional-returning operation against a clock: whichever finishes first wins and the other
/// is cancelled. For lookups a save waits on but can do without, such as altitude - running out of
/// time is just `nil`, never an error.
public enum Deadline {
    public static func value<T: Sendable>(
        within seconds: Double, _ operation: @escaping @Sendable () async -> T?
    ) async -> T? {
        await withTaskGroup(of: T?.self) { group in
            group.addTask { await operation() }
            group.addTask {
                try? await Task.sleep(for: .seconds(seconds))
                return nil
            }
            // The group waits for both children before returning, so the loser is cancelled here
            // rather than left to run out its own time.
            defer { group.cancelAll() }
            return await group.next() ?? nil
        }
    }
}
