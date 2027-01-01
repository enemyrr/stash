import Foundation
import LocalStore
import RcloneCrypt
import S3Client
import os

/// Keeps one drive's `LocalStore` in sync with its bucket in the background: lists directories,
/// drains the operation queue, and downloads file content on request.
///
/// The file system reaches the network only through `ensureListed`, `fetch`, and `ensureResident`, which wait a bounded time.
/// Every failure is retried later; nothing here blocks a caller indefinitely.
public final class SyncEngine: Sendable {
	public enum Failure: Error {
		case timedOut
		case offline
		case notUploaded
		case missingContent
		case deleteFailed(count: Int)
		case moveIncomplete(count: Int)
	}

	public let store: LocalStore
	let client: S3Client
	let keys: KeyMapper
	let shouldDeferUpload: @Sendable (Int64) -> Bool
	private let state = OSAllocatedUnfairLock(initialState: State())
	private static let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "StashCore", category: "sync")

	static let maxOperations = 4
	/// Unit of content download. Small enough that a slow but working network shows progress within `stall`.
	static let chunkSize: Int64 = 2 << 20
	static let fetchWindow = 4
	/// A visited directory is listed again when its listing is older than this.
	static let listingTTL: TimeInterval = 15
	/// Directories not visited for this long are no longer refreshed.
	static let visitWindow: TimeInterval = 600
	static let maxRetryDelay: TimeInterval = 60
	/// HEAD requests in flight per directory when reading modification times.
	static let mtimeConcurrency = 8
	/// Kept items are listed and downloaded again this often, to pick up remote changes in folders nobody visits.
	static let keepInterval: TimeInterval = 300
	/// A download of a kept file fails after this long without a chunk arriving.
	static let keepStall: Duration = .seconds(30)

	private struct ChunkKey: Hashable {
		let id: Int64
		let index: Int64
		let etag: String?
	}

	private struct State: Sendable {
		var loop: Task<Void, Never>?
		var isKicked = false
		var workers: [Int64: Task<Void, Never>] = [:]
		var mtimeFetches: Set<Int64> = []
		var listings: [Int64: Task<Void, any Error>] = [:]
		var chunks: [ChunkKey: Task<Void, any Error>] = [:]
		/// When a chunk of the file last arrived.
		var progress: [Int64: ContinuousClock.Instant] = [:]
		/// rclone crypt file headers by item, with the version they belong to.
		var headers: [Int64: (etag: String?, data: Data)] = [:]
		var listedAt: [Int64: Date] = [:]
		var visitedAt: [Int64: Date] = [:]
		var isOffline = false
		var keeping: Task<Void, Never>?
		var isKeepDue = false
	}

	/// `shouldDeferUpload` holds back uploads of files that are still being written.
	public init(
		store: LocalStore, client: S3Client, keys: KeyMapper,
		shouldDeferUpload: @escaping @Sendable (Int64) -> Bool = { _ in false }
	) {
		self.store = store
		self.client = client
		self.keys = keys
		self.shouldDeferUpload = shouldDeferUpload
	}

	/// True after a network failure, until the next successful request.
	public var isOffline: Bool { state.withLock { $0.isOffline } }

	public func start() {
		state.withLock { state in
			guard state.loop == nil else { return }
			state.loop = Task.detached { [self] in await runLoop() }
		}
	}

	/// Returns once no operation is running, so the store can be closed and reopened without a stale upload landing later.
	public func stop() async {
		let loop = state.withLock { state in
			defer { state.loop = nil }
			return state.loop
		}
		loop?.cancel()
		await loop?.value
		let keeping = state.withLock { $0.keeping }
		keeping?.cancel()
		await keeping?.value
		let workers = state.withLock { Array($0.workers.values) }
		for worker in workers { worker.cancel() }
		for worker in workers { await worker.value }
	}

	/// Runs queued operations now instead of at the next tick.
	public func kick() {
		state.withLock { $0.isKicked = true }
	}

	private func runLoop() async {
		var refreshedAt = Date.distantPast
		var keptAt = Date.distantPast
		while !Task.isCancelled {
			startReadyOperations()
			if Date().timeIntervalSince(refreshedAt) >= Self.listingTTL {
				refreshedAt = Date()
				refreshVisitedDirectories()
			}
			if Date().timeIntervalSince(keptAt) >= Self.keepInterval {
				keptAt = Date()
				downloadKept()
			}
			for _ in 0..<8 where !state.withLock({ $0.isKicked }) {
				try? await Task.sleep(for: .milliseconds(250))
			}
			state.withLock { $0.isKicked = false }
		}
	}

	// MARK: Listing

	/// Lists the directory in the background when its listing is stale, and keeps it fresh while it is visited.
	public func requestListing(_ dirId: Int64) {
		let isDue = state.withLock { state in
			state.visitedAt[dirId] = Date()
			return Date().timeIntervalSince(state.listedAt[dirId] ?? .distantPast) >= Self.listingTTL
		}
		if isDue { startListing(dirId) }
	}

	/// Like `requestListing`, but waits at most `timeout` for the listing when nothing is known about the directory yet.
	public func ensureListed(_ dirId: Int64, timeout: Duration) async {
		requestListing(dirId)
		let isUnknown = state.withLock { $0.listedAt[dirId] == nil && !$0.isOffline }
		guard isUnknown, (try? store.children(of: dirId, limit: 1).isEmpty) == true else { return }
		try? await Self.wait(for: startListing(dirId), timeout: timeout)
	}

	/// True when the directory was listed since the engine started, so its local children are complete.
	public func hasListed(_ dirId: Int64) -> Bool {
		state.withLock { $0.listedAt[dirId] != nil }
	}

	@discardableResult
	private func startListing(_ dirId: Int64) -> Task<Void, any Error> {
		state.withLock { state in
			if let task = state.listings[dirId] { return task }
			let task = Task<Void, any Error>.detached { [self] in
				await list(dirId)
				self.state.withLock { _ = $0.listings.removeValue(forKey: dirId) }
			}
			state.listings[dirId] = task
			return task
		}
	}

	private func refreshVisitedDirectories() {
		let now = Date()
		let due = state.withLock { state in
			state.visitedAt.filter { now.timeIntervalSince($0.value) < Self.visitWindow }.keys.filter {
				now.timeIntervalSince(state.listedAt[$0] ?? .distantPast) >= Self.listingTTL
			}
		}
		for dirId in due { startListing(dirId) }
	}

	private func list(_ dirId: Int64) async {
		do {
			guard let dir = try store.item(dirId), dir.isDirectory, dir.state != .deletedPending else { return }
			let listedAt = Date()
			// A directory that never reached the bucket has nothing to list.
			if let prefix = dir.remoteKey {
				let remotePrefix = keys.remoteKey(prefix)
				let result = try await client.listAll(prefix: remotePrefix.isEmpty ? nil : remotePrefix, delimiter: "/")
				let entries = keys.entries(result, prefix: prefix, listedAt: listedAt)
				let protected = try store.children(of: dirId, limit: .max).map(\.id).filter(shouldDeferUpload)
				try store.applyRemoteListing(dirId, entries: entries, listedAt: listedAt, protected: Set(protected))
				noteSuccess()
				startMtimeFetch(dirId)
			}
			state.withLock { $0.listedAt[dirId] = listedAt }
			// A running pass fetches what this listing added once its own listings are done.
			if state.withLock({ $0.keeping == nil }), try store.keepState(dirId) != .none { downloadKept() }
		} catch {
			noteFailure(error, "List")
		}
	}

	/// Reads the rclone modification times of the directory's files with HEAD, in the background.
	/// Until then they show the upload time from the listing.
	private func startMtimeFetch(_ dirId: Int64) {
		guard state.withLock({ $0.mtimeFetches.insert(dirId).inserted }) else { return }
		Task.detached { [self] in
			defer { self.state.withLock { _ = $0.mtimeFetches.remove(dirId) } }
			let files = (try? store.filesNeedingRemoteMtime(in: dirId)) ?? []
			await withTaskGroup(of: Void.self) { group in
				for (index, file) in files.enumerated() {
					if index >= Self.mtimeConcurrency { await group.next() }
					group.addTask { await self.fetchMtime(file) }
				}
			}
		}
	}

	private func fetchMtime(_ file: Item) async {
		guard !isOffline, let key = file.remoteKey, let etag = file.remoteEtag else { return }
		do {
			let info = try await client.head(keys.remoteKey(key))
			guard info.etag == etag else { return }
			try store.setRemoteMtime(file.id, etag: etag, mtime: info.metadata["mtime"].flatMap(Self.date(rcloneMtime:)))
			noteSuccess()
		} catch {
			noteFailure(error, "Head")
		}
	}

	/// rclone's `X-Amz-Meta-Mtime`: seconds since the epoch as a decimal string, such as `1783019161.590893708`.
	static func rcloneMtime(_ date: Date) -> String {
		var string = String(format: "%.6f", date.timeIntervalSince1970)
		while string.hasSuffix("0") { string.removeLast() }
		if string.hasSuffix(".") { string.removeLast() }
		return string
	}

	static func date(rcloneMtime string: String) -> Date? {
		Double(string).flatMap { $0.isFinite ? Date(timeIntervalSince1970: $0) : nil }
	}

	// MARK: Content

	/// Caches `range` of a file, fetching its missing chunks at most `fetchWindow` at a time. Waits while chunks keep
	/// arriving: throws `timedOut` after `stall` without one, and `offline` at once while offline, so callers such as
	/// thumbnailers don't queue up behind the network. Fetches still running when this throws finish in the background.
	/// Throws `CancellationError` instead of starting more chunks once the task is cancelled.
	public func fetch(_ id: Int64, range: Range<Int64>, stall: Duration) async throws {
		let start = ContinuousClock.now
		var running: [Task<Void, any Error>] = []
		for index in Self.chunks(range) {
			try Task.checkCancellation()
			if let task = try startChunk(id, index) { running.append(task) }
			if running.count >= Self.fetchWindow { try await wait(for: running.removeFirst(), id, since: start, stall: stall) }
		}
		for task in running { try await wait(for: task, id, since: start, stall: stall) }
	}

	/// Like `fetch` for the whole file.
	public func ensureResident(_ id: Int64, stall: Duration) async throws {
		guard let item = try store.item(id), !item.isDirectory else { return }
		try await fetch(id, range: 0..<item.size, stall: stall)
	}

	/// Starts fetching `range` in the background, for read-ahead. Does nothing while offline.
	public func prefetch(_ id: Int64, range: Range<Int64>) {
		for index in Self.chunks(range) { _ = try? startChunk(id, index) }
	}

	private static func chunks(_ range: Range<Int64>) -> Range<Int64> {
		range.isEmpty ? 0..<0 : range.lowerBound / chunkSize..<(range.upperBound - 1) / chunkSize + 1
	}

	/// Starts fetching the missing blocks of chunk `index`, or returns the fetch already underway.
	/// Returns nil when the chunk is cached.
	private func startChunk(_ id: Int64, _ index: Int64) throws -> Task<Void, any Error>? {
		let (missing, etag) = try store.missingRanges(id, in: index * Self.chunkSize..<(index + 1) * Self.chunkSize)
		guard let first = missing.first, let last = missing.last else { return nil }
		let key = ChunkKey(id: id, index: index, etag: etag)
		return try state.withLock { state in
			if let task = state.chunks[key] { return task }
			guard !state.isOffline else { throw Failure.offline }
			let task = Task<Void, any Error>.detached { [self] in
				defer { self.state.withLock { _ = $0.chunks.removeValue(forKey: key) } }
				do {
					let started = ContinuousClock.now
					try await download(id, first.lowerBound..<last.upperBound, etag: etag)
					Self.log.debug("Fetched \(id) chunk \(index) in \(ContinuousClock.now - started, privacy: .public)")
					self.state.withLock { $0.progress[id] = .now }
					noteSuccess()
				} catch {
					noteFailure(error, "Download")
					throw error
				}
			}
			state.chunks[key] = task
			return task
		}
	}

	/// Waits for `task` while the file's chunks keep arriving.
	private func wait(for task: Task<Void, any Error>, _ id: Int64, since start: ContinuousClock.Instant, stall: Duration) async throws {
		while true {
			let deadline = max(start, state.withLock { $0.progress[id] } ?? start) + stall
			guard deadline > .now else { throw Failure.timedOut }
			do {
				return try await Self.wait(for: task, timeout: deadline - .now)
			} catch Failure.timedOut {}
		}
	}

	/// Fetches block-aligned `range` of remote version `etag` with a Range GET and caches it.
	/// rclone crypt needs the file's 32-byte header too; it is fetched once per version, alongside the first chunk.
	private func download(_ id: Int64, _ range: Range<Int64>, etag: String?) async throws {
		guard let item = try store.item(id), !item.isDirectory else { return }
		guard let plainKey = item.remoteKey else { throw Failure.notUploaded }
		let key = keys.remoteKey(plainKey)
		let data: Data
		if let cipher = keys.cipher {
			guard let span = RcloneCipher.contentRange(plainOffset: range.lowerBound, length: Int64(range.count), plainSize: item.size)
			else { return }
			let end = span.encryptedOffset + span.encryptedLength - 1
			let headerSize = Int64(RcloneCipher.headerSize)
			var header = state.withLock { $0.headers[id] }.flatMap { $0.etag == etag ? $0.data : nil }
			let blocks: Data
			if header == nil, span.firstBlock == 0 {
				let bytes = try await client.get(key, range: 0...end, ifMatch: etag)
				header = bytes.prefix(Int(headerSize))
				blocks = bytes.dropFirst(Int(headerSize))
			} else {
				let needsHeader = header == nil
				async let fetchedHeader = needsHeader ? client.get(key, range: 0...headerSize - 1, ifMatch: etag) : nil
				blocks = try await client.get(key, range: span.encryptedOffset...end, ifMatch: etag)
				if let fetched = try await fetchedHeader { header = fetched }
			}
			let fileHeader = Data(header ?? Data())
			state.withLock { $0.headers[id] = (etag, fileHeader) }
			data = try cipher.decrypt(range: span, header: fileHeader, blocks: Data(blocks))
		} else {
			data = try await client.get(key, range: range.lowerBound...range.upperBound - 1, ifMatch: etag)
		}
		// False when a listing replaced the version meanwhile; the next read starts over.
		try store.fillCache(id, offset: range.lowerBound, data: data, etag: etag)
	}

	// MARK: Keep

	/// Downloads everything below kept items in the background: lists their directories, including ones found on
	/// the way, then fetches the files that aren't fully cached. A call while a pass runs starts another one after it.
	public func downloadKept() {
		state.withLock { state in
			state.isKeepDue = true
			guard state.keeping == nil else { return }
			state.keeping = Task.detached { [self] in
				while self.state.withLock({ state in
					defer { state.isKeepDue = false }
					if !state.isKeepDue || Task.isCancelled { state.keeping = nil }
					return state.keeping != nil
				}) {
					await keepPass()
				}
			}
		}
	}

	private func keepPass() async {
		do {
			var listed = Set<Int64>()
			while !Task.isCancelled {
				let due = try store.keptDirectories().filter { listed.insert($0).inserted }
				if due.isEmpty { break }
				for dirId in due where !Task.isCancelled
					&& Date().timeIntervalSince(state.withLock { $0.listedAt[dirId] } ?? .distantPast) >= Self.listingTTL
				{
					_ = await startListing(dirId).result
				}
			}
			for file in try store.keptFilesToFetch() where !Task.isCancelled {
				do {
					try await fetch(file.id, range: 0..<file.size, stall: Self.keepStall)
				} catch is CancellationError {
					return
				} catch Failure.offline {
					return
				} catch {
					Self.log.error("Keeping \(file.id) failed: \(String(describing: error), privacy: .public)")
				}
			}
		} catch {
			Self.log.error("Keep failed: \(String(describing: error), privacy: .public)")
		}
	}

	// MARK: Operations

	private func startReadyOperations() {
		let free = Self.maxOperations - state.withLock { $0.workers.count }
		guard free > 0 else { return }
		// While uploads are paused only moves and deletes start, except those that wait for a paused upload.
		// The run loop reads the flag at least every 2 s, which picks up a resume.
		let isPaused = store.isUploadPaused
		var claimed: [SyncOperation] = []
		do {
			let ready = try store.nextBatch(limit: free) {
				isPaused ? $0.kind == .move || $0.kind == .delete : $0.kind != .upload || !shouldDeferUpload($0.itemId)
			}
			for op in ready {
				do {
					claimed += try store.markInFlight([op.id])
				} catch {
					Self.log.error("Claim failed: \(String(describing: error), privacy: .public)")
					try? fail(op, error)
				}
			}
		} catch {
			Self.log.error("Reading the queue failed: \(String(describing: error), privacy: .public)")
		}
		state.withLock { [claimed] state in
			for op in claimed {
				state.workers[op.id] = Task.detached { [self] in
					await run(op)
					self.state.withLock {
						$0.workers[op.id] = nil
						$0.isKicked = true
					}
				}
			}
		}
	}

	private func run(_ op: SyncOperation) async {
		do {
			let etag = try await perform(op)
			try store.complete(op.id, etag: etag)
			noteSuccess()
		} catch {
			noteFailure(error, "Operation")
			// Without this the operation would stay in flight until the next mount.
			while true {
				do {
					return try fail(op, error)
				} catch {
					Self.log.error("Recording a failure failed: \(String(describing: error), privacy: .public)")
					guard (try? await Task.sleep(for: .seconds(5))) != nil else { return }
				}
			}
		}
	}

	/// Queues the operation again after a delay that doubles with each attempt.
	private func fail(_ op: SyncOperation, _ error: any Error) throws {
		let delay = min(pow(2, Double(op.attempts)), Self.maxRetryDelay)
		try store.fail(op.id, retryAfter: Date().addingTimeInterval(delay), reason: Self.reason(error))
	}

	/// Why an operation failed, for the user. Nil when it was only interrupted.
	static func reason(_ error: any Error) -> String? {
		switch error {
		case is CancellationError: nil
		case S3Error.network: "The server can’t be reached."
		case S3Error.accessDenied: "The server refused access."
		case let S3Error.http(status, code, _): "The server answered with \(code ?? "error \(status)")."
		case StoreError.contentMissing: "Its content is missing on this Mac."
		case StoreError.noSpace, StoreError.io(errno: ENOSPC): "This Mac is out of space."
		default: "Something went wrong (\(error))."
		}
	}

	/// Returns the new ETag for uploads, touches, and moves of one file.
	private func perform(_ op: SyncOperation) async throws -> String? {
		let key = keys.remoteKey(op.key)
		switch op.kind {
		case .upload:
			guard let content = op.contentURL, let item = try store.item(op.itemId) else { throw Failure.missingContent }
			// A new file only takes a free key, and an edit only replaces the version it was made from.
			let base = item.remoteKey == op.key ? op.baseEtag : nil
			return try await upload(content, to: op.key, replacing: base, mtime: item.mtime, isRetry: op.attempts > 0)
		case .mkdir:
			// S3 has no directories. A zero-byte `dir/` marker keeps empty ones; rclone lists it as a directory.
			try await client.put(key, data: Data())
			return nil
		case .move:
			return try await move(from: op.fromKey ?? "", to: op.key, known: store.item(op.itemId)?.remoteEtag, isRetry: op.attempts > 0)
		case .delete:
			try await delete(key, itemId: op.itemId)
			return nil
		case .touch:
			// A copy onto itself replaces the metadata without sending the content. A remote change since wins.
			guard let item = try store.item(op.itemId), let etag = item.remoteEtag, item.remoteKey == op.key else { return nil }
			do {
				return try await client.copy(
					from: key, to: key, sourceIfMatch: etag, updatingMetadata: ["mtime": Self.rcloneMtime(item.mtime)])
			} catch let error as S3Error where error == .notFound || error == .preconditionFailed {
				return nil
			}
		}
	}

	/// Sends the file with its mtime in rclone's metadata. `base` is the remote version it was made from, if any.
	private func upload(
		_ content: URL, to plainKey: String, replacing base: String?, mtime: Date, isRetry: Bool
	) async throws -> String {
		var file = content
		let encrypted = store.makeStagingURL()
		defer { try? FileManager.default.removeItem(at: encrypted) }
		if let cipher = keys.cipher {
			try cipher.encryptFile(at: content, to: encrypted)
			file = encrypted
		}
		let key = keys.remoteKey(plainKey), mtime = Self.rcloneMtime(mtime)
		let size = try Int64(file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
		// Hetzner ignores conditions on CompleteMultipartUpload, so big files check the key first.
		if size < client.config.multipart.threshold {
			do {
				return try await client.put(
					key, fileURL: file, metadata: ["mtime": mtime], condition: base.map(Precondition.ifMatch) ?? .ifNoneMatch("*"))
			} catch let error as S3Error where error == .preconditionFailed || error == .notFound {}
		}
		let condition = try await clearKey(plainKey, size: size, mtime: mtime, base: base, isRetry: isRetry)
		return try await client.put(key, fileURL: file, metadata: ["mtime": mtime], condition: condition)
	}

	/// Makes sure that writing a file to the key loses nothing, and returns the condition to write it with.
	/// It may replace `base`. A retry may also replace the same file, because an earlier attempt can have landed without
	/// a reply. Like rclone, that compares size and mtime. Any other version there is first copied to a conflict name.
	private func clearKey(_ plainKey: String, size: Int64, mtime: String?, base: String?, isRetry: Bool) async throws -> Precondition {
		let key = keys.remoteKey(plainKey)
		guard let current = try await head(key) else { return .ifNoneMatch("*") }
		if current.etag != base, !(isRetry && Self.isSameFile(current, size: size, mtime: mtime)) {
			let slash = plainKey.lastIndex(of: "/").map(plainKey.index(after:)) ?? plainKey.startIndex
			let now = Date()
			for attempt in 1... {
				let name = conflictName(for: String(plainKey[slash...]), date: now, attempt: attempt)
				let conflictKey = keys.remoteKey(plainKey[..<slash] + name)
				if let taken = try await head(conflictKey) {
					// Copied by an earlier attempt.
					if taken.etag == current.etag
						|| isRetry && Self.isSameFile(taken, size: current.size, mtime: current.metadata["mtime"]) { break }
					continue
				}
				try await client.copy(from: key, to: conflictKey, sourceIfMatch: current.etag, condition: .ifNoneMatch("*"))
				break
			}
		}
		return .ifMatch(current.etag)
	}

	private static func isSameFile(_ info: ObjectInfo, size: Int64, mtime: String?) -> Bool {
		info.size == size && (size == 0 || mtime != nil && info.metadata["mtime"] == mtime)
	}

	private func head(_ key: String) async throws -> ObjectInfo? {
		do { return try await client.head(key) } catch S3Error.notFound { return nil }
	}

	/// Server-side copy and delete, per object for a prefix. A missing source counts as moved.
	/// Encrypted names are encrypted per segment, so keys below a moved prefix keep their suffix.
	/// Only sources that were copied are deleted; the move fails if any wasn't, and the retry moves what is left.
	/// Returns the new ETag when one file was moved and it was still the version `known` here.
	private func move(from: String, to: String, known: String?, isRetry: Bool) async throws -> String? {
		let source = keys.remoteKey(from), destination = keys.remoteKey(to)
		guard from.hasSuffix("/") else {
			guard let copy = try await copyFile(source, to: to, isRetry: isRetry) else { return nil }
			try await client.delete(source)
			return copy.sourceEtag == known ? copy.etag : nil
		}
		let objects = try await client.listAll(prefix: source).objects
		let taken = Dictionary(try await client.listAll(prefix: destination).objects.map { ($0.key, $0.etag) }) { $1 }
		var moved: [String] = []
		for object in objects {
			let target = destination + String(decoding: object.key.utf8.dropFirst(source.utf8.count), as: UTF8.self)
			let isCopied: Bool
			if let etag = taken[target] {
				// Folder markers are all alike. A name that doesn't decrypt can't get a conflict name, so it stays.
				if target.hasSuffix("/") || etag == object.etag { isCopied = true }
				else if let plainKey = keys.plainKey(target) { isCopied = try await copyFile(object.key, to: plainKey, isRetry: isRetry) != nil }
				else { isCopied = false }
			} else {
				isCopied = try await copy(object.key, target, ifMatch: object.etag, condition: .ifNoneMatch("*")) != nil
			}
			if isCopied { moved.append(object.key) }
		}
		try await deleteKeys(moved)
		guard moved.count == objects.count else { throw Failure.moveIncomplete(count: objects.count - moved.count) }
		return nil
	}

	/// Copies one file without losing another version at the destination. Returns nil when the source does not exist.
	private func copyFile(_ source: String, to plainKey: String, isRetry: Bool) async throws -> (etag: String, sourceEtag: String)? {
		guard let info = try await head(source) else { return nil }
		let condition = try await clearKey(plainKey, size: info.size, mtime: info.metadata["mtime"], base: info.etag, isRetry: isRetry)
		return try await copy(source, keys.remoteKey(plainKey), ifMatch: info.etag, condition: condition).map { ($0, info.etag) }
	}

	/// Returns the new ETag, or nil when the source does not exist.
	private func copy(_ source: String, _ destination: String, ifMatch etag: String, condition: Precondition) async throws -> String? {
		do {
			return try await client.copy(from: source, to: destination, sourceIfMatch: etag, condition: condition)
		} catch S3Error.notFound {
			return nil
		}
	}

	/// Deletes the object. For a directory key, ending in `/`, deletes its marker and the objects below it that the
	/// store knows; anything else there, such as names that don't decrypt, stays. Missing keys count as deleted.
	private func delete(_ key: String, itemId: Int64) async throws {
		guard key.hasSuffix("/") else { return try await client.delete(key) }
		let known = Set(try store.remoteKeys(inSubtreeOf: itemId).map(keys.remoteKey)).union([key])
		try await deleteKeys(client.listAll(prefix: key).objects.map(\.key).filter(known.contains))
	}

	/// Batches of 100 keep each request well inside Hetzner's time limits.
	private func deleteKeys(_ keys: [String]) async throws {
		for start in stride(from: 0, to: keys.count, by: 100) {
			let failures = try await client.deleteObjects(Array(keys[start..<min(start + 100, keys.count)]))
			guard failures.isEmpty else { throw Failure.deleteFailed(count: failures.count) }
		}
	}

	// MARK: Helpers

	private func noteSuccess() {
		state.withLock { $0.isOffline = false }
	}

	private func noteFailure(_ error: any Error, _ context: StaticString) {
		if case .network? = error as? S3Error { state.withLock { $0.isOffline = true } }
		Self.log.error("\(context, privacy: .public) failed: \(String(describing: error), privacy: .public)")
	}

	/// Waits for `task` at most `timeout`. On timeout the task keeps running.
	static func wait(for task: Task<Void, any Error>, timeout: Duration) async throws {
		let pending = OSAllocatedUnfairLock<CheckedContinuation<Void, any Error>?>(initialState: nil)
		try await withCheckedThrowingContinuation { continuation in
			pending.withLock { $0 = continuation }
			Task {
				let result = await task.result
				pending.withLock { $0.take() }?.resume(with: result)
			}
			Task {
				try? await Task.sleep(for: timeout)
				pending.withLock { $0.take() }?.resume(throwing: Failure.timedOut)
			}
		}
	}
}
