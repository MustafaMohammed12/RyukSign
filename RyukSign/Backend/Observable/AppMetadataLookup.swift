//
//  AppMetadataLookup.swift
//  RyukSign
//
//  Extra app-page facts AltStore source JSON doesn't carry (supported
//  languages, minimum iOS as a fallback) from the public iTunes lookup
//  API — the same endpoint AppStoreHelper uses for screenshots.
//  Cached per bundle ID in memory and on disk (7 days, misses
//  1 day) so reopening an app page — or relaunching — doesn't
//  refetch facts that barely change; empty when not listed.
//

import Foundation

@MainActor
enum AppMetadataLookup {
	struct Metadata: Codable, Sendable {
		var languages: [String] = []
		var minimumOSVersion: String?
		// App Store listing facts for the App Store-style detail
		// page. All optional: shown only when the listing really
		// carries them, never invented.
		var rating: Double?
		var ratingCount: Int?
		var ageRating: String?
		var genre: String?
		var developer: String?
		var fileSizeBytes: Int64?
		var version: String?
		var releaseNotes: String?
		var appDescription: String?
		var releaseDate: Date?
		var sellerName: String?
		var trackName: String?
		var artworkURL: URL?
		/// Original App Store screenshots (iPhone first),
		/// for poster artwork. Optional so entries cached
		/// before this field existed still decode.
		var screenshotURLs: [URL]?
		/// App Store track ID, needed for the customer
		/// reviews feed. Optional so entries cached before
		/// this field existed still decode.
		var trackId: Int?
		/// Device models the listing declares support for
		/// (e.g. "iPhone12ProMax-iPhone12ProMax"), for the
		/// Information section's Compatibility row. Optional
		/// so entries cached before this field existed still
		/// decode; a fetched listing stores [] when Apple
		/// sends none, so nil means "not fetched yet".
		var supportedDevices: [String]?
		/// Content advisories behind the age rating (e.g.
		/// "Infrequent/Mild Cartoon or Fantasy Violence"),
		/// verbatim from the listing. Same nil/[] contract
		/// as supportedDevices. The lookup payload carries
		/// no in-app-purchase, privacy, or accessibility
		/// facts, so those rows are omitted, never invented.
		var advisories: [String]?
	}

	/// One real App Store customer review, verbatim from
	/// Apple's customer-reviews feed — never invented,
	/// summarised, or reworded.
	struct Review: Codable, Identifiable, Sendable {
		var id: String
		var author: String
		var title: String
		var body: String
		var rating: Int
		var version: String?
		var date: Date?
	}

	private struct _Response: Decodable, Sendable {
		struct Result: Decodable, Sendable {
			let languageCodesISO2A: [String]?
			let minimumOsVersion: String?
			let averageUserRating: Double?
			let userRatingCount: Int?
			let contentAdvisoryRating: String?
			let primaryGenreName: String?
			let artistName: String?
			let fileSizeBytes: String?
			let version: String?
			let releaseNotes: String?
			let description: String?
			let currentVersionReleaseDate: String?
			let sellerName: String?
			let trackName: String?
			let artworkUrl512: String?
			let trackId: Int?
			let bundleId: String?
			let screenshotUrls: [String]?
			let ipadScreenshotUrls: [String]?
			let supportedDevices: [String]?
			let advisories: [String]?
		}
		let results: [Result]
	}

	private struct _Entry: Codable, Sendable {
		var date: Date
		var metadata: Metadata
	}

	private static var _cache: [String: _Entry]?
	private static var _cacheLoadTask: Task<[String: _Entry], Never>?
	private static var _inFlight: [String: Task<Metadata, Never>] = [:]
	/// Save coalescing generation (see _saveCache).
	private static var _saveGeneration = 0

	private static var _fileURL: URL {
		URL.applicationSupportDirectory
			.appendingPathComponent("Wasmio", isDirectory: true)
			.appendingPathComponent("AppStoreMetadata.json")
	}

