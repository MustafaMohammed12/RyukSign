//
//  HomeHeroSnapshot.swift
//  RyukSign
//
//  Instant Home, first frame: the last hero the user saw is
//  persisted (text + downscaled artwork files) and restored
//  synchronously at view creation, so a cold launch paints the
//  finished hero immediately — artwork, title, description — instead
//  of a loading shape while catalogs decode and images fetch.
//  The live catalog rebuild replaces it behind the scenes and
//  re-saves the snapshot (prefetching the next batch's artwork
//  into the image pipeline at the same time).
//

import SwiftUI
import ImageIO
import Nuke

struct HomeHeroSnapshotItem: Codable, Identifiable, Sendable {
	let id: String
	let name: String
	let subtitle: String
	/// Legacy: hero meta line removed (title + description
	/// only); field kept so old snapshots still decode.
	let meta: String
	/// Remote artwork (screenshot, or icon when no screenshot).
	let artworkURL: String?
	let isIconArtwork: Bool
	/// Local downscaled copy in the snapshot cache directory.
	var artworkFile: String?
	let tintRed: Double
	let tintGreen: Double
	let tintBlue: Double
	/// Icon the colour field is derived from (v2). Persisted
	/// so the first frame can paint the exact field without
	/// waiting for the live catalog entry.
	var iconURL: String? = nil
	/// Spatial icon palette (v2): 4 RGB triples (top-leading,
	/// top-trailing, centre, bottom) + saturation = 13 values.
	/// First frame paints the finished gradient immediately —
	/// no slate placeholder, no icon fetch, no re-extraction.
	var palette: [Double]? = nil
	/// Arcade Games hero page: its poster fills the
	/// whole hero in Card and Full Screen; nil in
	/// older payloads.
	var isArcadeGame: Bool? = nil
	/// Exact-box renditions (poster9 files): the Full Screen
	/// whole-picture fit and the Cards fill crop, each
	/// decoded at its live box. No single bitmap can be
	/// both — a whole-fit banner upscales ~2.2x filling
	/// the tall card, a card crop is not the whole
	/// picture Full Screen shows — so both are stored
	/// and the showing style picks its own. Nil in
	/// older payloads (artworkFile alone then).
	var artworkFullFile: String? = nil
	var artworkCardFile: String? = nil
	/// Original artwork aspect, recorded at save time:
	/// the Cards rendition is cropped to the card box,
	/// so icon-in-disguise detection can no longer read
	/// it from the decoded bitmap.
	var artworkAspect: Double? = nil

	var tint: Color { Color(red: tintRed, green: tintGreen, blue: tintBlue) }

	/// Stored file for the showing style, falling back
	/// to the other rendition / legacy single file so
	/// an older snapshot still paints (as placeholder
	/// or, in older payloads, as the only copy there is).
	func artworkFile(card: Bool) -> String? {
		(card ? artworkCardFile : artworkFullFile)
			?? artworkFile
			?? (card ? artworkFullFile : artworkCardFile)
	}
}

struct HomeHeroSnapshot {
	var items: [HomeHeroSnapshotItem]
	var page: Int
	/// Decoded artwork by page index: the visible page at
	/// load (neighbours pre-decode into the store cache and
	/// the carousel's state, never in a view body).
	var images: [Int: UIImage]
}

enum HomeHeroSnapshotStore {
	private struct Payload: Codable {
		/// nil/1 = legacy payload; 2 adds iconURL + palette.
		var version: Int? = 2
		var items: [HomeHeroSnapshotItem]
		var page: Int
	}

	// Application Support, not Caches: iOS purges Caches under
	// storage pressure, which silently turned the next cold
	// launch back into a loading shape. Excluded from backup —
	// every byte here is re-downloadable artwork.
	static var directory: URL {
		URL.applicationSupportDirectory
			.appendingPathComponent("Wasmio", isDirectory: true)
			.appendingPathComponent("HomeHero", isDirectory: true)
	}

	private static var _legacyDirectory: URL {
		let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
			?? URL.temporaryDirectory
		return base.appendingPathComponent("wasm-home-hero", isDirectory: true)
	}

