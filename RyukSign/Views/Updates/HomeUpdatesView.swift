//
//  HomeUpdatesView.swift
//  RyukSign
//
//  The Updates page behind Home's avatar, App Store account-page style,
//  but general: updates for installed apps, new versions of any app in
//  your sources/GitHub, and your Telegram channels. The tab/avatar
//  badge counts the same scope (installed updates + unseen new
//  versions); notifications already cover library + source/GitHub
//  releases via UpdateNotifications.
//

import SwiftUI
import UIKit
import Combine
import UserNotifications
import CoreData
import AltSourceKit
import NimbleExtensions

// MARK: - General updates model

@MainActor
final class GeneralUpdatesModel: ObservableObject {
	static let shared = GeneralUpdatesModel()

	/// A recent release of an app that is not in the library.
	struct NewVersion: Identifiable, Sendable {
		let source: ASRepository
		let app: ASRepository.App
		let sourceID: String?
		let sourceName: String
		let isGitHub: Bool
		let date: Date
		/// Stable identity for seen-tracking: source|app|version.
		let key: String
		var id: String { key }
	}

	@Published private(set) var newVersions: [NewVersion] = []
	@Published private(set) var unseenKeys: Set<String> = []

	/// Last computed badge, persisted so Home/tab show the count
	/// instantly on open. It only changes on a complete recompute
	/// (sources loaded), never counts up from 0 while loading.
	@Published private(set) var cachedBadgeCount: Int =
		UserDefaults.standard.integer(forKey: "RyukSign.generalUpdates.cachedBadge")
	@Published private(set) var cachedInstalledCount: Int =
		UserDefaults.standard.integer(forKey: "RyukSign.generalUpdates.cachedInstalled")
	@Published private(set) var cachedUnseenCount: Int =
		UserDefaults.standard.integer(forKey: "RyukSign.generalUpdates.cachedUnseen")

	/// Installed updates plus unseen new versions, from cache until
	/// a complete background refresh replaces it silently.
	var badgeCount: Int { cachedBadgeCount }

	/// Wasmio itself never counts toward this badge: its
	/// update is owned by SelfUpdateManager (card + its own
	/// notification), so counting it here double-counted the
	/// same update the self-update route already surfaces.
	private static func _isOwnBundle(_ bundleID: String?) -> Bool {
		guard let bundleID else { return false }
		let id = bundleID.lowercased()
		return id == "io.wasmsign.ios" || id == "ryuk2.anoxclan.com"
			|| id == Bundle.main.bundleIdentifier?.lowercased()
	}

	/// Installed-update half of the badge, own bundle excluded.
	private var _installedUpdateCount: Int {
		AppUpdateChecker.shared.hasComputed
			? AppUpdateChecker.shared.updates
				.filter { !Self._isOwnBundle($0.id) }.count
			: cachedInstalledCount
	}

	private func _persistBadge(installed: Int, unseen: Int) {
		// Equality guards: identical recomputes must not
		// republish, rewrite defaults, or re-set the icon
		// badge (each invalidated Home/tab observers).
		if cachedInstalledCount != installed { cachedInstalledCount = installed }
		if cachedUnseenCount != unseen { cachedUnseenCount = unseen }
		if cachedBadgeCount != installed + unseen { cachedBadgeCount = installed + unseen }
		let defaults = UserDefaults.standard
		defaults.set(cachedBadgeCount, forKey: "RyukSign.generalUpdates.cachedBadge")
		defaults.set(installed, forKey: "RyukSign.generalUpdates.cachedInstalled")
		defaults.set(unseen, forKey: "RyukSign.generalUpdates.cachedUnseen")
		defaults.set(newVersions.map(\.key), forKey: "RyukSign.generalUpdates.cachedSummary")
		defaults.set(Date.now.timeIntervalSince1970, forKey: "RyukSign.generalUpdates.cachedAt")
		_syncIconBadge()
	}

	/// iOS app-icon badge mirrors the Home bell count exactly,
	/// on every recompute and on clear (markAllSeen).
	func _syncIconBadge() {
		UNUserNotificationCenter.current().setBadgeCount(badgeCount)
	}

	private static let _seenKey = "RyukSign.generalUpdates.seen"
	// v2: seen keys moved to stable app identity (below), so
	// the baseline reseeds silently once instead of flooding
	// the badge with every current release as unseen.
	private static let _seededKey = "RyukSign.generalUpdates.seeded.v2"
	/// How far back a release still counts as a new version.
	private static let _window: TimeInterval = 14 * 24 * 3600
	private static let _cap = 60

	private var _task: Task<Void, Never>?
	private var _cancellables = Set<AnyCancellable>()

