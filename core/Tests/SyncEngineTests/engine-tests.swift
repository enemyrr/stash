import Foundation
import LocalStore
@testable import S3Client
@testable import SyncEngine
import Testing

/// The engine against an in-memory bucket, without encryption.
@Suite struct EngineTests {
	let directory = FileManager.default.temporaryDirectory.appendingPathComponent("engine-\(UUID().uuidString)")
	let store: LocalStore
	let engine: SyncEngine
	let bucket: FakeBucket

	init() throws {
		store = try LocalStore(directory: directory)
		let (client, bucket) = FakeS3.client()
		self.bucket = bucket
		engine = SyncEngine(store: store, client: client, keys: KeyMapper(cipher: nil))
	}

	/// Lists `dirId` and waits for it.
	func list(_ dirId: Int64 = Item.rootId) async {
		await engine.ensureListed(dirId, timeout: .seconds(5))
	}

	/// Runs the engine until `done` holds, and waits for it to stop, so the next call can start it again.
	func run(until done: () throws -> Bool) async throws {
		engine.start()
		let deadline = Date().addingTimeInterval(20)
		do {
			while try !done() {
				guard Date() < deadline else { throw SyncEngine.Failure.timedOut }
				engine.kick()
				try await Task.sleep(for: .milliseconds(50))
			}
		} catch {
			await engine.stop()
			throw error
		}
		await engine.stop()
	}

	func runQueue() async throws {
		try await run { try store.queuedOperations().isEmpty }
	}

	func content(_ key: String) -> String? {
		bucket.object(key).map { String(decoding: $0.data, as: UTF8.self) }
	}

	@Test func readsRcloneMtimeAfterListing() async throws {
		bucket.put("a.txt", "a", metadata: ["mtime": "1700000000.5"])
		bucket.put("b.txt", "b")
		await list()
		let a = try #require(try store.lookup(parent: Item.rootId, name: "a.txt"))
		try await run { try store.filesNeedingRemoteMtime(in: Item.rootId).isEmpty }
		#expect(try store.item(a.id)?.mtime == Date(timeIntervalSince1970: 1_700_000_000.5))
		let b = try #require(try store.lookup(parent: Item.rootId, name: "b.txt"))
		#expect(abs(b.mtime.timeIntervalSinceNow) < 60)
	}

	@Test func uploadSendsMtimeAndTouchUpdatesItInPlace() async throws {
		let file = try store.createFile(in: Item.rootId, name: "new.txt")
		try store.write(file.id, offset: 0, data: Data("hello".utf8))
		try store.setMtime(file.id, to: Date(timeIntervalSince1970: 1_600_000_000.25))
		try await runQueue()
		#expect(bucket.object("new.txt")?.metadata["mtime"] == "1600000000.25")

		try store.setMtime(file.id, to: Date(timeIntervalSince1970: 1_500_000_000))
		#expect(try store.queuedOperations().map(\.kind) == [.touch])
		try await runQueue()
		let object = try #require(bucket.object("new.txt"))
		#expect(object.metadata["mtime"] == "1500000000")
		#expect(content("new.txt") == "hello")
		#expect(try store.item(file.id)?.remoteEtag == object.etag)
		#expect(try store.read(file.id, range: 0..<5) == .data(Data("hello".utf8)))
	}

	@Test func editOfAnOutdatedVersionKeepsTheRemoteOneAsConflict() async throws {
		bucket.put("a.txt", "old")
		await list()
		let a = try #require(try store.lookup(parent: Item.rootId, name: "a.txt"))
		try store.fillCache(a.id, offset: 0, data: Data("old".utf8), etag: a.remoteEtag)
		bucket.put("a.txt", "remote")
		try store.write(a.id, offset: 0, data: Data("local".utf8))
		try await runQueue()
		#expect(content("a.txt") == "local")
		let conflict = try #require(bucket.keys.first { $0.hasPrefix("a (conflict") })
		#expect(content(conflict) == "remote")
	}

