import Foundation

/// The durable operation queue the sync engine drains to S3.
///
/// Ordering: moves and deletes are barriers for the paths they touch. A barrier runs only when every earlier
/// operation on those paths, above or below them, has finished, and later ones there wait for it. Everything else
/// runs in parallel, at most one operation per item, so a failing operation never holds up unrelated ones.
extension LocalStore {
	/// Operations past this many are not looked at until earlier ones finish. Local-only ones don't count: they stay.
	static let maxScannedOperations = 5_000

	/// Returns up to `limit` operations that are ready to run and pass `isEligible`. Does not claim them.
	/// Ones that don't pass still hold back the later operations that depend on them.
	public func nextBatch(
		limit: Int, now: Date = Date(), isEligible: (SyncOperation) -> Bool = { _ in true }
	) throws -> [SyncOperation] {
		guard limit > 0 else { return [] }
		let now = now.timeIntervalSince1970
		return try withReader { db in
			var batch: [SyncOperation] = []
			var busyItems = Set<Int64>()
			var all = PathClaims(), barriers = PathClaims()
			var scanned = 0
			try db.each("SELECT \(Connection.operationColumns), retry_after FROM ops ORDER BY id") { row in
				let op = Connection.operation(from: row)
				// Uploads and mkdirs of local-only items wait here until the item moves out, if ever.
				if !op.kind.isBarrier, isLocalOnlyKey(op.key) { return true }
				let paths = [op.key, op.fromKey].compactMap(\.self)
				let isBlocked = busyItems.contains(op.itemId) || paths.contains(where: (op.kind.isBarrier ? all : barriers).overlaps)
				if !isBlocked, !op.isInFlight, row.double(7) <= now, isEligible(op) { batch.append(op) }
				busyItems.insert(op.itemId)
				for path in paths {
					all.insert(path)
					if op.kind.isBarrier { barriers.insert(path) }
				}
				scanned += 1
				return batch.count < limit && scanned < Self.maxScannedOperations
			}
			return batch
		}
	}

	/// Claims pending operations and returns the ones claimed, with current keys.
	/// An upload is claimed only when its content is fully cached. Its `contentURL` then points to a
	/// stable copy, so later local writes do not change what is being sent.
	/// A failure to claim one operation leaves it pending; the call throws only when nothing was claimed.
	public func markInFlight(_ ids: [Int64]) throws -> [SyncOperation] {
		var claimed: [SyncOperation] = []
		var firstError: (any Error)?
		for id in ids {
			do {
				if let op = try claim(id) { claimed.append(op) }
			} catch {
				firstError = firstError ?? error
			}
		}
		if claimed.isEmpty, let firstError { throw firstError }
		return claimed
	}

	private func claim(_ id: Int64) throws -> SyncOperation? {
		guard let itemId = try withReader({ try $0.operation(id)?.itemId }) else { return nil }
		return try withFileLock(itemId) {
			try withWriter { db -> SyncOperation? in
				guard let op = try db.operation(id), !op.isInFlight else { return nil }
				var contentURL: URL?
				var baseEtag: String?
				if op.kind == .upload {
					let info = try db.cacheInfo(op.itemId)
					guard info.isFullyResident else { return nil }
					contentURL = try snapshotContent(info, opId: id)
					baseEtag = info.remoteEtag
				}
				try db.run("UPDATE ops SET state = 1 WHERE id = ?", id)
				var claimed = try db.operation(id)
				claimed?.contentURL = contentURL
				claimed?.baseEtag = baseEtag
				return claimed
			}
		}
	}

	/// Records that the operation reached S3. `etag` is the new object's ETag for uploads, touches, and moves of one file.
	public func complete(_ opId: Int64, etag: String? = nil) throws {
		try withWriter { db in
			guard let op = try db.operation(opId) else { return }
			try db.run("DELETE FROM ops WHERE id = ?", opId)
			db.unlinkAfterCommit(stagingFile(opId))
			let now = Date().timeIntervalSince1970

			switch op.kind {
			case .upload, .mkdir:
				if op.kind == .upload { try db.noteUploaded(op.itemId) }
				// Uploads send the item's mtime, so the new version's metadata mtime is known.
				try db.run(
					"UPDATE items SET remote_key = ?1, remote_etag = ?2, meta_etag = ?2, synced_at = ?3 WHERE id = ?4",
					op.key, etag, now, op.itemId)
				guard let item = try db.item(op.itemId), item.state.isDirty else { return }
				let isSettled = try db.first(
					"SELECT 1 FROM ops WHERE item_id = ? AND kind IN (0, 1) LIMIT 1", op.itemId) { _ in true } == nil
				if op.kind == .upload {
					// The upload sent fully cached content, so every block is now local data of a known version.
					let info = try db.cacheInfo(op.itemId)
					var blocks = BlockBitmap()
					for block in 0..<info.blockCount where info.isPresent(block) { blocks[block] = true }
					try db.saveCache(
						info, blocks: blocks, size: info.size, remoteSize: isSettled ? info.size : info.remoteSize,
						cacheEtag: etag)
				}
				if isSettled { try db.run("UPDATE items SET state = 0 WHERE id = ?", op.itemId) }
			case .move:
				try db.moveRemoteKeys(from: op.fromKey ?? "", to: op.key, now: now)
				if let etag { try db.noteSameContent(op.itemId, etag: etag, now: now) }
				try db.run("UPDATE items SET state = 0 WHERE id = ? AND state = 4", op.itemId)
				try db.markListingStale(forKey: op.fromKey ?? "", now: now)
				try db.markListingStale(forKey: op.key, now: now)
			case .delete:
				try db.markListingStale(forKey: op.key, now: now)
				if let item = try db.item(op.itemId), item.state == .deletedPending {
					try purgeSubtree(db, item.id)
				}
			case .touch:
				// The copy made a new version of the same content: the cache stays current.
				if let etag { try db.noteSameContent(op.itemId, etag: etag, now: now) }
			}
		}
	}

