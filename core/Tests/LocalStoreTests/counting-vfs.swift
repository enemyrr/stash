import Foundation
import SQLite3
import Synchronization

/// SQLite I/O made by the current task, counted by `CountingVFS`.
final class SQLiteStats: Sendable {
	@TaskLocal static var current: SQLiteStats?

	/// Transactions written to the WAL, counted from commit frames.
	let commits = Atomic<Int>(0)
	let walSyncs = Atomic<Int>(0)
	let databaseSyncs = Atomic<Int>(0)
	let walBytes = Atomic<Int>(0)
	let databaseBytes = Atomic<Int>(0)
}

/// A shim over the default VFS that counts syncs, bytes, and WAL commits for `SQLiteStats.current`.
/// Registered as the default, so connections opened afterwards go through it.
enum CountingVFS {
	fileprivate static let header = 16
	fileprivate static let kindMainDB: Int32 = 0, kindWAL: Int32 = 1, kindOther: Int32 = 2

	nonisolated(unsafe) fileprivate static let real = sqlite3_vfs_find(nil)!
	nonisolated(unsafe) private static let vfs = allocate(makeVFS())
	nonisolated(unsafe) fileprivate static let methods = allocate(makeMethods())
	private static let registered: Void = { _ = sqlite3_vfs_register(vfs, 1) }()

	static func install() { _ = registered }

	/// SQLite keeps both pointers, so they live for the whole process.
	private static func allocate<T>(_ value: T) -> UnsafeMutablePointer<T> {
		let pointer = UnsafeMutablePointer<T>.allocate(capacity: 1)
		pointer.initialize(to: value)
		return pointer
	}

	/// Frames, each a 24-byte header and a 4 KiB page, follow the 32-byte WAL header.
	/// A header with a nonzero "database size" field ends a transaction.
	fileprivate static func commitFrames(_ buffer: UnsafeRawPointer?, _ amount: Int32, _ offset: sqlite3_int64) -> Int {
		guard let buffer else { return 0 }
		let frame: Int64 = 24 + 4096
		var start = offset < 32 ? 32 : offset + (frame - (offset - 32) % frame) % frame
		var commits = 0
		while start + 8 <= offset + Int64(amount) {
			let size = buffer.loadUnaligned(fromByteOffset: Int(start - offset) + 4, as: UInt32.self)
			if size != 0 { commits += 1 }
			start += frame
		}
		return commits
	}

	fileprivate static func kind(_ file: UnsafeMutablePointer<sqlite3_file>) -> Int32 {
		UnsafeMutableRawPointer(file).load(fromByteOffset: 8, as: Int32.self)
	}

	fileprivate static func innerFile(_ file: UnsafeMutablePointer<sqlite3_file>?) -> UnsafeMutablePointer<sqlite3_file> {
		(UnsafeMutableRawPointer(file!) + CountingVFS.header).assumingMemoryBound(to: sqlite3_file.self)
	}

	fileprivate static func io(_ file: UnsafeMutablePointer<sqlite3_file>) -> sqlite3_io_methods {
		file.pointee.pMethods.pointee
	}

	private static func makeVFS() -> sqlite3_vfs {
		var vfs = real.pointee
		vfs.zName = UnsafePointer(strdup("counting"))
		vfs.szOsFile = real.pointee.szOsFile + Int32(header)
		vfs.pNext = nil
		vfs.xOpen = { _, name, file, flags, outFlags in
			let raw = UnsafeMutableRawPointer(file!)
			let kind = flags & SQLITE_OPEN_MAIN_DB != 0 ? CountingVFS.kindMainDB : flags & SQLITE_OPEN_WAL != 0 ? CountingVFS.kindWAL : CountingVFS.kindOther
			raw.storeBytes(of: kind, toByteOffset: 8, as: Int32.self)
			let inner = CountingVFS.innerFile(file)
			let code = CountingVFS.real.pointee.xOpen(CountingVFS.real, name, inner, flags, outFlags)
			file!.pointee.pMethods = inner.pointee.pMethods == nil ? nil : UnsafePointer(CountingVFS.methods)
			return code
		}
		return vfs
	}

