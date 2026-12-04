import Foundation

/// Cache files live in 256 folders named by the id's low byte in hex, `cache/x<hex>/<id>`, so no folder grows past a
/// few thousand entries. The `x` keeps a folder name from matching an id. Older versions kept the files flat in
/// `cache/`; opening the store moves them.
extension LocalStore {
	private static let shardNames = (0..<256).map { String(format: "x%02x", $0) }

	func cacheFile(_ id: Int64) -> String {
		cachePath + "/" + Self.shardNames[Int(UInt8(truncatingIfNeeded: id))] + "/" + String(id)
	}

	/// Creates the shard folders and moves flat cache files into them, a batch of names at a time.
	/// Each move is one rename, so an interrupted run leaves the rest flat for the next open. A flat file replaces a
	/// sharded one: only an older version writes flat files, so the flat one is newer.
	static func shardCache(at cachePath: String) throws {
		for name in shardNames where mkdir(cachePath + "/" + name, 0o700) != 0 && errno != EEXIST {
			throw StoreError.io(errno: errno)
		}
		while true {
			let names = try flatCacheFiles(in: cachePath, limit: 4_096)
			if names.isEmpty { return }
			for (name, id) in names {
				let target = cachePath + "/" + shardNames[Int(UInt8(truncatingIfNeeded: id))] + "/" + name
				guard Darwin.rename(cachePath + "/" + name, target) == 0 || errno == ENOENT else { throw StoreError.io(errno: errno) }
			}
		}
	}

	/// Up to `limit` regular files in `cachePath` named by an item id.
	private static func flatCacheFiles(in cachePath: String, limit: Int) throws -> [(String, Int64)] {
		guard let dir = opendir(cachePath) else { throw StoreError.io(errno: errno) }
		defer { closedir(dir) }
		var names: [(String, Int64)] = []
		while names.count < limit, let entry = readdir(dir) {
			guard entry.pointee.d_type == DT_REG else { continue }
			let name = withUnsafeBytes(of: entry.pointee.d_name) { String(decoding: $0.prefix(Int(entry.pointee.d_namlen)), as: UTF8.self) }
			if let id = Int64(name), String(id) == name { names.append((name, id)) }
		}
		return names
	}
}