	/// Returns the operation to pending. It will not be offered again before `retryAfter`.
	/// `reason` is shown to the user when the operation keeps failing.
	public func fail(_ opId: Int64, retryAfter: Date, reason: String? = nil) throws {
		try withWriter { db in
			try db.run(
				"UPDATE ops SET state = 0, attempts = attempts + 1, retry_after = ?, error = ? WHERE id = ?",
				retryAfter.timeIntervalSince1970, reason, opId)
			try db.dropContentOpsOfTombstones()
			db.unlinkAfterCommit(stagingFile(opId))
		}
	}

	/// Every queued operation, in order.
	public func queuedOperations() throws -> [SyncOperation] {
		try withReader { db in
			try db.query("SELECT \(Connection.operationColumns) FROM ops ORDER BY id", map: Connection.operation(from:))
		}
	}

	private func stagingFile(_ opId: Int64) -> String { stagingPath + "/upload-" + String(opId) }

	/// Clones the cache file (APFS copy-on-write, copy elsewhere) to the staging area.
	/// A file that was never written to has no cache file and gets one, because completing the upload marks its blocks
	/// cached. When written content has no cache file, this throws instead of sending zeros.
	private func snapshotContent(_ info: CacheInfo, opId: Int64) throws -> URL {
		let path = stagingFile(opId), cached = cacheFile(info.id)
		unlink(path)
		if access(cached, F_OK) != 0 {
			guard errno == ENOENT else { throw StoreError.io(errno: errno) }
			guard info.cachedBytes == 0 else { throw StoreError.contentMissing }
			try writeCacheFile(info.id) { _ in }
		}
		guard copyfile(cached, path, nil, copyfile_flags_t(COPYFILE_CLONE)) == 0,
			Darwin.truncate(path, off_t(info.size)) == 0
		else { throw StoreError.io(errno: errno) }
		return URL(fileURLWithPath: path)
	}
}

/// Paths of queued operations. Two paths overlap when they are equal or one is above the other.
private struct PathClaims {
	private var paths = Set<Substring>()
	private var ancestors = Set<Substring>()

	mutating func insert(_ key: String) {
		let path = Self.path(key)
		paths.insert(path)
		ancestors.formUnion(Self.ancestors(of: path))
	}

	func overlaps(_ key: String) -> Bool {
		let path = Self.path(key)
		return paths.contains(path) || ancestors.contains(path) || Self.ancestors(of: path).contains(where: paths.contains)
	}

	private static func path(_ key: String) -> Substring { key.hasSuffix("/") ? key.dropLast() : Substring(key) }

	private static func ancestors(of path: Substring) -> [Substring] {
		path.indices.filter { path[$0] == "/" }.map { path[..<$0] }
	}
}

extension Connection {
	static let operationColumns = "id, kind, item_id, key, from_key, attempts, state"

	static func operation(from row: Row) -> SyncOperation {
		SyncOperation(
			id: row.int64(0), kind: OperationKind(rawValue: row.int(1)) ?? .upload, itemId: row.int64(2),
			key: row.string(3), fromKey: row.optionalString(4), attempts: row.int(5), isInFlight: row.int(6) == 1)
	}

	func operation(_ id: Int64) throws -> SyncOperation? {
		try first("SELECT \(Self.operationColumns) FROM ops WHERE id = ?", id, map: Self.operation(from:))
	}

