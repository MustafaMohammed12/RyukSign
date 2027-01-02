//
//  ZipWriter.swift
//  RyukSign
//
//  Created by Ryuk
//

import Foundation
import Minizip

// Zip.zipFiles encrypts with a zero CRC, which every other unzipper rejects as a wrong password
enum ZipWriter {
	struct Failure: LocalizedError {
		var errorDescription: String? { .localized("Couldn't create the archive.") }
	}

	private static let _utf8Names: UInt = 1 << 11

	private struct Entry {
		let url: URL
		let path: String
		let isDirectory: Bool
		let size: Int64
		let date: Date
	}

	/// Entries at caller-chosen archive paths, read straight from
	/// where they live — a full backup streams the Library in place
	/// instead of copying gigabytes into staging first. Directories
	/// are walked recursively; symlinked files are stored dereferenced.
	static func write(
		entries roots: [(url: URL, path: String)],
		skippingTopLevel: [String: Set<String>] = [:],
		to destination: URL,
		level: Int32,
		progress: (Double) -> Void = { _ in }
	) throws {
		let entries = try roots.flatMap {
			try _entries($0.url, named: $0.path, skippingTopLevel: skippingTopLevel[$0.path] ?? [])
		}
		try _write(entries, to: destination, password: nil, level: level, progress: progress)
	}

	static func write(_ urls: [URL], to destination: URL, password: String?, level: Int32, progress: (Double) -> Void) throws {
		var names = Set<String>()
		let entries = try urls.flatMap { try _entries($0, named: _unique($0, &names)) }
		try _write(entries, to: destination, password: password, level: level, progress: progress)
	}

	private static func _write(_ entries: [Entry], to destination: URL, password: String?, level: Int32, progress: (Double) -> Void) throws {
		let total = max(1, entries.reduce(0) { $0 + $1.size })

		guard let zip = zipOpen(destination.path, APPEND_STATUS_CREATE) else { throw Failure() }
		var written: Int64 = 0
		var lastProgress = -1.0

		do {
			for entry in entries {
				// Cancel from the progress card stops the
				// archive between files, not at the end.
				try Task.checkCancellation()
				// One pool per entry: a backup streams tens of
				// thousands of files (Telegram/Tweaks) on a
				// detached task with no pool drain until it
				// ends, so autoreleased buffers from every
				// read/write used to pile up for the whole
				// archive and jetsam the app mid-backup.
				try autoreleasepool {
					var info = _info(entry.date)
					let crc = password == nil || entry.isDirectory ? 0 : try _crc(entry.url)
					guard zipOpenNewFileInZip4(
						zip, entry.path, &info, nil, 0, nil, 0, nil,
						Z_DEFLATED, level, 0, -MAX_WBITS, DEF_MEM_LEVEL, Z_DEFAULT_STRATEGY,
						entry.isDirectory ? nil : password, crc, 1, _utf8Names
					) == ZIP_OK else { throw Failure() }

					if !entry.isDirectory {
						try _stream(entry.url) { buffer in
							guard zipWriteInFileInZip(zip, buffer.baseAddress, UInt32(buffer.count)) == ZIP_OK else { throw Failure() }
							written += Int64(buffer.count)
							// Per-64KiB callbacks flooded the
							// caller's progress state; a tenth
							// of a percent is plenty.
							let fraction = Double(written) / Double(total)
							if fraction - lastProgress >= 0.001 || fraction >= 1 {
								lastProgress = fraction
								progress(fraction)
							}
						}
					}
					guard zipCloseFileInZip(zip) == ZIP_OK else { throw Failure() }
				}
			}
		} catch {
			zipClose(zip, nil)
			try? FileManager.default.removeItem(at: destination)
			throw error
		}
		guard zipClose(zip, nil) == ZIP_OK else {
			try? FileManager.default.removeItem(at: destination)
			throw Failure()
		}
	}

	private static func _unique(_ url: URL, _ names: inout Set<String>) -> String {
		var name = url.lastPathComponent
		var number = 2
		while !names.insert(name).inserted {
			let file = url.lastPathComponent as NSString
			name = "\(file.deletingPathExtension) (\(number))" + (file.pathExtension.isEmpty ? "" : ".\(file.pathExtension)")
			number += 1
		}
		return name
	}

