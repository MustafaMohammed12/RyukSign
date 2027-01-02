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
import UIKit
import NimbleViews


// MARK: - Backup job center

/// Owns every long backup job (create, upload, download,
/// open, restore, sign-in, delete) so it keeps running
/// while he browses the rest of the app: the job is not
/// tied to the Backups page, Hide only shrinks the capsule
/// to a mini pill, and results that need the Backups page
/// (restore sheet, password, save-to-Files picker) wait
/// here until he comes back to it.
@MainActor
final class BackupJobCenter: ObservableObject {
	static let shared = BackupJobCenter()

	struct PendingImport: Identifiable {
		let id = UUID()
		let url: URL
		let isTemporary: Bool
		let needsPassword: Bool
	}

	@Published private(set) var isRunning = false
	@Published private(set) var isMinimized = false
	/// The Backups page can sit inside a sheet (Home
	/// profile), where the root capsule is behind the
	/// sheet: the page shows its own capsule and the root
	/// one stands down, so there is never two of them.
	@Published var isBackupPageVisible = false
	@Published var pendingImport: PendingImport?
	@Published var pendingArchive: BackupArchive?
	@Published var pendingExportURL: URL?
	/// Where he dragged the capsule / mini pill, kept here
	/// (committed when the finger lifts) so the root mount
	/// and the Backups-page mount agree on the spot when
	/// he moves between them mid-job. Reset every new job:
	/// a fresh backup starts centred, pill at the bottom.
	@Published var capsuleOffset: CGSize = .zero
	@Published var pillOffset: CGSize = .zero

	private var _task: Task<Void, Never>?
	private var _generation = 0
	private var _backgroundTask: UIBackgroundTaskIdentifier = .invalid

	/// Starts a job unless one is already running. The work
	/// runs in a task this center owns, so leaving the
	/// Backups page (or hiding the capsule) never stops it.
	@discardableResult
	func run(_ work: @escaping @MainActor () async -> Void) -> Bool {
		guard !isRunning else {
			Toast.error(String.localized("A backup job is already running."))
			show()
			return false
		}
		capsuleOffset = .zero
		pillOffset = .zero
		isRunning = true
		isMinimized = false
		_generation += 1
		let generation = _generation
		// Grace period if he leaves the app mid-backup;
		// iOS still decides how long that lasts.
		_backgroundTask = UIApplication.shared.beginBackgroundTask(
			withName: "WasmSign backup"
		) { [weak self] in
			Task { @MainActor in self?._endBackgroundTask() }
		}
		_task = Task { @MainActor in
			await work()
			guard generation == _generation else { return }
			_task = nil
			_endBackgroundTask()
			withAnimation(.spring(response: 0.42, dampingFraction: 0.86)) {
				isRunning = false
				isMinimized = false
			}
		}
		return true
	}

	func cancel() {
		_task?.cancel()
	}

	/// Hide is not cancel: the capsule shrinks to a mini
	/// pill with the live percent, the job keeps running,
	/// and one tap on the pill brings the capsule back.
	func hide() {
		withAnimation(.spring(response: 0.42, dampingFraction: 0.86)) {
			isMinimized = true
		}
	}

	func show() {
		withAnimation(.spring(response: 0.42, dampingFraction: 0.86)) {
			isMinimized = false
		}
	}

	private func _endBackgroundTask() {
		guard _backgroundTask != .invalid else { return }
		UIApplication.shared.endBackgroundTask(_backgroundTask)
		_backgroundTask = .invalid
	}
}

// MARK: - Floating backup capsule

/// Option 3, from the update-card idea: a floating glass
/// capsule in the centre of the screen with the live
/// phase, percent and progress, plus Hide and Cancel.
/// It never blocks the app — everything behind it stays
/// usable while the backup runs in the background. Hide
/// shrinks it to a mini ring pill at the bottom; tapping
/// the pill reopens the capsule. Both can be dragged by
/// finger to anywhere on screen (kept fully on screen so
/// Hide/Cancel stay reachable), and the surface is mostly
/// opaque so the text stays clear over busy pages.
struct BackupJobCapsule: View {
	/// True for the app-root mount; the in-page mount
	/// leaves it false and sits closer to the bottom.
	var atRoot = false
	@ObservedObject private var _job = BackupJobCenter.shared
	@ObservedObject private var _manager = BackupManager.shared
	@ObservedObject private var _drive = GoogleDriveBackup.shared
	@ObservedObject private var _bottomBar = BottomBarMetrics.shared