	/// Decoded snapshot artwork, shared by the first-frame
	/// load, the neighbour pre-decode and the carousel's
	/// off-main window decode.
	private static let _decodedCache: NSCache<NSString, UIImage> = {
		let cache = NSCache<NSString, UIImage>()
		cache.countLimit = 12
		// Bounded decode (see image(for:)): a poster
		// costs a few MB, neighbours stay resident.
		cache.totalCostLimit = 24 * 1024 * 1024
		return cache
	}()

	private static let _prepareLock = NSLock()
	private static var _prepared = false
	/// Guards _loaded + save/page generations (save runs
	/// detached, load/page run on the main thread).
	private static let _stateLock = NSLock()
	private static var _saveGeneration = 0
	private static var _pageGeneration = 0

	private static func _prepareDirectory() {
		_prepareLock.lock()
		defer { _prepareLock.unlock() }
		// Once per launch: directory creation + legacy
		// migration used to run (with a directory listing)
		// on every load, save and page change.
		guard !_prepared else { return }
		_prepared = true
		let fm = FileManager.default
		try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
		var values = URLResourceValues()
		values.isExcludedFromBackup = true
		var dir = directory
		try? dir.setResourceValues(values)
		// One-time migration from the old Caches location.
		guard let legacy = try? fm.contentsOfDirectory(
			at: _legacyDirectory, includingPropertiesForKeys: nil
		) else { return }
		for file in legacy {
			let destination = directory.appendingPathComponent(file.lastPathComponent)
			if fm.fileExists(atPath: destination.path) {
				try? fm.removeItem(at: file)
			} else {
				try? fm.moveItem(at: file, to: destination)
			}
		}
		try? fm.removeItem(at: _legacyDirectory)
	}

	private static var payloadURL: URL {
		directory.appendingPathComponent("snapshot.json")
	}

	/// Synchronous restore for the first frame: tiny JSON plus
	/// the visible page's (and neighbours') local artwork.
	/// Returns nil when nothing was ever saved (first install).
	private static var _loaded: HomeHeroSnapshot??
	static func load() -> HomeHeroSnapshot? {
		_stateLock.lock()
		if let cached = _loaded {
			_stateLock.unlock()
			return cached
		}
		_stateLock.unlock()
		let result = _loadFromDisk()
		_stateLock.lock()
		_loaded = result
		_stateLock.unlock()
		return result
	}

	private static func _loadFromDisk() -> HomeHeroSnapshot? {
		_prepareDirectory()
		guard let data = try? Data(contentsOf: payloadURL, options: .mappedIfSafe),
			  !data.isEmpty
		else { return nil }
		guard let payload = try? JSONDecoder().decode(Payload.self, from: data),
			  (payload.version ?? 1) <= 2,
			  !payload.items.isEmpty
		else {
			// Corrupt / future payload: drop it so the next
			// save starts clean instead of failing every launch.
			try? FileManager.default.removeItem(at: payloadURL)
			return nil
		}
		let items = Array(payload.items.prefix(10))
		let page = min(max(payload.page, 0), items.count - 1)
		// Only the visible page decodes synchronously for the
		// first frame, in the showing style's rendition
		// (neighbours used to add two more full hero JPEG
		// decodes to cold start). Current +/- 1 pre-decode
		// off-main into the decoded cache behind the paint;
		// the carousel also decodes its window into state,
		// so no neighbour ever decodes in a view body.
		let card = WasmHeroStyle.current == .card
		var images: [Int: UIImage] = [:]
		if let image = image(for: items[page], card: card) {
			images[page] = image
		}
		let neighbours = [page - 1, page + 1]
			.filter { items.indices.contains($0) }
			.map { items[$0] }
		if !neighbours.isEmpty {
			Task.detached(priority: .utility) {
				for item in neighbours { _ = image(for: item, card: card) }
			}
		}
		return HomeHeroSnapshot(items: items, page: page, images: images)
	}

