//
//  BackupView.swift
//  RyukSign
//
//  Backups, Watusi-style: Sign In with Google, Storage breakdown,
//  What to Back Up, Google Drive Back Up All / Restore All, and
//  Files Export / Import. The backup itself covers everything in
//  WasmSign; Drive is just where the file lives.
//

import SwiftUI
import NimbleViews

// MARK: - View
struct BackupView: View {
	@ObservedObject private var _drive = GoogleDriveBackup.shared
	@ObservedObject private var _manager = BackupManager.shared
	@Environment(\.openURL) private var _openURL

	@State private var _isWorking = false
	@State private var _workTask: Task<Void, Never>?
	@State private var _showRestorePassword = false
	@State private var _password = ""
	@State private var _pendingImportURL: URL?
	@State private var _pendingImportIsTemporary = false
	@State private var _archive: BackupArchive?
	@State private var _showExportPicker = false
	@State private var _exportToDrive = false
	@State private var _pendingExport: (components: BackupComponents, password: String)?
	@State private var _pendingSummary: BackupRestoreSummary?
	@State private var _pendingRestore: (archive: BackupArchive, components: BackupComponents)?
	@State private var _sizes: [BackupComponents: Int64] = [:]
	@State private var _showGoogleSetup = false
	@State private var _clientIDField = ""
	/// Watusi-style switches: what each backup includes, kept
	/// between visits. Everything on until he turns a switch off.
	@AppStorage("WasmSign.backup.selectedComponents")
	private var _selectedRaw = BackupComponents.all.rawValue

	private var _selected: BackupComponents {
		BackupComponents(rawValue: _selectedRaw).intersection(.all)
	}

	private func _switch(_ component: BackupComponents) -> Binding<Bool> {
		Binding(
			get: { _selected.contains(component) },
			set: { isOn in
				var next = _selected
				if isOn { next.insert(component) } else { next.remove(component) }
				_selectedRaw = next.rawValue
			}
		)
	}

	private static let _componentColors: [BackupComponents: Color] = [
		.library: .blue,
		.certificates: .green,
		.sources: .orange,
		.settings: .purple,
		.tweaks: .pink,
		.files: .teal,
		.accounts: .red,
	]

	// MARK: Body
	var body: some View {
		NBList(String.localized("Backups")) {
			_googleSection
			_storageSection
			_whatSection
			_driveSection
			_filesSection
		}
		.disabled(_isWorking)
		.animation(.easeInOut(duration: 0.2), value: _isWorking)
		.overlay { _workingOverlay }
		.task {
			_sizes = await BackupManager.shared.componentSizes()
			if _drive.isSignedIn { try? await _drive.refreshBackups() }
		}
		.sheet(isPresented: $_showExportPicker, onDismiss: _runExport) {
			let available = BackupManager.shared.availableComponents()
			BackupComponentsView(
				title: _exportToDrive
					? .localized("Back Up to Google Drive")
					: .localized("Export to Files"),
				confirmTitle: _exportToDrive
					? .localized("Back Up")
					: .localized("Create"),
				available: available.components,
				initialSelection: _selected.intersection(available.components),
				counts: available.counts,
				footer: .localized("Choose what to include in this backup. Library Apps and Files can make it large. Accounts & Tokens covers your GitHub token, Telegram sign-in and session, tweak-store sign-ins, Google sign-in and the Web Manager password."),
				passwordFooter: .localized("Leave it empty for an unencrypted backup. Accounts & Tokens needs a password, so tokens and sessions are never stored in the clear."),
				onConfirm: { components, password in
					// The sheet and the switches are one choice:
					// confirming there updates the switches here,
					// keeping switches for empty components as set.
					let kept = _selected.subtracting(available.components)
					_selectedRaw = kept.union(components).rawValue
					_pendingExport = (components, password)
				}
			)
		}
		.sheet(item: $_archive, onDismiss: _runRestore) { archive in
			BackupComponentsView(
				title: .localized("Restore from Backup"),
				confirmTitle: .localized("Restore"),
				available: archive.contents,
				counts: _archiveCounts(archive),
				detail: .localized(
					"Created %@ · WasmSign %@",
					arguments: archive.manifest.createdAt.formatted(date: .abbreviated, time: .shortened),
					archive.manifest.appVersion
				),
				footer: .localized("Nothing is deleted. Anything already here is skipped."),
				onConfirm: { components, _ in
					_pendingRestore = (archive, components)
				}
			)
		}
		.sheet(isPresented: $_showGoogleSetup) { _googleSetupSheet }
		.alert(String.localized("Backup Password"), isPresented: $_showRestorePassword) {
			SecureField(String.localized("Password"), text: $_password)
			Button(String.localized("Cancel"), role: .cancel) {}
			Button(String.localized("Continue")) { _openBackup() }
		} message: {
			Text(verbatim: .localized("Enter the password this backup was encrypted with."))
		}
	}

