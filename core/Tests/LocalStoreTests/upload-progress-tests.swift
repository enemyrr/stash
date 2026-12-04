import Foundation
import Testing
@testable import LocalStore

@Suite struct UploadProgressTests {
	/// Uploads the first ready operation, as the sync engine would.
	func uploadOne(_ store: LocalStore) throws {
		let op = try #require(try store.markInFlight(store.nextBatch(limit: 1).map(\.id)).first)
		try store.complete(op.id, etag: "etag-\(op.id)")
	}

	@Test func batchCountsFilesAndBytesUntilTheQueueEmpties() throws {
		let dir = makeDirectory()
		defer { removeDirectory(dir) }
		let store = try LocalStore(directory: dir)

		for (name, size) in [("a", 10), ("b", 20), (".DS_Store", 5)] {
			let file = try store.createFile(in: Item.rootId, name: name)
			try store.write(file.id, offset: 0, data: bytes(1, size))
		}
		#expect(try LocalStore.uploadProgress(in: dir) == UploadProgress(pendingFiles: 2, pendingBytes: 30, uploadedFiles: 0, uploadedBytes: 0))

		try uploadOne(store)
		#expect(try LocalStore.uploadProgress(in: dir) == UploadProgress(pendingFiles: 1, pendingBytes: 20, uploadedFiles: 1, uploadedBytes: 10))

		// A file queued mid-batch joins it.
		let c = try store.createFile(in: Item.rootId, name: "c")
		try store.write(c.id, offset: 0, data: bytes(1, 7))
		#expect(try LocalStore.uploadProgress(in: dir).totalBytes == 37)

		try syncAll(store)
		#expect(try LocalStore.uploadProgress(in: dir) == UploadProgress(pendingFiles: 0, pendingBytes: 0, uploadedFiles: 0, uploadedBytes: 0))

		// The next upload starts a new batch.
		let d = try store.createFile(in: Item.rootId, name: "d")
		try store.write(d.id, offset: 0, data: bytes(1, 3))
		let e = try store.createFile(in: Item.rootId, name: "e")
		try store.write(e.id, offset: 0, data: bytes(1, 4))
		try uploadOne(store)
		#expect(try LocalStore.uploadProgress(in: dir) == UploadProgress(pendingFiles: 1, pendingBytes: 4, uploadedFiles: 1, uploadedBytes: 3))
	}

	@Test func pauseFlagSurvivesReopening() throws {
		let dir = makeDirectory()
		defer { removeDirectory(dir) }
		#expect(!LocalStore.isUploadPaused(in: dir))
		try LocalStore.setUploadPaused(true, in: dir)
		try LocalStore.setUploadPaused(true, in: dir)
		#expect(try LocalStore(directory: dir).isUploadPaused)
		try LocalStore.setUploadPaused(false, in: dir)
		try LocalStore.setUploadPaused(false, in: dir)
		#expect(!LocalStore.isUploadPaused(in: dir))
	}
}
