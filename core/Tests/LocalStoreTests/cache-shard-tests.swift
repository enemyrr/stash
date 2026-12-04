import Foundation
import Testing
@testable import LocalStore

@Suite struct CacheShardTests {
	@Test func cacheFilesLiveInShardFolders() throws {
		let dir = makeDirectory()
		defer { removeDirectory(dir) }
		let store = try LocalStore(directory: dir)

		let file = try store.createFile(in: Item.rootId, name: "f")
		try store.write(file.id, offset: 0, data: bytes(7, 10))
		let shard = String(format: "x%02x", file.id & 0xff)
		#expect(store.cacheFile(file.id) == dir.path + "/cache/\(shard)/\(file.id)")
		#expect(try Data(contentsOf: URL(fileURLWithPath: store.cacheFile(file.id))) == bytes(7, 10))
		#expect(!FileManager.default.fileExists(atPath: dir.path + "/cache/\(file.id)"))
	}

	@Test func openingMovesFlatCacheFilesIntoShards() throws {
		let dir = makeDirectory()
		defer { removeDirectory(dir) }
		var ids: [Int64] = []
		do {
			let store = try LocalStore(directory: dir)
			for index in 0..<3 {
				let file = try store.createFile(in: Item.rootId, name: "f\(index)")
				try store.write(file.id, offset: 0, data: bytes(UInt8(index), 10))
				ids.append(file.id)
			}
			// As an older version left them: flat, and for the last one also a stale sharded copy.
			for id in ids { try FileManager.default.moveItem(atPath: store.cacheFile(id), toPath: dir.path + "/cache/\(id)") }
			try bytes(0xEE, 10).write(to: URL(fileURLWithPath: store.cacheFile(ids[2])))
		}

		let store = try LocalStore(directory: dir)
		for (index, id) in ids.enumerated() {
			#expect(try store.read(id, range: 0..<10) == .data(bytes(UInt8(index), 10)))
			#expect(!FileManager.default.fileExists(atPath: dir.path + "/cache/\(id)"))
		}
	}

	@Test func shardingMovesEveryFlatFileAcrossBatches() throws {
		let cache = makeDirectory().appendingPathComponent("cache").path
		defer { removeDirectory(URL(fileURLWithPath: cache).deletingLastPathComponent()) }
		try FileManager.default.createDirectory(atPath: cache, withIntermediateDirectories: true)
		let count = 5_000
		for id in 1...count { FileManager.default.createFile(atPath: "\(cache)/\(id)", contents: nil) }
		FileManager.default.createFile(atPath: "\(cache)/notes.txt", contents: nil)

		try LocalStore.shardCache(at: cache)

		let flat = try FileManager.default.contentsOfDirectory(atPath: cache).filter { !$0.hasPrefix("x") }
		#expect(flat == ["notes.txt"])
		let sharded = try FileManager.default.subpathsOfDirectory(atPath: cache).filter { $0.contains("/") }
		#expect(sharded.count == count)
		#expect(FileManager.default.fileExists(atPath: "\(cache)/xe8/1000"))
	}
}