	private init() {
		Publishers.MergeMany(
			SourcesViewModel.shared.$sources.map { _ in }.eraseToAnyPublisher(),
			SourcesViewModel.shared.$isFinished.map { _ in }.eraseToAnyPublisher(),
			AppUpdateChecker.shared.$updates.map { _ in }.eraseToAnyPublisher(),
			SourceCollections.shared.$hiddenApps.removeDuplicates().map { _ in }.eraseToAnyPublisher()
		)
		.debounce(for: .milliseconds(300), scheduler: RunLoop.main)
		.sink { [weak self] in self?._recompute() }
		.store(in: &_cancellables)
		_syncIconBadge()
		_recompute()
	}

	func markAllSeen() {
		guard !unseenKeys.isEmpty else { return }
		// Ordered ledger: suffixing a Set drops arbitrary
		// entries, including ones just marked seen.
		var seen = UserDefaults.standard.stringArray(forKey: Self._seenKey) ?? []
		let known = Set(seen)
		seen.append(contentsOf: newVersions.map(\.key).filter { !known.contains($0) })
		UserDefaults.standard.set(Array(seen.suffix(500)), forKey: Self._seenKey)
		UserDefaults.standard.set(true, forKey: Self._seededKey)
		unseenKeys = []
		_persistBadge(installed: _installedUpdateCount, unseen: 0)
	}

	private struct _Snapshot: Sendable {
		let sourceID: String?
		let sourceName: String
		let repository: ASRepository
		let isGitHub: Bool
	}

	private func _recompute() {
		let snapshots: [_Snapshot] = SourcesViewModel.shared.sources
			.filter { $0.key.identifier != BuiltInSources.gamesIdentifier }
			.map { alt, repo in
			_Snapshot(
				sourceID: alt.identifier,
				sourceName: alt.name ?? repo.name ?? "",
				repository: repo,
				isGitHub: alt.sourceURL.flatMap { GitHubSource.parse($0) } != nil
			)
		}
		let libraryKeys = AppUpdateChecker.shared.libraryKeys
		let hidden = SourceCollections.shared.hiddenApps
		let window = Self._window
		let cap = Self._cap

		_task?.cancel()
		_task = Task {
			let built = await Task.detached(priority: .utility) { () -> [NewVersion] in
				let now = Date.now
				// One entry per app: bundle id AND normalized
				// name both map to the kept copy, so the same
				// app mirrored under another bundle id / name
				// variant never counts or shows twice.
				func normalizedName(_ name: String) -> String {
					var s = name.lowercased()
					for sep in ["_v", "-v", " v", "_", "-"] {
						if let r = s.range(of: sep) {
							let tail = s[r.upperBound...]
							if tail.first?.isNumber == true {
								s = String(s[..<r.lowerBound]); break
							}
						}
					}
					return s.filter { $0.isLetter || $0.isNumber }
				}
				var bestByApp: [String: NewVersion] = [:]
				for snapshot in snapshots {
					for app in snapshot.repository.apps {
						guard let version = app.currentVersion, !version.isEmpty,
							  let date = app.currentDate?.date,
							  date <= now.addingTimeInterval(24 * 3600),
							  date >= now.addingTimeInterval(-window)
						else { continue }
						// Installed apps live in the updates section,
						// never duplicated here.
						if let bundleID = app.id, libraryKeys.contains(bundleID) { continue }
						if SourceCollections.isHidden(app, in: snapshot.repository, hidden: hidden) { continue }
						let item = NewVersion(
							source: snapshot.repository,
							app: app,
							sourceID: snapshot.sourceID,
							sourceName: snapshot.sourceName,
							isGitHub: snapshot.isGitHub,
							date: date,
							// Stable identity only: currentUniqueId
							// embeds a per-decode UUID for versions[]
							// catalogs, so seen-tracking never matched
							// after a source reload and the badge
							// re-counted the same releases as unseen.
							key: (snapshot.sourceID ?? snapshot.sourceName) + "|"
								+ (app.id?.lowercased() ?? "name:" + app.currentName.lowercased())
								+ "|" + version
						)
						let bundleKey = (app.id ?? app.currentUniqueId).lowercased()
						let nameKey = normalizedName(app.currentName)
						let keys = nameKey.isEmpty
							? [bundleKey] : [bundleKey, "n:" + nameKey]
						let existing = keys.lazy.compactMap { bestByApp[$0] }.first
						if let existing {
							let existingVersion = existing.app.currentVersion ?? ""
							if date > existing.date
								|| (date == existing.date
									&& AppUpdateChecker.isNewerVersion(version, than: existingVersion)) {
								// Drop every key still pointing at
								// the replaced copy, or it would
								// survive as a duplicate.
								bestByApp = bestByApp.filter {
									$0.value.key != existing.key
								}
								for key in keys { bestByApp[key] = item }
							} else {
								// Loser keys still map to the kept
								// copy: no transitive duplicates.
								for key in keys where bestByApp[key] == nil {
									bestByApp[key] = existing
								}
							}
						} else {
							for key in keys { bestByApp[key] = item }
						}
					}
				}
				var seenKeys = Set<String>()
				let distinct = bestByApp.values.filter {
					seenKeys.insert($0.key).inserted
				}
				return Array(distinct.sorted { $0.date > $1.date }.prefix(cap))
			}.value
			guard !Task.isCancelled else { return }
			// Incomplete load (sources still fetching / installed
			// updates not computed yet): keep showing the cached
			// badge and list; the finished-load trigger recomputes.
			let configured = Storage.shared.getSources().count
			guard configured == 0
				|| (SourcesViewModel.shared.isFinished && !snapshots.isEmpty
					&& AppUpdateChecker.shared.hasComputed)
			else { return }
			if newVersions.map(\.key) != built.map(\.key) { newVersions = built }
			_updateUnseen()
			_persistBadge(
				installed: _installedUpdateCount,
				unseen: unseenKeys.count
			)
		}
	}

