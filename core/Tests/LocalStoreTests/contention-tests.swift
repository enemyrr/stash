import Foundation
import Testing
@testable import LocalStore

@Suite struct ContentionTests {
	/// A long write transaction holds the writer, and an upload claim waits for it. Lookups, listings, and cached reads
	/// still answer at once, even for a file that shares the waiting claim's file lock.
	@Test func readersDontWaitForTheWriter() throws {
		let dir = makeDirectory()
		defer { removeDirectory(dir) }
		let store = try LocalStore(directory: dir)

		let files = try (0...64).map { try store.createFile(in: Item.rootId, name: "f\($0)") }
		let file = files[0]
		let neighbor = try #require(files.first { $0.id != file.id && $0.id % 64 == file.id % 64 })
		try store.write(file.id, offset: 0, data: bytes(1, 64))
		try store.write(neighbor.id, offset: 0, data: bytes(2, 64))
		let upload = try #require(try store.queuedOperations().first { $0.itemId == neighbor.id })

		let background = DispatchGroup()
		let holding = DispatchSemaphore(value: 0)
		DispatchQueue.global().async(group: background) {
			try? store.withWriter { _ in
				holding.signal()
				Thread.sleep(forTimeInterval: 1)
			}
		}
		holding.wait()
		DispatchQueue.global().async(group: background) { _ = try? store.markInFlight([upload.id]) }
		Thread.sleep(forTimeInterval: 0.05)

		var item: Item?, found: Item?, children: [Item] = [], read: ReadResult?
		let elapsed = try ContinuousClock().measure {
			item = try store.item(file.id)
			found = try store.lookup(parent: Item.rootId, name: "f0")
			children = try store.children(of: Item.rootId)
			read = try store.read(file.id, range: 0..<64)
		}
		background.wait()
		print("Reads while the writer was held for 1 s: \(elapsed)")
		#expect(elapsed < .milliseconds(200))
		#expect(item?.size == 64)
		#expect(found?.id == file.id)
		#expect(children.count == files.count)
		#expect(read == .data(bytes(1, 64)))
		#expect(try store.queuedOperations().first { $0.id == upload.id }?.isInFlight == true)
	}

	/// With a lock timeout, as the file system sets, a mutation gives up with EBUSY instead of waiting out the writer.
	@Test func boundedMutationsGiveUpWhileTheWriterIsHeld() throws {
		let dir = makeDirectory()
		defer { removeDirectory(dir) }
		let store = try LocalStore(directory: dir)
		let file = try store.createFile(in: Item.rootId, name: "f")

		let background = DispatchGroup()
		let holding = DispatchSemaphore(value: 0)
		DispatchQueue.global().async(group: background) {
			try? store.withWriter { _ in
				holding.signal()
				Thread.sleep(forTimeInterval: 1)
			}
		}
		holding.wait()

		let elapsed = ContinuousClock().measure {
			LocalStore.$lockTimeout.withValue(.milliseconds(100)) {
				#expect(throws: StoreError.io(errno: EBUSY)) { try store.write(file.id, offset: 0, data: bytes(1, 8)) }
				#expect(throws: StoreError.io(errno: EBUSY)) { try store.createDirectory(in: Item.rootId, name: "d") }
			}
		}
		background.wait()
		#expect(elapsed < .milliseconds(500))

		try store.write(file.id, offset: 0, data: bytes(1, 8))
		#expect(try store.read(file.id, range: 0..<8) == .data(bytes(1, 8)))
		#expect(try store.root("d") == nil)
	}
}