	/// Appends an operation, coalescing with what is already queued:
	/// - an upload joins a pending upload of the same item, which reads the latest content when it runs;
	/// - a move right after a pending move of the same item extends it, or cancels it on a round trip.
	func enqueue(_ kind: OperationKind, itemId: Int64, key: String, fromKey: String? = nil) throws {
		switch kind {
		case .upload, .touch:
			let isQueued = try first(
				"SELECT 1 FROM ops WHERE item_id = ? AND kind = ? AND state = 0 LIMIT 1", itemId, kind.rawValue) { _ in true } != nil
			if isQueued { return }
		case .move:
			// A move that was tried may have moved part of a prefix; retargeting it would split the subtree.
			if let last = try first("SELECT \(Self.operationColumns) FROM ops ORDER BY id DESC LIMIT 1", map: Self.operation(from:)),
				last.kind == .move, !last.isInFlight, last.attempts == 0, last.itemId == itemId, last.key == fromKey
			{
				// A new row, so a claim of the old one, chosen for its old paths, finds nothing.
				try run("DELETE FROM ops WHERE id = ?", last.id)
				if last.fromKey != key { try enqueue(.move, itemId: itemId, key: key, fromKey: last.fromKey) }
				return
			}
		case .mkdir, .delete:
			break
		}
		if kind == .upload { try startUploadBatchIfIdle() }
		try run("INSERT INTO ops (kind, item_id, key, from_key) VALUES (?, ?, ?, ?)", kind.rawValue, itemId, key, fromKey)
	}

	/// Moves the subtree's pending operations to the end of the queue and rewrites keys under `oldPrefix`.
	/// `contentOnly` leaves moves and deletes in place.
	func requeuePendingOps(under id: Int64, replacingPrefix oldPrefix: String, with newPrefix: String, contentOnly: Bool = false) throws {
		var ops: [SyncOperation] = []
		for itemId in try subtreeIds(id) {
			ops += try query(
				"SELECT \(Self.operationColumns) FROM ops WHERE item_id = ? AND state = 0", itemId, map: Self.operation(from:))
		}
		if contentOnly { ops.removeAll { $0.kind.isBarrier } }
		try requeue(ops, replacingPrefix: oldPrefix, with: newPrefix)
	}

	/// Moves pending operations to the end of the queue, keeping their order.
	func requeue(_ ops: [SyncOperation], replacingPrefix oldPrefix: String? = nil, with newPrefix: String? = nil) throws {
		for op in ops.sorted(by: { $0.id < $1.id }) {
			var key = op.key
			if let oldPrefix, let newPrefix, key.utf8.starts(with: oldPrefix.utf8) {
				key = newPrefix + String(decoding: key.utf8.dropFirst(oldPrefix.utf8.count), as: UTF8.self)
			}
			try run(
				"""
				INSERT INTO ops (kind, item_id, key, from_key, attempts, retry_after, error)
				SELECT kind, item_id, ?, from_key, attempts, retry_after, error FROM ops WHERE id = ?
				""",
				key, op.id)
			try run("DELETE FROM ops WHERE id = ?", op.id)
		}
	}

	/// Points `remote_key`s at their new location after a server-side move.
	func moveRemoteKeys(from: String, to: String, now: Double) throws {
		if from.hasSuffix("/") {
			let upperBound = String(from.dropLast()) + "0"  // "0" sorts right after "/"
			try run(
				"""
				UPDATE items SET remote_key = ?2 || substr(remote_key, length(?1) + 1), synced_at = ?4
				WHERE remote_key >= ?1 AND remote_key < ?3
				""",
				from, to, upperBound, now)
		} else {
			try run("UPDATE items SET remote_key = ?, synced_at = ? WHERE remote_key = ?", to, now, from)
		}
	}

	/// Records a new remote version with the same content, so what is cached stays current.
	func noteSameContent(_ id: Int64, etag: String, now: Double) throws {
		try run(
			"""
			UPDATE items SET cache_etag = CASE WHEN cache_etag = remote_etag THEN ?1 ELSE cache_etag END,
				remote_etag = ?1, meta_etag = CASE WHEN meta_etag = remote_etag THEN ?1 ELSE meta_etag END, synced_at = ?2
			WHERE id = ?3
			""",
			etag, now, id)
	}

	/// Listings of the directory holding `key` that started before `now` predate this change.
	func markListingStale(forKey key: String, now: Double) throws {
		let path = key.hasSuffix("/") ? key.dropLast() : Substring(key)
		let parent = path.lastIndex(of: "/").map { String(path[...$0]) } ?? ""
		try run("UPDATE items SET synced_at = ? WHERE remote_key = ? AND is_dir = 1 AND state != 3", now, parent)
	}

	/// Uploads and mkdirs of deleted items can never run. The queued delete covers them.
	func dropContentOpsOfTombstones() throws {
		try run(
			"""
			DELETE FROM ops WHERE kind IN (0, 1) AND state = 0
				AND EXISTS (SELECT 1 FROM items WHERE items.id = ops.item_id AND state = 3)
			""")
	}
}
