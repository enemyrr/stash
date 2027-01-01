import Foundation
import LocalStore
@testable import S3Client
@testable import SyncEngine
import Testing

private let testBucket: S3Config? = {
	let env = ProcessInfo.processInfo.environment
	guard let endpoint = env["STASH_TEST_S3_ENDPOINT"].flatMap(URL.init(string:)), let bucket = env["STASH_TEST_S3_BUCKET"],
		let accessKey = env["STASH_TEST_S3_ACCESS_KEY"], let secretKey = env["STASH_TEST_S3_SECRET_KEY"]
	else { return nil }
	return S3Config(
		endpoint: endpoint, region: env["STASH_TEST_S3_REGION"] ?? "us-east-1", bucket: bucket, accessKeyId: accessKey,
		secretAccessKey: secretKey, multipart: MultipartPolicy(threshold: 6 << 20, partSize: 5 << 20))
}()

/// The engine against the real bucket set in `STASH_TEST_S3_*`. Writes only under `_stash-core-test/`.
@Suite(.enabled(if: testBucket != nil, "STASH_TEST_S3_* is not set"))
struct BucketTests {
	/// The bigger size is a multipart upload, whose conditions Hetzner ignores and whose ETag changes when copied.
	@Test(.timeLimit(.minutes(5)), arguments: [1_000, 7 << 20])
	func neverOverwritesAnUnseenVersion(size: Int) async throws {
		let client = S3Client(config: try #require(testBucket))
		let directory = FileManager.default.temporaryDirectory.appendingPathComponent("bucket-\(UUID().uuidString)")
		let store = try LocalStore(directory: directory)
		let engine = SyncEngine(store: store, client: client, keys: KeyMapper(cipher: nil))
		var folder = Item.rootId, prefix = ""
		for name in ["_stash-core-test", "engine-\(UUID().uuidString)"] {
			folder = try store.createDirectory(in: folder, name: name).id
			prefix += name + "/"
		}
		func content(_ byte: UInt8) -> Data { Data(repeating: byte, count: size) }
		func runQueue() async throws {
			engine.start()
			while try !store.queuedOperations().isEmpty {
				if let issue = try LocalStore.syncIssue(in: directory) { Issue.record("\(issue)"); break }
				engine.kick()
				try await Task.sleep(for: .milliseconds(100))
			}
			await engine.stop()
		}
		/// First byte of each object below the test's folder, by key.
		func objects() async throws -> [String: UInt8] {
			var result: [String: UInt8] = [:]
			for object in try await settled({ try await client.listAll(prefix: prefix) }).objects where object.size > 0 {
				#expect(object.size == size)
				result[String(object.key.dropFirst(prefix.count))] = try await settled { try await client.get(object.key, range: 0...0) }.first
			}
			return result
		}
		func conflict(_ name: String, _ attempt: Int = 1) -> String { conflictName(for: name, date: Date(), attempt: attempt) }

		do {
			// A retried upload of a new file.
			try await settled { try await client.put(prefix + "a.bin", data: content(1)) }
			let file = try store.createFile(in: folder, name: "a.bin")
			try store.write(file.id, offset: 0, data: content(2))
			let op = try #require(try store.queuedOperations().last)
			_ = try store.markInFlight([op.id])
			try store.fail(op.id, retryAfter: Date())
			try await runQueue()
			#expect(try await objects() == ["a.bin": 2, conflict("a.bin"): 1])

			// An edit of an outdated version.
			try await settled { try await client.put(prefix + "a.bin", data: content(3)) }
			try store.write(file.id, offset: 0, data: content(4))
			try await runQueue()
			#expect(try await objects() == ["a.bin": 4, conflict("a.bin"): 1, conflict("a.bin", 2): 3])

			// A move to a taken name.
			try await settled { try await client.put(prefix + "b.bin", data: content(5)) }
			try store.rename(file.id, to: folder, name: "b.bin")
			try await runQueue()
			#expect(try await objects() == ["b.bin": 4, conflict("b.bin"): 5, conflict("a.bin"): 1, conflict("a.bin", 2): 3])
			let etag = try await settled { try await client.head(prefix + "b.bin").etag }
			#expect(try etag == store.item(file.id)?.remoteEtag)

			// A folder move to a taken folder.
			let source = try store.createDirectory(in: folder, name: "d")
			try store.rename(file.id, to: source.id, name: "x.bin")
			try await runQueue()
			try await settled { try await client.put(prefix + "e/x.bin", data: content(6)) }
			try store.rename(source.id, to: folder, name: "e")
			try await runQueue()
			let moved = try await objects()
			#expect(moved["e/x.bin"] == 4 && moved["e/" + conflict("x.bin")] == 6 && moved["d/x.bin"] == nil)
		} catch {
			await engine.stop()
			try await cleanUp(client, prefix)
			throw error
		}
		try await cleanUp(client, prefix)
		try FileManager.default.removeItem(at: directory)
	}

	private func cleanUp(_ client: S3Client, _ prefix: String) async throws {
		precondition(prefix.hasPrefix("_stash-core-test/engine-"))
		let keys = try await settled { try await client.listAll(prefix: prefix).objects.map(\.key) }
		#expect(try await settled { try await client.deleteObjects(keys + ["_stash-core-test/"]) }.isEmpty)
	}

	/// Repeats a request that is refused. Hetzner refuses some requests at random while a key is new.
	private func settled<T>(_ request: () async throws -> T) async throws -> T {
		for _ in 0..<10 {
			do { return try await request() } catch S3Error.accessDenied {}
			try await Task.sleep(for: .milliseconds(200))
		}
		return try await request()
	}
}
