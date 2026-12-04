import Foundation
import Testing
@testable import LocalStore

@Suite struct KeepTests {
	/// A root with `kept/sub/file`, `kept/top`, and `other`, each 1 MiB and cached.
	private func makeTree(_ store: LocalStore) throws -> (kept: Item, sub: Item, nested: Item, top: Item, other: Item) {
		let size = Int64(mib)
		try listRoot(store, [RemoteEntry(key: "kept/"), RemoteEntry(key: "other", size: size, etag: "o")])
		let kept = try #require(try store.root("kept"))
		try store.applyRemoteListing(
			kept.id, entries: [RemoteEntry(key: "kept/sub/"), RemoteEntry(key: "kept/top", size: size, etag: "t")], listedAt: Date())
		let sub = try #require(try store.lookup(parent: kept.id, name: "sub"))
		try store.applyRemoteListing(sub.id, entries: [RemoteEntry(key: "kept/sub/file", size: size, etag: "f")], listedAt: Date())
		let nested = try #require(try store.lookup(parent: sub.id, name: "file"))
		let top = try #require(try store.lookup(parent: kept.id, name: "top"))
		let other = try #require(try store.root("other"))
		for item in [nested, top, other] {
			try store.fillCache(item.id, offset: 0, data: bytes(1, mib), etag: item.remoteEtag)
		}
		return (kept, sub, nested, top, other)
	}

	@Test func keptItemsSkipEviction() throws {
		let dir = makeDirectory()
		defer { removeDirectory(dir) }
		let store = try LocalStore(directory: dir)
		let tree = try makeTree(store)

		try store.setKeep(tree.kept.id, true)
		#expect(try store.usage().keptBytes == Int64(2 * mib))
		try store.evictCache(toBytes: 0)
		#expect(try store.item(tree.other.id)?.contentState == ContentState.none)
		#expect(try store.item(tree.top.id)?.contentState == .full)
		#expect(try store.item(tree.nested.id)?.contentState == .full)
	}

	@Test func keepingAFolderKeepsEverythingBelowIt() throws {
		let dir = makeDirectory()
		defer { removeDirectory(dir) }
		let store = try LocalStore(directory: dir)
		let tree = try makeTree(store)

		try store.setKeep(tree.kept.id, true)
		#expect(try store.keepState(tree.kept.id) == .kept)
		#expect(try store.keepState(tree.nested.id) == .inherited)
		#expect(try store.keepState(tree.other.id) == KeepState.none)
		#expect(try Set(store.keptDirectories()) == [Item.rootId, tree.kept.id, tree.sub.id])

		// A file that arrives later in a kept folder is fetched, then kept.
		try store.applyRemoteListing(
			tree.sub.id,
			entries: [RemoteEntry(key: "kept/sub/file", size: Int64(mib), etag: "f"), RemoteEntry(key: "kept/sub/new", size: 4, etag: "n")],
			listedAt: Date())
		let new = try #require(try store.lookup(parent: tree.sub.id, name: "new"))
		#expect(try store.keptFilesToFetch().map(\.id) == [new.id])
		try store.fillCache(new.id, offset: 0, data: Data("new!".utf8), etag: "n")
		#expect(try store.keptFilesToFetch().isEmpty)
		try store.evictCache(toBytes: 0)
		#expect(try store.isFullyResident(new.id))
	}

	@Test func unkeepingMakesItemsEvictable() throws {
		let dir = makeDirectory()
		defer { removeDirectory(dir) }
		let store = try LocalStore(directory: dir)
		let tree = try makeTree(store)

		try store.setKeep(tree.kept.id, true)
		try store.setKeep(tree.kept.id, false)
		#expect(try store.keepState(tree.nested.id) == KeepState.none)
		#expect(try store.evictCache(toBytes: 0) == Int64(3 * mib))
		#expect(try store.item(tree.nested.id)?.contentState == ContentState.none)
		#expect(try store.item(tree.top.id)?.contentState == ContentState.none)
	}