	private func _updateUnseen() {
		let defaults = UserDefaults.standard
		let keys = Set(newVersions.map(\.key))
		// First run records the baseline so the badge doesn't open
		// with two weeks of releases already in it.
		guard defaults.bool(forKey: Self._seededKey) else {
			if !keys.isEmpty {
				defaults.set(Array(keys), forKey: Self._seenKey)
				defaults.set(true, forKey: Self._seededKey)
			}
			if !unseenKeys.isEmpty { unseenKeys = [] }
			return
		}
		let seen = Set(defaults.stringArray(forKey: Self._seenKey) ?? [])
		// Own bundle stays listed, but never unseen/badge-counted.
		let ownKeys = Set(newVersions
			.filter { Self._isOwnBundle($0.app.id) }.map(\.key))
		let unseen = keys.subtracting(seen).subtracting(ownKeys)
		if unseenKeys != unseen { unseenKeys = unseen }
	}
}

// MARK: - Updates icon

/// The Updates mark: a glass squircle in the app's teal→blue→
/// purple family with the refresh arrows, replacing the old flat
/// blue/purple circle. Static layers only (gradient + rim +
/// highlight), so it costs nothing while scrolling.
struct WasmUpdatesIcon: View {
	var size: CGFloat = 56

	var body: some View {
		let corner = size * 0.30
		ZStack {
			RoundedRectangle(cornerRadius: corner, style: .continuous)
				.fill(LinearGradient(
					colors: [
						Color(red: 0.10, green: 0.78, blue: 0.72),
						Color(red: 0.16, green: 0.48, blue: 0.96),
						Color(red: 0.55, green: 0.30, blue: 0.95),
					],
					startPoint: .topLeading, endPoint: .bottomTrailing))
			// Glass sheen across the top half.
			RoundedRectangle(cornerRadius: corner, style: .continuous)
				.fill(LinearGradient(
					colors: [Color.white.opacity(0.35), Color.white.opacity(0.0)],
					startPoint: .top, endPoint: .center))
			Image(systemName: "arrow.triangle.2.circlepath")
				.font(.system(size: size * 0.44, weight: .semibold))
				.foregroundStyle(.white)
				.shadow(color: .black.opacity(0.18), radius: 2, y: 1)
		}
		.frame(width: size, height: size)
		.overlay(
			RoundedRectangle(cornerRadius: corner, style: .continuous)
				.strokeBorder(Color.white.opacity(0.35), lineWidth: 0.8))
		.shadow(color: Color(red: 0.16, green: 0.48, blue: 0.96).opacity(0.35),
				radius: 10, y: 4)
		.accessibilityHidden(true)
	}
}

// MARK: - Updates page

struct HomeUpdatesView: View {
	@ObservedObject private var _checker = AppUpdateChecker.shared
	@ObservedObject private var _general = GeneralUpdatesModel.shared
	@ObservedObject private var _telegram = TelegramFilesModel.shared
	@ObservedObject private var _sourcesVM = SourcesViewModel.shared
	@State private var _pullRefresh = HomePullRefreshModel()
	@State private var _showUpdateAll = false
	/// Unseen keys as they were when the page opened, so the NEW dots
	/// stay visible for this visit even though the badge clears.
	@State private var _unseenOnOpen: Set<String> = []
	@State private var _filter: _Filter = .all
	@Namespace private var _filterNS
	// Latest Telegram files across every joined channel/group.
	// Loaded only on this page (never Home), newest first.
	@State private var _telegramFiles: [TelegramChatFile] = []
	@State private var _telegramChannelOffset: String? = ""
	@State private var _telegramGroupOffset: String? = ""
	@State private var _telegramHasMore = false
	@State private var _telegramLoading = false
	@State private var _telegramLoaded = false
	@State private var _telegramError: String?
	@State private var _telegramGeneration = 0
	@State private var _telegramDownloading: Set<String> = []
	@State private var _telegramDone: Set<String> = []
	@State private var _openTelegramChat: TelegramChatSummary?

