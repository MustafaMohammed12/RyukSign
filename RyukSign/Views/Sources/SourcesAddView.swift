//
//  SourcesAddView.swift
//  RyukSign
//
//  Created by samara on 1.05.2025.
//

import SwiftUI
import NimbleViews
import NimbleExtensions
import AltSourceKit
import NimbleJSON
import OSLog
import UIKit.UIImpactFeedbackGenerator

// MARK: - View
struct SourcesAddView: View {
	@Environment(\.dismiss) var dismiss

	@State private var _filteredRecommendedSourcesData: [(url: URL, data: ASRepository)] = []
	func _refreshFilteredRecommendedSourcesData() {
		let filtered = recommendedSourcesData
			.filter { (url, data) in
				let id = data.id ?? url.absoluteString
				return !Storage.shared.sourceExists(id)
			}
			.sorted { lhs, rhs in
				let lhsName = lhs.data.name ?? ""
				let rhsName = rhs.data.name ?? ""
				return lhsName.localizedCaseInsensitiveCompare(rhsName) == .orderedAscending
			}
		_filteredRecommendedSourcesData = filtered
	}

	@State var recommendedSourcesData: [(url: URL, data: ASRepository)] = []
	/// Featured sources, each verified live 2026-12-27: official or
	/// developer-run legal sources, plus GitHub repos whose Releases
	/// carry IPA assets (handled by the GitHub source support).
	/// Static: rebuilt (with force-unwrapped URL parsing) on
	/// every view init before.
	static let recommendedSources: [URL] = [
		"https://apps.altstore.io",
		"https://sidestore.io/apps-v2.json",
		"https://alt.getutm.app",
		"https://provenance-emu.com/apps.json",
		"https://altstore.oatmealdome.me/",
		"https://alt.crystall1ne.dev",
		"https://stikdebug.xyz/index.json",
		"https://ish.app/altstore.json",
		"https://dl.yattee.stream/altstore.json",
		"https://xitrix.github.io/iTorrent/AltStore.json",
		"https://raw.githubusercontent.com/Aidoku/Aidoku/altstore/apps.json",
		"https://apps.manicemu.site/altstore",
		"https://pokemmo.com/altstore",
		"https://github.com/hrydgard/ppsspp",
		"https://github.com/LiveContainer/LiveContainer",
		"https://github.com/claration/feather",
		"https://github.com/DonutWare/Fladder"
	].compactMap { URL(string: $0) }

	/// Markdown-parsed once per app language instead of on
	/// every body pass (each keystroke in the URL field
	/// re-parsed it).
	private static var _footerCache: [String: AttributedString] = [:]
	static var _sourceURLFooter: AttributedString {
		let language = String.appLanguageCode ?? ""
		if let cached = _footerCache[language] { return cached }
		let parsed = (try? AttributedString(markdown: String.localized("AltStore repositories and GitHub repositories (github.com/owner/repo or just owner/repo) are supported. GitHub sources list IPA assets from Releases.") + " [\(String.localized("Learn more about how to setup a repository..."))](https://faq.altstore.io/developers/make-a-source)")) ?? AttributedString()
		_footerCache[language] = parsed
		return parsed
	}

	// MARK: - Ryuk Repos Collection
	@State var ryukRepos: [URL] = []
	@State var ryukReposCount: Int = 0
	@State var ryukReposFetchError: String? = nil

	@State private var _isImporting = false
	@State var _isAddingRyukRepos = false
	@State var _isFetchingRyukRepos = false
	@State private var _isSavingSource = false
	@State private var _addingFeaturedURLs: Set<URL> = []
	@State private var _sourceURL = ""
	@State private var _userAgent: String?
	@State private var _showRyukErrorAlert = false

