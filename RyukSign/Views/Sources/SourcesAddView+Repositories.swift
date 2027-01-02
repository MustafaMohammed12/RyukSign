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

			let urls = strings.compactMap { URL(string: $0) }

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
			Toast.error(String.localized("No WasmSign repositories available"), duration: .sticky)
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
					Storage.shared.addSources(repos: dict) { _ in
						Toast.success(String.localized("Successfully added %lld WasmSign repositories", arguments: dict.count))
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
					Storage.shared.addSources(repos: dict) { _ in
						// Completion thread isn't Storage's
						// contract; the caller touches UI state.
						Task { @MainActor in competion(true, dict.count) }
					}
				}
			}
		}
	}

}