	// MARK: Google account

	@ViewBuilder
	private var _googleSection: some View {
		Section {
			if _drive.isSignedIn {
				HStack(spacing: 12) {
					Image(systemName: "person.crop.circle.fill")
						.font(.title2)
						.foregroundStyle(.green)
					VStack(alignment: .leading, spacing: 2) {
						Text(verbatim: _drive.accountName ?? String.localized("Google Drive"))
							.font(.wasm(.body).weight(.semibold))
						if let email = _drive.accountEmail {
							Text(verbatim: email)
								.font(.wasm(.footnote))
								.foregroundStyle(.secondary)
						}
					}
					Spacer()
					Button(String.localized("Sign Out"), role: .destructive) {
						_drive.signOut()
					}
					.font(.wasm(.footnote).weight(.semibold))
				}
			} else {
				Button {
					_signIn()
				} label: {
					HStack(spacing: 12) {
						Image(systemName: "person.crop.circle.badge.plus")
							.font(.title2)
						VStack(alignment: .leading, spacing: 2) {
							Text(verbatim: .localized("Sign In with Google"))
								.font(.wasm(.body).weight(.semibold))
							Text(verbatim: .localized("Back up to your Google Drive"))
								.font(.wasm(.footnote))
								.foregroundStyle(.secondary)
						}
						Spacer()
						NewTag(setting: "backup.googleDrive")
					}
				}
				.settingsAnchor(String.localized("Sign In with Google"))
			}
		}
	}

	// MARK: Storage

	@ViewBuilder
	private var _storageSection: some View {
		NBSection(String.localized("Storage")) {
			VStack(alignment: .leading, spacing: 10) {
				Text(verbatim: .localized("Total backup size"))
					.font(.wasm(.footnote))
					.foregroundStyle(.secondary)
				Text(verbatim: ByteCountFormatter.string(
					fromByteCount: _totalSize, countStyle: .file))
					.font(.wasm(.largeTitle).weight(.bold))

				_segmentedBar

				ForEach(BackupComponents.ordered.filter {
					_selected.contains($0) && (_sizes[$0] ?? 0) > 0
				}, id: \.rawValue) { component in
					HStack(spacing: 8) {
						Circle()
							.fill(Self._componentColors[component] ?? .gray)
							.frame(width: 9, height: 9)
						Text(verbatim: component.title)
						Spacer()
						Text(verbatim: ByteCountFormatter.string(
							fromByteCount: _sizes[component] ?? 0, countStyle: .file))
							.foregroundStyle(.secondary)
					}
					.font(.wasm(.subheadline))
				}
			}
			.padding(.vertical, 4)
		}
	}

	private var _totalSize: Int64 {
		guard !_selected.isEmpty else { return 0 }
		let local = BackupComponents.ordered
			.filter { _selected.contains($0) }
			.reduce(Int64(0)) { $0 + (_sizes[$1] ?? 0) }
		if local > 0 { return local }
		return _drive.backups.first?.size ?? 0
	}

	@ViewBuilder
	private var _segmentedBar: some View {
		let total = max(_totalSize, 1)
		GeometryReader { geometry in
			HStack(spacing: 2) {
				ForEach(BackupComponents.ordered.filter {
					_selected.contains($0) && (_sizes[$0] ?? 0) > 0
				}, id: \.rawValue) { component in
					RoundedRectangle(cornerRadius: 3)
						.fill(Self._componentColors[component] ?? .gray)
						.frame(width: max(
							geometry.size.width * CGFloat(_sizes[component] ?? 0) / CGFloat(total) - 2,
							3))
				}
				if _totalSize == 0 {
					RoundedRectangle(cornerRadius: 3)
						.fill(Color.secondary.opacity(0.3))
				}
			}
		}
		.frame(height: 10)
	}

	// MARK: What to back up