	private static func _entries(_ root: URL, named name: String, skippingTopLevel: Set<String> = []) throws -> [Entry] {
		let base = root.standardizedFileURL.path
		let keys: [URLResourceKey] = [.isDirectoryKey, .isRegularFileKey, .fileSizeKey, .contentModificationDateKey, .isSymbolicLinkKey]

		func entry(_ url: URL) -> Entry? {
			guard let values = try? url.resourceValues(forKeys: Set(keys)) else { return nil }
			// A symlinked file is stored dereferenced (its target's
			// bytes under the link's name); a symlinked directory is
			// left out rather than duplicated or followed outside.
			var linkedDirectory: ObjCBool = false
			if values.isSymbolicLink == true,
			   FileManager.default.fileExists(atPath: url.path, isDirectory: &linkedDirectory),
			   linkedDirectory.boolValue {
				return nil
			}
			let isDirectory = values.isDirectory == true
			// Only directories and regular files can be archived.
			// A FIFO/socket/device in the tree (TDLib and tweak
			// bundles both leave odd files behind) would block
			// forever on open or fail the whole backup.
			guard isDirectory || values.isRegularFile == true else { return nil }
			let relative = name + url.standardizedFileURL.path.dropFirst(base.count)
			return Entry(
				url: url,
				path: isDirectory ? relative + "/" : relative,
				isDirectory: isDirectory,
				size: Int64(values.isSymbolicLink == true
					? (try? url.resolvingSymlinksInPath().resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
					: values.fileSize ?? 0),
				date: values.contentModificationDate ?? Date()
			)
		}

		guard let rootEntry = entry(root) else { return [] }
		guard rootEntry.isDirectory else { return [rootEntry] }

		guard let enumerator = FileManager.default.enumerator(
			at: root, includingPropertiesForKeys: keys) else { return [rootEntry] }
		var entries = [rootEntry]
		var enumerated = 0
		while let item = enumerator.nextObject() {
			// Walking a huge tree is itself the long part
			// before any byte is written: Cancel must land
			// here too, not only between archived files.
			enumerated += 1
			if enumerated % 1024 == 0 { try Task.checkCancellation() }
			guard let url = item as? URL else { continue }
			// Prune whole subtrees instead of walking them and
			// filtering after: Telegram's files/ downloads are
			// excluded from the backup but used to be enumerated
			// in full, and a symlinked directory must never be
			// descended (duplication, or a cycle that enumerates
			// forever and jetsams).
			let values = try? url.resourceValues(
				forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
			if values?.isDirectory == true {
				let relative = url.standardizedFileURL.path.dropFirst(base.count + 1)
				let top = String(relative.split(separator: "/").first ?? "")
				if skippingTopLevel.contains(top)
					|| values?.isSymbolicLink == true {
					enumerator.skipDescendants()
					continue
				}
			} else if !skippingTopLevel.isEmpty {
				let relative = url.standardizedFileURL.path.dropFirst(base.count + 1)
				if skippingTopLevel.contains(
					String(relative.split(separator: "/").first ?? "")) {
					continue
				}
			}
			if let child = autoreleasepool(invoking: { entry(url) }) {
				entries.append(child)
			}
		}
		return entries
	}

	private static func _stream(_ url: URL, _ body: (UnsafeRawBufferPointer) throws -> Void) throws {
		let handle = try FileHandle(forReadingFrom: url)
		defer { try? handle.close() }
		while true {
			// Between chunks, not just between files: one
			// multi-gigabyte entry (a Library IPA) otherwise
			// ignores Cancel until it is fully archived.
			try Task.checkCancellation()
			// Pool per chunk, same jetsam guard as _write: the
			// chunk and its bridged buffers die here, not at
			// the end of a multi-gigabyte archive.
			let done = try autoreleasepool { () throws -> Bool in
				guard let chunk = try handle.read(upToCount: 1 << 16),
				      !chunk.isEmpty else { return true }
				try chunk.withUnsafeBytes(body)
				return false
			}
			if done { break }
		}
	}

	private static func _crc(_ url: URL) throws -> UInt {
		var crc: UInt = 0
		try _stream(url) { buffer in
			crc = crc32(crc, buffer.bindMemory(to: UInt8.self).baseAddress, UInt32(buffer.count))
		}
		return crc
	}

	private static func _info(_ date: Date) -> zip_fileinfo {
		let parts = Calendar(identifier: .gregorian).dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
		var info = zip_fileinfo()
		info.tmz_date = tm_zip(
			tm_sec: UInt32(parts.second ?? 0),
			tm_min: UInt32(parts.minute ?? 0),
			tm_hour: UInt32(parts.hour ?? 0),
			tm_mday: UInt32(parts.day ?? 1),
			tm_mon: UInt32((parts.month ?? 1) - 1),
			tm_year: UInt32(parts.year ?? 1980)
		)
		return info
	}
}