	/// Clear Cache: hero snapshot + artwork + palettes go
	/// with the catalogs, so a cleared Home never resurrects
	/// a stale first frame.
	static func clear() {
		_stateLock.lock()
		_loaded = .some(nil)
		_saveGeneration += 1
		_pageGeneration += 1
		_stateLock.unlock()
		_decodedCache.removeAllObjects()
		HeroPaletteDiskCache.clear()
		Task.detached(priority: .utility) {
			try? FileManager.default.removeItem(at: directory)
			_prepareLock.lock()
			_prepared = false
			_prepareLock.unlock()
		}
	}

	static func image(for item: HomeHeroSnapshotItem) -> UIImage? {
		image(for: item, card: WasmHeroStyle.current == .card)
	}

	static func image(for item: HomeHeroSnapshotItem, card: Bool) -> UIImage? {
		guard let file = item.artworkFile(card: card) else { return nil }
		let url = directory.appendingPathComponent(file)
		// File names are content hashes (immutable), so the
		// name alone is the cache key — no filesystem stat on
		// every view-body call.
		let key = file as NSString
		if let cached = _decodedCache.object(forKey: key) { return cached }
		// Downsample during decode (ImageIO thumbnail) instead of
		// decoding the full JPEG and scaling it on every draw.
		// The stored rendition is already exact-box bounded
		// (Full fit / Cards crop at display scale), so the
		// cap must never downsample it below its box — the
		// old 1800px cap blurred wide landscape renditions
		// and did nothing for the portrait Cards upscale,
		// which was a stored-size problem, not a decode cap.
		// Icon tile is 140pt: 420px.
		let maxPixelSize = item.isIconArtwork ? 420 : 4096
		guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
			  let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, [
				kCGImageSourceCreateThumbnailFromImageAlways: true,
				kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
				kCGImageSourceCreateThumbnailWithTransform: true
			  ] as CFDictionary)
		else { return nil }
		let image = UIImage(cgImage: cgImage)
		_decodedCache.setObject(
			image, forKey: key,
			cost: cgImage.width * cgImage.height * 4
		)
		return image
	}

	/// Persist the visible hero window and prefetch artwork.
	/// The text payload (names, palettes, artwork references
	/// already on disk) is written FIRST, before any network
	/// prefetch: the old order wrote the snapshot only after
	/// every prefetch finished, so a slow network left the
	/// previous launch's hero as the next first frame.
	/// Rebuild bursts coalesce (latest window wins).
	/// `fullProcessor` / `cardProcessor` are the live
	/// hero processors at each style's exact box;
	/// prefetch and the showing style's local copy use
	/// the SAME one (one request, cache hit), and the
	/// other style's rendition is stored beside it.
	static func save(items: [HomeHeroSnapshotItem], page: Int,
					 prefetchURLs: [URL], iconStyle: Bool = false,
					 fullProcessor: HomeCoverCropProcessor,
					 cardProcessor: HomeCoverCropProcessor,
					 liveIsCard: Bool) {
		guard !items.isEmpty else { return }
		_stateLock.lock()
		_saveGeneration += 1
		let generation = _saveGeneration
		_stateLock.unlock()
		Task.detached(priority: .utility) {
			// Coalesce rebuild bursts during launch.
			try? await Task.sleep(nanoseconds: 250_000_000)
			guard _isCurrentSave(generation) else { return }
			let fm = FileManager.default
			_prepareDirectory()
			var saved = Array(items.prefix(10))
			// Reuse artwork files / palettes from the previous
			// snapshot for the same apps, so the immediate
			// payload below is already a finished first frame.
			if let previous = _diskPayload() {
				let byID = Dictionary(previous.items.map { ($0.id, $0) },
									  uniquingKeysWith: { first, _ in first })
				for index in saved.indices {
					guard let old = byID[saved[index].id] else { continue }
					// Reuse only current-generation files for
					// the same artwork: an older copy
					// (hero-poster8 width-only, hero-icon5)
					// must never be served again as the
					// sharp first frame — the width-only
					// banner upscaled ~2.2x in Cards.
					if old.artworkURL == saved[index].artworkURL {
						let prefix = saved[index].isIconArtwork
							? "hero-icon6-" : "hero-poster9-"
						func reusable(_ file: String?) -> String? {
							guard let file, file.hasPrefix(prefix),
								  fm.fileExists(atPath: directory
									.appendingPathComponent(file).path)
							else { return nil }
							return file
						}
						if saved[index].artworkFile == nil {
							saved[index].artworkFile = reusable(old.artworkFile)
						}
						if saved[index].artworkFullFile == nil {
							saved[index].artworkFullFile = reusable(old.artworkFullFile)
						}
						if saved[index].artworkCardFile == nil {
							saved[index].artworkCardFile = reusable(old.artworkCardFile)
						}
						if saved[index].artworkAspect == nil {
							saved[index].artworkAspect = old.artworkAspect
						}
					}
					if saved[index].palette == nil {
						// Only the same icon's palette may be
						// reused; a changed icon under the same
						// app id kept the old colours forever.
						saved[index].palette =
							(old.iconURL == saved[index].iconURL
								? old.palette : nil)
							?? saved[index].iconURL.flatMap(HeroPaletteDiskCache.components(for:))
					}
				}
			}
			for index in saved.indices where saved[index].palette == nil {
				saved[index].palette = saved[index].iconURL
					.flatMap(HeroPaletteDiskCache.components(for:))
			}
			_writePayload(saved, page: page)
			// Warm the pipeline cache for the visible
			// window, a few at a time, at low priority,
			// with the ONE live processor/box the showing
			// hero itself uses — the old prefetch decoded
			// a third size (390x697 fit) beside the live
			// 390x320 and the width-only local copy, so
			// nothing it warmed was ever the bitmap the
			// page displayed.
			let liveProcessor = liveIsCard ? cardProcessor : fullProcessor
			let iconURLs = Set(saved.compactMap { item -> String? in
				guard let raw = item.artworkURL else { return nil }
				return item.isIconArtwork
					|| (item.isArcadeGame != true && iconStyle)
					? raw : nil
			})
			var seen = Set<String>()
			let requests: [ImageRequest] = prefetchURLs.compactMap { url in
				guard seen.insert(url.absoluteString).inserted else { return nil }
				let isIcon = iconURLs.contains(url.absoluteString)
					|| (iconStyle && !saved.contains {
						$0.artworkURL == url.absoluteString
							&& $0.isArcadeGame == true
					})
				let processor: any ImageProcessing = isIcon
					? _HomeDecode.iconTile : liveProcessor
				return ImageRequest(
					url: url, processors: [processor],
					priority: .low)
			}
			for start in stride(from: 0, to: requests.count, by: 4) {
				let chunk = Array(requests[start..<min(start + 4, requests.count)])
				await withTaskGroup(of: Void.self) { group in
					for request in chunk {
						group.addTask {
							_ = try? await ImagePipeline.shared.image(for: request)
						}
					}
				}
			}
			guard _isCurrentSave(generation) else { return }
			// Local exact-box copies for the snapshot pages,
			// encoded a few at a time. Posters store BOTH
			// renditions — Full whole-fit and Cards fill
			// crop, each bounded by its fitted/display box
			// and never upscaled — because the old single
			// width-only copy (390pt wide) left a banner at
			// 1170x657px to fill a 1002x1464px card. The
			// showing style's rendition is the prefetch
			// request itself (cache hit, no third decode);
			// the other is one extra bounded decode in the
			// background. Filenames hash URL + processor
			// identifier, so a geometry change writes new
			// files instead of reusing the old box's.
			for start in stride(from: 0, to: saved.count, by: 3) {
				let end = min(start + 3, saved.count)
				let written: [(Int, String?, String?, String?, Double?)] =
					await withTaskGroup(
						of: (Int, String?, String?, String?, Double?)?.self
					) { group in
						for index in start..<end {
							let item = saved[index]
							group.addTask {
								guard let raw = item.artworkURL,
									  let url = URL(string: raw)
								else { return nil }
								// Stable across launches
								// (String.hashValue is not).
								func fileName(
									_ processor: any ImageProcessing,
									suffix: String) -> String {
									var hash: UInt64 = 5381
									for byte in (raw + "|" + processor.identifier).utf8 {
										hash = hash &* 33 &+ UInt64(byte)
									}
									return item.isIconArtwork
										? "hero-icon6-\(hash).jpg"
										: "hero-poster9-\(hash)-\(suffix).jpg"
								}
								func store(
									_ processor: any ImageProcessing,
									suffix: String
								) async -> (String?, Double?) {
									let name = fileName(processor, suffix: suffix)
									let request = ImageRequest(
										url: url, processors: [processor],
										priority: .low)
									guard let image = try? await ImagePipeline
										.shared.image(for: request)
									else { return (nil, nil) }
									let aspect = Double(
										HomeOriginalArtwork.aspect(of: image))
									let file = directory
										.appendingPathComponent(name)
									if !fm.fileExists(atPath: file.path) {
										// Processor output is already
										// exact-box pixels; encode as
										// is, no second downscale.
										guard let data = image.jpegData(
											compressionQuality: 0.95),
											(try? data.write(to: file, options: .atomic)) != nil
										else { return (nil, aspect) }
									}
									return (name, aspect)
								}
								if item.isIconArtwork {
									let (file, aspect) = await store(
										_HomeDecode.iconTile, suffix: "icon")
									return (index, file, nil, nil, aspect)
								}
								let (full, fullAspect) = await store(
									fullProcessor, suffix: "full")
								let (card, cardAspect) = await store(
									cardProcessor, suffix: "card")
								return (index, liveIsCard ? card : full,
										full, card, fullAspect ?? cardAspect)
							}
						}
						var out: [(Int, String?, String?, String?, Double?)] = []
						for await hit in group { if let hit { out.append(hit) } }
						return out
					}
				for (index, file, full, card, aspect) in written {
					if let file { saved[index].artworkFile = file }
					if let full { saved[index].artworkFullFile = full }
					if let card { saved[index].artworkCardFile = card }
					if let aspect { saved[index].artworkAspect = aspect }
				}
			}
			guard _isCurrentSave(generation) else { return }
			_writePayload(saved, page: page)
			// Prune artwork no longer referenced (palettes stay).
			let keep = Set(saved.flatMap {
				[$0.artworkFile, $0.artworkFullFile, $0.artworkCardFile]
					.compactMap { $0 }
			}).union(["snapshot.json", HeroPaletteDiskCache.fileName])
			if let files = try? fm.contentsOfDirectory(atPath: directory.path) {
				for file in files where !keep.contains(file) {
					try? fm.removeItem(at: directory.appendingPathComponent(file))
				}
			}
		}
	}

	private static func _isCurrentSave(_ generation: Int) -> Bool {
		_stateLock.lock()
		defer { _stateLock.unlock() }
		return generation == _saveGeneration
	}

	private static func _diskPayload() -> Payload? {
		guard let data = try? Data(contentsOf: payloadURL, options: .mappedIfSafe)
		else { return nil }
		return try? JSONDecoder().decode(Payload.self, from: data)
	}

	private static func _writePayload(_ items: [HomeHeroSnapshotItem], page: Int) {
		guard !items.isEmpty else { return }
		let clamped = min(max(page, 0), items.count - 1)
		let payload = Payload(version: 2, items: items, page: clamped)
		if let data = try? JSONEncoder().encode(payload) {
			try? data.write(to: payloadURL, options: .atomic)
		}
		_stateLock.lock()
		// Always move the in-memory copy: when load() had
		// cached nil (first install), saves never reached
		// _loaded and a recreated Home saw no hero at all.
		// Decoded images carry over only for the same item
		// ids in the same slots — keyed by index, they
		// otherwise paint the previous batch's artwork.
		let previous = _loaded ?? nil
		let sameItems = previous.map {
			$0.items.map(\.id) == items.map(\.id)
		} ?? false
		_loaded = HomeHeroSnapshot(
			items: items, page: clamped,
			images: sameItems ? (previous?.images ?? [:]) : [:])
		_stateLock.unlock()
	}

	/// Cheap page-only update so a relaunch resumes on the page
	/// the user left. Debounced and served from the in-memory
	/// snapshot — swiping/auto-advance used to read + decode +
	/// rewrite the whole payload on every page change.
	static func savePage(_ page: Int) {
		_stateLock.lock()
		_pageGeneration += 1
		let generation = _pageGeneration
		let saveGeneration = _saveGeneration
		if var current = _loaded ?? nil, !current.items.isEmpty {
			current.page = min(max(page, 0), current.items.count - 1)
			_loaded = current
		}
		_stateLock.unlock()
		Task.detached(priority: .utility) {
			try? await Task.sleep(nanoseconds: 600_000_000)
			_stateLock.lock()
			let current = generation == _pageGeneration
			let snapshot = _loaded ?? nil
			_stateLock.unlock()
			guard current else { return }
			_prepareDirectory()
			// A save() since this page change owns the items:
			// writing the captured snapshot would resurrect
			// the previous hero. Its payload already carries
			// a page; only the in-memory page above moved.
			_stateLock.lock()
			let saveMoved = saveGeneration != _saveGeneration
			_stateLock.unlock()
			if saveMoved {
				return
			} else if let snapshot, !snapshot.items.isEmpty {
				_writePayload(snapshot.items, page: page)
			} else if var payload = _diskPayload(), !payload.items.isEmpty {
				payload.version = 2
				payload.page = min(max(page, 0), payload.items.count - 1)
				if let encoded = try? JSONEncoder().encode(payload) {
					try? encoded.write(to: payloadURL, options: .atomic)
				}
			}
		}
	}

}

