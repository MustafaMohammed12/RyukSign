//
//  BackupManager.swift
//  RyukSign
//
//  Created by Ryuk
//

import Combine
import CoreData
import Foundation
import Zip

struct BackupComponents: OptionSet, Hashable, Codable {
	let rawValue: Int

	static let certificates = BackupComponents(rawValue: 1 << 0)
	static let sources = BackupComponents(rawValue: 1 << 1)
	static let settings = BackupComponents(rawValue: 1 << 2)
	static let tweaks = BackupComponents(rawValue: 1 << 3)
	/// GitHub token, Telegram credentials/session, tweak-store
	/// sign-ins and the Web Manager password. Secrets, so this
	/// component is only written into a password-encrypted backup.
	static let accounts = BackupComponents(rawValue: 1 << 4)
	/// Every Library app, signed and imported, records and files.
	static let library = BackupComponents(rawValue: 1 << 5)
	/// User files: exported IPAs, the entitlements library, the
	/// Web Manager inbox and everything loose in Documents
	/// (profile/background pictures included).
	static let files = BackupComponents(rawValue: 1 << 6)

	/// Every component: all switches on.
	static let all: BackupComponents = [
		.certificates, .sources, .settings, .tweaks, .accounts, .library, .files,
	]

	static let ordered: [BackupComponents] = [
		.certificates, .library, .sources, .settings, .tweaks, .files, .accounts,
	]

	init(rawValue: Int) { self.rawValue = rawValue }

	init(from decoder: Decoder) throws {
		rawValue = try decoder.singleValueContainer().decode(Int.self)
	}

	func encode(to encoder: Encoder) throws {
		var container = encoder.singleValueContainer()
		try container.encode(rawValue)
	}

	var title: String {
		switch self {
		case .certificates: .localized("Certificates")
		case .library: .localized("Library Apps")
		case .sources: .localized("Sources")
		case .settings: .localized("Settings")
		case .tweaks: .localized("Tweaks")
		case .files: .localized("Files")
		case .accounts: .localized("Accounts & Tokens")
		default: ""
		}
	}

	var icon: String {
		switch self {
		case .certificates: "checkmark.seal"
		case .library: "square.grid.2x2"
		case .sources: TabEnum.sources.icon
		case .settings: "gear"
		case .tweaks: TabEnum.tweaks.icon
		case .files: "folder"
		case .accounts: "key.fill"
		default: "questionmark"
		}
	}
}

struct BackupManifest: Codable {
	var version: Int
	var createdAt: Date
	var appVersion: String
	var contents: BackupComponents?
	var includesTweaks: Bool?
	var includesAccounts: Bool?
	var counts: [String: Int]?
	var selectedCertUUID: String?
	var certificates: [Cert]
	var sources: [Source]
	var library: [App]?

	struct Cert: Codable {
		var uuid: String
		var nickname: String?
		var password: String?
		var expiration: Date
		var ppq: Bool
		var date: Date?
		var isDefault: Bool?
		var revoked: Bool?
		var sortIndex: Int32?
	}

	struct Source: Codable {
		var identifier: String
		var name: String?
		var url: URL
		var iconURL: URL?
		var date: Date?
	}

	struct App: Codable {
		var uuid: String
		var signed: Bool
		var name: String?
		var identifier: String?
		var originalIdentifier: String?
		var version: String?
		var icon: String?
		var appDescription: String?
		var source: URL?
		var date: Date?
		var sortIndex: Int32
		var certificateUUID: String?
	}

	var storedContents: BackupComponents {
		if let contents { return contents }
		var inferred: BackupComponents = [.settings]
		if !certificates.isEmpty { inferred.insert(.certificates) }
		if !sources.isEmpty { inferred.insert(.sources) }
		if includesTweaks == true { inferred.insert(.tweaks) }
		if includesAccounts == true { inferred.insert(.accounts) }
		if !(library ?? []).isEmpty { inferred.insert(.library) }
		return inferred
	}

	func count(of component: BackupComponents) -> Int? {
		switch component {
		case .certificates: certificates.count
		case .sources: sources.count
		case .library: library?.count
		default: counts?[String(component.rawValue)]
		}
	}
}

final class BackupArchive: Identifiable {
	let id = UUID()
	let manifest: BackupManifest
	fileprivate let root: URL
	private let _work: URL

	fileprivate init(manifest: BackupManifest, root: URL, work: URL) {
		self.manifest = manifest
		self.root = root
		self._work = work
	}

	deinit {
		try? FileManager.default.removeItem(at: _work)
	}

	var contents: BackupComponents { manifest.storedContents }
}

struct BackupRestoreSummary {
	private(set) var restored: BackupComponents = []
	private var _added: [BackupComponents: Int] = [:]
	private var _skipped: [BackupComponents: Int] = [:]

	mutating func record(_ component: BackupComponents, added: Int, skipped: Int) {
		restored.insert(component)
		_added[component] = added
		_skipped[component] = max(0, skipped)
	}

	var lines: [String] {
		BackupComponents.ordered.compactMap { component in
			guard restored.contains(component) else { return nil }
			let added = _added[component] ?? 0
			let skipped = _skipped[component] ?? 0
			return skipped > 0
			? String.localized("%@: %lld added, %lld skipped", arguments: component.title, added, skipped)
			: String.localized("%@: %lld added", arguments: component.title, added)
		}
	}
}

/// Coalesces progress reports from the detached
/// zip/crypto task. Every report used to spawn a
/// main-actor task and publish, re-rendering the
/// capsule and the whole Backups page per 0.1% of
/// zip and per 4 MiB crypto chunk; a queued report
/// could also land in the *next* job and overwrite
/// its phase. The gate drops stale generations and
/// anything closer than half a percent / half a
/// second, phase changes and completion aside.
private final class _BackupReportGate: @unchecked Sendable {
	private let _lock = NSLock()
	private var _generation = 0
	private var _phase: String?
	private var _fraction: Double?
	private var _time = Date.distantPast

	func begin() -> Int {
		_lock.lock()
		defer { _lock.unlock() }
		_generation += 1
		_phase = nil
		_fraction = nil
		_time = .distantPast
		return _generation
	}

	func invalidate() {
		_lock.lock()
		defer { _lock.unlock() }
		_generation += 1
		_phase = nil
		_fraction = nil
	}