	/// First load reads + decodes up to 300 description-heavy
	/// entries; that used to run synchronously on the main
	/// actor inside the first metadata()/batch call, freezing
	/// the push (or Home's ranking pass) behind a file decode.
	/// Load off-main once, coalesced; callers all await.
	private static func _loadCache() async -> [String: _Entry] {
		if let cache = _cache { return cache }
		if let running = _cacheLoadTask {
			let loaded = await running.value
			if _cache == nil { _cache = loaded }
			return _cache ?? loaded
		}
		let fileURL = _fileURL
		let task = Task.detached(priority: .utility) {
			(try? Data(contentsOf: fileURL))
				.flatMap { try? JSONDecoder().decode([String: _Entry].self, from: $0) } ?? [:]
		}
		_cacheLoadTask = task
		let loaded = await task.value
		if _cache == nil { _cache = loaded }
		_cacheLoadTask = nil
		return _cache ?? loaded
	}

	private static func _saveCache() {
		guard var cache = _cache else { return }
		// Cap growth: descriptions/release notes make entries
		// chunky, and 300 recent apps is plenty of warm pages.
		if cache.count > 300 {
			let excess = cache.sorted { $0.value.date < $1.value.date }
				.prefix(cache.count - 300)
			for (key, _) in excess { cache.removeValue(forKey: key) }
			_cache = cache
		}
		// Coalesced + debounced: a Top 10 Games batch store
		// used to spawn one full-cache JSON encode + atomic
		// write PER GAME (up to 40 racing writes of a
		// description-heavy file) on every ranking pass —
		// IO/CPU storm behind Home scroll. Only the latest
		// snapshot writes, once, behind the paint.
		_saveGeneration += 1
		let generation = _saveGeneration
		let snapshot = cache
		let fileURL = _fileURL
		Task.detached(priority: .utility) {
			try? await Task.sleep(nanoseconds: 400_000_000)
			let current = await MainActor.run { generation == _saveGeneration }
			guard current else { return }
			try? FileManager.default.createDirectory(
				at: fileURL.deletingLastPathComponent(),
				withIntermediateDirectories: true
			)
			if let data = try? JSONEncoder().encode(snapshot) {
				// Recheck after the encode: a newer save
				// scheduled while this snapshot encoded
				// must not be overwritten by it landing last.
				let stillCurrent = await MainActor.run { generation == _saveGeneration }
				guard stillCurrent else { return }
				try? data.write(to: fileURL, options: .atomic)
			}
		}
	}

	private static func _isFresh(_ entry: _Entry) -> Bool {
		// A miss (not on the App Store) expires sooner: the app
		// may get listed, and a day of empty facts is enough.
		let ttl: TimeInterval = entry.metadata.trackName == nil ? 86_400 : 7 * 86_400
		return Date().timeIntervalSince(entry.date) < ttl
	}

	static func metadata(for bundleID: String) async -> Metadata {
		if let entry = await _loadCache()[bundleID], _isFresh(entry) {
			// Entries cached before trackId existed would
			// block the reviews feed for a week; refetch
			// those once so the field lands. Same for the
			// Information section's supportedDevices /
			// advisories: nil there means a pre-field cache.
			if entry.metadata.trackName == nil
				|| (entry.metadata.trackId != nil
					&& entry.metadata.screenshotURLs != nil
					&& entry.metadata.supportedDevices != nil
					&& entry.metadata.advisories != nil) {
				return entry.metadata
			}
		}
		// Coalesce concurrent lookups for the same app (detail
		// page + Top 10 artwork ask at the same time).
		if let running = _inFlight[bundleID] {
			return await running.value
		}
		let task = Task { await _fetch(bundleID) }
		_inFlight[bundleID] = task
		let result = await task.value
		_inFlight[bundleID] = nil
		return result
	}

	/// Query-value encoding that also escapes `&`, `=` and
	/// `+`: `.urlQueryAllowed` leaves them, so a source-
	/// controlled bundle ID could inject extra lookup
	/// parameters (or turn into spaces via `+`).
	private nonisolated static func _encodedQueryValue(_ value: String) -> String? {
		value.addingPercentEncoding(
			withAllowedCharacters: CharacterSet.urlQueryAllowed
				.subtracting(CharacterSet(charactersIn: "&=+")))
	}