	private enum _Filter: String, CaseIterable {
		case all, yourApps, github, telegram
		var title: String {
			switch self {
			case .all: return .localized("All")
			case .yourApps: return .localized("Your Apps")
			case .github: return "GitHub"
			case .telegram: return "Telegram"
			}
		}
	}
	private var _githubVersions: [GeneralUpdatesModel.NewVersion] {
		_general.newVersions.filter(\.isGitHub)
	}

	@FetchRequest(
		entity: AltSource.entity(),
		sortDescriptors: [NSSortDescriptor(keyPath: \AltSource.name, ascending: true)]
	) private var _sources: FetchedResults<AltSource>

	var body: some View {
		ScrollView {
			LazyVStack(alignment: .leading, spacing: 14) {
				WasmPullMarker(model: _pullRefresh, space: "wasmUpdatesScroll")
				_header
				_filterRow
				Group {
					if (_filter == .all || _filter == .yourApps) && !_checker.updates.isEmpty { _installedSection }
					if _filter == .all && !_general.newVersions.isEmpty { _newVersionsSection }
					if _filter == .github && !_githubVersions.isEmpty { _newVersionsSection }
					if _filter == .all || _filter == .telegram { _telegramSection }
					if _isEmptyForFilter { _empty }
				}
				.id(_filter)
				.transition(.opacity.combined(with: .offset(y: 10)))
			}
			.padding(.horizontal, 16)
			.padding(.bottom, 32)
			.frame(maxWidth: 820)
			.frame(maxWidth: .infinity)
		}
		.navigationTitle(String.localized("Updates"))
		.navigationBarTitleDisplayMode(.large)
		.wasmPullRefresh(model: _pullRefresh, space: "wasmUpdatesScroll") {
			async let telegramRefresh: Void = _loadTelegramFiles(reset: true)
			await _sourcesVM.fetchSources(Array(_sources), refresh: true)
			await _checker.recompute()
			await telegramRefresh
		}
		.navigationDestination(isPresented: Binding(
			get: { _openTelegramChat != nil },
			set: { if !$0 { _openTelegramChat = nil } }
		)) {
			if let _openTelegramChat { TelegramChatFilesView(chat: _openTelegramChat) }
		}
		.sheet(isPresented: $_showUpdateAll) {
			UpdateAllView(updates: _checker.updates, sort: .date, ascending: false)
		}
		.onAppear {
			_unseenOnOpen = _general.unseenKeys
			_general.markAllSeen()
			_telegram.restoreSessionIfNeeded()
			if _telegram.isConnected, !_telegramLoaded {
				Task { await _loadTelegramFiles(reset: true) }
			}
		}
		.onChange(of: _telegram.isConnected) { connected in
			if connected, !_telegramLoaded {
				Task { await _loadTelegramFiles(reset: true) }
			}
		}
		.onChange(of: _filter) { filter in
			if filter == .telegram, _telegram.isConnected, !_telegramLoaded {
				Task { await _loadTelegramFiles(reset: true) }
			}
		}
	}

	private var _isEmptyForFilter: Bool {
		switch _filter {
		case .all: return false // Telegram section always carries its own state
		case .yourApps: return _checker.updates.isEmpty
		case .github: return _githubVersions.isEmpty
		case .telegram: return false // the section itself shows loading/empty/connect states
		}
	}

	private var _filterRow: some View {
		HStack(spacing: 7) {
			ForEach(_Filter.allCases, id: \.self) { filter in
				Button {
					guard _filter != filter else { return }
					withAnimation(.spring(response: 0.34, dampingFraction: 0.85)) { _filter = filter }
				} label: {
					Text(filter.title)
						.font(.wasm(.subheadline).weight(.semibold))
						.lineLimit(1).minimumScaleFactor(0.72)
						.frame(maxWidth: .infinity).frame(height: 40)
						.background {
							if _filter == filter {
								Capsule().fill(Color.primary.opacity(0.16))
									.matchedGeometryEffect(id: "updatesFilter", in: _filterNS)
							}
						}
						.wasmGlassSurface(corner: 20)
						.scaleEffect(_filter == filter ? 1.02 : 1)
				}
				.buttonStyle(.plain)
			}
		}
		.animation(.spring(response: 0.34, dampingFraction: 0.85), value: _filter)
	}

	// MARK: Header