	/// Live drag positions, local so dragging re-renders
	/// only the capsule (publishing every move on the job
	/// center would re-render the Backups page behind it).
	/// The resting spot is committed to the center when
	/// the finger lifts, and read back whenever this mount
	/// becomes the visible one.
	@State private var _capsuleOffset: CGSize = .zero
	@State private var _pillOffset: CGSize = .zero
	@State private var _capsuleDragStart: CGSize?
	@State private var _pillDragStart: CGSize?
	@State private var _capsuleSize: CGSize = .zero
	@State private var _pillSize: CGSize = .zero
	/// A drag that starts on Hide/Cancel (or the pill)
	/// must not fire that button when the finger lifts:
	/// once the drag is real, button taps are ignored
	/// until shortly after it ends. Plain taps never set
	/// this, so Hide/Cancel work as before.
	@State private var _ignoreTapsUntil = Date.distantPast
	/// True while a real drag is in progress (including
	/// holding still mid-drag); GestureState resets itself
	/// if the gesture is cancelled, so taps can never be
	/// left permanently ignored.
	@GestureState private var _dragMoved = false

	private var _phaseText: String {
		_manager.phaseText ?? _drive.phaseText ?? String.localized("Working…")
	}

	private var _progress: Double? {
		_manager.phaseText != nil ? _manager.progress : _drive.progress
	}

	private var _tapsIgnored: Bool { _dragMoved || Date() < _ignoreTapsUntil }

	var body: some View {
		if _job.isRunning && (!atRoot || !_job.isBackupPageVisible) {
			GeometryReader { geometry in
				Group {
					if _job.isMinimized {
						_miniPill(container: geometry.size)
							.offset(_clamped(_pillOffset, size: _pillSize,
											  in: geometry.size, minimized: true))
					} else {
						_capsule(container: geometry.size)
							.offset(_clamped(_capsuleOffset, size: _capsuleSize,
											  in: geometry.size, minimized: false))
					}
				}
				// Full capsule dead-centre by default (his
				// pick over the bottom seat, where it covered
				// page content); only the hidden mini pill
				// sits at the bottom. Dragging offsets from
				// that seat, clamped inside this container.
				.padding(.bottom, _job.isMinimized ? (atRoot ? 60 + _bottomBar.height : 16) : 0)
				.frame(
					maxWidth: .infinity,
					maxHeight: .infinity,
					alignment: _job.isMinimized ? .bottom : .center
				)
			}
			.transition(.scale(scale: 0.92).combined(with: .opacity))
			.onAppear { _syncOffsets() }
			.onChange(of: _job.isRunning) { running in
				if running { _syncOffsets() }
			}
			.onChange(of: _job.isBackupPageVisible) { _ in _syncOffsets() }
		}
	}

	private func _syncOffsets() {
		_capsuleOffset = _job.capsuleOffset
		_pillOffset = _job.pillOffset
		_capsuleDragStart = nil
		_pillDragStart = nil
	}

	/// Keeps the whole capsule/pill on screen: the offset
	/// is clamped so no edge crosses the container (minus
	/// a small margin), wherever the finger drags it.
	private func _clamped(_ offset: CGSize, size: CGSize,
						  in container: CGSize, minimized: Bool) -> CGSize {
		guard size.width > 0, size.height > 0,
			  container.width > 0, container.height > 0 else { return offset }
		let margin: CGFloat = 8
		let bottom = minimized ? (atRoot ? 60 + _bottomBar.height : 16) : 0
		let seat = CGPoint(
			x: container.width / 2,
			y: minimized
				? container.height - bottom - size.height / 2
				: container.height / 2
		)
		func clamp(_ value: CGFloat, _ low: CGFloat, _ high: CGFloat) -> CGFloat {
			low <= high ? min(max(value, low), high) : (low + high) / 2
		}
		return CGSize(
			width: clamp(offset.width,
						 margin + size.width / 2 - seat.x,
						 container.width - margin - size.width / 2 - seat.x),
			height: clamp(offset.height,
						  margin + size.height / 2 - seat.y,
						  container.height - margin - size.height / 2 - seat.y)
		)
	}

