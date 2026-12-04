import Foundation
import Synchronization

/// Local-first metadata, operation queue, and content cache for one Stash volume.
///
/// Every call is answered from local SQLite and cache files and never touches the network.
/// One writer connection serializes mutations. A pool of WAL reader connections serves lookups and never waits for it.
public final class LocalStore: Sendable {
	/// The longest a call waits for the writer or a file lock before it throws EBUSY. `nil`, the default, waits as long
	/// as it takes. The file system sets it, so slow background work delays its requests but never hangs them.
	@TaskLocal public static var lockTimeout: Duration?

	public static let blockSize: Int64 = 1 << 20

	public let directory: URL
	public let cacheBudget: Int64
	let cachePath: String
	let stagingPath: String
	private let databasePath: String
	private let writer: Connection
	/// Held for a write transaction. A semaphore, so waiters are served in order and can give up.
	private let writerLock = DispatchSemaphore(value: 1)
	private let readers = Mutex<[Connection]>([])
	/// Striped per-item locks. Held while reading or writing an item's cache file,
	/// so a reader never mixes a bitmap with a file from another version.
	private let fileLocks: [DispatchSemaphore] = (0..<64).map { _ in DispatchSemaphore(value: 1) }
	/// Last-access times kept in memory so reads never take the writer. Flushed before eviction.
	private let accessTimes = Mutex<[Int64: Double]>([:])

	/// Opens or creates the store in `directory`.
	/// In-flight operations from a previous run return to pending, and staged files are deleted.
	public init(directory: URL, cacheBudget: Int64 = 10 << 30) throws {
		self.directory = directory
		self.cacheBudget = cacheBudget
		cachePath = directory.appendingPathComponent("cache").path
		stagingPath = directory.appendingPathComponent("staging").path
		databasePath = directory.appendingPathComponent("store.sqlite").path

		let files = FileManager.default
		try? files.removeItem(atPath: stagingPath)
		for path in [cachePath, stagingPath] {
			try files.createDirectory(atPath: path, withIntermediateDirectories: true)
		}
		try Self.shardCache(at: cachePath)

		let db = try Connection(path: databasePath)
		try db.execute("PRAGMA journal_mode = WAL; PRAGMA synchronous = FULL; PRAGMA fullfsync = ON")
		try Schema.migrate(db)
		// An interrupted operation may have reached S3, so it counts as an attempt.
		try db.run("UPDATE ops SET state = 0, attempts = attempts + 1 WHERE state = 1")
		try db.dropContentOpsOfTombstones()
		writer = db
	}

	// MARK: Connections

	/// Runs `body` in a read transaction on a pooled reader connection.
	func withReader<T>(_ body: (Connection) throws -> T) throws -> T {
		try Self.fileLock?.take()
		let db = try readers.withLock { $0.popLast() } ?? makeReader()
		defer { readers.withLock { if $0.count < 8 { $0.append(db) } } }
		try db.run("BEGIN")
		defer { try? db.run("COMMIT") }
		return try body(db)
	}

	/// Runs `body` in an immediate write transaction, then the file work it queued in `afterCommit`.
	/// A commit that is not `durable` skips the sync. A power loss may drop it until the next durable commit, which
	/// syncs it too. Only for changes that may be lost and that queue no file work.
	func withWriter<T: Sendable>(durable: Bool = true, _ body: (Connection) throws -> T) throws -> T {
		// The writer comes before a file lock, so a file lock taken by a reader in the same scope is taken again after it.
		let fileLock = Self.fileLock
		fileLock?.release()
		try Self.wait(for: writerLock)
		defer { writerLock.signal() }
		try fileLock?.take()
		let db = writer
		db.afterCommit = []
		defer { db.afterCommit = [] }
		try db.execute(durable ? "PRAGMA synchronous = FULL" : "PRAGMA synchronous = NORMAL")
		try db.run("BEGIN IMMEDIATE")
		do {
			let result = try body(db)
			try db.run("COMMIT")
			for work in db.afterCommit { work() }
			return result
		} catch {
			try? db.run("ROLLBACK")
			throw error
		}
	}

	/// Holds the item's file lock for the transactions in `body` and what follows them. The lock is taken by the first
	/// transaction: a writer takes it only once it holds the writer, so readers of the file never queue behind other writes.
	/// `body` must not nest another file lock or start tasks: the lock belongs to this scope and thread.
	func withFileLock<T>(_ id: Int64, _ body: () throws -> T) rethrows -> T {
		let lock = FileLock(fileLocks[Int(UInt64(bitPattern: id) % UInt64(fileLocks.count))])
		defer { lock.release() }
		return try Self.$fileLock.withValue(lock, operation: body)
	}

	@TaskLocal private static var fileLock: FileLock?

	/// Waits for `semaphore`, at most `lockTimeout`.
	private static func wait(for semaphore: DispatchSemaphore) throws {
		guard let timeout = lockTimeout else { return semaphore.wait() }
		guard semaphore.wait(timeout: .now() + timeout / .seconds(1)) == .success else { throw StoreError.io(errno: EBUSY) }
	}

	/// One `withFileLock` scope's lock. Used by one thread at a time.
	private final class FileLock: @unchecked Sendable {
		let semaphore: DispatchSemaphore
		private var isHeld = false

		init(_ semaphore: DispatchSemaphore) { self.semaphore = semaphore }

		func take() throws {
			guard !isHeld else { return }
			try LocalStore.wait(for: semaphore)
			isHeld = true
		}

		func release() {
			guard isHeld else { return }
			isHeld = false
			semaphore.signal()
		}
	}

	private func makeReader() throws -> Connection {
		let db = try Connection(path: databasePath)
		try db.execute("PRAGMA query_only = ON")
		return db
	}

	func noteAccess(_ id: Int64) {
		let now = Date().timeIntervalSince1970
		accessTimes.withLock { $0[id] = now }
	}

	func takeAccessTimes() -> [Int64: Double] {
		accessTimes.withLock { times in
			defer { times = [:] }
			return times
		}
	}

	// MARK: Lookups

	/// Returns the item, including tombstones (`state == .deletedPending`).
	public func item(_ id: Int64) throws -> Item? {
		try withReader { try $0.item(id) }
	}

	/// Returns the live child named `name`. Names are compared byte for byte.
	public func lookup(parent: Int64, name: String) throws -> Item? {
		try withReader { try $0.lookup(parent, name) }
	}

	/// Returns live children sorted by name. Pass the last name of the previous page as `after`.
	public func children(of parent: Int64, after: String? = nil, limit: Int = 1_000) throws -> [Item] {
		try withReader { db in
			try db.query(
				"""
				SELECT \(Connection.itemColumns) FROM items
				WHERE parent_id = ? AND state != 3 AND name > ? ORDER BY name LIMIT ?
				""",
				parent, after ?? "", limit, map: Connection.item(from:))
		}
	}

	/// The remote keys of the item and its descendants, tombstones included.
	public func remoteKeys(inSubtreeOf id: Int64) throws -> [String] {
		try withReader { db in
			try db.subtreeIds(id).compactMap { try db.item($0)?.remoteKey }
		}
	}

	/// Returns the slash-separated path from the root, or `""` for the root.
	public func path(of id: Int64) throws -> String? {
		try withReader { try $0.path(id) }
	}
}