	private static func makeMethods() -> sqlite3_io_methods {
		var m = sqlite3_io_methods()
		m.iVersion = 3
		m.xClose = { file in
			let inner = CountingVFS.innerFile(file)
			return CountingVFS.io(inner).xClose(inner)
		}
		m.xRead = { file, buffer, amount, offset in
			let inner = CountingVFS.innerFile(file)
			return CountingVFS.io(inner).xRead(inner, buffer, amount, offset)
		}
		m.xWrite = { file, buffer, amount, offset in
			let inner = CountingVFS.innerFile(file)
			if let stats = SQLiteStats.current {
				switch CountingVFS.kind(file!) {
				case CountingVFS.kindWAL:
					stats.walBytes.add(Int(amount), ordering: .relaxed)
					stats.commits.add(CountingVFS.commitFrames(buffer, amount, offset), ordering: .relaxed)
				case CountingVFS.kindMainDB: stats.databaseBytes.add(Int(amount), ordering: .relaxed)
				default: break
				}
			}
			return CountingVFS.io(inner).xWrite(inner, buffer, amount, offset)
		}
		m.xTruncate = { file, size in
			let inner = CountingVFS.innerFile(file)
			return CountingVFS.io(inner).xTruncate(inner, size)
		}
		m.xSync = { file, flags in
			if let stats = SQLiteStats.current {
				switch CountingVFS.kind(file!) {
				case CountingVFS.kindWAL: stats.walSyncs.add(1, ordering: .relaxed)
				case CountingVFS.kindMainDB: stats.databaseSyncs.add(1, ordering: .relaxed)
				default: break
				}
			}
			let inner = CountingVFS.innerFile(file)
			return CountingVFS.io(inner).xSync(inner, flags)
		}
		m.xFileSize = { file, size in
			let inner = CountingVFS.innerFile(file)
			return CountingVFS.io(inner).xFileSize(inner, size)
		}
		m.xLock = { file, level in
			let inner = CountingVFS.innerFile(file)
			return CountingVFS.io(inner).xLock(inner, level)
		}
		m.xUnlock = { file, level in
			let inner = CountingVFS.innerFile(file)
			return CountingVFS.io(inner).xUnlock(inner, level)
		}
		m.xCheckReservedLock = { file, out in
			let inner = CountingVFS.innerFile(file)
			return CountingVFS.io(inner).xCheckReservedLock(inner, out)
		}
		m.xFileControl = { file, op, arg in
			let inner = CountingVFS.innerFile(file)
			return CountingVFS.io(inner).xFileControl(inner, op, arg)
		}
		m.xSectorSize = { file in
			let inner = CountingVFS.innerFile(file)
			return CountingVFS.io(inner).xSectorSize(inner)
		}
		m.xDeviceCharacteristics = { file in
			let inner = CountingVFS.innerFile(file)
			return CountingVFS.io(inner).xDeviceCharacteristics(inner)
		}
		m.xShmMap = { file, page, size, extend, out in
			let inner = CountingVFS.innerFile(file)
			guard let map = CountingVFS.io(inner).xShmMap else { return SQLITE_IOERR }
			return map(inner, page, size, extend, out)
		}
		m.xShmLock = { file, offset, count, flags in
			let inner = CountingVFS.innerFile(file)
			guard let lock = CountingVFS.io(inner).xShmLock else { return SQLITE_IOERR }
			return lock(inner, offset, count, flags)
		}
		m.xShmBarrier = { file in
			let inner = CountingVFS.innerFile(file)
			CountingVFS.io(inner).xShmBarrier?(inner)
		}
		m.xShmUnmap = { file, delete in
			let inner = CountingVFS.innerFile(file)
			guard let unmap = CountingVFS.io(inner).xShmUnmap else { return SQLITE_OK }
			return unmap(inner, delete)
		}
		m.xFetch = { file, offset, amount, out in
			let inner = CountingVFS.innerFile(file)
			guard CountingVFS.io(inner).iVersion >= 3, let fetch = CountingVFS.io(inner).xFetch else {
				out?.pointee = nil
				return SQLITE_OK
			}
			return fetch(inner, offset, amount, out)
		}
		m.xUnfetch = { file, offset, pointer in
			let inner = CountingVFS.innerFile(file)
			guard CountingVFS.io(inner).iVersion >= 3, let unfetch = CountingVFS.io(inner).xUnfetch else { return SQLITE_OK }
			return unfetch(inner, offset, pointer)
		}
		return m
	}
}
