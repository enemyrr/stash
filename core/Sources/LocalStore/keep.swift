import Foundation

/// Keep on This Mac: kept items and everything below them stay cached. The sync engine downloads them while they fit,
/// and only writes can evict them once fully cached. Partly downloaded files stay evictable.
extension LocalStore {
	public func keepState(_ id: Int64) throws -> KeepState {
		try withReader { db in
			var current: Int64? = id
			while let next = current {
				guard let (parent, keep) = try db.first(
					"SELECT parent_id, keep FROM items WHERE id = ?", next, map: { ($0.optionalInt64(0), $0.bool(1)) })
				else { throw StoreError.notFound }
				if keep { return next == id ? .kept : .inherited }
				current = parent
			}
			return .none
		}
	}

	/// Keeps the item and everything below it cached, or lets it be evicted again.
	/// Throws `noSpace` when the kept files known so far and the dirty data don't fit in the budget together.
	public func setKeep(_ id: Int64, _ keep: Bool) throws {
		try withWriter { db in
			_ = try db.liveItem(id)
			try db.run("UPDATE items SET keep = ? WHERE id = ?", keep, id)
			guard keep else { return }
			let kept = try db.first(
				"""
				WITH RECURSIVE \(Connection.keptItems)
				SELECT coalesce(sum(size), 0) FROM items WHERE id IN kept AND is_dir = 0 AND state IN (0, 4)
				""") { $0.int64(0) } ?? 0
			guard try db.usage(budget: cacheBudget).dirtyBytes + kept <= cacheBudget else { throw StoreError.noSpace }
		}
	}

	/// The directories to list for kept items: live directories below them, and the folders that hold them.
	public func keptDirectories() throws -> [Int64] {
		try withReader { db in
			try db.query(
				"""
				WITH RECURSIVE \(Connection.keptItems)
				SELECT id FROM items WHERE id IN kept AND is_dir = 1 AND state != 3
				UNION SELECT parent_id FROM items WHERE keep = 1 AND state != 3 AND parent_id IS NOT NULL
				"""
			) { $0.int64(0) }
		}
	}

	/// Synced files below kept items that are not fully cached, as many as fit in the budget next to the data that
	/// can't be evicted. The rest wait until there is room.
	public func keptFilesToFetch() throws -> [Item] {
		try withReader { db in
			var room = cacheBudget - (try db.unevictableBytes(except: 0))
			var files: [Item] = []
			try db.each(
				"""
				WITH RECURSIVE \(Connection.keptItems)
				SELECT \(Connection.itemColumns) FROM items
				WHERE id IN kept AND is_dir = 0 AND state IN (0, 4) AND content_state != 2 ORDER BY id
				"""
			) { row in
				let file = Connection.item(from: row)
				if file.size <= room {
					files.append(file)
					room -= file.size
				}
				return true
			}
			return files
		}
	}
}

extension Connection {
	/// A CTE of kept items and their descendants, tombstones included.
	static let keptItems = """
		kept(id) AS (SELECT id FROM items WHERE keep = 1 UNION SELECT items.id FROM items JOIN kept ON items.parent_id = kept.id)
		"""

	/// Cached bytes that eviction for a download can't free: dirty items and fully cached kept items, except `id`.
	/// Dirty bytes come from the `usage` table, so only kept items are read.
	func unevictableBytes(except id: Int64) throws -> Int64 {
		let dirty = try first(
			"SELECT dirty - coalesce((SELECT cached_bytes FROM items WHERE id = ? AND state IN (1, 2)), 0) FROM usage",
			id) { $0.int64(0) } ?? 0
		return try dirty + keptBytes(except: id)
	}

	/// Cached bytes of fully cached kept items that are not dirty, except `id`.
	func keptBytes(except id: Int64 = 0) throws -> Int64 {
		try first(
			"""
			WITH RECURSIVE \(Self.keptItems)
			SELECT coalesce(sum(cached_bytes), 0) FROM items
			WHERE id IN kept AND id != ? AND state NOT IN (1, 2) AND content_state = 2
			""",
			id) { $0.int64(0) } ?? 0
	}
}