	/// One lookup round-trip with decode + mapping off the
	/// main actor (a 40-result batch payload decoded on main
	/// behind Home scroll). `nil` = network/HTTP/parse
	/// failure (never cached); `[]` = Apple answered, no
	/// such app (cacheable miss).
	private nonisolated static func _lookupMetadata(
		from url: URL
	) async -> [(bundleId: String?, metadata: Metadata)]? {
		guard
			let (data, response) = try? await URLSession.shared.data(from: url),
			(response as? HTTPURLResponse)?.statusCode == 200
		else { return nil }
		return await Task.detached(priority: .utility) {
			guard let decoded = try? JSONDecoder().decode(_Response.self, from: data)
			else { return nil }
			return decoded.results.map { (bundleId: $0.bundleId, metadata: _metadata(from: $0)) }
		}.value
	}

	private static func _fetch(_ bundleID: String) async -> Metadata {
		// Same storefront as the batch lookup and
		// AppStoreHelper: without `country` a non-US-only
		// listing missed here while its banner resolved.
		let country = Locale.current.region?.identifier ?? "US"
		guard
			let encoded = _encodedQueryValue(bundleID),
			let url = URL(string: "https://itunes.apple.com/lookup?bundleId=\(encoded)&country=\(country)"),
			let results = await _lookupMetadata(from: url)
		else {
			// Network/parse failure is not a miss — don't cache
			// it, or one offline moment empties the page for a day.
			return await _loadCache()[bundleID]?.metadata ?? Metadata()
		}
		// The result must be THIS app: caching whatever
		// came first under the requested bundle ID would
		// pin another app's rating/reviews to this page
		// for a week if Apple ever answers differently.
		guard let first = results.first(where: {
			$0.bundleId == nil
				|| $0.bundleId?.lowercased() == bundleID.lowercased()
		}) else {
			// Cache the miss too, so scrolling back to this app
			// doesn't refetch a bundle ID the App Store doesn't know.
			await _store(Metadata(), for: bundleID)
			return Metadata()
		}
		await _store(first.metadata, for: bundleID)
		return first.metadata
	}

	private nonisolated static func _metadata(from first: _Response.Result) -> Metadata {
		let iso = ISO8601DateFormatter()
		let shots = (first.screenshotUrls?.isEmpty == false)
			? first.screenshotUrls ?? [] : first.ipadScreenshotUrls ?? []
		return Metadata(
			languages: first.languageCodesISO2A ?? [],
			minimumOSVersion: first.minimumOsVersion,
			// Apple sends 0 / 0 for an unrated listing:
			// that is "no rating", not a 0.0-star app.
			rating: (first.averageUserRating ?? 0) > 0
				? first.averageUserRating : nil,
			ratingCount: (first.userRatingCount ?? 0) > 0
				? first.userRatingCount : nil,
			ageRating: first.contentAdvisoryRating,
			genre: first.primaryGenreName,
			developer: first.artistName,
			fileSizeBytes: first.fileSizeBytes.flatMap { Int64($0) },
			version: first.version,
			releaseNotes: first.releaseNotes,
			appDescription: first.description,
			releaseDate: first.currentVersionReleaseDate.flatMap { iso.date(from: $0) },
			sellerName: first.sellerName,
			trackName: first.trackName,
			artworkURL: first.artworkUrl512.flatMap(URL.init(string:)),
			screenshotURLs: shots.compactMap(URL.init(string:)),
			trackId: first.trackId,
			supportedDevices: first.supportedDevices ?? [],
			advisories: first.advisories ?? []
		)
	}

