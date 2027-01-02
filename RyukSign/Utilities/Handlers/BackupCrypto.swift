//
//  BackupCrypto.swift
//  RyukSign
//
//  Created by Ryuk
//

import Foundation
import CryptoKit
import CommonCrypto
import NimbleExtensions

enum BackupCrypto {
	private static let magic = Data("RYUKBK1\n".utf8)
	/// Chunked streaming format: a full backup carries the whole
	/// Library, far too large to seal as one in-memory blob.
	/// Layout: magic, salt, then frames of
	/// [UInt32 big-endian length][AES-GCM combined box] per chunk.
	private static let streamMagic = Data("RYUKBK2\n".utf8)
	private static let plainMagic = Data("RYUKBK0\n".utf8)
	private static let _chunkCount = 4 << 20
	private static let saltCount = 16
	private static let iterations = 200_000

	enum Failure: LocalizedError {
		case badFormat
		case wrongPassword
		case passwordRequired
		case cryptoFailed

		var errorDescription: String? {
			switch self {
			case .badFormat: String.localized("This file isn't a valid WasmSign backup.")
			case .wrongPassword: String.localized("Incorrect password or corrupted backup.")
			case .passwordRequired: String.localized("This backup needs a password.")
			case .cryptoFailed: String.localized("Backup encryption failed, please try again.")
			}
		}
	}

	static func isEncrypted(_ url: URL) -> Bool {
		guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
		defer { try? handle.close() }
		let head = try? handle.read(upToCount: magic.count)
		return head == magic || head == streamMagic
	}

	/// What a backup's first bytes say, from a prefix fetched
	/// before the file itself (Drive Range peek) so Restore
	/// can prompt for the password immediately.
	enum HeaderCheck {
		case plain
		case encrypted
		case invalid
	}

	static func headerCheck(_ prefix: Data) -> HeaderCheck {
		let bytes = Data(prefix)
		guard bytes.count >= plainMagic.count else { return .invalid }
		let head = bytes.prefix(plainMagic.count)
		if head == plainMagic { return .plain }
		if head == magic || head == streamMagic { return .encrypted }
		return .invalid
	}