	@ViewBuilder
	private var _whatSection: some View {
		NBSection(String.localized("What to Back Up")) {
			ForEach(BackupComponents.ordered, id: \.rawValue) { component in
				Toggle(isOn: _switch(component)) {
					HStack(spacing: 12) {
						Image(systemName: component.icon)
							.frame(width: 26)
							.foregroundStyle(Self._componentColors[component] ?? .primary)
						VStack(alignment: .leading, spacing: 2) {
							Text(verbatim: component.title)
							Text(verbatim: _lastBackupText)
								.font(.wasm(.footnote))
								.foregroundStyle(.secondary)
						}
						Spacer()
						Text(verbatim: _sizes[component].map {
							ByteCountFormatter.string(fromByteCount: $0, countStyle: .file)
						} ?? "…")
							.foregroundStyle(.secondary)
						Circle()
							.fill(Self._componentColors[component] ?? .gray)
							.frame(width: 8, height: 8)
					}
				}
				.tint(Self._componentColors[component] ?? .accentColor)
			}

			HStack {
				Button(String.localized("Select All")) {
					_selectedRaw = BackupComponents.all.rawValue
				}
				.disabled(_selected == .all)
				Spacer()
				Button(String.localized("Deselect All")) {
					_selectedRaw = 0
				}
				.disabled(_selected.isEmpty)
			}
			.font(.wasm(.footnote).weight(.semibold))
		} footer: {
			Text(verbatim: .localized("Only the switched-on items go into a backup, to Google Drive or to Files. Everything is on by default: certificates, library apps, sources, settings, tweaks, files and accounts."))
		}
	}

	private var _lastBackupText: String {
		guard let date = _drive.lastBackupDate else {
			return String.localized("Last backup: Never")
		}
		return String.localized(
			"Last backup: %@",
			arguments: date.formatted(date: .abbreviated, time: .shortened))
	}

	// MARK: Google Drive

	@ViewBuilder
	private var _driveSection: some View {
		NBSection(String.localized("Google Drive")) {
			Button {
				guard _drive.isSignedIn else { _signIn(); return }
				guard _hasSelection else { _emptySelectionToast(); return }
				_exportToDrive = true
				_pendingExport = nil
				_showExportPicker = true
			} label: {
				_row(icon: "arrow.up.circle",
					 title: .localized("Back Up All"),
					 subtitle: .localized("See what changed and choose what to upload"))
			}
			.settingsAnchor(String.localized("Back Up All"))

			Button {
				guard _drive.isSignedIn else { _signIn(); return }
				guard let newest = _drive.backups.first else {
					Toast.error(String.localized("No backups in Google Drive yet."))
					return
				}
				_restoreFromDrive(newest)
			} label: {
				_row(icon: "arrow.down.circle",
					 title: .localized("Restore All"),
					 subtitle: .localized("Get every item back from its newest backup"))
			}
			.settingsAnchor(String.localized("Restore All"))

			ForEach(_drive.backups) { backup in
				HStack(spacing: 12) {
					Image(systemName: "archivebox")
						.frame(width: 26)
						.foregroundStyle(.secondary)
					VStack(alignment: .leading, spacing: 2) {
						Text(verbatim: backup.createdTime?.formatted(
							date: .abbreviated, time: .shortened) ?? backup.name)
							.font(.wasm(.subheadline).weight(.semibold))
						Text(verbatim: ByteCountFormatter.string(
							fromByteCount: backup.size, countStyle: .file))
							.font(.wasm(.footnote))
							.foregroundStyle(.secondary)
					}
					Spacer()
					Button(String.localized("Restore")) {
						_restoreFromDrive(backup)
					}
					.font(.wasm(.footnote).weight(.semibold))
					Menu {
						Button(String.localized("Delete from Drive"), role: .destructive) {
							_deleteFromDrive(backup)
						}
					} label: {
						Image(systemName: "ellipsis.circle")
							.foregroundStyle(.secondary)
					}
				}
			}

			Toggle(isOn: $_drive.allowsCellular) {
				Label(String.localized("Cellular Data"), systemImage: "antenna.radiowaves.left.and.right")
			}
		} footer: {
			Text(verbatim: .localized("Backups go to the WasmSign Backups folder in your Drive. WasmSign can only see files it created there, never the rest of your Drive."))
		}
	}

	// MARK: Files

	@ViewBuilder
	private var _filesSection: some View {
		NBSection(String.localized("Files")) {
			Button {
				guard _hasSelection else { _emptySelectionToast(); return }
				_exportToDrive = false
				_pendingExport = nil
				_showExportPicker = true
			} label: {
				_row(icon: "square.and.arrow.up",
					 title: .localized("Export to Files…"),
					 subtitle: .localized("Save the items you choose in one backup file"))
			}
			.settingsAnchor(String.localized("Export to Files"))

			Button {
				DocumentPicker.open([.ryukBackup], folder: .backups) { urls in
					guard let url = urls.first else { return }
					_pendingImportURL = url
					_pendingImportIsTemporary = false
					_password = ""
					if BackupCrypto.isEncrypted(url) {
						_showRestorePassword = true
					} else {
						_openBackup()
					}
				}
			} label: {
				_row(icon: "square.and.arrow.down",
					 title: .localized("Import from File…"),
					 subtitle: .localized("Restore data from a backup file saved on this device."))
			}
			.settingsAnchor(String.localized("Import from File"))
		}
	}

