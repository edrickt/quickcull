import Foundation

/// Runs blocking CPU work on a dispatch queue instead of a cooperative-pool
/// thread.
///
/// A demosaic or a 45 MP JPEG encode parks its thread for hundreds of
/// milliseconds, and both halves of the per-file pipeline do it. The
/// cooperative pool has roughly one thread per core while the import runs up to
/// `min(cores, RAM GiB)` workers, so leaving that work on the pool starves every
/// other async task in the process — scrubbing included, even though the main
/// actor is free.
enum OffPool {
    static func run<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: work())
            }
        }
    }
}