	@Test func directoryMoveKeepsSourcesThatWereNotCopied() async throws {
		bucket.put("dir/x", "x")
		bucket.put("dir/y", "y")
		await list()
		let dir = try #require(try store.lookup(parent: Item.rootId, name: "dir"))
		bucket.failCopies(from: "dir/y")
		try store.rename(dir.id, to: Item.rootId, name: "moved")
		try await run { try store.queuedOperations().first?.attempts ?? 0 > 0 }
		#expect(bucket.keys == ["dir/y", "moved/x"])
	}

	@Test func directoryDeleteLeavesObjectsTheStoreDoesNotKnow() async throws {
		bucket.put("d/")
		await list()
		let d = try #require(try store.lookup(parent: Item.rootId, name: "d"))
		await list(d.id)
		bucket.put("d/late.txt", "late")
		try store.delete(d.id)
		try await runQueue()
		#expect(bucket.keys == ["d/late.txt"])
	}

	/// The bucket's conflict copies, by content.
	var conflicts: [String?] { bucket.keys.filter { $0.contains("(conflict") }.map(content) }

	func create(_ name: String, in parent: Int64 = Item.rootId, _ content: String) throws -> Item {
		let file = try store.createFile(in: parent, name: name)
		return try store.write(file.id, offset: 0, data: Data(content.utf8))
	}

	@Test func retriedUploadKeepsAnUnseenRemoteFile() async throws {
		bucket.put("a.txt", "remote")
		_ = try create("a.txt", "local")
		// The first attempt failed, as when offline.
		let op = try #require(try store.markInFlight(store.nextBatch(limit: 1).map(\.id)).first)
		try store.fail(op.id, retryAfter: Date())
		try await runQueue()
		#expect(content("a.txt") == "local")
		#expect(conflicts == ["remote"])
	}

	@Test func uploadWithALostReplyIsNotAConflict() async throws {
		bucket.loseReply(toPut: "a.txt")
		let file = try create("a.txt", "local")
		try await runQueue()
		#expect(bucket.keys == ["a.txt"])
		#expect(try store.item(file.id)?.remoteEtag == bucket.object("a.txt")?.etag)
	}

	@Test func editOfAFileDeletedRemotelyUploadsItAgain() async throws {
		let file = try create("a.txt", "old")
		try await runQueue()
		FakeS3.buckets.withLock { $0[bucket.host]!.objects["a.txt"] = nil }
		try store.write(file.id, offset: 0, data: Data("new".utf8))
		try await runQueue()
		#expect(content("a.txt") == "new")
	}

	@Test func moveKeepsAnUnseenFileAtItsDestination() async throws {
		let file = try create("a.txt", "local")
		try await runQueue()
		bucket.put("b.txt", "remote")
		try store.rename(file.id, to: Item.rootId, name: "b.txt")
		try await runQueue()
		#expect(content("a.txt") == nil)
		#expect(content("b.txt") == "local")
		#expect(conflicts == ["remote"])
		#expect(try store.item(file.id)?.remoteEtag == bucket.object("b.txt")?.etag)
		#expect(try store.read(file.id, range: 0..<5) == .data(Data("local".utf8)))
	}

	@Test func moveOfAVersionNotSeenHereDropsTheCachedOne() async throws {
		let file = try create("a.txt", "old")
		try await runQueue()
		bucket.put("a.txt", "new")
		try store.rename(file.id, to: Item.rootId, name: "b.txt")
		try await runQueue()
		#expect(content("b.txt") == "new")
		// Until the next listing the cached version stays tied to its own ETag, so an edit of it can't replace the new one.
		#expect(try store.item(file.id)?.remoteEtag != bucket.object("b.txt")?.etag)
		await list()
		try await run { if case .missing = try store.read(file.id, range: 0..<3) { true } else { false } }
	}

	@Test func firstUploadKeepsAnUnseenFileOfTheSameSizeAndMtime() async throws {
		let file = try create("a.txt", "local")
		try store.setMtime(file.id, to: Date(timeIntervalSince1970: 1_600_000_000))
		bucket.put("a.txt", "other", metadata: ["mtime": "1600000000"])
		try await runQueue()
		#expect(content("a.txt") == "local")
		#expect(conflicts == ["other"])
	}

