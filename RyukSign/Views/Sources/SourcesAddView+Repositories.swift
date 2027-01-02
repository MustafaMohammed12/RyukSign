//
//  SourcesAddView+Repositories.swift
//  RyukSign
//

import SwiftUI
import NimbleViews
import AltSourceKit
import OSLog
import UIKit.UIImpactFeedbackGenerator

extension SourcesAddView {
	/// How many of these would actually be added:
	/// Storage silently skips identifiers already
	/// present, so reporting dict.count claimed
	/// "added N" for sources the user already had.
	func _newSourceCount(_ dict: [URL: ASRepository]) -> Int {
		var identifiers = Set<String>()
		return dict.filter { url, repo in
			let identifier = repo.id ?? url.absoluteString
			return identifiers.insert(identifier).inserted
				&& !Storage.shared.sourceExists(identifier)
		}.count
	}

	// MARK: - Fetch Ryuk Repos List
	func _fetchRyukReposList() async {
		// One fetch at a time: .task, the retry alert and
		// the section button could all race the same list.
		let shouldFetch = await MainActor.run { () -> Bool in
			guard !_isFetchingRyukRepos else { return false }
			_isFetchingRyukRepos = true
			ryukReposFetchError = nil
			return true
		}
		guard shouldFetch else { return }
		defer {
			Task { @MainActor in _isFetchingRyukRepos = false }
		}

		do {
			let (data, response) = try await URLSession.shared.data(from: RyukSignAPI.reposListURL)

			guard let httpResponse = response as? HTTPURLResponse,
				httpResponse.statusCode == 200 else {
				await MainActor.run {
					ryukReposFetchError = .localized("Failed to fetch repository list. Server returned an error.")
					Logger.misc.error("Failed to fetch Ryuk repos: Invalid response")
				}
				return
			}

			let raw = try JSONSerialization.jsonObject(with: data, options: [])

			guard let strings = raw as? [String] else {
				await MainActor.run {
					ryukReposFetchError = .localized("Unexpected JSON format in repos.json")
				}
				return
			}

			// Only real http(s) source URLs, de-duplicated:
			// a relative/junk string used to inflate the
			// count and then fail silently at add time.
			var seen = Set<String>()
			let urls = strings.compactMap { raw -> URL? in
				let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
				guard let url = URL(string: trimmed),
					let scheme = url.scheme?.lowercased(),
					scheme == "http" || scheme == "https",
					url.host != nil,
					seen.insert(url.absoluteString).inserted
				else { return nil }
				return url
			}

			await MainActor.run {
				ryukRepos = urls
				ryukReposCount = urls.count
				ryukReposFetchError = nil
				Logger.misc.info("Successfully fetched \(urls.count) Ryuk repos")
			}

		} catch {
			await MainActor.run {
				if (error as NSError).code == NSURLErrorNotConnectedToInternet ||
					(error as NSError).code == NSURLErrorTimedOut ||
					(error as NSError).code == NSURLErrorNetworkConnectionLost {
					ryukReposFetchError = .localized("No internet connection. Please check your network and try again.")
				} else {
					ryukReposFetchError = .localized("Failed to load repositories: %@", arguments: error.localizedDescription)
				}
				ryukReposCount = 0
				Logger.misc.error("Failed to fetch Ryuk repos: \(error.localizedDescription)")
			}
		}
	}

	// MARK: - Ryuk Repos Handler
	func _addRyukRepos() {
		guard !ryukRepos.isEmpty else {
			_isAddingRyukRepos = false
			Toast.error(String.localized("No Wasmio repositories available"), duration: .sticky)
			return
		}

		Task {
			let fetched = await FR.fetchRepositories(from: ryukRepos)
			let dict = Dictionary(fetched, uniquingKeysWith: { first, _ in first })

			await MainActor.run {
				if dict.isEmpty {
					_isAddingRyukRepos = false
					Toast.error(String.localized("Failed to fetch repository data. Please check your connection and try again."), duration: .sticky)
				} else {
					let newCount = _newSourceCount(dict)
					// addSources can call back more than
					// once (per-repo error + final): the
					// toast/dismiss must happen once.
					var finished = false
					Storage.shared.addSources(repos: dict) { _ in
						guard !finished else { return }
						finished = true
						Toast.success(newCount == 0
							? String.localized("Those repositories are already added")
							: String.localized("Successfully added %lld Wasmio repositories", arguments: newCount))
						_isAddingRyukRepos = false
						_refreshFilteredRecommendedSourcesData()
						dismiss()
					}
				}
			}
		}
	}

	func _fetchRecommendedRepositories() async {
		let fetched = await FR.fetchRepositories(from: Self.recommendedSources)
		await MainActor.run {
			recommendedSourcesData = fetched
			_refreshFilteredRecommendedSourcesData()
		}
	}

	func _fetchImportedRepositories(
		_ code: String?,
		competion: @escaping (Bool, Int) -> Void
	) {
		guard let code else {
			competion(false, 0)
			return
		}

		Task {
			// Clipboard decode (base64/decrypt/split of an
			// arbitrarily large paste) off the main thread;
			// it ran in the button action before.
			let repoUrls = await Task.detached(priority: .userInitiated) {
				ASDeobfuscator(with: code).decode()
					.compactMap { URL(string: $0) }
			}.value
			guard !repoUrls.isEmpty else {
				await MainActor.run { competion(false, 0) }
				return
			}

			let fetched = await FR.fetchRepositories(from: repoUrls)

			let dict = Dictionary(fetched, uniquingKeysWith: { first, _ in first })

			await MainActor.run {
				if dict.isEmpty {
					competion(false, 0)
				} else {
					let newCount = _newSourceCount(dict)
					var finished = false
					Storage.shared.addSources(repos: dict) { _ in
						guard !finished else { return }
						finished = true
						// Completion thread isn't Storage's
						// contract; the caller touches UI state.
						Task { @MainActor in competion(true, newCount) }
					}
				}
			}
		}
	}

}
