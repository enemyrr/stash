import FSKit
import LocalStore

/// One item of the volume, keyed by its LocalStore id. Buffers writes until close, sync, or reclaim,
/// because each store write flushes to disk twice.
final class StashNode: FSItem {
	/// Pending writes are committed once they reach this size.
	static let maxPendingBytes = 8 << 20

	let id: Int64
	let isDirectory: Bool
	/// Content of a read-only file served by the volume itself, outside the store.
	let virtualContent: Data?
	/// Guards the state below. Never held across a store call, so attributes and the engine never wait for a commit.
	private let lock = NSLock()
	/// Serializes commits. Held across store writes.
	private let commitLock = NSLock()
	private var pending: [(offset: Int64, data: Data)] = []
	private var pendingBytes = 0
	/// Bumped when buffered writes are discarded, so a commit running meanwhile leaves the buffer alone.
	private var generation = 0
	private var isOpenForWrite = false
	private var lastWrite = Date.distantPast
	private var lastReadEnd: Int64 = -1

	init(id: Int64, isDirectory: Bool, virtualContent: Data? = nil) {
		self.id = id
		self.isDirectory = isDirectory
		self.virtualContent = virtualContent
	}

	/// Store ids start at 1 for the root; FSKit's root is 2 and its parent 1.
	var fileID: FSItem.Identifier { FSItem.Identifier(rawValue: UInt64(id) + 1)! }

	static func fileID(parent: Int64?) -> FSItem.Identifier {
		parent.map { FSItem.Identifier(rawValue: UInt64($0) + 1)! } ?? .parentOfRoot
	}

	/// True while the file is being written, and shortly after, so the engine uploads it once it settles.
	var isBusy: Bool {
		lock.withLock { isOpenForWrite || !pending.isEmpty || Date().timeIntervalSince(lastWrite) < 2 }
	}

	/// The end of the furthest pending write, or 0. Read it before the size in the store: a commit writes to the store
	/// before it drops the write from here, so the larger of the two is never short.
	var pendingEnd: Int64 {
		lock.withLock { pending.map { $0.offset + Int64($0.data.count) }.max() ?? 0 }
	}

	/// Records a read. Returns true when it continues the previous one, so the file is being read in order.
	func noteRead(_ range: Range<Int64>) -> Bool {
		lock.withLock {
			defer { lastReadEnd = range.upperBound }
			return range.lowerBound == lastReadEnd
		}
	}

	/// Also counts as activity, which holds back the upload for a moment.
	func setOpenForWrite(_ isOpen: Bool) {
		lock.withLock {
			isOpenForWrite = isOpen
			lastWrite = Date()
		}
	}

	/// Buffers a write, appending to the previous one when contiguous, and commits the buffer once it is full or
	/// the file is not open for writing. When that commit fails, this write is dropped and earlier ones stay buffered.
	func write(_ data: Data, at offset: Int64, to store: LocalStore) throws {
		let (shouldCommit, generation) = lock.withLock {
			lastWrite = Date()
			if let last = pending.last, last.offset + Int64(last.data.count) == offset {
				pending[pending.count - 1].data.append(data)
			} else {
				pending.append((offset, data))
			}
			pendingBytes += data.count
			return (pendingBytes >= Self.maxPendingBytes || !isOpenForWrite, self.generation)
		}
		// A commit running meanwhile writes this one too, or leaves it buffered for the next.
		guard shouldCommit, lockCommits() else { return }
		defer { commitLock.unlock() }
		do {
			try commitLocked(to: store)
		} catch {
			lock.withLock {
				// Writes are buffered one at a time and committed in order, so this one is still the tail.
				guard generation == self.generation, let last = pending.indices.last else { return }
				pending[last].data.removeLast(data.count)
				if pending[last].data.isEmpty { pending.removeLast() }
				pendingBytes -= data.count
			}
			throw error
		}
	}

	/// Writes buffered data to the store in order. On failure the unwritten part stays buffered.
	func commit(to store: LocalStore) throws {
		try withCommitLock { try commitLocked(to: store) }
	}

	/// Commits, then runs `body` before any other commit, such as a truncate.
	@discardableResult
	func flushed<T>(to store: LocalStore, _ body: () throws -> T) throws -> T {
		try withCommitLock {
			try commitLocked(to: store)
			return try body()
		}
	}

	/// Throws EBUSY when the commit lock isn't free within `LocalStore.lockTimeout`.
	private func withCommitLock<T>(_ body: () throws -> T) throws -> T {
		guard lockCommits() else { throw StoreError.io(errno: EBUSY) }
		defer { commitLock.unlock() }
		return try body()
	}

	/// Takes the commit lock, waiting at most `LocalStore.lockTimeout`. Returns false when it isn't free by then.
	private func lockCommits() -> Bool {
		guard let timeout = LocalStore.lockTimeout else {
			commitLock.lock()
			return true
		}
		return commitLock.lock(before: Date(timeIntervalSinceNow: timeout / .seconds(1)))
	}

	/// Takes `lock` only between store calls, so writes can be buffered meanwhile.
	private func commitLocked(to store: LocalStore) throws {
		while let next = lock.withLock({ pending.first.map { (entry: $0, generation: generation) } }) {
			try store.write(id, offset: next.entry.offset, data: next.entry.data)
			lock.withLock {
				guard next.generation == generation else { return }
				// A contiguous write may have grown the entry meanwhile. Only what was written leaves the buffer.
				let count = next.entry.data.count
				if pending[0].data.count == count {
					pending.removeFirst()
				} else {
					pending[0] = (pending[0].offset + Int64(count), Data(pending[0].data.dropFirst(count)))
				}
				pendingBytes -= count
			}
		}
	}

	func discardPending() {
		lock.withLock {
			pending = []
			pendingBytes = 0
			generation += 1
		}
	}
}