	func shouldReport(generation: Int, phase: String,
					  fraction: Double?) -> Bool {
		_lock.lock()
		defer { _lock.unlock() }
		guard generation == _generation else { return false }
		let now = Date()
		let phaseChanged = phase != _phase
		let fractionMoved: Bool
		if let fraction, let last = _fraction {
			fractionMoved = abs(fraction - last) >= 0.005 || fraction >= 1
		} else {
			fractionMoved = (fraction == nil) != (_fraction == nil)
		}
		guard phaseChanged || fractionMoved
				|| now.timeIntervalSince(_time) >= 0.5 else { return false }
		_phase = phase
		_fraction = fraction
		_time = now
		return true
	}
}

@MainActor
final class BackupManager: ObservableObject {
	static let shared = BackupManager()
	private let _fm = FileManager.default

	/// What the progress card shows while a backup, export,
	/// open or restore runs: current phase and 0...1 fraction
	/// (nil while a phase has no measurable progress).
	@Published private(set) var phaseText: String?
	@Published private(set) var progress: Double?

	nonisolated private let _reportGate = _BackupReportGate()

	/// Progress callbacks arrive on the detached zip/crypto
	/// task; hop to the main actor for the published state.
	nonisolated private func _report(_ phase: String, _ fraction: Double?,
									 generation: Int) {
		guard _reportGate.shouldReport(
			generation: generation, phase: phase, fraction: fraction)
		else { return }
		Task { @MainActor in
			// A queued report must not resurrect the card
			// after the job finished and cleared its phase.
			guard BackupManager.shared.phaseText != nil else { return }
			BackupManager.shared.phaseText = phase
			BackupManager.shared.progress = fraction
		}
	}

	private func _finishPhase() {
		_reportGate.invalidate()
		phaseText = nil
		progress = nil
	}

	enum Failure: LocalizedError {
		case empty
		case accountsNeedPassword
		case notEnoughSpace(needed: Int64, free: Int64)

		var errorDescription: String? {
			switch self {
			case .empty: String.localized("Nothing to back up.")
			case .accountsNeedPassword: String.localized("Accounts & Tokens can only be included in a password-encrypted backup. Set a password and try again.")
			case .notEnoughSpace(let needed, let free):
				String.localized("Not enough free space for this backup: it needs about %@ and only %@ is free. Turn off Library Apps or free up space, then try again.",
					arguments: ByteCountFormatter.string(fromByteCount: needed, countStyle: .file),
					ByteCountFormatter.string(fromByteCount: free, countStyle: .file))
			}
		}
	}

	/// Secrets payload of the accounts component. Only ever written inside
	/// the password-sealed archive (AES-GCM, PBKDF2), never in the clear.
	private struct AccountSecrets: Codable {
		var githubToken: String?
		var telegramApiId: String?
		var telegramApiHash: String?
		var telegramPhone: String?
		var telegramDbKey: String?
		var telegramPinnedChatIds: String?
		var webManagerPassword: String?
		var tweakStoreItems: [String: String]?
		var googleClientID: String?
		var googleRefreshToken: String?
		var googleEmail: String?
	}

	private static var _telegramDirectory: URL {
		URL.applicationSupportDirectory.appendingPathComponent("Telegram", isDirectory: true)
	}

	private static var _telegramChatsCache: URL {
		URL.applicationSupportDirectory.appendingPathComponent("TelegramChatsCache.json")
	}

	/// File-backed data the defaults plist cannot carry: per-app and
	/// preset icons, where each library app came from, download and
	/// install history, and Repo Maker drafts.
	private static var _settingsExtras: [(archiveName: String, source: URL)] {
		let support = URL.applicationSupportDirectory
		return [
			("lastSigningIcons", support.appendingPathComponent("LastSigningIcons", isDirectory: true)),
			("presetIcons", support.appendingPathComponent("PresetIcons", isDirectory: true)),
			("AppOrigins.json", support.appendingPathComponent("AppOrigins.json")),
			("downloadHistory", support.appendingPathComponent("DownloadHistory", isDirectory: true)),
			("installHistory", support.appendingPathComponent("InstallHistory", isDirectory: true)),
			("repoMaker", support.appendingPathComponent("WasmSign/RepoMaker", isDirectory: true)),
			// Drafts live under Wasmio, imported .debs under the
			// legacy WasmSign folder above — both are the user's
			// own work, so both travel.
			("repoMakerDrafts", support.appendingPathComponent("Wasmio/RepoMaker", isDirectory: true)),
		]
	}

	/// Managed folders backed up as the Files component.
	/// Signed/Unsigned travel as Library Apps, Certificates and
	/// Tweaks as their own components; everything else the app
	/// keeps — exported IPAs, entitlements, the Web Manager
	/// inbox, activity logs and the trash — travels here.
	private var _filesRoots: [(archiveName: String, source: URL)] {
		[
			("files/archives", _fm.archives),
			("files/entitlements", _fm.entitlementsLibrary),
			("files/webManager", _fm.webManagerInbox),
			("files/logs", _fm.logs),
			("files/trash", URL.applicationSupportDirectory
				.appendingPathComponent("Trash", isDirectory: true)),
		]
	}

	/// Local HTTPS install certificate + private key. A secret,
	/// so it travels inside Accounts & Tokens (encrypted only),
	/// never in Settings or Files.
	private static var _localCertificateDirectory: URL {
		URL.applicationSupportDirectory
			.appendingPathComponent("LocalCertificate", isDirectory: true)
	}

	private static let _managedDocumentsNames: Set<String> = [
		"Signed", "Unsigned", "Certificates", "Tweaks",
		"Archives", "Entitlements", "WebManager", "Logs",
	]