	/// Batch lookup for ranking (Top 10 Games): real App
	/// Store rating / rating count / release date /
	/// screenshots for many bundle IDs in chunked
	/// multi-bundle requests instead of one request per
	/// game. Fresh cache entries are reused; misses are
	/// cached like single lookups; a network failure
	/// returns whatever stale cache exists and caches
	/// nothing. Keys are the bundle IDs as passed in.
	static func metadata(forBundleIDs bundleIDs: [String]) async -> [String: Metadata] {
		var result: [String: Metadata] = [:]
		var missing: [String] = []
		var missingSeen = Set<String>()
		let cache = await _loadCache()
		for bundleID in bundleIDs where result[bundleID] == nil {
			if let entry = cache[bundleID], _isFresh(entry),
			   entry.metadata.trackName == nil
				|| (entry.metadata.trackId != nil
					&& entry.metadata.screenshotURLs != nil
					&& entry.metadata.supportedDevices != nil
					&& entry.metadata.advisories != nil) {
				result[bundleID] = entry.metadata
			} else if missingSeen.insert(bundleID).inserted {
				missing.append(bundleID)
			}
		}
		// A single lookup for the same app may already be
		// running (detail page open while ranking runs):
		// join it instead of asking Apple twice.
		var toFetch: [String] = []
		for bundleID in missing {
			if let running = _inFlight[bundleID] {
				result[bundleID] = await running.value
			} else {
				toFetch.append(bundleID)
			}
		}
		guard !toFetch.isEmpty else { return result }
		let country = Locale.current.region?.identifier ?? "US"
		for start in stride(from: 0, to: toFetch.count, by: 40) {
			let chunk = Array(toFetch[start..<min(start + 40, toFetch.count)])
			// Encode each ID on its own; only the separators
			// stay literal commas. If any ID fails to
			// encode, the whole chunk falls back below —
			// dropping it from the query would cache it
			// as an App Store miss it never was.
			let encoded = chunk.map { _encodedQueryValue($0) }
			let joined = encoded.compactMap { $0 }
				.joined(separator: ",")
			guard
				encoded.allSatisfy({ $0 != nil }),
				!joined.isEmpty,
				let url = URL(string: "https://itunes.apple.com/lookup?bundleId=\(joined)&country=\(country)"),
				let results = await _lookupMetadata(from: url)
			else {
				// Offline chunk: stale cache beats nothing,
				// and nothing new is cached.
				for bundleID in chunk {
					if let stale = _cache?[bundleID]?.metadata {
						result[bundleID] = stale
					}
				}
				continue
			}
			var byLower: [String: Metadata] = [:]
			for item in results {
				guard let id = item.bundleId else { continue }
				byLower[id.lowercased()] = item.metadata
			}
			// Merge the whole chunk into the cache in one
			// mutation; copying the 300-entry dictionary per
			// game on the main actor was pure waste. One
			// save after the whole batch (see _saveCache
			// coalescing).
			if _cache == nil { _cache = [:] }
			for bundleID in chunk {
				let metadata = byLower[bundleID.lowercased()] ?? Metadata()
				_cache?[bundleID] = _Entry(date: Date(), metadata: metadata)
				result[bundleID] = metadata
			}
		}
		_saveCache()
		return result
	}

	private static func _store(_ metadata: Metadata, for bundleID: String) async {
		// Await the first load so a store landing during it
		// can't clobber the on-disk cache with one entry.
		_ = await _loadCache()
		if _cache == nil { _cache = [:] }
		_cache?[bundleID] = _Entry(date: Date(), metadata: metadata)
		_saveCache()
	}

	// MARK: - Real App Store reviews

	private struct _ReviewEntry: Codable, Sendable {
		var date: Date
		var reviews: [Review]
	}

	private static var _reviewCache: [String: _ReviewEntry]?
	private static var _reviewCacheLoadTask: Task<[String: _ReviewEntry], Never>?
	private static var _reviewsInFlight: [String: Task<[Review], Never>] = [:]
	/// Save coalescing generation (see _saveReviewCache).
	private static var _reviewSaveGeneration = 0

	private static var _reviewFileURL: URL {
		URL.applicationSupportDirectory
			.appendingPathComponent("Wasmio", isDirectory: true)
			.appendingPathComponent("AppStoreReviews.json")
	}

	/// Same off-main first load as _loadCache.
	private static func _loadReviewCache() async -> [String: _ReviewEntry] {
		if let cache = _reviewCache { return cache }
		if let running = _reviewCacheLoadTask {
			let loaded = await running.value
			if _reviewCache == nil { _reviewCache = loaded }
			return _reviewCache ?? loaded
		}
		let fileURL = _reviewFileURL
		let task = Task.detached(priority: .utility) {
			(try? Data(contentsOf: fileURL))
				.flatMap { try? JSONDecoder().decode([String: _ReviewEntry].self, from: $0) } ?? [:]
		}
		_reviewCacheLoadTask = task
		let loaded = await task.value
		if _reviewCache == nil { _reviewCache = loaded }
		_reviewCacheLoadTask = nil
		return _reviewCache ?? loaded
	}

