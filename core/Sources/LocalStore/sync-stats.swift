import Synchronization

/// Syncs LocalStore makes on files outside SQLite, such as cache files, by the current task.
/// Write-amplification tests bind one with `$current.withValue`. Unbound, it costs one task-local read per sync.
final class SyncStats: Sendable {
	@TaskLocal static var current: SyncStats?

	/// F_FULLFSYNC: drains the drive's write cache.
	let fullSyncs = Atomic<Int>(0)
	/// F_BARRIERFSYNC: orders the data before later writes without draining the cache.
	let barrierSyncs = Atomic<Int>(0)
}