	private var _header: some View {
		HStack(spacing: 14) {
			WasmUpdatesIcon(size: 60)
			VStack(alignment: .leading, spacing: 3) {
				Text(verbatim: .localized("Updates"))
					.font(.wasm(.title2).weight(.bold))
					.fixedSize(horizontal: false, vertical: true)
				Text(_summary)
					.font(.wasm(.subheadline))
					.foregroundStyle(.secondary)
					.fixedSize(horizontal: false, vertical: true)
			}
			Spacer(minLength: 0)
		}
		.padding(16)
		.wasmGlassSurface(corner: 24)
	}

	private var _summary: String {
		var parts: [String] = []
		if !_checker.updates.isEmpty {
			parts.append(String(format: .localized("%d installed updates"), _checker.updates.count))
		}
		if !_general.newVersions.isEmpty {
			parts.append(String(format: .localized("%d new versions"), _general.newVersions.count))
		}
		return parts.isEmpty ? String.localized("Everything is up to date") : parts.joined(separator: " · ")
	}

	// MARK: Installed updates

	private var _installedSection: some View {
		VStack(alignment: .leading, spacing: 12) {
			_sectionHeader(title: .localized("Available Updates")) {
				Button(String.localized("Update All")) { _showUpdateAll = true }
					.font(.wasm(.subheadline).weight(.semibold))
					.padding(.horizontal, 14).padding(.vertical, 7)
					.wasmGlassButton(corner: 16)
			}
			ForEach(Array(_checker.updates.enumerated()), id: \.element.id) { index, update in
				_installedCard(update)
					.wasmRowAppear(index: index)
			}
		}
	}

	private func _installedCard(_ update: AppUpdate) -> some View {
		let app = update.best.app
		return VStack(alignment: .leading, spacing: 10) {
			NavigationLink {
				SourceAppsDetailView(source: update.best.repository, app: app)
			} label: {
				VStack(alignment: .leading, spacing: 10) {
					HStack(alignment: .top, spacing: 14) {
						HomeAppIcon(url: app.iconURL, size: 60)
						VStack(alignment: .leading, spacing: 5) {
							_title(update.name)
							_tag(String.localized("INSTALLED"), color: .orange)
						}
						Spacer(minLength: 0)
					}
					_metaChips(app: app, version: update.best.version)
					Text(String(format: .localized("You have %@ · from %@"),
								update.installedVersion, update.best.sourceName))
						.font(.wasm(.caption)).foregroundStyle(.secondary)
						.fixedSize(horizontal: false, vertical: true)
					if let notes = _notes(app) { _notesText(notes) }
					if update.candidates.count > 1 {
						Text(String(format: .localized("Also in %d other sources"),
									update.candidates.count - 1))
							.font(.wasm(.caption2)).foregroundStyle(.secondary)
							.fixedSize(horizontal: false, vertical: true)
					}
				}
				.contentShape(Rectangle())
			}
			.buttonStyle(.wasmPress(scale: 0.98))

			HStack(spacing: 10) {
				_sourceLabel(update.best.sourceName)
				Spacer(minLength: 8)
				HomeGetButton(app: app, source: update.best.repository, sourceID: update.best.sourceID)
			}
		}
		.padding(16)
		.wasmGlassSurface(corner: 24)
		.contextMenu {
			SourceAppMenu(app: app, repository: update.best.repository,
						  sourceID: update.best.sourceID, updateKey: update.id)
		}
	}

	// MARK: New versions (any app)

	private var _newVersionsSection: some View {
		VStack(alignment: .leading, spacing: 12) {
			_sectionHeader(title: .localized("New Versions")) {
				Text(verbatim: .localized("Last 14 days"))
					.font(.wasm(.caption)).foregroundStyle(.secondary)
					.padding(.horizontal, 12).padding(.vertical, 6)
					.wasmGlassSurface(corner: 14)
			}
			ForEach(Array((_filter == .github ? _githubVersions : _general.newVersions).enumerated()), id: \.element.id) { index, item in
				_newVersionCard(item)
					.wasmRowAppear(index: index)
			}
		}
	}