	private static func _saveReviewCache() {
		guard var cache = _reviewCache else { return }
		if cache.count > 300 {
			let excess = cache.sorted { $0.value.date < $1.value.date }
				.prefix(cache.count - 300)
			for (key, _) in excess { cache.removeValue(forKey: key) }
			_reviewCache = cache
		}
		// Coalesced + debounced like _saveCache: uncoalesced,
		// concurrent review stores raced whole-cache writes
		// and an older snapshot could land last, silently
		// dropping newer entries.
		_reviewSaveGeneration += 1
		let generation = _reviewSaveGeneration
		let snapshot = cache
		let fileURL = _reviewFileURL
		Task.detached(priority: .utility) {
			try? await Task.sleep(nanoseconds: 400_000_000)
			let current = await MainActor.run { generation == _reviewSaveGeneration }
			guard current else { return }
			try? FileManager.default.createDirectory(
				at: fileURL.deletingLastPathComponent(),
				withIntermediateDirectories: true
			)
			if let data = try? JSONEncoder().encode(snapshot) {
				// Recheck after the encode: a newer save
				// scheduled while this snapshot encoded
				// must not be overwritten by it landing last.
				let stillCurrent = await MainActor.run { generation == _reviewSaveGeneration }
				guard stillCurrent else { return }
				try? data.write(to: fileURL, options: .atomic)
			}
		}
	}

	/// Up to 3 most recent real App Store reviews for the
	/// app page's review cards. Cached on disk for a day
	/// (reviews move faster than listing facts); empty when
	/// the app isn't listed or has no written reviews.
	/// The user's storefront first, US as fallback when it
	/// has none — either way the text is Apple's, verbatim.
	static func reviews(for bundleID: String) async -> [Review] {
		if let entry = await _loadReviewCache()[bundleID] {
			// An empty result is only trusted briefly: Apple's
			// feed intermittently answers 200 with no entries
			// for apps that plainly have reviews, and caching
			// that for a day hid the cards until tomorrow.
			let ttl: TimeInterval = entry.reviews.isEmpty ? 1_800 : 86_400
			if Date().timeIntervalSince(entry.date) < ttl {
				return entry.reviews
			}
		}
		if let running = _reviewsInFlight[bundleID] {
			return await running.value
		}
		let task = Task { await _fetchReviews(bundleID) }
		_reviewsInFlight[bundleID] = task
		let result = await task.value
		_reviewsInFlight[bundleID] = nil
		return result
	}

	private static func _fetchReviews(_ bundleID: String) async -> [Review] {
		// No track ID = not listed (or lookup failed):
		// no reviews exist to show, and nothing is cached
		// here — the metadata cache already governs retry.
		guard let trackId = await metadata(for: bundleID).trackId else {
			return []
		}
		let storefront = (Locale.current.region?.identifier ?? "US").lowercased()
		// Apple's feed is flaky per URL spelling: one spelling
		// can answer 200-empty while another returns the
		// reviews. Walk the spellings (user storefront first,
		// then US) and keep the first non-empty answer.
		var fetched: [Review]?
		var sawAnswer = false
		for store in storefront == "us" ? ["us"] : [storefront, "us"] {
			for variant in _ReviewFeedVariant.allCases {
				let result = await _reviewsFeed(
					trackId: trackId, storefront: store, variant: variant)
				if let result {
					sawAnswer = true
					if !result.isEmpty {
						fetched = result
						break
					}
				}
			}
			if fetched != nil { break }
		}
		guard let reviews = fetched else {
			// No spelling produced reviews. Stale real cards
			// beat blanking the section, and an empty answer
			// must never overwrite them.
			if let stale = await _loadReviewCache()[bundleID]?.reviews,
			   !stale.isEmpty {
				return stale
			}
			guard sawAnswer else { return [] }
			// Apple answered everywhere with no written
			// reviews: cache that briefly (see reviews()).
			_ = await _loadReviewCache()
			if _reviewCache == nil { _reviewCache = [:] }
			_reviewCache?[bundleID] = _ReviewEntry(date: Date(), reviews: [])
			_saveReviewCache()
			return []
		}
		_ = await _loadReviewCache()
		if _reviewCache == nil { _reviewCache = [:] }
		_reviewCache?[bundleID] = _ReviewEntry(date: Date(), reviews: reviews)
		_saveReviewCache()
		return reviews
	}

	/// URL spellings of the same feed; Apple caches them
	/// separately and any one can be empty while another
	/// has the reviews.
	private enum _ReviewFeedVariant: CaseIterable, Sendable {
		case recent
		case recentAltSpelling
		case helpful