	/// Drag anywhere on the capsule/pill, buttons included
	/// (simultaneous, so their taps still land). Movement
	/// past a few points arms the tap guard above, so
	/// lifting the finger after a drag cannot trigger
	/// Hide, Cancel or the pill's reopen tap.
	private func _dragGesture(offset: Binding<CGSize>, start: Binding<CGSize?>,
							  size: CGSize, container: CGSize,
							  minimized: Bool,
							  commit: @escaping (CGSize) -> Void) -> some Gesture {
		DragGesture(minimumDistance: 6, coordinateSpace: .global)
			.updating($_dragMoved) { value, moved, _ in
				if hypot(value.translation.width, value.translation.height) > 12 {
					moved = true
				}
			}
			.onChanged { value in
				if start.wrappedValue == nil {
					start.wrappedValue = offset.wrappedValue
				}
				if hypot(value.translation.width, value.translation.height) > 12 {
					_ignoreTapsUntil = Date().addingTimeInterval(0.45)
				}
				let base = start.wrappedValue ?? .zero
				offset.wrappedValue = _clamped(
					CGSize(width: base.width + value.translation.width,
						   height: base.height + value.translation.height),
					size: size, in: container, minimized: minimized)
			}
			.onEnded { value in
				if hypot(value.translation.width, value.translation.height) > 12 {
					_ignoreTapsUntil = Date().addingTimeInterval(0.45)
				}
				start.wrappedValue = nil
				commit(offset.wrappedValue)
			}
	}

	/// Mostly-opaque backing under the glass: the clear
	/// glass alone let busy page content through and the
	/// phase/percent text was hard to read. Material blur
	/// plus a strong system-background fill keeps a hint
	/// of glass while the text stays clear in both modes,
	/// whatever the Glass Transparency slider says.
	private func _backing(corner: CGFloat) -> some View {
		ZStack {
			RoundedRectangle(cornerRadius: corner, style: .continuous)
				.fill(.regularMaterial)
			RoundedRectangle(cornerRadius: corner, style: .continuous)
				.fill(Color(.systemBackground).opacity(0.92))
		}
	}

	private func _capsule(container: CGSize) -> some View {
		HStack(spacing: 12) {
			_ring(size: 46)

			VStack(alignment: .leading, spacing: 5) {
				HStack(alignment: .firstTextBaseline, spacing: 8) {
					Text(verbatim: _phaseText)
						.font(.wasm(.subheadline).weight(.semibold))
						.lineLimit(2)
						.fixedSize(horizontal: false, vertical: true)
					Spacer(minLength: 0)
					if let progress = _progress {
						Text(verbatim: "\(Int((min(max(progress, 0), 1) * 100).rounded()))%")
							.font(.wasm(.headline).weight(.bold))
							.monospacedDigit()
					}
				}
				_bar
			}

			VStack(spacing: 8) {
				Button {
					guard !_tapsIgnored else { return }
					_job.hide()
				} label: {
					Label(String.localized("Hide"), systemImage: "eye.slash")
						.font(.wasm(.footnote).weight(.semibold))
						.frame(minWidth: 76, minHeight: 30)
						.wasmGlassButton(corner: 15)
				}
				.accessibilityLabel(String.localized("Hide backup progress"))

				Button(role: .destructive) {
					guard !_tapsIgnored else { return }
					_job.cancel()
				} label: {
					Label(String.localized("Cancel"), systemImage: "xmark")
						.font(.wasm(.footnote).weight(.semibold))
						.foregroundStyle(.red)
						.frame(minWidth: 76, minHeight: 30)
						.wasmGlassButton(corner: 15)
				}
				.accessibilityLabel(String.localized("Cancel backup"))
			}
		}
		.padding(.horizontal, 16)
		.padding(.vertical, 14)
		.frame(width: min(540, max(container.width - 32, 0)))
		.background { _backing(corner: 28) }
		.wasmGlassButton(corner: 28, flat: true)
		.shadow(color: .black.opacity(0.22), radius: 16, y: 6)
		.contentShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
		.onGeometryChange(for: CGSize.self) { $0.size } action: { _capsuleSize = $0 }
		.simultaneousGesture(_dragGesture(
			offset: $_capsuleOffset, start: $_capsuleDragStart,
			size: _capsuleSize, container: container, minimized: false
		) { _job.capsuleOffset = $0 })
		.accessibilityHint(String.localized("Drag to move"))
	}