	private func _newVersionCard(_ item: GeneralUpdatesModel.NewVersion) -> some View {
		VStack(alignment: .leading, spacing: 10) {
			NavigationLink {
				SourceAppsDetailView(source: item.source, app: item.app)
			} label: {
				VStack(alignment: .leading, spacing: 10) {
					HStack(alignment: .top, spacing: 14) {
						HomeAppIcon(url: item.app.iconURL, size: 60)
						VStack(alignment: .leading, spacing: 5) {
							HStack(alignment: .top, spacing: 7) {
								if _unseenOnOpen.contains(item.key) {
									Circle().fill(Color.accentColor)
										.frame(width: 8, height: 8)
										.padding(.top, 7)
								}
								_title(item.app.currentName)
							}
							_tag(item.isGitHub ? String.localized("GITHUB") : String.localized("NEW"),
								 color: item.isGitHub ? .purple : .blue)
						}
						Spacer(minLength: 0)
					}
					_metaChips(app: item.app, version: item.app.currentVersion ?? "")
					if let notes = _notes(item.app) { _notesText(notes) }
				}
				.contentShape(Rectangle())
			}
			.buttonStyle(.wasmPress(scale: 0.98))

			HStack(spacing: 10) {
				_sourceLabel(item.sourceName)
				Spacer(minLength: 8)
				HomeGetButton(app: item.app, source: item.source, sourceID: item.sourceID)
			}
		}
		.padding(16)
		.wasmGlassSurface(corner: 24)
		.contextMenu {
			SourceAppMenu(app: item.app, repository: item.source, sourceID: item.sourceID)
		}
	}

	// MARK: Telegram

	/// Newest IPA/deb/dylib files from ALL joined channels and
	/// groups, mixed together by date — not a channel list. The
	/// All filter previews the newest ten; the Telegram filter
	/// shows the full feed with Load more. Channels themselves
	/// stay one tap away behind See All / Open channel.
	private var _telegramSection: some View {
		VStack(alignment: .leading, spacing: 12) {
			_sectionHeader(title: .localized("Latest from Telegram")) {
				NavigationLink {
					TelegramFilesView()
				} label: {
					Text(verbatim: .localized("See All"))
						.font(.wasm(.subheadline).weight(.semibold))
						.foregroundStyle(Color.wasmSeeAll)
						.padding(.horizontal, 14).padding(.vertical, 7)
						.wasmGlassButton(corner: 16)
				}
			}
			if !_telegram.isConnected {
				_telegramNotice(
					icon: "paperplane",
					text: _telegram.isRestoring
						? .localized("Connecting to Telegram…")
						: .localized("Connect Telegram to see the newest files from all your channels here."))
			} else if let _telegramError, _telegramFiles.isEmpty {
				_telegramNotice(icon: "exclamationmark.triangle.fill", text: _telegramError)
				Button(String.localized("Try Again")) {
					Task { await _loadTelegramFiles(reset: true) }
				}
				.font(.wasm(.subheadline).weight(.semibold))
				.padding(.horizontal, 16).padding(.vertical, 9)
				.wasmGlassButton(corner: 16)
			} else if _telegramLoading && _telegramFiles.isEmpty {
				HStack(spacing: 12) {
					ProgressView()
					Text(verbatim: .localized("Loading newest files from all channels…"))
						.font(.wasm(.subheadline)).foregroundStyle(.secondary)
						.fixedSize(horizontal: false, vertical: true)
					Spacer(minLength: 0)
				}
				.padding(16)
				.wasmGlassSurface(corner: 22)
			} else if _telegramLoaded && _telegramFiles.isEmpty {
				_telegramNotice(
					icon: "doc.badge.plus",
					text: .localized("No IPA, dylib or deb files in your channels yet."))
			} else {
				let visible = _filter == .telegram
					? _telegramFiles : Array(_telegramFiles.prefix(10))
				ForEach(Array(visible.enumerated()), id: \.element.uniqueKey) { index, file in
					_telegramFileCard(file)
						.wasmRowAppear(index: index)
				}
				if _filter == .telegram && _telegramHasMore {
					Button {
						Task { await _loadTelegramFiles(reset: false) }
					} label: {
						HStack(spacing: 10) {
							Spacer()
							if _telegramLoading { ProgressView() }
							Text(verbatim: .localized("Load more"))
								.font(.wasm(.subheadline).weight(.semibold))
							Spacer()
						}
						.padding(.vertical, 13)
						.contentShape(Rectangle())
					}
					.buttonStyle(.wasmPress(scale: 0.98))
					.wasmGlassSurface(corner: 20)
					.disabled(_telegramLoading)
				}
			}
		}
	}

	private func _telegramNotice(icon: String, text: String) -> some View {
		HStack(alignment: .top, spacing: 12) {
			Image(systemName: icon)
				.font(.wasm(.title3)).foregroundStyle(.secondary)
			Text(text)
				.font(.wasm(.subheadline)).foregroundStyle(.secondary)
				.fixedSize(horizontal: false, vertical: true)
				.multilineTextAlignment(.leading)
			Spacer(minLength: 0)
		}
		.padding(16)
		.wasmGlassSurface(corner: 22)
	}

	private func _telegramSummary(for file: TelegramChatFile) -> TelegramChatSummary {
		_telegram.chats.first { $0.id == file.chatId }
			?? TelegramChatSummary(
				id: file.chatId,
				title: file.chatTitle.isEmpty ? .localized("Channel") : file.chatTitle,
				isChannel: true, fileCount: 0)
	}

