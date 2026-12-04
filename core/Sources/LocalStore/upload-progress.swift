import Foundation

/// The current upload batch: files with a queued upload, and those uploaded since the queue last ran out of them.
/// Uploads of local-only names don't count; they never run.
public struct UploadProgress: Sendable, Equatable {
	public var pendingFiles: Int
	public var pendingBytes: Int64
	public var uploadedFiles: Int
	public var uploadedBytes: Int64

	public var totalFiles: Int { pendingFiles + uploadedFiles }
	public var totalBytes: Int64 { pendingBytes + uploadedBytes }
}

extension LocalStore {
	/// Reads the upload batch without opening the store for writing, so another process can call it.
	public static func uploadProgress(in directory: URL) throws -> UploadProgress {
		let db = try Connection(path: directory.appendingPathComponent("store.sqlite").path, readOnly: true)
		try db.run("BEGIN")
		defer { try? db.run("COMMIT") }
		var sizes: [Int64: Int64] = [:]
		try db.each("SELECT ops.item_id, ops.key, items.size FROM ops JOIN items ON items.id = ops.item_id WHERE ops.kind = 0") {
			if !isLocalOnlyKey($0.string(1)) { sizes[$0.int64(0)] = $0.int64(2) }
			return true
		}
		var progress = UploadProgress(
			pendingFiles: sizes.count, pendingBytes: sizes.values.reduce(0, +), uploadedFiles: 0, uploadedBytes: 0)
		// The counters of a finished batch stay until the next upload is queued. A store the module hasn't migrated yet
		// has none.
		if progress.pendingFiles > 0,
			let batch = try? db.first("SELECT files, bytes FROM upload_batch", map: { ($0.int(0), $0.int64(1)) })
		{
			(progress.uploadedFiles, progress.uploadedBytes) = batch
		}
		return progress
	}

	/// True while the user has paused uploads. A file in the store directory, so the app can set it while the file
	/// system module runs the engine, and it survives restarts of both.
	public var isUploadPaused: Bool { Self.isUploadPaused(in: directory) }

	public static func isUploadPaused(in directory: URL) -> Bool {
		access(pauseFile(in: directory), F_OK) == 0
	}

	public static func setUploadPaused(_ isPaused: Bool, in directory: URL) throws {
		let path = pauseFile(in: directory)
		if isPaused {
			try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
			let fd = open(path, O_WRONLY | O_CREAT, 0o644)
			guard fd >= 0 else { throw StoreError.io(errno: errno) }
			close(fd)
		} else if unlink(path) != 0, errno != ENOENT {
			throw StoreError.io(errno: errno)
		}
	}

	private static func pauseFile(in directory: URL) -> String {
		directory.appendingPathComponent("uploads-paused").path
	}
}

extension Connection {
	/// Counts an upload of the item toward the current batch.
	func noteUploaded(_ itemId: Int64) throws {
		try run("UPDATE upload_batch SET files = files + 1, bytes = bytes + IFNULL((SELECT size FROM items WHERE id = ?), 0)", itemId)
	}

	/// Starts a new batch when no upload that can run is queued. Call before queueing an upload.
	func startUploadBatchIfIdle() throws {
		guard try first("SELECT 1 FROM upload_batch WHERE files > 0", map: { _ in true }) != nil else { return }
		var isIdle = true
		try each("SELECT key FROM ops WHERE kind = 0") { row in
			isIdle = isLocalOnlyKey(row.string(0))
			return isIdle
		}
		if isIdle { try run("UPDATE upload_batch SET files = 0, bytes = 0") }
	}
}