	/// Total prefix bytes needed to verify a password against
	/// a chunked (RYUKBK2) backup: magic + salt + frame
	/// length + the first frame. Nil for the old single-blob
	/// format (its only frame is the whole file) and for a
	/// corrupt frame length — the same cap unsealFile uses,
	/// so a hostile header can never make the peek fetch
	/// more than one chunk.
	static func firstFrameByteCount(_ prefix: Data) -> Int? {
		let bytes = Data(prefix)
		let header = streamMagic.count + saltCount + 4
		guard bytes.count >= header,
			  bytes.prefix(streamMagic.count) == streamMagic
		else { return nil }
		let length = bytes.subdata(in: (header - 4)..<header)
			.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).bigEndian }
		guard length > 0, length <= UInt32(_chunkCount + 64) else { return nil }
		return header + Int(length)
	}

	/// Verifies a password against the first frame in a
	/// fetched prefix, before the backup is downloaded:
	/// true/false when the prefix settles it, nil when it
	/// cannot (old format, short prefix) and the answer
	/// must wait for the real unseal. Runs the same PBKDF2
	/// as unsealing, so call it off the main actor.
	static func verifyPassword(prefix: Data, password: String) -> Bool? {
		guard headerCheck(prefix) == .encrypted else { return nil }
		guard !password.isEmpty else { return false }
		let bytes = Data(prefix)
		guard let total = firstFrameByteCount(bytes), bytes.count >= total
		else { return nil }
		let header = streamMagic.count + saltCount
		let salt = bytes.subdata(in: streamMagic.count..<header)
		let frame = bytes.subdata(in: (header + 4)..<total)
		guard let key = try? _deriveKey(password: password, salt: salt)
		else { return nil }
		do {
			_ = try AES.GCM.open(try AES.GCM.SealedBox(combined: frame), using: key)
			return true
		} catch {
			return false
		}
	}

	/// File-to-file seal: never holds more than one chunk in memory.
	/// Empty password writes the plain magic plus a streamed copy.
	static func sealFile(_ source: URL, to destination: URL, password: String) throws {
		let input = try FileHandle(forReadingFrom: source)
		defer { try? input.close() }
		FileManager.default.createFile(atPath: destination.path, contents: nil)
		let output = try FileHandle(forWritingTo: destination)
		defer { try? output.close() }

		guard !password.isEmpty else {
			try output.write(contentsOf: plainMagic)
			try _copyChunks(input, output)
			return
		}

		let salt = try _randomBytes(saltCount)
		let key = try _deriveKey(password: password, salt: salt)
		try output.write(contentsOf: streamMagic)
		try output.write(contentsOf: salt)
		while true {
			try Task.checkCancellation()
			// Pool per chunk: this runs on a detached task, so
			// without it every 4 MiB chunk's bridged buffers
			// stay autoreleased until the whole backup is
			// sealed — the jetsam that killed large backups.
			let done = try autoreleasepool { () throws -> Bool in
				guard let chunk = try input.read(upToCount: _chunkCount),
				      !chunk.isEmpty else { return true }
				guard let combined = try AES.GCM.seal(chunk, using: key).combined else {
					throw Failure.cryptoFailed
				}
				var length = UInt32(combined.count).bigEndian
				try output.write(contentsOf: Data(bytes: &length, count: 4))
				try output.write(contentsOf: combined)
				return false
			}
			if done { break }
		}
	}

	/// Streamed copy, one pool per chunk (see sealFile).
	private static func _copyChunks(_ input: FileHandle, _ output: FileHandle, progress: (Double) -> Void = { _ in }) throws {
		let start = (try? input.offset()) ?? 0
		let total = (try? input.seekToEnd()) ?? 0
		try input.seek(toOffset: start)
		while true {
			try Task.checkCancellation()
			if total > 0, let offset = try? input.offset() {
				progress(min(1, Double(offset) / Double(total)))
			}
			let done = try autoreleasepool { () throws -> Bool in
				guard let chunk = try input.read(upToCount: _chunkCount),
				      !chunk.isEmpty else { return true }
				try output.write(contentsOf: chunk)
				return false
			}
			if done { break }
		}
	}


	/// Seal a file in place, expanding it backwards chunk by chunk.
	/// A full backup is gigabytes; writing a second sealed copy next
	/// to the plain pack doubled the space it needed and failed with
	/// "isn't enough space" on devices with plenty free for one copy.
	/// Going backwards is safe: each frame lands past its source
	/// chunk, over bytes of later chunks that were already sealed.
	static func sealFileInPlace(_ url: URL, password: String, progress: (Double) -> Void = { _ in }) throws {
		let handle = try FileHandle(forUpdating: url)
		defer { try? handle.close() }
		let size = try handle.seekToEnd()
		let chunks = size == 0 ? 0 : Int((size + UInt64(_chunkCount) - 1) / UInt64(_chunkCount))

		if password.isEmpty {
			// Shift backwards by the magic length, then write it.
			var remaining = size
			while remaining > 0 {
				try Task.checkCancellation()
				progress(size == 0 ? 1 : Double(size - remaining) / Double(size))
				let count = min(UInt64(_chunkCount), remaining)
				let start = remaining - count
				try autoreleasepool {
					try handle.seek(toOffset: start)
					let data = try _readExact(handle, Int(count)) ?? Data()
					guard data.count == Int(count) else { throw Failure.cryptoFailed }
					try handle.seek(toOffset: start + UInt64(plainMagic.count))
					try handle.write(contentsOf: data)
				}
				remaining = start
			}
			try handle.seek(toOffset: 0)
			try handle.write(contentsOf: plainMagic)
			try handle.truncate(atOffset: size + UInt64(plainMagic.count))
			return
		}

		let salt = try _randomBytes(saltCount)
		let key = try _deriveKey(password: password, salt: salt)
		let header = streamMagic.count + saltCount
		// Frame = 4-byte length + nonce/tag overhead (28) + chunk.
		let frameOverhead = 4 + 28
		for index in stride(from: chunks - 1, through: 0, by: -1) {
			try Task.checkCancellation()
			progress(chunks == 0 ? 1 : Double(chunks - 1 - index) / Double(chunks))
			// Pool per chunk (see sealFile): chunk + sealed box
			// are ~8 MiB a round and must die each round.
			try autoreleasepool {
				let start = UInt64(index) * UInt64(_chunkCount)
				let count = min(UInt64(_chunkCount), size - start)
				try handle.seek(toOffset: start)
				let chunk = try _readExact(handle, Int(count)) ?? Data()
				guard chunk.count == Int(count),
				      let combined = try AES.GCM.seal(chunk, using: key).combined
				else { throw Failure.cryptoFailed }
				let destination = UInt64(header + index * (_chunkCount + frameOverhead))
				var length = UInt32(combined.count).bigEndian
				try handle.seek(toOffset: destination)
				try handle.write(contentsOf: Data(bytes: &length, count: 4))
				try handle.write(contentsOf: combined)
			}
		}
		try handle.seek(toOffset: 0)
		try handle.write(contentsOf: streamMagic)
		try handle.write(contentsOf: salt)
		let finalSize = chunks == 0
			? UInt64(header)
			: UInt64(header + (chunks - 1) * (_chunkCount + frameOverhead))
				+ UInt64(frameOverhead) + (size - UInt64(chunks - 1) * UInt64(_chunkCount))
		try handle.truncate(atOffset: finalSize)
	}

	/// File-to-file unseal for every format ever written: plain (0),
	/// single-blob encrypted (1, read whole — those backups predate
	/// Library support and are small), chunked encrypted (2).
	static func unsealFile(_ source: URL, to destination: URL, password: String, progress: (Double) -> Void = { _ in }) throws {
		let input = try FileHandle(forReadingFrom: source)
		defer { try? input.close() }
		guard let head = try input.read(upToCount: plainMagic.count),
		      head.count == plainMagic.count
		else { throw Failure.badFormat }

		FileManager.default.createFile(atPath: destination.path, contents: nil)
		let output = try FileHandle(forWritingTo: destination)
		defer { try? output.close() }

		if head == plainMagic {
			try _copyChunks(input, output, progress: progress)
			return
		}

		guard head == magic || head == streamMagic else { throw Failure.badFormat }
		guard !password.isEmpty else { throw Failure.passwordRequired }
		guard let salt = try input.read(upToCount: saltCount), salt.count == saltCount else {
			throw Failure.badFormat
		}
		let key = try _deriveKey(password: password, salt: salt)

		if head == magic {
			// Single-blob format: the whole box and its
			// plaintext are in memory at once, so a crafted
			// or corrupted multi-gigabyte RYUKBK1 file would
			// jetsam the app instead of failing. Real
			// single-blob backups predate Library support
			// and are far below this cap.
			let start = try input.offset()
			let end = try input.seekToEnd()
			guard end - start <= 512 * 1024 * 1024 else {
				throw Failure.badFormat
			}
			try input.seek(toOffset: start)
			let box = try input.readToEnd() ?? Data()
			do {
				try output.write(contentsOf: AES.GCM.open(try AES.GCM.SealedBox(combined: box), using: key))
			} catch {
				throw Failure.wrongPassword
			}
			return
		}

		let totalSize = (try? source.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
		while true {
			try Task.checkCancellation()
			if totalSize > 0, let offset = try? input.offset() {
				progress(min(1, Double(offset) / Double(totalSize)))
			}
			let done = try autoreleasepool { () throws -> Bool in
				guard let header = try _readExact(input, 4) else { return true }
				guard header.count == 4 else { throw Failure.badFormat }
				let length = header.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).bigEndian }
				// A frame is one chunk plus nonce and tag; anything
				// bigger is corruption, not a chunk to allocate.
				guard length > 0, length <= UInt32(_chunkCount + 64),
				      let box = try _readExact(input, Int(length)),
				      box.count == Int(length)
				else { throw Failure.badFormat }
				do {
					try output.write(contentsOf: AES.GCM.open(try AES.GCM.SealedBox(combined: box), using: key))
				} catch {
					throw Failure.wrongPassword
				}
				return false
			}
			if done { break }
		}
	}

	static func seal(_ plaintext: Data, password: String) throws -> Data {
		guard !password.isEmpty else { return plainMagic + plaintext }

		let salt = try _randomBytes(saltCount)
		let sealed = try AES.GCM.seal(plaintext, using: try _deriveKey(password: password, salt: salt))
		guard let combined = sealed.combined else { throw Failure.cryptoFailed }
		var out = magic
		out.append(salt)
		out.append(combined)
		return out
	}

	static func unseal(_ data: Data, password: String) throws -> Data {
		if data.prefix(plainMagic.count) == plainMagic {
			return data.dropFirst(plainMagic.count)
		}
		guard data.count > magic.count + saltCount, data.prefix(magic.count) == magic else {
			throw Failure.badFormat
		}
		guard !password.isEmpty else { throw Failure.passwordRequired }
		let salt = data.subdata(in: magic.count..<(magic.count + saltCount))
		let box = data.subdata(in: (magic.count + saltCount)..<data.count)
		let key = try _deriveKey(password: password, salt: salt)
		do {
			return try AES.GCM.open(try AES.GCM.SealedBox(combined: box), using: key)
		} catch {
			throw Failure.wrongPassword
		}
	}

	/// read(upToCount:) may return short before EOF; frames need exact.
	private static func _readExact(_ handle: FileHandle, _ count: Int) throws -> Data? {
		var data = Data()
		data.reserveCapacity(count)
		while data.count < count {
			guard let chunk = try handle.read(upToCount: count - data.count), !chunk.isEmpty else {
				return data.isEmpty ? nil : data
			}
			data.append(chunk)
		}
		return data
	}

	private static func _randomBytes(_ count: Int) throws -> Data {
		var bytes = Data(count: count)
		let status = bytes.withUnsafeMutableBytes { buffer -> Int32 in
			guard let base = buffer.baseAddress else { return errSecAllocate }
			return SecRandomCopyBytes(kSecRandomDefault, count, base)
		}
		guard status == errSecSuccess else { throw Failure.cryptoFailed }
		return bytes
	}

	private static func _deriveKey(password: String, salt: Data) throws -> SymmetricKey {
		var derived = [UInt8](repeating: 0, count: 32)
		let pw = Array(password.utf8)
		let status = pw.withUnsafeBytes { pwBuf in
			salt.withUnsafeBytes { saltBuf in
				CCKeyDerivationPBKDF(
					CCPBKDFAlgorithm(kCCPBKDF2),
					pwBuf.baseAddress?.assumingMemoryBound(to: Int8.self), pw.count,
					saltBuf.bindMemory(to: UInt8.self).baseAddress, salt.count,
					CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
					UInt32(iterations),
					&derived, derived.count
				)
			}
		}
		guard Int(status) == kCCSuccess else { throw Failure.cryptoFailed }
		return SymmetricKey(data: Data(derived))
	}
}