	private func _miniPill(container: CGSize) -> some View {
		Button {
			guard !_tapsIgnored else { return }
			_job.show()
		} label: {
			HStack(spacing: 8) {
				_ring(size: 26)
				if let progress = _progress {
					Text(verbatim: "\(Int((min(max(progress, 0), 1) * 100).rounded()))%")
						.font(.wasm(.subheadline).weight(.semibold))
						.monospacedDigit()
				}
				Image(systemName: "chevron.up")
					.font(.wasm(.caption2).weight(.bold))
					.opacity(0.55)
			}
			.padding(.horizontal, 13)
			.padding(.vertical, 9)
			.background { _backing(corner: 24) }
			.wasmGlassButton(corner: 24, flat: true)
			.shadow(color: .black.opacity(0.22), radius: 12, y: 5)
		}
		.buttonStyle(.wasmPress(scale: 0.97))
		.contentShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
		.onGeometryChange(for: CGSize.self) { $0.size } action: { _pillSize = $0 }
		.simultaneousGesture(_dragGesture(
			offset: $_pillOffset, start: $_pillDragStart,
			size: _pillSize, container: container, minimized: true
		) { _job.pillOffset = $0 })
		.accessibilityLabel(String.localized("Show backup progress"))
		.accessibilityHint(String.localized("Drag to move"))
	}

	@ViewBuilder
	private func _ring(size: CGFloat) -> some View {
		ZStack {
			if let progress = _progress {
				Circle()
					.stroke(Color.teal.opacity(0.25), lineWidth: 3)
				Circle()
					.trim(from: 0, to: min(max(progress, 0), 1))
					.stroke(Color.teal, style: StrokeStyle(lineWidth: 3, lineCap: .round))
					.rotationEffect(.degrees(-90))
					.animation(.easeInOut(duration: 0.3), value: progress)
				Image(systemName: "archivebox.fill")
					.font(.system(size: size * 0.38, weight: .semibold))
					.foregroundStyle(.teal)
			} else {
				ProgressView()
					.controlSize(size > 30 ? .regular : .small)
					.tint(.teal)
			}
		}
		.frame(width: size, height: size)
	}

	@ViewBuilder
	private var _bar: some View {
		if let progress = _progress {
			GeometryReader { geometry in
				ZStack(alignment: .leading) {
					Capsule()
						.fill(Color.primary.opacity(0.14))
					Capsule()
						.fill(Color.teal)
						.frame(width: max(geometry.size.width * min(max(progress, 0), 1), 6))
						.animation(.easeInOut(duration: 0.3), value: progress)
				}
			}
			.frame(height: 6)
		}
	}
}

// MARK: - View
struct BackupView: View {
	@ObservedObject private var _drive = GoogleDriveBackup.shared
	@ObservedObject private var _manager = BackupManager.shared
	@Environment(\.openURL) private var _openURL

