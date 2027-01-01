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
			while let chunk = try input.read(upToCount: _chunkCount), !chunk.isEmpty {
				try output.write(contentsOf: chunk)
			}
			return
		}

		let salt = try _randomBytes(saltCount)
		let key = try _deriveKey(password: password, salt: salt)
		try output.write(contentsOf: streamMagic)
		try output.write(contentsOf: salt)
		while let chunk = try input.read(upToCount: _chunkCount), !chunk.isEmpty {
			guard let combined = try AES.GCM.seal(chunk, using: key).combined else {
				throw Failure.cryptoFailed
			}
			var length = UInt32(combined.count).bigEndian
			try output.write(contentsOf: Data(bytes: &length, count: 4))
			try output.write(contentsOf: combined)
		}
	}


	/// Seal a file in place, expanding it backwards chunk by chunk.
	/// A full backup is gigabytes; writing a second sealed copy next
	/// to the plain pack doubled the space it needed and failed with
	/// "isn't enough space" on devices with plenty free for one copy.
	/// Going backwards is safe: each frame lands past its source
	/// chunk, over bytes of later chunks that were already sealed.
	static func sealFileInPlace(_ url: URL, password: String) throws {
		let handle = try FileHandle(forUpdating: url)
		defer { try? handle.close() }
		let size = try handle.seekToEnd()
		let chunks = size == 0 ? 0 : Int((size + UInt64(_chunkCount) - 1) / UInt64(_chunkCount))

		if password.isEmpty {
			// Shift backwards by the magic length, then write it.
			var remaining = size
			while remaining > 0 {
				let count = min(UInt64(_chunkCount), remaining)
				let start = remaining - count
				try handle.seek(toOffset: start)
				let data = try _readExact(handle, Int(count)) ?? Data()
				guard data.count == Int(count) else { throw Failure.cryptoFailed }
				try handle.seek(toOffset: start + UInt64(plainMagic.count))
				try handle.write(contentsOf: data)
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
	static func unsealFile(_ source: URL, to destination: URL, password: String) throws {
		let input = try FileHandle(forReadingFrom: source)
		defer { try? input.close() }
		guard let head = try input.read(upToCount: plainMagic.count),
		      head.count == plainMagic.count
		else { throw Failure.badFormat }

		FileManager.default.createFile(atPath: destination.path, contents: nil)
		let output = try FileHandle(forWritingTo: destination)
		defer { try? output.close() }

		if head == plainMagic {
			while let chunk = try input.read(upToCount: _chunkCount), !chunk.isEmpty {
				try output.write(contentsOf: chunk)
			}
			return
		}

		guard head == magic || head == streamMagic else { throw Failure.badFormat }
		guard !password.isEmpty else { throw Failure.passwordRequired }
		guard let salt = try input.read(upToCount: saltCount), salt.count == saltCount else {
			throw Failure.badFormat
		}
		let key = try _deriveKey(password: password, salt: salt)

		if head == magic {
			let box = try input.readToEnd() ?? Data()
			do {
				try output.write(contentsOf: AES.GCM.open(try AES.GCM.SealedBox(combined: box), using: key))
			} catch {
				throw Failure.wrongPassword
			}
			return
		}

		while let header = try _readExact(input, 4) {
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
		}
	}

	static func seal(_ plaintext: Data, password: String) throws -> Data {
		guard !password.isEmpty else { return plainMagic + plaintext }

		let salt = try _randomBytes(saltCount)
		let sealed = try AES.GCM.seal(plaintext, using: try _deriveKey(password: password, salt: salt))
		var out = magic
		out.append(salt)
		out.append(sealed.combined!)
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
		let status = bytes.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, count, $0.baseAddress!) }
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