	private func _row(icon: String, title: String, subtitle: String) -> some View {
		HStack(spacing: 12) {
			Image(systemName: icon)
				.font(.title3)
				.frame(width: 26)
			VStack(alignment: .leading, spacing: 2) {
				Text(verbatim: title)
					.font(.wasm(.body).weight(.semibold))
				Text(verbatim: subtitle)
					.font(.wasm(.footnote))
					.foregroundStyle(.secondary)
					.fixedSize(horizontal: false, vertical: true)
			}
			Spacer()
		}
		.contentShape(Rectangle())
	}

	// MARK: Google setup sheet

	@ViewBuilder
	private var _googleSetupSheet: some View {
		NBNavigationView(String.localized("Sign In with Google"), displayMode: .inline) {
			Form {
				Section {
					Text(verbatim: .localized("Google needs your own OAuth client ID for WasmSign — it takes two minutes, once, and the backup then goes to your Drive only."))
						.font(.wasm(.subheadline))
						.fixedSize(horizontal: false, vertical: true)
					Button {
						_openURL(URL(string: "https://console.cloud.google.com/apis/credentials")!)
					} label: {
						Label(String.localized("Open Google Cloud Console"), systemImage: "safari")
					}
				} footer: {
					Text(verbatim: .localized(
						"1. Create a project and enable the Google Drive API.\n2. OAuth consent screen: External, add your email as a test user.\n3. Credentials → Create OAuth client ID → iOS, bundle ID %@.\n4. Copy the client ID and paste it below.",
						arguments: Bundle.main.bundleIdentifier ?? "io.wasmsign.ios"))
				}

				NBSection(String.localized("OAuth Client ID")) {
					TextField("123456789-abc.apps.googleusercontent.com", text: $_clientIDField)
						.autocorrectionDisabled()
						.textInputAutocapitalization(.never)
						.keyboardType(.asciiCapable)
				} footer: {
					Text(verbatim: .localized("The client ID is not a secret. Your password goes to Google's own page, never to WasmSign, and the sign-in token stays in the Keychain."))
				}
			}
			.dismissableKeyboard()
			.toolbar {
				NBToolbarButton(role: .cancel)
				NBToolbarButton(
					String.localized("Save & Sign In"),
					style: .text,
					placement: .confirmationAction,
					isDisabled: !GoogleDriveBackup.isValidClientID(_clientIDField)
				) {
					_drive.clientID = _clientIDField
					_showGoogleSetup = false
					_signIn()
				}
			}
		}
		.onAppear { _clientIDField = _drive.clientID }
	}

	// MARK: Progress card

	/// One card for every long backup job — creating, encrypting,
	/// uploading, downloading, decrypting, extracting, restoring:
	/// what is happening now, how far along it is, and Cancel.
	/// Local phases come from BackupManager, Drive transfer
	/// phases from GoogleDriveBackup; whichever is running wins.
	private var _phaseText: String {
		_manager.phaseText ?? _drive.phaseText ?? String.localized("Working…")
	}

	private var _phaseProgress: Double? {
		_manager.phaseText != nil ? _manager.progress : _drive.progress
	}