	// MARK: Body
	var body: some View {
		NBNavigationView(String.localized("Add Source"), displayMode: .inline) {
			formContent
				.toolbar { toolbarContent }
				.animation(.default, value: _filteredRecommendedSourcesData.map { $0.data.id ?? "" })
				.alert("Failed to Load Wasmio Repos", isPresented: $_showRyukErrorAlert) {
					Button("OK", role: .cancel) { }
					Button("Retry") {
						Task {
							await _fetchRyukReposList()
						}
					}
				} message: {
					Text(verbatim: ryukReposFetchError ?? String.localized("An unknown error occurred"))
				}
				.task {
					// Parallel: the repos list used to wait
					// behind fetching/decoding all 17
					// featured catalogs.
					async let recommended: Void = _fetchRecommendedRepositories()
					async let ryuk: Void = _fetchRyukReposList()
					_ = await (recommended, ryuk)
				}
		}
	}

	@ViewBuilder
	var formContent: some View {
		Form {
			sourceURLSection
			importExportSection
			ryukReposSection
			displaySection
			featuredSection
		}
		.dismissableKeyboard()
	}

	@ViewBuilder
	var sourceURLSection: some View {
		NBSection(String.localized("Source URL")) {
			TextField(String.localized("Enter Source URL"), text: $_sourceURL)
				.keyboardType(.URL)
				.textInputAutocapitalization(.never)
			NavigationLink {
				Form {
					UserAgentOverrideSections(value: $_userAgent)
				}
				.navigationTitle(String.localized("User-Agent"))
			} label: {
				LabeledContent(String.localized("User-Agent"), value: _userAgent == nil ? String.localized("Default") : String.localized("Custom"))
			}
		} footer: {
			Text(Self._sourceURLFooter)
		}
	}

	@ViewBuilder
	var importExportSection: some View {
		Section {
			Button(String.localized("Import"), systemImage: "square.and.arrow.down") {
				_isImporting = true
				_fetchImportedRepositories(UIPasteboard.general.string) { success, count in
					_isImporting = false
					if success, count == 0 {
						Toast.success(String.localized("Those sources are already added"))
					} else if success {
						Toast.success(count == 1 ? String.localized("Successfully imported 1 source") : String.localized("Successfully imported %lld sources", arguments: count))
					} else {
						Toast.error(String.localized("No valid sources found in clipboard"), duration: .sticky)
					}
				}
			}
			.disabled(_isImporting || _isAddingRyukRepos || _isSavingSource)

			Button(String.localized("Export"), systemImage: "doc.on.doc") {
				// sourceURL is optional (everywhere else in
				// Storage it is compactMap'd); force-unwrapping
				// it here crashed Export on a source without one.
				let urls = Storage.shared.getSources()
					.compactMap { $0.sourceURL?.absoluteString }
				if urls.isEmpty {
					Toast.error(String.localized("No sources to export"), duration: .sticky)
				} else {
					UIPasteboard.general.string = urls.joined(separator: "\n")
					Toast.success(urls.count == 1 ? String.localized("Successfully exported 1 source to clipboard") : String.localized("Successfully exported %lld sources to clipboard", arguments: urls.count))
				}
			}
		} footer: {
			Text(verbatim: .localized("Supports importing from KravaSign/MapleSign and ESign."))
		}
	}