	@Test func keepingMoreThanTheBudgetFails() throws {
		let dir = makeDirectory()
		defer { removeDirectory(dir) }
		let store = try LocalStore(directory: dir, cacheBudget: Int64(2 * mib))
		let tree = try makeTree(store)

		#expect(throws: StoreError.noSpace) { try store.setKeep(Item.rootId, true) }
		#expect(try store.keepState(tree.other.id) == KeepState.none)
		try store.setKeep(tree.kept.id, true)
		for item in [tree.nested, tree.top] {
			try store.fillCache(item.id, offset: 0, data: bytes(1, mib), etag: item.remoteEtag)
		}
		#expect(try store.item(tree.other.id)?.contentState == ContentState.none)

		// Writes may evict kept files. The evicted file waits for room before it is fetched again.
		let file = try store.createFile(in: Item.rootId, name: "new")
		try store.write(file.id, offset: 0, data: bytes(2, mib / 2))
		let evicted = try [tree.nested, tree.top].filter { try !store.isFullyResident($0.id) }
		#expect(evicted.count == 1)
		#expect(try store.keptFilesToFetch().isEmpty)
		try syncAll(store)
		try store.evictCache(toBytes: 0)
		#expect(try store.keptFilesToFetch().map(\.id) == evicted.map(\.id))
	}

	@Test func writesEvictOtherFilesBeforeKeptOnes() throws {
		let dir = makeDirectory()
		defer { removeDirectory(dir) }
		let store = try LocalStore(directory: dir, cacheBudget: Int64(3 * mib))
		let m = Int64(mib)

		try listRoot(store, ["a", "b", "other"].map { RemoteEntry(key: $0, size: m, etag: $0) })
		let a = try #require(try store.root("a"))
		let b = try #require(try store.root("b"))
		let other = try #require(try store.root("other"))
		for item in [a, b, other] {
			try store.fillCache(item.id, offset: 0, data: bytes(1, mib), etag: item.remoteEtag)
		}
		try store.setKeep(a.id, true)
		try store.setKeep(b.id, true)
		for item in [b, a, other] { _ = try store.read(item.id, range: 0..<1) }
		try store.evictCache(toBytes: 3 * m)

		// The least recently used kept file goes only after every other file.
		let file = try store.createFile(in: Item.rootId, name: "new")
		try store.write(file.id, offset: 0, data: bytes(2, 2 * mib))
		#expect(try store.item(other.id)?.contentState == ContentState.none)
		#expect(try store.item(b.id)?.contentState == ContentState.none)
		#expect(try store.item(a.id)?.contentState == .full)
	}

	@Test func dirtyKeptFilesCountOnce() throws {
		let dir = makeDirectory()
		defer { removeDirectory(dir) }
		let store = try LocalStore(directory: dir, cacheBudget: Int64(3 * mib))
		let m = Int64(mib)

		try listRoot(store, [
			RemoteEntry(key: "kept", size: m, etag: "k"), RemoteEntry(key: "other", size: m, etag: "o"),
			RemoteEntry(key: "big", size: 2 * m, etag: "b"),
		])
		let kept = try #require(try store.root("kept"))
		let other = try #require(try store.root("other"))
		let big = try #require(try store.root("big"))
		for item in [kept, other] {
			try store.fillCache(item.id, offset: 0, data: bytes(1, mib), etag: item.remoteEtag)
		}
		try store.setKeep(kept.id, true)
		try store.write(kept.id, offset: 0, data: Data("edit".utf8))
		#expect(try store.usage().keptBytes == 0)

		// 1 MiB can't be evicted, so a 2 MiB download fits by evicting `other`.
		#expect(try store.fillCache(big.id, offset: 0, data: bytes(1, 2 * mib), etag: "b"))
		#expect(try store.isFullyResident(big.id))
		#expect(try store.item(other.id)?.contentState == ContentState.none)
		#expect(try store.isFullyResident(kept.id))
	}

	@Test func partlyCachedKeptFilesStayEvictable() throws {
		let dir = makeDirectory()
		defer { removeDirectory(dir) }
		let store = try LocalStore(directory: dir)
		let m = Int64(mib)

		try listRoot(store, [RemoteEntry(key: "big", size: 2 * m, etag: "b")])
		let big = try #require(try store.root("big"))
		try store.setKeep(big.id, true)
		try store.fillCache(big.id, offset: 0, data: bytes(1, mib), etag: "b")
		#expect(try store.usage().keptBytes == 0)
		#expect(try store.evictCache(toBytes: 0) == m)
		// The folder that holds a kept file is listed too, so a remote change reaches it.
		#expect(try store.keptDirectories() == [Item.rootId])
	}
}