	@ViewBuilder
	private var _workingOverlay: some View {
		if _isWorking {
			ZStack {
				Color(.systemBackground).opacity(0.6).ignoresSafeArea()
				VStack(spacing: 14) {
					Image(systemName: "archivebox.fill")
						.font(.title)
						.foregroundStyle(.teal)

					Text(verbatim: _phaseText)
						.font(.wasm(.headline))
						.multilineTextAlignment(.center)
						.fixedSize(horizontal: false, vertical: true)

					if let progress = _phaseProgress {
						Text(verbatim: "\(Int((progress * 100).rounded()))%")
							.font(.wasm(.largeTitle).weight(.bold))
							.monospacedDigit()
						ProgressView(value: min(max(progress, 0), 1))
							.frame(width: 220)
					} else {
						ProgressView()
							.controlSize(.large)
					}

					Button(String.localized("Cancel"), role: .cancel) {
						_workTask?.cancel()
					}
					.font(.wasm(.body).weight(.semibold))
					.padding(.top, 2)
				}
				.padding(28)
				.frame(maxWidth: 300)
				.background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20))
			}
			.transition(.opacity)
		}
	}

	// MARK: Actions

	private var _hasSelection: Bool {
		!_selected.intersection(
			BackupManager.shared.availableComponents().components).isEmpty
	}

	private func _emptySelectionToast() {
		Toast.error(String.localized(
			"Turn on at least one item in What to Back Up first."))
	}

	private func _signIn() {
		guard _drive.isConfigured else {
			_showGoogleSetup = true
			return
		}
		_isWorking = true
		_workTask = Task {
			do {
				try await _drive.signIn()
				Toast.success(String.localized("Signed in to Google Drive"))
			} catch {
				if !(error is CancellationError) {
					Toast.error(error.localizedDescription)
				}
			}
			_isWorking = false
		}
	}

	private func _archiveCounts(_ archive: BackupArchive) -> [BackupComponents: Int] {
		BackupComponents.ordered.reduce(into: [:]) { result, component in
			result[component] = archive.manifest.count(of: component)
		}
	}

	private func _runExport() {
		guard let pending = _pendingExport else { return }
		_pendingExport = nil
		let toDrive = _exportToDrive
		_isWorking = true
		_workTask = Task {
			do {
				let url = try await BackupManager.shared.makeBackup(
					password: pending.password,
					components: pending.components
				)
				if toDrive {
					_ = try await _drive.uploadBackup(fileURL: url)
					try? FileManager.default.removeItem(
						at: url.deletingLastPathComponent())
					Toast.success(String.localized("Backed up to Google Drive"))
				} else {
					Toast.success(String.localized("Backup created"))
					DocumentPicker.export([url])
				}
				_sizes = await BackupManager.shared.componentSizes()
			} catch {
				if error is CancellationError {
					Toast.error(String.localized("Backup cancelled."))
				} else {
					Toast.error(error.localizedDescription)
				}
			}
			_isWorking = false
		}
	}

	private func _restoreFromDrive(_ backup: DriveBackupFile) {
		_isWorking = true
		_workTask = Task {
			do {
				let url = try await _drive.downloadBackup(backup)
				_pendingImportURL = url
				_pendingImportIsTemporary = true
				_password = ""
				_isWorking = false
				if BackupCrypto.isEncrypted(url) {
					_showRestorePassword = true
				} else {
					_openBackup()
				}
			} catch {
				_isWorking = false
				if !(error is CancellationError) {
					Toast.error(error.localizedDescription)
				}
			}
		}
	}

	private func _deleteFromDrive(_ backup: DriveBackupFile) {
		_isWorking = true
		_workTask = Task {
			do {
				try await _drive.deleteBackup(backup)
				Toast.success(String.localized("Backup deleted from Google Drive"))
			} catch {
				Toast.error(error.localizedDescription)
			}
			_isWorking = false
		}
	}

	private func _openBackup() {
		guard let url = _pendingImportURL else { return }
		let password = _password
		let temporary = _pendingImportIsTemporary
		_isWorking = true
		_workTask = Task {
			do {
				let archive = try await BackupManager.shared.open(url, password: password)
				_isWorking = false
				if temporary {
					try? FileManager.default.removeItem(
						at: url.deletingLastPathComponent())
				}
				guard !archive.contents.isEmpty else {
					Toast.error(String.localized("This backup is empty."))
					return
				}
				_archive = archive
			} catch {
				_isWorking = false
				if error is CancellationError {
					Toast.error(String.localized("Restore cancelled."))
				} else {
					Toast.error(error.localizedDescription)
				}
			}
		}
	}

	private func _runRestore() {
		guard let pending = _pendingRestore else { return }
		_pendingRestore = nil
		_isWorking = true
		_workTask = Task {
			_pendingSummary = await BackupManager.shared.restore(
				pending.archive, components: pending.components)
			_isWorking = false
			_presentRestoreComplete()
		}
	}

	private func _presentRestoreComplete() {
		guard let summary = _pendingSummary else { return }
		_pendingSummary = nil

		let needsRestart = !summary.restored.intersection([.settings, .certificates, .library, .files, .accounts]).isEmpty
		let message = needsRestart
			? summary.lines.joined(separator: "\n") + "\n\n" + .localized("WasmSign will restart to apply the backup.")
			: summary.lines.joined(separator: "\n")

		UIAlertController.showAlert(
			title: .localized("Restore Complete"),
			message: message,
			actions: [
				needsRestart
				? UIAlertAction(title: .localized("Restart"), style: .default) { _ in
					UIApplication.shared.suspendAndReopen()
				}
				: UIAlertAction(title: .localized("Done"), style: .default, handler: nil)
			]
		)
	}
}
