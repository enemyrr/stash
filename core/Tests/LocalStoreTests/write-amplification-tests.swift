import Foundation
import Testing
@testable import LocalStore

/// Counts SQLite commits and syncs, and LocalStore's own file syncs, over the life of small files.
@Suite(.serialized) struct WriteAmplificationTests {
	struct Counts: CustomStringConvertible {
		var commits = 0.0, walSyncs = 0.0, databaseSyncs = 0.0, fileFullSyncs = 0.0, fileBarriers = 0.0
		var walKiB = 0.0, databaseKiB = 0.0

		/// Every sync that drains the drive's write cache. SQLite runs with `fullfsync`, so its syncs all do.
		var fullSyncs: Double { walSyncs + databaseSyncs + fileFullSyncs }

		var description: String {
			String(
				format: "commits %.2f, full syncs %.2f (WAL %.2f, db %.2f, files %.2f), file barriers %.2f, WAL %.1f KiB, db %.1f KiB",
				commits, fullSyncs, walSyncs, databaseSyncs, fileFullSyncs, fileBarriers, walKiB, databaseKiB)
		}
	}

	/// Runs `body` and returns its counts divided by `files`.
	func measure(files: Int, _ body: () throws -> Void) throws -> Counts {
		let sqlite = SQLiteStats(), cache = SyncStats()
		try SQLiteStats.$current.withValue(sqlite) {
			try SyncStats.$current.withValue(cache, operation: body)
		}
		let n = Double(files)
		return Counts(
			commits: Double(sqlite.commits.load(ordering: .relaxed)) / n,
			walSyncs: Double(sqlite.walSyncs.load(ordering: .relaxed)) / n,
			databaseSyncs: Double(sqlite.databaseSyncs.load(ordering: .relaxed)) / n,
			fileFullSyncs: Double(cache.fullSyncs.load(ordering: .relaxed)) / n,
			fileBarriers: Double(cache.barrierSyncs.load(ordering: .relaxed)) / n,
			walKiB: Double(sqlite.walBytes.load(ordering: .relaxed)) / n / 1024,
			databaseKiB: Double(sqlite.databaseBytes.load(ordering: .relaxed)) / n / 1024)
	}

	/// What Finder and the sync engine do per copied file: create, write on close, set the mtime,
	/// claim the upload, complete it.
	func copyAndUpload(files: Int) throws -> Counts {
		CountingVFS.install()
		let dir = makeDirectory()
		defer { removeDirectory(dir) }
		let store = try LocalStore(directory: dir)
		return try measure(files: files) {
			for index in 0..<files {
				let file = try store.createFile(in: Item.rootId, name: "f\(index)")
				try store.write(file.id, offset: 0, data: bytes(1, 10_000))
				try store.setMtime(file.id, to: Date(timeIntervalSince1970: 1_700_000_000))
				for op in try store.markInFlight(store.nextBatch(limit: 1).map(\.id)) {
					try store.complete(op.id, etag: "etag-\(op.id)")
				}
			}
		}
	}

	/// Reads of small remote files: one block fetched into the cache each.
	func fetch(files: Int) throws -> Counts {
		CountingVFS.install()
		let dir = makeDirectory()
		defer { removeDirectory(dir) }
		let store = try LocalStore(directory: dir)
		try listRoot(store, (0..<files).map { RemoteEntry(key: "r\($0)", size: 10_000, etag: "e\($0)") })
		let items = try store.children(of: Item.rootId, limit: files)
		return try measure(files: files) {
			for item in items {
				try store.fillCache(item.id, offset: 0, data: bytes(2, 10_000), etag: item.remoteEtag)
			}
		}
	}

	@Test func smallFileLife() throws {
		let one = try copyAndUpload(files: 1)
		let many = try copyAndUpload(files: 1_000)
		let fetched = try fetch(files: 1_000)
		print("copy and upload, 1 file: \(one)")
		print("copy and upload, per file of 1000: \(many)")
		print("fetch, per file of 1000: \(fetched)")

		// Create and mtime commit unsynced; the write's commit syncs them and its barriered cache data.
		#expect(one.commits == 5)
		#expect(one.fullSyncs == 3)
		#expect(one.fileBarriers == 1)
		#expect(many.fullSyncs < 3.2)
		#expect(fetched.fullSyncs < 1.1)
	}

	@Test func syncMakesUnsyncedCommitsDurable() throws {
		CountingVFS.install()
		let dir = makeDirectory()
		defer { removeDirectory(dir) }
		let store = try LocalStore(directory: dir)

		let created = try measure(files: 1) { _ = try store.createFile(in: Item.rootId, name: "f") }
		#expect(created.commits == 1)
		#expect(created.walSyncs == 0)
		let synced = try measure(files: 1) { try store.sync() }
		#expect(synced.fileFullSyncs == 1)
		// The next durable commit syncs again.
		let file = try #require(try store.root("f"))
		let written = try measure(files: 1) { try store.write(file.id, offset: 0, data: bytes(1, 10)) }
		#expect(written.commits == 1)
		#expect(written.walSyncs == 1)
	}
}