	@Test func moveWithALostReplyIsNotAConflict() async throws {
		let file = try create("a.txt", "local")
		try await runQueue()
		bucket.loseReply(toPut: "b.txt")
		try store.rename(file.id, to: Item.rootId, name: "b.txt")
		try await runQueue()
		#expect(bucket.keys == ["b.txt"])
	}

	@Test func directoryMoveKeepsUnseenFilesAtItsDestination() async throws {
		let dir = try store.createDirectory(in: Item.rootId, name: "d")
		_ = try create("x.txt", in: dir.id, "local")
		_ = try create("y.txt", in: dir.id, "y")
		try await runQueue()
		bucket.put("e/")
		bucket.put("e/x.txt", "remote")
		try store.rename(dir.id, to: Item.rootId, name: "e")
		try await runQueue()
		#expect(content("e/x.txt") == "local")
		#expect(content("e/y.txt") == "y")
		#expect(conflicts == ["remote"])
		#expect(!bucket.keys.contains { $0.hasPrefix("d/") })
	}

	@Test func failingUploadIsReportedAndOnlyHoldsItsOwnPath() async throws {
		let other = try create("other.txt", "other")
		try await runQueue()
		bucket.denyPuts(to: "bad.txt")
		let bad = try create("bad.txt", "bad")
		try store.rename(other.id, to: Item.rootId, name: "moved.txt")
		try await run { try LocalStore.syncIssue(in: directory) != nil }
		let issue = try #require(try LocalStore.syncIssue(in: directory))
		#expect(issue.kind == .upload && issue.name == "bad.txt" && issue.reason == "The server refused access.")
		#expect(bucket.keys == ["moved.txt"])

		try store.delete(bad.id)
		try await runQueue()
		#expect(try LocalStore.syncIssue(in: directory) == nil)
	}

	@Test func pauseHoldsUploadsAndTheBarriersBehindThem() async throws {
		bucket.put("first.txt", "1")
		bucket.put("last.txt", "2")
		await list()
		try store.delete(try #require(try store.lookup(parent: Item.rootId, name: "first.txt")).id)
		let file = try store.createFile(in: Item.rootId, name: "new.txt")
		try store.write(file.id, offset: 0, data: Data("new".utf8))
		try store.rename(try #require(try store.lookup(parent: Item.rootId, name: "last.txt")).id, to: Item.rootId, name: "moved.txt")
		let dir = try store.createDirectory(in: Item.rootId, name: "dir")
		_ = try create("in.txt", in: dir.id, "in")
		_ = try store.markInFlight(store.nextBatch(limit: 10).filter { $0.kind == .mkdir }.map(\.id)).map { try store.complete($0.id) }
		try store.rename(dir.id, to: Item.rootId, name: "renamed")
		try LocalStore.setUploadPaused(true, in: directory)

		engine.start()
		defer { Task { [engine] in await engine.stop() } }

		// The delete and the move of other files run; the uploads, and the folder's move behind its upload, wait.
		for _ in 0..<10 {
			engine.kick()
			try await Task.sleep(for: .milliseconds(100))
		}
		#expect(bucket.keys == ["moved.txt"])
		#expect(try store.queuedOperations().map(\.kind) == [.upload, .upload, .move])

		// A resume is picked up within the run loop's 2 s tick, without a kick.
		try LocalStore.setUploadPaused(false, in: directory)
		let deadline = Date().addingTimeInterval(4)
		while try !store.queuedOperations().isEmpty {
			guard Date() < deadline else { throw SyncEngine.Failure.timedOut }
			try await Task.sleep(for: .milliseconds(50))
		}
		#expect(bucket.keys == ["moved.txt", "new.txt", "renamed/in.txt"])
	}

	@Test func rcloneMtimeFormat() {
		#expect(SyncEngine.rcloneMtime(Date(timeIntervalSince1970: 1_783_019_161.5)) == "1783019161.5")
		#expect(SyncEngine.rcloneMtime(Date(timeIntervalSince1970: 1_783_019_160)) == "1783019160")
		#expect(SyncEngine.date(rcloneMtime: "1783019161.590893708")?.timeIntervalSince1970 == 1_783_019_161.590893708)
		#expect(SyncEngine.date(rcloneMtime: "nope") == nil)
	}
}