	@ObservedObject private var _job = BackupJobCenter.shared
	@State private var _showRestorePassword = false
	@State private var _password = ""
	@State private var _restorePasswordWrong = false
	@State private var _pendingImportURL: URL?
	@State private var _pendingImportIsTemporary = false
	/// A Drive backup waiting on its password, asked for
	/// before the download starts. The prefix (header +
	/// first encrypted frame, when the peek fetched it)
	/// lets a wrong password be caught before gigabytes
	/// move; it holds no secret beyond the backup's own
	/// first chunk and is dropped with the prompt.
	@State private var _pendingDriveBackup: DriveBackupFile?
	@State private var _pendingDrivePrefix: Data?
	@State private var _archive: BackupArchive?
	@State private var _showExportPicker = false
	@State private var _exportToDrive = false
	@State private var _pendingExport: (components: BackupComponents, password: String)?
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
		.overlay(alignment: .center) { BackupJobCapsule() }
		.onAppear { _job.isBackupPageVisible = true }
		.onDisappear { _job.isBackupPageVisible = false }
		.task {
			_sizes = await BackupManager.shared.componentSizes()
			if _drive.isSignedIn { try? await _drive.refreshBackups() }
			_consumePending()
		}
		.onChange(of: _job.pendingImport?.id) { _ in _consumePending() }
		.onChange(of: _job.pendingArchive?.id) { _ in _consumePending() }
		.onChange(of: _job.pendingExportURL) { _ in _consumePending() }
		.onChange(of: _job.isRunning) { running in
			if !running {
				_consumePending()
				Task { _sizes = await BackupManager.shared.componentSizes() }
			}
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
			Button(String.localized("Cancel"), role: .cancel) { _cancelRestorePassword() }
			Button(String.localized("Continue")) { _continueRestorePassword() }
		} message: {
			Text(verbatim: .localized(_restorePasswordWrong
				? "Incorrect password. Try again."
				: "Enter the password this backup was encrypted with."))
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
					// Signing out mid-upload/download tore
					// the token and folder out from under
					// the running job.
					.disabled(_job.isRunning)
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
				guard _guardIdle() else { return }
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
				guard _guardIdle() else { return }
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
				guard _guardIdle() else { return }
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
				guard _guardIdle() else { return }
				DocumentPicker.open([.ryukBackup], folder: .backups) { urls in
					guard let url = urls.first else { return }
					_pendingImportURL = url
					// asCopy: this is our temp copy, not
					// his file — deleting it after open
					// stops multi-gigabyte imports piling
					// up in tmp.
					_pendingImportIsTemporary = true
					_password = ""
					_restorePasswordWrong = false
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

	// MARK: Actions

	/// One backup job at a time: starting another while one
	/// runs brings its capsule back instead of queueing.
	private func _guardIdle() -> Bool {
		guard !_job.isRunning else {
			Toast.error(String.localized("A backup job is already running."))
			_job.show()
			return false
		}
		return true
	}

	/// Results a background job left for this page: a
	/// downloaded backup to open, an opened backup to
	/// restore, or a created backup to save to Files.
	/// Consumed on arrival and again on return, so hiding
	/// the capsule and browsing elsewhere loses nothing.
	private func _consumePending() {
		// A result lands a beat before its job clears
		// isRunning; consuming then would try to start the
		// next job (opening the downloaded backup) while
		// the center still counts the old one as running.
		// Wait for idle — onChange(isRunning) retries.
		guard !_job.isRunning else { return }
		if let pending = _job.pendingImport {
			_job.pendingImport = nil
			_pendingImportURL = pending.url
			_pendingImportIsTemporary = pending.isTemporary
			_password = ""
			if pending.needsPassword {
				_showRestorePassword = true
			} else {
				_openBackup()
			}
		}
		if let archive = _job.pendingArchive {
			_job.pendingArchive = nil
			guard !archive.contents.isEmpty else {
				Toast.error(String.localized("This backup is empty."))
				return
			}
			_archive = archive
		}
		if let url = _job.pendingExportURL {
			_job.pendingExportURL = nil
			// asCopy export: once the picker finishes
			// (saved or cancelled), our temp backup goes
			// instead of leaking in tmp forever.
			DocumentPicker.export([url]) { _removeTemporaryBackup(url) }
		}
	}

	private var _hasSelection: Bool {
		!_selected.intersection(
			BackupManager.shared.availableComponents().components).isEmpty
	}

	private func _emptySelectionToast() {
		Toast.error(String.localized(
			"Turn on at least one item in What to Back Up first."))
	}

	private func _signIn() {
		guard _guardIdle() else { return }
		guard _drive.isConfigured else {
			_showGoogleSetup = true
			return
		}
		_job.run {
			do {
				try await _drive.signIn()
				Toast.success(String.localized("Signed in to Google Drive"))
			} catch {
				if !(error is CancellationError) {
					Toast.error(error.localizedDescription)
				}
			}
		}
	}

	private func _archiveCounts(_ archive: BackupArchive) -> [BackupComponents: Int] {
		BackupComponents.ordered.reduce(into: [:]) { result, component in
			result[component] = archive.manifest.count(of: component)
		}
	}

	/// Deletes a temporary backup file, plus its parent
	/// directory when that directory is one of our unique
	/// temp dirs. A picked import is a copy in the shared
	/// picker inbox, so only the file itself goes there.
	private func _removeTemporaryBackup(_ url: URL) {
		try? FileManager.default.removeItem(at: url)
		let parent = url.deletingLastPathComponent()
		if parent.lastPathComponent.hasPrefix("WasmDriveRestore_")
			|| parent.lastPathComponent.hasPrefix("RyukBackupOut_") {
			try? FileManager.default.removeItem(at: parent)
		}
	}

	private func _runExport() {
		guard let pending = _pendingExport else { return }
		_pendingExport = nil
		let toDrive = _exportToDrive
		_job.run {
			var created: URL?
			do {
				let url = try await BackupManager.shared.makeBackup(
					password: pending.password,
					components: pending.components
				)
				created = url
				if toDrive {
					_ = try await _drive.uploadBackup(fileURL: url)
					_removeTemporaryBackup(url)
					Toast.success(String.localized("Backed up to Google Drive"))
				} else {
					Toast.success(String.localized("Backup created"))
					// The save picker belongs to the Backups
					// page: if he hid the capsule and went
					// elsewhere, it waits there for him.
					_job.pendingExportURL = url
				}
			} catch {
				// A failed/cancelled upload must not leak
				// the finished backup in tmp.
				if let created { _removeTemporaryBackup(created) }
				if error is CancellationError {
					Toast.error(String.localized("Backup cancelled."))
				} else {
					Toast.error(error.localizedDescription)
				}
			}
		}
	}

	/// Restore asks for the password first, not after the
	/// download: a Range peek at the backup's first bytes
	/// says whether it is encrypted (and fetches the first
	/// frame, so a wrong password is caught before the
	/// download too). Plain backups skip the prompt and
	/// download straight away; a failed peek still prompts
	/// first — empty Continue restores a plain backup.
	private func _restoreFromDrive(_ backup: DriveBackupFile) {
		guard _guardIdle() else { return }
		_job.run {
			do {
				switch try await _drive.backupHeader(backup) {
				case .plain:
					try await _downloadAndOpen(backup, password: "")
				case .encrypted(let prefix):
					_pendingDriveBackup = backup
					_pendingDrivePrefix = prefix
					_password = ""
					_restorePasswordWrong = false
					_showRestorePassword = true
				case .unknown:
					_pendingDriveBackup = backup
					_pendingDrivePrefix = nil
					_password = ""
					_restorePasswordWrong = false
					_showRestorePassword = true
				}
			} catch {
				if !(error is CancellationError) {
					Toast.error(error.localizedDescription)
				}
			}
		}
	}

	/// Password entered for a Drive backup: verify it
	/// against the peeked first frame first (wrong = prompt
	/// again, nothing downloaded), then download and open
	/// in the same job — no second wait on this page.
	private func _downloadDriveBackup(_ backup: DriveBackupFile, password: String, prefix: Data?) {
		_job.run {
			do {
				if let prefix {
					let verified = await Task.detached(priority: .userInitiated) {
						BackupCrypto.verifyPassword(prefix: prefix, password: password)
					}.value
					if verified == false {
						_pendingDriveBackup = backup
						_pendingDrivePrefix = prefix
						_password = ""
						_restorePasswordWrong = true
						_showRestorePassword = true
						return
					}
				}
				try await _downloadAndOpen(backup, password: password)
			} catch {
				if error is CancellationError {
					Toast.error(String.localized("Restore cancelled."))
				} else {
					Toast.error(error.localizedDescription)
				}
			}
		}
	}

	/// Download + open as one job. A wrong password keeps
	/// the downloaded file and re-prompts (via pendingImport,
	/// consumed when this job ends or he returns here), so
	/// retrying never re-downloads gigabytes; every other
	/// failure removes the temp copy instead of leaking it.
	@MainActor
	private func _downloadAndOpen(_ backup: DriveBackupFile, password: String) async throws {
		let url = try await _drive.downloadBackup(backup)
		do {
			let archive = try await BackupManager.shared.open(url, password: password)
			_removeTemporaryBackup(url)
			_job.pendingArchive = archive
		} catch BackupCrypto.Failure.wrongPassword {
			_restorePasswordWrong = true
			_job.pendingImport = .init(
				url: url, isTemporary: true, needsPassword: true)
		} catch BackupCrypto.Failure.passwordRequired {
			_restorePasswordWrong = false
			_job.pendingImport = .init(
				url: url, isTemporary: true, needsPassword: true)
		} catch {
			_removeTemporaryBackup(url)
			throw error
		}
	}

	private func _continueRestorePassword() {
		if let backup = _pendingDriveBackup {
			let password = _password
			let prefix = _pendingDrivePrefix
			_pendingDriveBackup = nil
			_pendingDrivePrefix = nil
			_password = ""
			_restorePasswordWrong = false
			_downloadDriveBackup(backup, password: password, prefix: prefix)
		} else {
			_openBackup()
		}
	}

	private func _cancelRestorePassword() {
		_password = ""
		_restorePasswordWrong = false
		if _pendingDriveBackup != nil {
			// Nothing was downloaded yet; just drop it.
			_pendingDriveBackup = nil
			_pendingDrivePrefix = nil
		} else if _pendingImportIsTemporary, let url = _pendingImportURL {
			// A downloaded backup kept for a password retry:
			// cancelling deletes the temp copy.
			_removeTemporaryBackup(url)
			_pendingImportURL = nil
			_pendingImportIsTemporary = false
		}
	}

	private func _deleteFromDrive(_ backup: DriveBackupFile) {
		guard _guardIdle() else { return }
		_job.run {
			do {
				try await _drive.deleteBackup(backup)
				Toast.success(String.localized("Backup deleted from Google Drive"))
			} catch {
				Toast.error(error.localizedDescription)
			}
		}
	}

	private func _openBackup() {
		guard let url = _pendingImportURL else { return }
		let password = _password
		_password = ""
		let temporary = _pendingImportIsTemporary
		_job.run {
			do {
				let archive = try await BackupManager.shared.open(url, password: password)
				if temporary {
					_removeTemporaryBackup(url)
				}
				_job.pendingArchive = archive
			} catch BackupCrypto.Failure.wrongPassword {
				// Keep the file (downloaded or picked) and
				// prompt again instead of starting over.
				_restorePasswordWrong = true
				_job.pendingImport = .init(
					url: url, isTemporary: temporary, needsPassword: true)
			} catch BackupCrypto.Failure.passwordRequired {
				_restorePasswordWrong = false
				_job.pendingImport = .init(
					url: url, isTemporary: temporary, needsPassword: true)
			} catch {
				if temporary {
					_removeTemporaryBackup(url)
				}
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
		_job.run {
			do {
				let summary = try await BackupManager.shared.restore(
					pending.archive, components: pending.components)
				_presentRestoreComplete(summary)
			} catch is CancellationError {
				Toast.error(String.localized(
					"Restore cancelled. Items already restored stay restored."))
			} catch {
				Toast.error(error.localizedDescription)
			}
		}
	}

	private func _presentRestoreComplete(_ summary: BackupRestoreSummary) {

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