	private func _telegramFileCard(_ file: TelegramChatFile) -> some View {
		let chat = _telegramSummary(for: file)
		let parts = file.displayParts
		let downloading = _telegramDownloading.contains(file.uniqueKey)
		return Button { _startTelegramDownload(file) } label: {
			HStack(alignment: .top, spacing: 13) {
				ChannelAvatar(chat: chat, size: 52)
				VStack(alignment: .leading, spacing: 4) {
					_title(parts.title)
					HStack(spacing: 6) {
						_tag((file.kind?.rawValue ?? "file").uppercased(),
							 color: _telegramKindColor(file.kind))
						if let version = parts.version {
							Text("v\(version)")
								.font(.wasm(.caption).weight(.semibold))
								.foregroundStyle(.secondary)
						}
						if let tag = parts.tag {
							Text(tag)
								.font(.wasm(.caption)).foregroundStyle(.secondary)
								.lineLimit(1)
						}
					}
					Text(chat.title)
						.font(.wasm(.caption).weight(.semibold))
						.foregroundStyle(.secondary)
						.lineLimit(1)
					HStack(spacing: 5) {
						Text(ByteCountFormatter.string(fromByteCount: file.size, countStyle: .file))
						Text("·")
						Text(file.date.formatted(.relative(presentation: .named)))
					}
					.font(.wasm(.caption)).foregroundStyle(.secondary)
					if downloading {
						ProgressView(value: _telegram.downloadProgress[file.id] ?? 0)
							.tint(_telegramKindColor(file.kind))
					}
				}
				Spacer(minLength: 4)
				if downloading {
					DownloadRing(progress: _telegram.downloadProgress[file.id] ?? 0,
								 color: _telegramKindColor(file.kind))
				} else if _telegramDone.contains(file.uniqueKey) {
					SuccessCheck()
				} else {
					Image(systemName: "arrow.down.circle.fill")
						.font(.wasm(size: 30))
						.foregroundStyle(Color.accentColor)
				}
			}
			.padding(14)
			.contentShape(Rectangle())
		}
		.buttonStyle(.wasmPress(scale: 0.98))
		.wasmGlassSurface(corner: 22)
		.disabled(downloading)
		.contextMenu {
			Button { _startTelegramDownload(file) } label: {
				Label(String.localized("Download"), systemImage: "arrow.down.circle")
			}
			Button { _openTelegramChat = chat } label: {
				Label(String.localized("Open channel"), systemImage: "megaphone.fill")
			}
			Button { UIPasteboard.general.string = file.filename } label: {
				Label(String.localized("Copy filename"), systemImage: "doc.on.doc")
			}
		}
	}

	private func _telegramKindColor(_ kind: TelegramFileKind?) -> Color {
		switch kind {
		case .ipa: return .blue
		case .dylib: return .purple
		case .deb: return .orange
		case nil: return .gray
		}
	}