		func path(trackId: Int) -> String {
			switch self {
			case .recent:
				return "page=1/id=\(trackId)/sortby=mostrecent/json"
			case .recentAltSpelling:
				return "id=\(trackId)/sortBy=mostRecent/page=1/json"
			case .helpful:
				return "page=1/id=\(trackId)/sortby=mosthelpful/json"
			}
		}
	}

	/// One customer-reviews feed round-trip. `nil` means
	/// the request failed; `[]` means Apple answered and
	/// there are no written reviews in this storefront.
	private nonisolated static func _reviewsFeed(
		trackId: Int, storefront: String, variant: _ReviewFeedVariant
	) async -> [Review]? {
		guard let url = URL(string: "https://itunes.apple.com/\(storefront)/rss/customerreviews/\(variant.path(trackId: trackId))")
		else { return nil }
		var request = URLRequest(url: url)
		request.timeoutInterval = 12
		guard
			let (data, response) = try? await URLSession.shared.data(for: request),
			(response as? HTTPURLResponse)?.statusCode == 200,
			let feed = await Task.detached(priority: .utility, operation: {
				try? JSONDecoder().decode(_ReviewsFeed.self, from: data)
			}).value
		else { return nil }
		let iso = ISO8601DateFormatter()
		var seen = Set<String>()
		return feed.entries.compactMap { entry -> Review? in
			// Entry 0 of page 1 is the app itself (metadata,
			// no im:rating) — it must be skipped, not fail
			// the whole decode. That strict decode is why
			// the cards never appeared: every real feed
			// threw, entries came back [], and the empty
			// result was cached.
			guard let ratingLabel = entry.rating?.label,
				  let rating = Int(ratingLabel),
				  (1...5).contains(rating),
				  let id = entry.id?.label,
				  let rawBody = entry.content?.label
			else { return nil }
			let body = rawBody.trimmingCharacters(in: .whitespacesAndNewlines)
			guard !body.isEmpty, seen.insert(id).inserted
			else { return nil }
			return Review(
				id: id,
				author: entry.author?.name.label ?? "",
				title: (entry.title?.label ?? "")
					.trimmingCharacters(in: .whitespacesAndNewlines),
				body: body,
				rating: rating,
				version: entry.version?.label,
				date: entry.updated.flatMap { iso.date(from: $0.label) }
			)
		}
		.prefix(3)
		.map { $0 }
	}

	/// Apple's RSS-as-JSON shape: every value is wrapped
	/// in a `label`, and a single review arrives as one
	/// object instead of a one-element array.
	private struct _ReviewsFeed: Decodable, Sendable {
		struct Label: Decodable, Sendable { let label: String }
		struct Author: Decodable, Sendable { let name: Label }
		struct Entry: Decodable, Sendable {
			// Every field optional: the app-metadata entry
			// Apple puts first has no rating/content, and
			// one such entry must not fail the whole array.
			let id: Label?
			let title: Label?
			let content: Label?
			let author: Author?
			let rating: Label?
			let version: Label?
			let updated: Label?

			enum CodingKeys: String, CodingKey {
				case id, title, content, author, updated
				case rating = "im:rating"
				case version = "im:version"
			}
		}
		let entries: [Entry]

		private enum _Keys: String, CodingKey { case feed }
		private enum _FeedKeys: String, CodingKey { case entry }

		init(from decoder: Decoder) throws {
			let root = try decoder.container(keyedBy: _Keys.self)
			let feed = try root.nestedContainer(keyedBy: _FeedKeys.self, forKey: .feed)
			if let many = try? feed.decode([Entry].self, forKey: .entry) {
				entries = many
			} else if let one = try? feed.decode(Entry.self, forKey: .entry) {
				entries = [one]
			} else {
				entries = []
			}
		}
	}

	/// "EN, AR, FR" -> localized language names in the user's locale,
	/// de-duplicated and sorted, e.g. ["Arabic", "English", "French"].
	static func languageNames(for codes: [String]) -> [String] {
		var seen = Set<String>()
		return codes
			.compactMap { code -> String? in
				let normalized = code.lowercased()
				guard seen.insert(normalized).inserted else { return nil }
				return Locale.current.localizedString(forLanguageCode: normalized)
					?? code.uppercased()
			}
			.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
	}
}
