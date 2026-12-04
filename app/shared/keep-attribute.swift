import Foundation

/// Keep on This Mac, as an extended attribute that the FSKit module answers. Setting it keeps the item and everything
/// below it downloaded. Removing it lets the cache evict them again. The attribute is never listed, so copies don't carry it.
enum KeepAttribute {
	static let name = "se.ribban.stash.keep"

	/// The attribute's value: the item is kept itself, or through a folder above it.
	enum State: String {
		case kept
		case inherited
	}

	/// `nil` when the item isn't kept.
	static func state(of url: URL) -> State? {
		var buffer = [UInt8](repeating: 0, count: 16)
		let count = getxattr(url.path, name, &buffer, buffer.count, 0, 0)
		return count > 0 ? State(rawValue: String(decoding: buffer.prefix(count), as: UTF8.self)) : nil
	}

	/// Throws the POSIX error, such as ENOSPC when the kept files don't fit in the cache.
	static func set(_ keep: Bool, on url: URL) throws {
		let result = keep ? setxattr(url.path, name, "1", 1, 0, 0) : removexattr(url.path, name, 0)
		guard result == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
	}
}