/// Persisted hero icon palettes (13 doubles per icon URL),
/// so a cold launch paints the exact colour field on the
/// first frame instead of slate-then-crossfade while the
/// icon re-downloads/re-extracts. One small JSON beside the
/// hero snapshot; loaded once, written debounced, capped.
enum HeroPaletteDiskCache {
	static let fileName = "palettes.json"
	private static let _limit = 240
	private static let _lock = NSLock()
	private static var _loaded = false
	private static var _values: [String: [Double]] = [:]
	private static var _order: [String] = []
	private static var _generation = 0

	private static var _url: URL {
		HomeHeroSnapshotStore.directory.appendingPathComponent(fileName)
	}

	static func components(for url: String) -> [Double]? {
		_lock.lock()
		defer { _lock.unlock() }
		_loadLocked()
		guard let value = _values[url], value.count == 13 else { return nil }
		return value
	}

	static func store(_ components: [Double], for url: String) {
		guard components.count == 13, !url.isEmpty else { return }
		_lock.lock()
		_loadLocked()
		if _values[url] == components {
			_lock.unlock()
			return
		}
		if _values[url] == nil { _order.append(url) }
		_values[url] = components
		while _order.count > _limit {
			_values.removeValue(forKey: _order.removeFirst())
		}
		_generation += 1
		let generation = _generation
		let snapshot = _values
		_lock.unlock()
		Task.detached(priority: .utility) {
			try? await Task.sleep(nanoseconds: 800_000_000)
			_lock.lock()
			let current = generation == _generation
			_lock.unlock()
			guard current,
				  let data = try? JSONEncoder().encode(snapshot)
			else { return }
			try? FileManager.default.createDirectory(
				at: HomeHeroSnapshotStore.directory,
				withIntermediateDirectories: true)
			try? data.write(to: _url, options: .atomic)
		}
	}

	static func clear() {
		_lock.lock()
		_values = [:]
		_order = []
		_loaded = true
		_generation += 1
		_lock.unlock()
		Task.detached(priority: .utility) {
			try? FileManager.default.removeItem(at: _url)
		}
	}

	private static func _loadLocked() {
		guard !_loaded else { return }
		_loaded = true
		guard let data = try? Data(contentsOf: _url, options: .mappedIfSafe),
			  let decoded = try? JSONDecoder().decode([String: [Double]].self, from: data)
		else { return }
		_values = decoded.filter { $0.value.count == 13 }
		_order = Array(_values.keys)
	}
}