	private func _startTelegramDownload(_ file: TelegramChatFile) {
		guard !_telegramDownloading.contains(file.uniqueKey) else { return }
		TelegramHaptics.tap()
		withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
			_ = _telegramDownloading.insert(file.uniqueKey)
		}
		Task {
			let ok = await _telegram.downloadAndImport(file)
			withAnimation(.spring(response: 0.45, dampingFraction: 0.7)) {
				_telegramDownloading.remove(file.uniqueKey)
				if ok { _ = _telegramDone.insert(file.uniqueKey) }
			}
			if ok { TelegramHaptics.success() } else { TelegramHaptics.error() }
		}
	}

	/// One global TDLib search page (channels + groups, empty
	/// query = newest documents everywhere), filtered to
	/// IPA/deb/dylib by the model and merged newest-first.
	/// Runs only while this page is open, so Home scroll and
	/// source updates never pay for it.
	@MainActor
	private func _loadTelegramFiles(reset: Bool) async {
		guard _telegram.isConnected else { return }
		if reset { _telegramGeneration += 1 }
		let generation = _telegramGeneration
		guard !_telegramLoading || reset else { return }
		_telegramLoading = true
		_telegramError = nil
		defer { if generation == _telegramGeneration { _telegramLoading = false } }
		do {
			let page = try await _telegram.searchFiles(
				query: "",
				channelOffset: reset ? "" : _telegramChannelOffset,
				groupOffset: reset ? "" : _telegramGroupOffset)
			guard generation == _telegramGeneration, !Task.isCancelled else { return }
			_telegramChannelOffset = page.channelOffset
			_telegramGroupOffset = page.groupOffset
			_telegramHasMore = page.hasMore
			if reset {
				_telegramFiles = page.files
			} else {
				let known = Set(_telegramFiles.map(\.uniqueKey))
				_telegramFiles += page.files.filter { !known.contains($0.uniqueKey) }
			}
			_telegramFiles.sort { $0.date > $1.date }
			_telegramLoaded = true
		} catch is CancellationError {
			// Superseded by a refresh; nothing to show.
		} catch {
			guard generation == _telegramGeneration else { return }
			_telegramError = telegramErrorMessage(error)
			_telegramLoaded = true
		}
	}

	// MARK: Pieces

	/// Titles wrap to two full lines and shrink a little before
	/// that — never cut with an ellipsis.
	private func _title(_ text: String) -> some View {
		Text(text)
			.font(.wasm(.headline))
			.lineLimit(2)
			.minimumScaleFactor(0.85)
			.fixedSize(horizontal: false, vertical: true)
			.multilineTextAlignment(.leading)
	}

	private func _notesText(_ notes: String) -> some View {
		Text(notes)
			.font(.wasm(.subheadline)).foregroundStyle(.secondary)
			.lineLimit(3)
			.fixedSize(horizontal: false, vertical: true)
			.multilineTextAlignment(.leading)
	}

	/// Version / size / time as separate labelled chips that wrap
	/// onto the next line instead of truncating mid-value.
	private func _metaChips(app: ASRepository.App, version: String) -> some View {
		let chips = _metaItems(app: app, version: version)
		return LazyVGrid(
			columns: [GridItem(.adaptive(minimum: 104), spacing: 8, alignment: .leading)],
			alignment: .leading, spacing: 8
		) {
			ForEach(chips, id: \.self) { chip in
				HStack(spacing: 5) {
					Image(systemName: chip.icon)
						.font(.wasm(.caption2).weight(.semibold))
					Text(chip.text)
						.font(.wasm(.caption).weight(.medium))
						.fixedSize(horizontal: false, vertical: true)
				}
				.foregroundStyle(.secondary)
				.padding(.horizontal, 10).padding(.vertical, 5)
				.wasmGlassSurface(corner: 12)
			}
		}
	}

	private struct _MetaItem: Hashable {
		let icon: String
		let text: String
	}

	private func _metaItems(app: ASRepository.App, version: String) -> [_MetaItem] {
		var items: [_MetaItem] = []
		if !version.isEmpty {
			items.append(_MetaItem(icon: "number",
				text: String(format: .localized("Version %@"), version)))
		}
		if let bytes = app.currentAppVersion?.size.map(Int64.init) ?? app.size, bytes > 0 {
			items.append(_MetaItem(icon: "internaldrive",
				text: ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)))
		}
		if let date = app.currentDate?.date {
			items.append(_MetaItem(icon: "clock",
				text: date.formatted(.relative(presentation: .named))))
		}
		return items
	}

	private func _sourceLabel(_ name: String) -> some View {
		HStack(spacing: 5) {
			Image(systemName: "tray.full")
				.font(.wasm(.caption2).weight(.semibold))
			Text(name)
				.font(.wasm(.caption).weight(.medium))
				.lineLimit(2)
				.fixedSize(horizontal: false, vertical: true)
				.multilineTextAlignment(.leading)
		}
		.foregroundStyle(.secondary)
	}

	private func _sectionHeader<Trailing: View>(
		title: String, @ViewBuilder trailing: () -> Trailing
	) -> some View {
		HStack(alignment: .center, spacing: 10) {
			Text(title).font(.wasm(.title3).weight(.bold))
				.fixedSize(horizontal: false, vertical: true)
			Spacer(minLength: 8)
			trailing()
		}
		.padding(.top, 10)
	}

	private func _tag(_ title: String, color: Color) -> some View {
		Text(title)
			.font(.wasm(.caption2).weight(.bold))
			.padding(.horizontal, 8).padding(.vertical, 3)
			.background(color.opacity(0.16), in: Capsule())
			.foregroundStyle(color)
			.fixedSize()
	}

	private func _notes(_ app: ASRepository.App) -> String? {
		let text = app.currentAppVersion?.localizedDescription
			?? app.versionDescription
			?? app.currentDescription
		guard let text else { return nil }
		let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
		return trimmed.isEmpty ? nil : trimmed
	}

	private var _empty: some View {
		VStack(spacing: 12) {
			WasmUpdatesIcon(size: 64)
			Text(verbatim: .localized("Up to Date")).font(.wasm(.headline))
			Text(verbatim: .localized("No updates or new versions in your sources, GitHub or Telegram."))
				.font(.wasm(.subheadline)).foregroundStyle(.secondary)
				.multilineTextAlignment(.center)
				.fixedSize(horizontal: false, vertical: true)
		}
		.frame(maxWidth: .infinity)
		.padding(.vertical, 36)
		.padding(.horizontal, 20)
		.wasmGlassSurface(corner: 24)
	}
}
