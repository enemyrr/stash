import Foundation

/// A queued operation that keeps failing.
public struct SyncIssue: Sendable, Equatable {
	public let kind: OperationKind
	/// The file or folder's name.
	public let name: String
	public let reason: String
}

extension LocalStore {
	/// Failures before an operation counts as an issue. With the engine's delays that takes about 7 seconds.
	static let issueAttempts = 3

	/// The oldest operation that keeps failing. Reads the store without opening it for writing, so another process can
	/// call it.
	public static func syncIssue(in directory: URL) throws -> SyncIssue? {
		let db = try Connection(path: directory.appendingPathComponent("store.sqlite").path, readOnly: true)
		return try db.first(
			"SELECT kind, key, error FROM ops WHERE error IS NOT NULL AND attempts >= ? ORDER BY id LIMIT 1", issueAttempts
		) { row in
			SyncIssue(
				kind: OperationKind(rawValue: row.int(0)) ?? .upload,
				name: row.string(1).split(separator: "/").last.map(String.init) ?? "", reason: row.string(2))
		}
	}
}