	/// Everything loose in Documents: user files and folders from
	/// the Files tab, profile and background pictures.
	private func _looseDocuments() -> [URL] {
		((try? _fm.contentsOfDirectory(
			at: URL.documentsDirectory, includingPropertiesForKeys: [.isSymbolicLinkKey]
		)) ?? []).filter {
			!Self._managedDocumentsNames.contains($0.lastPathComponent)
				&& (try? $0.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true
		}
	}

	/// Any key in the app's namespaces except device specific ones
	private static let _settingPrefixes = [
		"Feather.", "feather.", "RyukSign.", "WasmSign.", "signing_options", "wasm.",
	]
	private static let _settingDenylist: Set<String> = [
		Storage.selectedCertificateKey,      // restored from the manifest only when that cert comes back
		"feather.selectedCert",
		"RyukSign.premiumSourceHosts",       // premium activation is install-bound
		"RyukSign.defaultImportFolderBookmark", // security-scoped, dead on another install
		"Feather.webManager.pass", // secret, travels in Accounts & Tokens instead
		"WasmSign.googleDrive.email", // account identity, travels in Accounts & Tokens instead — never in a plain Settings backup
		"WasmSign.googleDrive.name",
		"WasmSign.googleDrive.clientID", // OAuth client, travels in Accounts & Tokens only
	]

	/// Keys outside the app prefixes that are still ours to restore.
	private static let _settingAllowlist: Set<String> = [
		"telegramPinnedChatIds", // pinned Telegram channels/groups
		"telegramPinnedNotifications",
		"telegramChannelSort",
		"telegramFileSort",
	]

	static func isBackupableSettingKey(_ key: String) -> Bool {
		if _settingAllowlist.contains(key) { return true }
		guard _settingPrefixes.contains(where: { key.hasPrefix($0) }) else { return false }
		if _settingDenylist.contains(key) { return false }
		if key.hasPrefix("Feather.certHash.") { return false }
		if key.hasPrefix("RyukSign.importFolderBookmark.") { return false }
		return true
	}

	func availableComponents() -> (components: BackupComponents, counts: [BackupComponents: Int]) {
		let filesCount = _filesRoots.reduce(0) { total, root in
			total + ((try? _fm.contentsOfDirectory(at: root.source, includingPropertiesForKeys: nil))?.count ?? 0)
		} + _looseDocuments().count
		let counts: [BackupComponents: Int] = [
			.certificates: Storage.shared.getAllCertificates().count,
			.library: Storage.shared.getAllApps().count,
			.sources: Storage.shared.getSources().count,
			.tweaks: TweakManager.shared.tweaks.count,
			.files: filesCount,
			.settings: UserDefaults.standard.dictionaryRepresentation().keys.filter(Self.isBackupableSettingKey).count,
			.accounts: (GitHubTokenStore.token != nil ? 1 : 0)
				+ (TelegramCredentials().isConfigured ? 1 : 0)
				+ TweakStoreAccount.signedInStoreCount
				+ (GoogleDriveBackup.shared.isSignedIn ? 1 : 0)
				+ (UserDefaults.standard.string(forKey: "Feather.webManager.pass")?.isEmpty == false ? 1 : 0)
				+ (_fm.fileExists(atPath: Self._localCertificateDirectory.path) ? 1 : 0),
		]
		var components: BackupComponents = []
		for (component, count) in counts where count > 0 { components.insert(component) }
		return (components, counts)
	}

	/// On-device size of each component, for the Watusi-style
	/// Storage breakdown. URL lists are gathered on the main actor;
	/// the recursive sizing runs detached so a multi-gigabyte
	/// Library never stalls the screen.
	/// Single-flight sizing walk. The Backups page asks
	/// on every appearance and after every job, and the
	/// detached walk is not stopped by the page going
	/// away — without this, bouncing in and out of the
	/// page piled up concurrent multi-gigabyte tree
	/// walks competing with the backup itself.
	private var _sizesTask: Task<[BackupComponents: Int64], Never>?

	func componentSizes() async -> [BackupComponents: Int64] {
		if let _sizesTask { return await _sizesTask.value }
		let task = Task { @MainActor in
			let sizes = await self._componentSizesUncached()
			self._sizesTask = nil
			return sizes
		}
		_sizesTask = task
		return await task.value
	}

	private func _componentSizesUncached() async -> [BackupComponents: Int64] {
		var roots: [BackupComponents: [URL]] = [:]
		roots[.certificates] = Storage.shared.getAllCertificates().flatMap { cert in
			[Storage.shared.getFile(.certificate, from: cert),
			 Storage.shared.getFile(.provision, from: cert)].compactMap { $0 }
		}
		roots[.library] = Storage.shared.getAllApps().compactMap {
			Storage.shared.getUuidDirectory(for: $0)
		}
		roots[.settings] = Self._settingsExtras.map(\.source)
		roots[.tweaks] = [_fm.tweaksLibrary]
		roots[.files] = _filesRoots.map(\.source) + _looseDocuments()
		// Telegram's files/ downloads are not backed up, so they
		// must not inflate the Accounts size either.
		let telegramRoots = ((try? _fm.contentsOfDirectory(
			at: Self._telegramDirectory, includingPropertiesForKeys: nil)) ?? [])
			.filter { $0.lastPathComponent != "files" }
		roots[.accounts] = telegramRoots + [
			Self._telegramChatsCache,
			Self._localCertificateDirectory,
		]
		let sourcesBytes = Int64(Storage.shared.getSources().reduce(0) {
			$0 + ($1.sourceURL?.absoluteString.utf8.count ?? 0)
				+ ($1.name?.utf8.count ?? 0) + 64
		})
		// Captured here, serialized detached below: the
		// defaults plist can carry large blobs, and
		// serializing it on the main actor stalled the
		// page that asked for sizes.
		let settings = UserDefaults.standard.dictionaryRepresentation()
			.filter { Self.isBackupableSettingKey($0.key) }

		return await Task.detached(priority: .utility) {
			var sizes: [BackupComponents: Int64] = [:]
			for (component, urls) in roots {
				sizes[component] = urls.reduce(Int64(0)) {
					$0 + FileManager.default.allocatedSize(at: $1)
				}
			}
			sizes[.sources] = sourcesBytes
			sizes[.settings, default: 0] += Int64((try? PropertyListSerialization.data(
				fromPropertyList: settings, format: .binary, options: 0))?.count ?? 0)
			return sizes
		}.value
	}

	func makeBackup(password: String, components: BackupComponents) async throws -> URL {
		let generation = _reportGate.begin()
		phaseText = String.localized("Preparing backup…")
		progress = nil
		defer { _finishPhase() }
		// Small generated pieces (manifest, settings, secrets) stage
		// here; everything big streams into the archive from where
		// it already lives, so a full backup never copies the
		// Library twice or holds it in memory.
		let staging = _fm.uniqueTemporaryDirectory("RyukBackup")
		// Staging and the not-yet-sealed archive can hold
		// plaintext secrets; keep both behind file
		// protection until first unlock (background jobs
		// still run after that).
		try _fm.createDirectory(at: staging, withIntermediateDirectories: true,
			attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
		defer { try? _fm.removeItem(at: staging) }

		var entries: [(url: URL, path: String)] = []
		var skipping: [String: Set<String>] = [:]
		var written: BackupComponents = []
		var counts: [String: Int] = [:]
		var certEntries: [BackupManifest.Cert] = []
		var sources: [BackupManifest.Source] = []
		var libraryApps: [BackupManifest.App] = []
		var selectedUUID: String?

		if components.contains(.certificates) {
			for cert in Storage.shared.getAllCertificates() {
				guard
					let uuid = cert.uuid, UUID(uuidString: uuid) != nil,
					let p12 = Storage.shared.getFile(.certificate, from: cert),
					let provision = Storage.shared.getFile(.provision, from: cert)
				else { continue }

				entries.append((p12, "certs/\(uuid)/certificate.p12"))
				entries.append((provision, "certs/\(uuid)/certificate.mobileprovision"))
				certEntries.append(.init(
					uuid: uuid,
					nickname: cert.nickname,
					password: cert.password,
					expiration: cert.expiration ?? Date(),
					ppq: cert.ppQCheck,
					date: cert.date,
					isDefault: cert.isDefault,
					revoked: cert.revoked,
					sortIndex: cert.sortIndex
				))
			}

			let stored = UserDefaults.standard.string(forKey: Storage.selectedCertificateKey)
			selectedUUID = certEntries.first { $0.uuid == stored }?.uuid
			if !certEntries.isEmpty { written.insert(.certificates) }
		}

		if components.contains(.library) {
			for app in Storage.shared.getAllApps() {
				guard let uuid = app.uuid, UUID(uuidString: uuid) != nil,
				      let directory = Storage.shared.getUuidDirectory(for: app),
				      _fm.fileExists(atPath: directory.path)
				else { continue }

				entries.append((directory, "library/\(app.isSigned ? "signed" : "unsigned")/\(uuid)"))
				libraryApps.append(.init(
					uuid: uuid,
					signed: app.isSigned,
					name: app.name,
					identifier: app.identifier,
					originalIdentifier: app.originalIdentifier,
					version: app.version,
					icon: app.icon,
					appDescription: app.appDescription,
					source: (app as? Signed)?.source ?? (app as? Imported)?.source,
					date: app.date,
					sortIndex: (app as? Signed)?.sortIndex ?? (app as? Imported)?.sortIndex ?? 0,
					certificateUUID: Storage.shared.getCertificate(from: app)?.uuid
				))
			}
			if !libraryApps.isEmpty { written.insert(.library) }
		}

		if components.contains(.sources) {
			sources = Storage.shared.getSources().compactMap { source in
				guard let url = source.sourceURL, let identifier = source.identifier else { return nil }
				guard !RyukSignAPI.isPremiumSource(url) else { return nil }
				return .init(
					identifier: identifier, name: source.name, url: url,
					iconURL: source.iconURL, date: source.date
				)
			}
			if !sources.isEmpty { written.insert(.sources) }
		}

		if components.contains(.settings) {
			var settings: [String: Any] = [:]
			for (key, value) in UserDefaults.standard.dictionaryRepresentation() where Self.isBackupableSettingKey(key) {
				settings[key] = value
			}
			if !settings.isEmpty {
				// Serialized detached: defaults can carry
				// large blobs, and this used to block the
				// main actor (and the capsule) in prep.
				let file = staging.appendingPathComponent("settings.plist")
				let captured = settings
				try await Task.detached(priority: .userInitiated) {
					let data = try PropertyListSerialization.data(
						fromPropertyList: captured, format: .binary, options: 0)
					try data.write(to: file)
				}.value
				entries.append((file, "settings.plist"))
				counts[String(BackupComponents.settings.rawValue)] = settings.count
				written.insert(.settings)
			}

			for extra in Self._settingsExtras where _fm.fileExists(atPath: extra.source.path) {
				entries.append((extra.source, extra.archiveName))
				written.insert(.settings)
			}
		}

		if components.contains(.tweaks), _fm.fileExists(atPath: _fm.tweaksLibrary.path) {
			entries.append((_fm.tweaksLibrary, "tweaks"))
			counts[String(BackupComponents.tweaks.rawValue)] = TweakManager.shared.tweaks.count
			written.insert(.tweaks)
		}

		if components.contains(.files) {
			var filesCount = 0
			for root in _filesRoots where _fm.fileExists(atPath: root.source.path) {
				let items = (try? _fm.contentsOfDirectory(at: root.source, includingPropertiesForKeys: nil)) ?? []
				guard !items.isEmpty else { continue }
				entries.append((root.source, root.archiveName))
				filesCount += items.count
			}
			for item in _looseDocuments() {
				entries.append((item, "files/documents/\(item.lastPathComponent)"))
				filesCount += 1
			}
			if filesCount > 0 {
				counts[String(BackupComponents.files.rawValue)] = filesCount
				written.insert(.files)
			}
		}

		if components.contains(.accounts) {
			// Tokens and session keys must never land in an
			// unencrypted (plainMagic) backup.
			guard !password.isEmpty else { throw Failure.accountsNeedPassword }

			let tweakStoreItems = TweakStoreAccount.backupItems()
			let secrets = AccountSecrets(
				githubToken: GitHubTokenStore.token,
				telegramApiId: TelegramKeychain.get("apiId"),
				telegramApiHash: TelegramKeychain.get("apiHash"),
				telegramPhone: TelegramKeychain.get("phone"),
				telegramDbKey: TelegramKeychain.get("dbKey"),
				telegramPinnedChatIds: UserDefaults.standard.string(forKey: "telegramPinnedChatIds"),
				webManagerPassword: UserDefaults.standard.string(forKey: "Feather.webManager.pass"),
				tweakStoreItems: tweakStoreItems.isEmpty ? nil : tweakStoreItems,
				googleClientID: GoogleDriveBackup.shared.isConfigured
					? GoogleDriveBackup.shared.clientID : nil,
				// A refresh token without its client ID can
				// never refresh; backing it up alone only
				// restored a stuck signed-in state.
				googleRefreshToken: GoogleDriveBackup.shared.isConfigured
					? GoogleDriveBackup.shared.refreshTokenForBackup : nil,
				googleEmail: GoogleDriveBackup.shared.isConfigured
					? GoogleDriveBackup.shared.accountEmail : nil
			)
			let hasTelegram = secrets.telegramApiId != nil || secrets.telegramApiHash != nil
			let hasLocalCertificate = _fm.fileExists(
				atPath: Self._localCertificateDirectory.path)
			let hasAnything = secrets.githubToken != nil || hasTelegram
				|| !tweakStoreItems.isEmpty
				|| secrets.googleRefreshToken != nil
				|| secrets.webManagerPassword?.isEmpty == false
				|| hasLocalCertificate
			if hasAnything {
				let accountsDir = staging.appendingPathComponent("accounts")
				try _fm.createDirectory(at: accountsDir, withIntermediateDirectories: true)
				let secretsFile = accountsDir.appendingPathComponent("secrets.json")
				// Plaintext tokens exist only in this staging
				// file, only until the archive is sealed:
				// keep it behind file protection meanwhile.
				try JSONEncoder().encode(secrets).write(
					to: secretsFile,
					options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
				entries.append((secretsFile, "accounts/secrets.json"))

				if hasTelegram, _fm.fileExists(atPath: Self._telegramDirectory.path) {
					// Session database only: the files/ subfolder holds
					// downloaded documents, which Telegram can fetch again.
					entries.append((Self._telegramDirectory, "accounts/telegram"))
					skipping["accounts/telegram"] = ["files"]
				}
				// The chats cache is a convenience copy, read
				// whole: cap it so a bloated cache can never
				// jetsam the backup, and decode/re-encode it
				// detached — up to 32 MiB of JSON on the main
				// actor froze the capsule for seconds in prep.
				if hasTelegram {
					let cacheFile = accountsDir.appendingPathComponent("TelegramChatsCache.json")
					let source = Self._telegramChatsCache
					let staged = await Task.detached(priority: .userInitiated) { () -> Bool in
						let size = (try? source
							.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
						guard size <= 32 * 1024 * 1024,
							  let data = try? Data(contentsOf: source),
							  var chats = try? JSONDecoder().decode(
								[TelegramChatSummary].self, from: data)
						else { return false }
						// Cached avatar paths point at this
						// install's container.
						for index in chats.indices { chats[index].photoPath = nil }
						guard let encoded = try? JSONEncoder().encode(chats),
							  (try? encoded.write(to: cacheFile)) != nil
						else { return false }
						return true
					}.value
					if staged {
						entries.append((cacheFile, "accounts/TelegramChatsCache.json"))
					}
				}

				if hasLocalCertificate {
					entries.append((Self._localCertificateDirectory,
									"accounts/localCertificate"))
				}
				counts[String(BackupComponents.accounts.rawValue)] =
					(secrets.githubToken != nil ? 1 : 0) + (hasTelegram ? 1 : 0)
					+ TweakStoreAccount.signedInStoreCount
					+ (secrets.googleRefreshToken != nil ? 1 : 0)
					+ (secrets.webManagerPassword?.isEmpty == false ? 1 : 0)
					+ (hasLocalCertificate ? 1 : 0)
				written.insert(.accounts)
			}
		}

		guard !written.isEmpty else { throw Failure.empty }

		let manifest = BackupManifest(
			version: 3,
			createdAt: Date(),
			appVersion: Bundle.main.version,
			contents: written,
			includesTweaks: written.contains(.tweaks),
			includesAccounts: written.contains(.accounts),
			counts: counts,
			selectedCertUUID: selectedUUID,
			certificates: certEntries,
			sources: sources,
			library: libraryApps.isEmpty ? nil : libraryApps
		)
		let encoder = JSONEncoder()
		encoder.outputFormatting = [.prettyPrinted]
		let manifestFile = staging.appendingPathComponent("manifest.json")
		try encoder.encode(manifest).write(to: manifestFile)
		entries.append((manifestFile, "manifest.json"))

		let outDir = _fm.uniqueTemporaryDirectory("RyukBackupOut")
		try _fm.createDirectory(at: outDir, withIntermediateDirectories: true,
			attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
		let file = outDir.appendingPathComponent("Wasmio-Backup-\(Self._stamp()).ryukbackup")

		// One copy only: the zip is written straight to the final
		// file and sealed in place. The old pack.zip + sealed copy
		// needed twice the backup's size in free space and failed
		// with "isn't enough space" despite plenty being free.
		//
		// Sizing, zipping and sealing all run detached: the
		// recursive allocatedSize walk over Library/Tweaks/
		// Telegram used to run here on the main actor, freezing
		// the Working overlay (and risking a watchdog kill)
		// before the archive even started.
		// Stored, not deflated: app bundles and IPAs barely shrink,
		// and a full backup should be fast and light, not a
		// minutes-long compression job.
		do {
			// Detached for the heavy work, but Cancel on the
			// progress card must reach it: forward cancellation
			// into the detached task, whose zip/crypto loops
			// check it between files and chunks.
			let work = Task.detached(priority: .userInitiated) { [self] in
				let fm = FileManager.default
				_report(String.localized("Checking free space…"), nil, generation: generation)
				let needed = entries.reduce(Int64(0)) {
					$0 + fm.allocatedSize(at: $1.url)
				} + 64 * 1024 * 1024
				if let free = fm.availableImportantCapacity(at: outDir), free < needed {
					throw Failure.notEnoughSpace(needed: needed, free: free)
				}
				do {
					// Zip is the long part (0-90%); sealing
					// the finished archive is the last 10%.
					_report(String.localized("Creating backup…"), 0, generation: generation)
					try ZipWriter.write(entries: entries, skippingTopLevel: skipping, to: file, level: 0) { fraction in
						_report(String.localized("Creating backup…"), fraction * 0.9, generation: generation)
					}
					_report(password.isEmpty
						? String.localized("Finishing backup…")
						: String.localized("Encrypting backup…"), 0.9, generation: generation)
					try BackupCrypto.sealFileInPlace(file, password: password) { fraction in
						_report(password.isEmpty
							? String.localized("Finishing backup…")
							: String.localized("Encrypting backup…"), 0.9 + fraction * 0.1, generation: generation)
					}
					_report(String.localized("Finishing backup…"), 1, generation: generation)
				} catch {
					let nsError = error as NSError
					if nsError.domain == NSCocoaErrorDomain,
					   nsError.code == NSFileWriteOutOfSpaceError {
						throw Failure.notEnoughSpace(
							needed: needed,
							free: fm.availableImportantCapacity(at: URL.documentsDirectory) ?? 0)
					}
					throw error
				}
			}
			try await withTaskCancellationHandler {
				try await work.value
			} onCancel: {
				work.cancel()
			}
		} catch {
			try? _fm.removeItem(at: outDir)
			throw error
		}
		return file
	}

	func open(_ url: URL, password: String) async throws -> BackupArchive {
		let generation = _reportGate.begin()
		phaseText = String.localized("Opening backup…")
		progress = nil
		defer { _finishPhase() }
		let work = _fm.uniqueTemporaryDirectory("RyukRestore")
		// The extracted tree holds plaintext secrets.json
		// until the archive is dropped.
		try _fm.createDirectory(at: work, withIntermediateDirectories: true,
			attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])

		do {
			let extractDir = work.appendingPathComponent("extract")
			let unpack = Task.detached(priority: .userInitiated) { [self] in
				let packURL = work.appendingPathComponent("pack.zip")
				_report(String.localized("Decrypting backup…"), 0, generation: generation)
				try BackupCrypto.unsealFile(url, to: packURL, password: password) { fraction in
					_report(String.localized("Decrypting backup…"), fraction * 0.5, generation: generation)
				}
				// Unzip has no progress callback; the card
				// shows the phase with a spinner for it.
				_report(String.localized("Extracting backup…"), nil, generation: generation)
				try FileManager.default.createDirectory(at: extractDir, withIntermediateDirectories: true)
				try ZipListing.requireSafe(packURL)
				try Zip.unzipFile(packURL, destination: extractDir, overwrite: true, password: nil)
				try? FileManager.default.removeItem(at: packURL)
			}
			try await withTaskCancellationHandler {
				try await unpack.value
			} onCancel: {
				unpack.cancel()
			}

			guard let root = _findRoot(in: extractDir) else { throw BackupCrypto.Failure.badFormat }
			// Read and decoded detached, with a cap: a
			// crafted backup's manifest.json is whatever
			// size the zip says, and reading it whole on
			// the main actor could freeze or jetsam.
			// A real manifest is kilobytes per app/cert.
			let manifestFile = root.appendingPathComponent("manifest.json")
			let manifest = try await Task.detached(priority: .userInitiated) {
				let size = (try? manifestFile
					.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
				guard size <= 64 * 1024 * 1024 else {
					throw BackupCrypto.Failure.badFormat
				}
				let data = try Data(contentsOf: manifestFile)
				return try JSONDecoder().decode(BackupManifest.self, from: data)
			}.value
			return BackupArchive(manifest: manifest, root: root, work: work)
		} catch {
			try? _fm.removeItem(at: work)
			throw error
		}
	}

	func restore(_ archive: BackupArchive, components: BackupComponents) async throws -> BackupRestoreSummary {
		let manifest = archive.manifest
		let root = archive.root
		let wanted = components.intersection(archive.contents)
		var summary = BackupRestoreSummary()

		// Per-component phase + percent on the progress card.
		// Restore work itself stays on the main actor (CoreData
		// records), yielding between components so the card
		// actually paints instead of freezing on "Working…".
		_ = _reportGate.begin()
		let steps = BackupComponents.ordered.filter { wanted.contains($0) }
		var stepIndex = 0
		func step(_ component: BackupComponents) async throws {
			// Cancel lands between components (and inside
			// the detached file copies below), instead of
			// being ignored for the whole restore.
			try Task.checkCancellation()
			phaseText = String.localized("Restoring %@…", arguments: component.title)
			progress = steps.isEmpty ? nil
				: Double(stepIndex) / Double(steps.count)
			stepIndex += 1
			await Task.yield()
		}
		defer { _finishPhase() }

		if wanted.contains(.certificates) { try await step(.certificates) }
		if wanted.contains(.certificates) {
			var added = 0
			var skipped = 0
			let existing = Set(Storage.shared.getAllCertificates().compactMap { $0.uuid })
			for cert in manifest.certificates {
				guard UUID(uuidString: cert.uuid) != nil else { skipped += 1; continue }
				if existing.contains(cert.uuid) { skipped += 1; continue }
				let srcDir = root.appendingPathComponent("certs").appendingPathComponent(cert.uuid)
				guard _fm.fileExists(atPath: srcDir.path) else { continue }
				let dstDir = _fm.certificates(cert.uuid)
				do {
					try _fm.removeFileIfNeeded(at: dstDir)
					try _fm.copyItem(at: srcDir, to: dstDir)
				} catch {
					continue
				}
				Storage.shared.addCertificate(
					uuid: cert.uuid,
					password: cert.password,
					nickname: cert.nickname,
					ppq: cert.ppq,
					expiration: cert.expiration
				) { _ in }
				if let restored = Storage.shared.certificate(for: cert.uuid) {
					if let date = cert.date { restored.date = date }
					if let isDefault = cert.isDefault { restored.isDefault = isDefault }
					if let revoked = cert.revoked { restored.revoked = revoked }
					if let sortIndex = cert.sortIndex { restored.sortIndex = sortIndex }
					Storage.shared.saveContext()
				}
				added += 1
			}
			summary.record(.certificates, added: added, skipped: skipped)

			if let cert = Storage.shared.certificate(for: manifest.selectedCertUUID) {
				UserDefaults.standard.set(cert.uuid, forKey: Storage.selectedCertificateKey)
			}
		}

		if wanted.contains(.library) { try await step(.library) }
		if wanted.contains(.library) {
			var added = 0
			var skipped = 0
			let existing = Storage.shared.libraryUUIDs
			for (index, app) in (manifest.library ?? []).enumerated() {
				// Yield periodically so the capsule paints
				// during a long Library restore, and let
				// Cancel land — saving what already moved
				// so records and folders stay in step.
				if index % 25 == 24 {
					await Task.yield()
					if Task.isCancelled {
						if added > 0 { Storage.shared.saveContext() }
						throw CancellationError()
					}
				}
				guard UUID(uuidString: app.uuid) != nil else { skipped += 1; continue }
				if existing.contains(app.uuid) { skipped += 1; continue }
				let srcDir = root.appendingPathComponent("library")
					.appendingPathComponent(app.signed ? "signed" : "unsigned")
					.appendingPathComponent(app.uuid)
				guard _fm.fileExists(atPath: srcDir.path) else { skipped += 1; continue }
				let dstDir = app.signed ? _fm.signed(app.uuid) : _fm.unsigned(app.uuid)
				if !_fm.fileExists(atPath: dstDir.path) {
					do {
						try _fm.createDirectory(
							at: dstDir.deletingLastPathComponent(),
							withIntermediateDirectories: true
						)
						// Move, not copy: the extracted tree is
						// temporary, and Library apps are gigabytes.
						try _fm.moveItem(at: srcDir, to: dstDir)
					} catch {
						skipped += 1
						continue
					}
				}
				let context = Storage.shared.context
				if app.signed {
					let record = Signed(context: context)
					record.uuid = app.uuid
					record.source = app.source
					record.date = app.date ?? Date()
					record.sortIndex = app.sortIndex
					record.certificate = Storage.shared.certificate(for: app.certificateUUID)
					record.originalIdentifier = app.originalIdentifier
					record.identifier = app.identifier
					record.name = app.name
					record.icon = app.icon
					record.version = app.version
					record.appDescription = app.appDescription
				} else {
					let record = Imported(context: context)
					record.uuid = app.uuid
					record.source = app.source
					record.date = app.date ?? Date()
					record.sortIndex = app.sortIndex
					record.originalIdentifier = app.originalIdentifier
					record.identifier = app.identifier
					record.name = app.name
					record.icon = app.icon
					record.version = app.version
					record.appDescription = app.appDescription
				}
				added += 1
			}
			if added > 0 { Storage.shared.saveContext() }
			summary.record(.library, added: added, skipped: skipped)
		}

		if wanted.contains(.sources) { try await step(.sources) }
		if wanted.contains(.sources) {
			var added = 0
			var skipped = 0
			for source in manifest.sources {
				if Storage.shared.sourceExists(source.identifier) { skipped += 1; continue }
				Storage.shared.addSource(source.url, name: source.name, identifier: source.identifier, iconURL: source.iconURL) { _ in }
				if let date = source.date,
				   let restored = Storage.shared.getSources().first(where: { $0.identifier == source.identifier }) {
					restored.date = date
					Storage.shared.saveContext()
				}
				added += 1
			}
			summary.record(.sources, added: added, skipped: skipped)
		}

		if wanted.contains(.settings) { try await step(.settings) }
		if wanted.contains(.settings) {
			// Parsed detached with a cap, applied here:
			// settings.plist in a crafted backup can be
			// arbitrarily large, and reading it whole on
			// the main actor froze/jetsammed restore.
			let settingsFile = root.appendingPathComponent("settings.plist")
			let dict = await Task.detached(priority: .userInitiated) { () -> [String: Any]? in
				let size = (try? settingsFile
					.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
				guard size <= 64 * 1024 * 1024,
					  let data = try? Data(contentsOf: settingsFile)
				else { return nil }
				return try? PropertyListSerialization.propertyList(
					from: data, options: [], format: nil) as? [String: Any]
			}.value
			if let dict {
				var added = 0
				for (key, value) in dict where Self.isBackupableSettingKey(key) {
					UserDefaults.standard.set(value, forKey: key)
					added += 1
				}
				Storage.shared.migrateCertificateSelection()
				summary.record(.settings, added: added, skipped: 0)
			}
		}

		if wanted.contains(.settings) {
			// File copies detached: history/icon trees can
			// be large, and copying them on the main actor
			// froze the capsule (and risked the watchdog)
			// for the whole component.
			let pairs = Self._settingsExtras.map {
				(src: root.appendingPathComponent($0.archiveName), dst: $0.source)
			}
			let extras = try await Self._detachedCancellable {
				var count = 0
				for pair in pairs
				where FileManager.default.fileExists(atPath: pair.src.path) {
					try Self._mergeCopy(from: pair.src, to: pair.dst)
					count += 1
				}
				return count
			}
			if extras > 0, !summary.restored.contains(.settings) {
				summary.record(.settings, added: extras, skipped: 0)
			}
		}

		if wanted.contains(.accounts) { try await step(.accounts) }
		if wanted.contains(.accounts) {
			let accountsDir = root.appendingPathComponent("accounts")
			var added = 0
			// Capped, detached decode like the manifest:
			// real secrets.json is a few kilobytes.
			let secretsFile = accountsDir.appendingPathComponent("secrets.json")
			let decodedSecrets = await Task.detached(priority: .userInitiated) { () -> AccountSecrets? in
				let size = (try? secretsFile
					.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
				guard size <= 16 * 1024 * 1024,
					  let data = try? Data(contentsOf: secretsFile)
				else { return nil }
				return try? JSONDecoder().decode(AccountSecrets.self, from: data)
			}.value
			if let secrets = decodedSecrets {
				if let token = secrets.githubToken {
					GitHubTokenStore.token = token
					added += 1
				}
				if let items = secrets.tweakStoreItems, !items.isEmpty {
					TweakStoreAccount.restoreBackupItems(items)
					added += Set(items.keys.filter { !$0.contains("|") && $0 != "device-id" }).count
				}
				if let pass = secrets.webManagerPassword, !pass.isEmpty {
					UserDefaults.standard.set(pass, forKey: "Feather.webManager.pass")
					added += 1
				}
				if secrets.googleRefreshToken != nil || secrets.googleClientID != nil {
					GoogleDriveBackup.shared.restoreAccount(
						clientID: secrets.googleClientID,
						refreshToken: secrets.googleRefreshToken,
						email: secrets.googleEmail)
					if secrets.googleRefreshToken != nil { added += 1 }
				}
				if secrets.telegramApiId != nil || secrets.telegramApiHash != nil {
					TelegramKeychain.set(secrets.telegramApiId, for: "apiId")
					TelegramKeychain.set(secrets.telegramApiHash, for: "apiHash")
					TelegramKeychain.set(secrets.telegramPhone, for: "phone")
					TelegramKeychain.set(secrets.telegramDbKey, for: "dbKey")
					if let pinned = secrets.telegramPinnedChatIds {
						UserDefaults.standard.set(pinned, forKey: "telegramPinnedChatIds")
					}

					let sessionSrc = accountsDir.appendingPathComponent("telegram")
					if _fm.fileExists(atPath: sessionSrc.path) {
						// Replace wholesale, detached: a
						// half-merged TDLib database would not
						// open, and copying the session on the
						// main actor froze restore. The copy
						// lands beside the old directory first,
						// so cancelling mid-copy leaves the
						// existing session intact. Restart
						// (prompted after restore) lets
						// Telegram pick the session up cleanly.
						let sessionDst = Self._telegramDirectory
						let replaced = try await Self._detachedCancellable {
							try Self._replaceDirectory(from: sessionSrc, to: sessionDst)
						}
						TelegramKeychain.set(replaced ? "1" : nil, for: "sessionReady")
					} else {
						// Credentials without a session: sign in fresh
						// instead of claiming a saved session exists.
						TelegramKeychain.set(nil, for: "sessionReady")
					}

					let cacheSrc = accountsDir.appendingPathComponent("TelegramChatsCache.json")
					if _fm.fileExists(atPath: cacheSrc.path) {
						let cacheDst = Self._telegramChatsCache
						_ = try await Self._detachedCancellable {
							try? FileManager.default.removeItem(at: cacheDst)
							try? FileManager.default.copyItem(at: cacheSrc, to: cacheDst)
						}
					}
					added += 1
				}
			}
			let localCertSrc = accountsDir.appendingPathComponent("localCertificate")
			if _fm.fileExists(atPath: localCertSrc.path) {
				// Replace wholesale (detached, beside-first
				// like the Telegram session) so cert, key
				// and profile stay one matched set; restart
				// applies it.
				let localCertDst = Self._localCertificateDirectory
				let replaced = try await Self._detachedCancellable {
					try Self._replaceDirectory(from: localCertSrc, to: localCertDst)
				}
				if replaced { added += 1 }
			}
			summary.record(.accounts, added: added, skipped: 0)
		}

		let tweaksDir = root.appendingPathComponent("tweaks")
		if wanted.contains(.tweaks) { try await step(.tweaks) }
		if wanted.contains(.tweaks), _fm.fileExists(atPath: tweaksDir.path) {
			let added = TweakManager.shared.mergeFromBackup(tweaksDir: tweaksDir)
			summary.record(.tweaks, added: added, skipped: (manifest.count(of: .tweaks) ?? added) - added)
		}

		if wanted.contains(.files) { try await step(.files) }
		if wanted.contains(.files) {
			// The big one: exported IPAs and loose files
			// are gigabytes of copyItem that used to run
			// on the main actor, freezing the capsule for
			// the whole component and ignoring Cancel.
			var pairs = _filesRoots.map {
				(src: root.appendingPathComponent($0.archiveName), dst: $0.source)
			}
			pairs.append((src: root.appendingPathComponent("files/documents"),
						  dst: URL.documentsDirectory))
			let result = try await Self._detachedCancellable {
				var added = 0
				var skipped = 0
				for pair in pairs
				where FileManager.default.fileExists(atPath: pair.src.path) {
					let merged = try Self._mergeCopySkippingExisting(
						from: pair.src, to: pair.dst)
					added += merged.added
					skipped += merged.skipped
				}
				return (added: added, skipped: skipped)
			}
			summary.record(.files, added: result.added, skipped: result.skipped)
		}

		progress = 1
		return summary
	}

	/// Runs restore file work detached, forwarding
	/// cancellation into it (the helpers check between
	/// items), so the main actor stays responsive and
	/// Cancel actually stops the copy.
	nonisolated private static func _detachedCancellable<T>(
		_ work: @escaping @Sendable () throws -> T
	) async throws -> T {
		let task = Task.detached(priority: .userInitiated, operation: work)
		return try await withTaskCancellationHandler {
			try await task.value
		} onCancel: {
			task.cancel()
		}
	}

	/// Copies `src` beside `dst`, then swaps it in.
	/// Cancelling or failing mid-copy leaves the existing
	/// directory untouched instead of deleted-but-not-
	/// replaced. Returns whether the swap happened.
	nonisolated private static func _replaceDirectory(from src: URL, to dst: URL) throws -> Bool {
		let fm = FileManager.default
		let staging = dst.deletingLastPathComponent()
			.appendingPathComponent(".restore-\(UUID().uuidString)", isDirectory: true)
		defer { try? fm.removeItem(at: staging) }
		do {
			try fm.createDirectory(at: dst.deletingLastPathComponent(),
								   withIntermediateDirectories: true)
			try fm.copyItem(at: src, to: staging)
			try Task.checkCancellation()
			try? fm.removeItem(at: dst)
			try fm.moveItem(at: staging, to: dst)
			return true
		} catch is CancellationError {
			throw CancellationError()
		} catch {
			return false
		}
	}

	/// Copies a file or merges a directory over whatever
	/// is already here. Iterative, not recursive: a
	/// crafted backup can nest directories thousands
	/// deep, and recursion overflowed the stack. Pool
	/// per item and a cancellation check per item, for
	/// the detached task this runs on.
	nonisolated private static func _mergeCopy(from src: URL, to dst: URL) throws {
		let fm = FileManager.default
		var stack: [(src: URL, dst: URL)] = [(src, dst)]
		while let pair = stack.popLast() {
			try Task.checkCancellation()
			try autoreleasepool {
				var isDirectory: ObjCBool = false
				guard fm.fileExists(atPath: pair.src.path,
									isDirectory: &isDirectory) else { return }
				if isDirectory.boolValue {
					try? fm.createDirectory(at: pair.dst,
											withIntermediateDirectories: true)
					for item in (try? fm.contentsOfDirectory(
						at: pair.src, includingPropertiesForKeys: nil)) ?? [] {
						stack.append((item, pair.dst.appendingPathComponent(
							item.lastPathComponent)))
					}
				} else {
					try? fm.createDirectory(
						at: pair.dst.deletingLastPathComponent(),
						withIntermediateDirectories: true)
					try? fm.removeItem(at: pair.dst)
					try? fm.copyItem(at: pair.src, to: pair.dst)
				}
			}
		}
	}

	/// Files restore never overwrites: anything already
	/// here stays, and is counted as skipped. Symlinks
	/// are not recreated. Iterative/pooled/cancellable
	/// like _mergeCopy.
	nonisolated private static func _mergeCopySkippingExisting(
		from src: URL, to dst: URL
	) throws -> (added: Int, skipped: Int) {
		let fm = FileManager.default
		var added = 0
		var skipped = 0
		var stack: [(src: URL, dst: URL)] = [(src, dst)]
		while let pair = stack.popLast() {
			try Task.checkCancellation()
			autoreleasepool {
				if (try? pair.src.resourceValues(
					forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
					skipped += 1
					return
				}
				var isDirectory: ObjCBool = false
				guard fm.fileExists(atPath: pair.src.path,
									isDirectory: &isDirectory) else { return }
				if isDirectory.boolValue {
					try? fm.createDirectory(at: pair.dst,
											withIntermediateDirectories: true)
					for item in (try? fm.contentsOfDirectory(
						at: pair.src, includingPropertiesForKeys: nil)) ?? [] {
						stack.append((item, pair.dst.appendingPathComponent(
							item.lastPathComponent)))
					}
					return
				}
				guard !fm.fileExists(atPath: pair.dst.path) else {
					skipped += 1
					return
				}
				do {
					try fm.createDirectory(
						at: pair.dst.deletingLastPathComponent(),
						withIntermediateDirectories: true)
					try fm.copyItem(at: pair.src, to: pair.dst)
					added += 1
				} catch {
					skipped += 1
				}
			}
		}
		return (added, skipped)
	}

	private func _findRoot(in dir: URL) -> URL? {
		if _fm.fileExists(atPath: dir.appendingPathComponent("manifest.json").path) { return dir }
		guard let items = try? _fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isDirectoryKey]) else { return nil }
		return items.first { _fm.fileExists(atPath: $0.appendingPathComponent("manifest.json").path) }
	}

	private static func _stamp() -> String {
		let formatter = DateFormatter()
		formatter.locale = Locale(identifier: "en_US_POSIX")
		formatter.dateFormat = "yyyyMMdd-HHmm"
		return formatter.string(from: Date())
	}
}