	@ViewBuilder
	var ryukReposSection: some View {
		Section {
			Button(action: {
				if ryukRepos.isEmpty {
					Task {
						await _fetchRyukReposList()
						if !ryukRepos.isEmpty {
							_isAddingRyukRepos = true
							_addRyukRepos()
						}
					}
				} else {
					_isAddingRyukRepos = true
					_addRyukRepos()
				}
			}) {
				HStack {
					Image(systemName: "bolt.fill")
						.foregroundColor(.orange)
					VStack(alignment: .leading, spacing: 2) {
						Text("Wasmio Repos")
							.font(.wasm(.headline))
							.foregroundColor(.primary)
						if ryukReposCount > 0 {
							Text("Add \(ryukReposCount) Wasmio curated repositories")
								.font(.wasm(.caption))
								.foregroundColor(.secondary)
						} else if ryukReposFetchError != nil {
							Text("Tap to retry loading repositories")
								.font(.wasm(.caption))
								.foregroundColor(.red)
						} else {
							Text("Loading repositories...")
								.font(.wasm(.caption))
								.foregroundColor(.secondary)
						}
					}
					Spacer()
					if _isAddingRyukRepos || (ryukReposCount == 0 && ryukReposFetchError == nil) {
						ProgressView()
							.scaleEffect(0.8)
					} else if ryukReposFetchError != nil {
						Image(systemName: "exclamationmark.triangle")
							.foregroundColor(.red)
							.font(.wasm(.caption))
					} else {
						Image(systemName: "chevron.right")
							.foregroundColor(.secondary)
							.font(.wasm(.caption))
					}
				}
				.contentShape(Rectangle())
			}
			.buttonStyle(PlainButtonStyle())
			.disabled(_isAddingRyukRepos || (ryukReposCount == 0 && ryukReposFetchError == nil))
		} footer: {
			if let error = ryukReposFetchError {
				Text(error)
					.foregroundColor(.red)
			} else {
				Text("Add a collection of popular repositories curated for Wasmio.")
			}
		}
	}

	@ViewBuilder
	var displaySection: some View {
		Section {
			SourcesHomePicker()
		} footer: {
			Text(verbatim: .localized("Default View is what the Sources tab opens to."))
		}
	}

	@ViewBuilder
	var featuredSection: some View {
		if !_filteredRecommendedSourcesData.isEmpty {
			NBSection(String.localized("Featured")) {
				ForEach(_filteredRecommendedSourcesData, id: \.url) { (url, source) in
					HStack(spacing: 2) {
						FRIconCellView(
							title: source.name ?? String.localized("Unknown"),
							subtitle: url.absoluteString,
							iconUrl: source.currentIconURL
						)
						Button {
							guard !_addingFeaturedURLs.contains(url) else { return }
							_addingFeaturedURLs.insert(url)
							Storage.shared.addSource(url, repository: source) { error in
								_addingFeaturedURLs.remove(url)
								_refreshFilteredRecommendedSourcesData()
								if let error = error {
									Toast.error(error.localizedDescription, duration: .sticky)
								} else {
									let sourceName = source.name ?? String.localized("Repository")
									Toast.success(String.localized("Successfully added %@", arguments: sourceName))
								}
							}
						} label: {
							NBButton(String.localized("Add"), systemImage: "arrow.down", style: .text)
						}
						.disabled(_addingFeaturedURLs.contains(url))
					}
				}
			} footer: {
				Text(verbatim: .localized("Official and developer-run sources, verified live. GitHub entries install IPA assets from Releases."))
			}
		}
	}

	@ToolbarContentBuilder
	var toolbarContent: some ToolbarContent {
		NBToolbarButton(role: .cancel)

		if !_isImporting && !_isAddingRyukRepos && !_isSavingSource {
			NBToolbarButton(
				String.localized("Save"),
				style: .text,
				placement: .confirmationAction,
				isDisabled: _userAgent.map { UserAgentSettings.validated($0) == nil } ?? false
			) {
				// Pasted URLs routinely carry surrounding
				// whitespace/newlines, which URL(string:)
				// rejects as "Invalid URL".
				let trimmedURL = _sourceURL
					.trimmingCharacters(in: .whitespacesAndNewlines)
				if trimmedURL.isEmpty {
					dismiss()
					return
				}

				_isSavingSource = true
				FR.handleSource(trimmedURL, showAlerts: false, userAgent: _userAgent) { result in
					_isSavingSource = false
					switch result {
					case .success(let sourceName):
						Toast.success(String.localized("Successfully added %@", arguments: sourceName))
						dismiss()
					case .failure(let error):
						Toast.error(error.localizedDescription, duration: .sticky)
					}
				}
			}
		} else {
			ToolbarItem(placement: .confirmationAction) {
				ProgressView()
			}
		}
	}

}
