//
//  GlassTransparency.swift
//  RyukSign
//
//  One central Liquid Glass clarity preference, like the
//  iPhone's own glass transparency slider: 0 is frosted /
//  tinted, 1 is fully clear (nearly fully transparent clear
//  Liquid Glass, rim only). Stored once in AppStorage,
//  injected into the environment at the root
//  (`wasmRootEnvironment`), and read by the shared glass
//  helpers (`WasmGlassButton`, `ClearGlassCircle`) and by
//  the native tab bar setup. Dragging publishes a quantized
//  draft (see `quantized(_:)`) that the root environment and
//  the tab bar setup follow live, so the tab bar, glass
//  buttons and glass containers everywhere track the thumb
//  — not only the preview, and not only after commit —
//  with no per-screen wiring.
//

import SwiftUI
import UIKit

enum GlassTransparency {
	static let key = "wasm.glassClarity"

	/// The look the app shipped with before the slider
	/// existed: clear glass over a whisper of wash. Every
	/// scale below is normalised so the default clarity
	/// reproduces that look exactly.
	static let defaultClarity = 0.72

	static func clamp(_ value: Double) -> Double {
		min(max(value, 0), 1)
	}

	/// Live-drag granularity: 2% steps. The draft feeds the
	/// root environment, so every step re-renders the glass
	/// surfaces under it; posting the raw slider value did
	/// that per touch tick and hung. 50 steps across the
	/// whole travel still reads continuous (the preview and
	/// the % label keep the exact value), and the committed
	/// value is always stored exact, never quantized.
	static func quantized(_ value: Double) -> Double {
		(clamp(value) * 50).rounded() / 50
	}

	/// For UIKit surfaces (the native tab bar) that read the
	/// preference outside SwiftUI.
	static var stored: Double {
		guard let value = UserDefaults.standard.object(forKey: key) as? Double else {
			return defaultClarity
		}
		return clamp(value)
	}

	/// Multiplier for a tone's translucent wash: 1 at the
	/// default, 0 at fully clear, stronger towards frosted.
	static func washScale(_ clarity: Double) -> Double {
		let clarity = clamp(clarity)
		if clarity >= defaultClarity {
			return (1 - clarity) / (1 - defaultClarity)
		}
		return 1 + (defaultClarity - clarity) / defaultClarity * 1.6
	}

	/// Multiplier for the hairline rim. The rim never fully
	/// vanishes, so a fully clear button/bar still reads as
	/// a shape (the screenshot look), just barely.
	static func edgeScale(_ clarity: Double) -> Double {
		let clarity = clamp(clarity)
		if clarity >= defaultClarity {
			let t = (clarity - defaultClarity) / (1 - defaultClarity)
			return 1 - t * 0.7
		}
		return 1 + (defaultClarity - clarity) / defaultClarity * 0.5
	}

	/// Extra page-coloured frost under flat (non-blurring)
	/// glass surfaces, so the frosted end reads frosted
	/// without a backdrop-blur pass per scrolling row.
	static func frostOpacity(_ clarity: Double) -> Double {
		surfaceFrost(clarity)
	}

	/// Tab-bar-only frost. The general surface curve reaches
	/// 0.92 at Frosted, which turned the floating iOS 26 bar
	/// into an opaque white pill over coloured Home artwork
	/// (2026-12-31 screenshot) and flattened the real glass.
	/// Keep the same live direction, but cap the wash so the
	/// system glass, adaptive labels and content behind the
	/// bar remain visible at every slider position.
	static func tabBarFrost(_ clarity: Double) -> Double {
		// Stronger than the first capped curve: at 0.42
		// max (and ~0.06 at the default) the bar barely
		// moved against coloured Home artwork, so the
		// slider read as dead on the bar even when the
		// wash was seated correctly (2027-01-01
		// screenshot). 0.55 at Frosted is still plainly
		// translucent glass, never the old opaque pill.
		min(surfaceFrost(clarity) * 0.6, 0.55)
	}

	/// Continuous page-coloured frost laid under the real
	/// glass on every surface. This is what makes the
	/// slider real across its whole travel: iOS 26
	/// `.clear` Liquid Glass is constant, and the tone
	/// wash is only 5-8%, so above the old 0.34 switch
	/// nothing visibly moved. Strong range (2026-12-31,
	/// Chroma-style clear tab bar): frost runs from 0.92
	/// at Frosted (near-opaque) to exactly 0 at Clear
	/// (only the system's clear glass + rim remains),
	/// normalised through the shipped default look
	/// (~0.13 at 0.72) so the default does not move, with
	/// a steeper-than-linear run on both sides so every
	/// part of the travel visibly changes the glass. A
	/// plain fill, so it costs no blur pass.
	static func surfaceFrost(_ clarity: Double) -> Double {
		let clarity = clamp(clarity)
		let atDefault = 0.13
		if clarity >= defaultClarity {
			let t = (1 - clarity) / (1 - defaultClarity)
			return atDefault * pow(t, 0.8)
		}
		let t = (defaultClarity - clarity) / defaultClarity
		return atDefault + (0.92 - atDefault) * pow(t, 1.2)
	}

	/// Posted by the slider whenever the quantized draft
	/// crosses a step (and once exact on commit/reset),
	/// with the draft clarity as an NSNumber, so the root
	/// environment and the native tab bar restyle live
	/// under the thumb (Chroma-style control) without
	/// writing AppStorage per tick, which invalidated the
	/// whole tree and hung.
	static let draftNotification = Notification.Name("wasm.glassClarityDraft")

	/// Material for the pre-iOS 26 fallback, and for how
	/// much blur sits under the wash. Nil at (near) fully
	/// clear: no material at all, just the rim.
	static func material(_ clarity: Double) -> Material? {
		switch clamp(clarity) {
		case ..<0.34: return .regularMaterial
		case ..<0.67: return .thinMaterial
		case ..<0.97: return .ultraThinMaterial
		default: return nil
		}
	}

	/// UIKit twin of `material(_:)` for the native tab bar
	/// on iOS versions without Liquid Glass.
	static func blurStyle(_ clarity: Double) -> UIBlurEffect.Style? {
		switch clamp(clarity) {
		case ..<0.34: return .systemMaterial
		case ..<0.67: return .systemThinMaterial
		case ..<0.97: return .systemUltraThinMaterial
		default: return nil
		}
	}
}

private struct GlassClarityKey: EnvironmentKey {
	static let defaultValue = GlassTransparency.defaultClarity
}

extension EnvironmentValues {
	/// Current glass clarity, 0 (frosted) to 1 (fully clear).
	var glassClarity: Double {
		get { self[GlassClarityKey.self] }
		set { self[GlassClarityKey.self] = GlassTransparency.clamp(newValue) }
	}
}

/// Reads the stored clarity at the root and publishes it
/// through the environment. While the slider drags, the
/// quantized draft overrides the stored value here, so
/// every glass helper below this root (buttons, circles,
/// containers — in the Settings sheet and on the tabs
/// behind it alike) tracks the thumb live instead of
/// waiting for commit. The draft only ever changes in
/// `quantized(_:)` steps and only when the step actually
/// changes, so a full sweep re-renders at most 50 times,
/// never per touch tick.
struct GlassClarityEnvironment: ViewModifier {
	@AppStorage(GlassTransparency.key)
	private var _clarity = GlassTransparency.defaultClarity
	/// In-flight quantized draft; nil when not dragging.
	@State private var _draft: Double?

	private var _effective: Double {
		// Once the commit lands the stored value equals
		// (or passes) the last draft step and takes over
		// again, exact — a leftover draft can never pin
		// the environment to a quantized value.
		if let _draft, abs(_draft - _clarity) > 0.0001 {
			return _draft
		}
		return _clarity
	}

	func body(content: Content) -> some View {
		content
			.environment(\.glassClarity, _effective)
			// The glass sits exactly where the thumb is:
			// no implicit animation chasing the draft or
			// the commit across the whole subtree.
			.animation(nil, value: _effective)
			.onReceive(
				NotificationCenter.default.publisher(
					for: GlassTransparency.draftNotification)
			) { note in
				guard let value = (note.object as? NSNumber)?.doubleValue
				else { return }
				// The commit/reset post carries the exact
				// stored value: land on stored truth, never
				// re-pin the environment to its quantized
				// step (up to 1% off, stuck until next drag).
				if abs(value - _clarity) <= 0.0001 {
					_draft = nil
					return
				}
				let step = GlassTransparency.quantized(value)
				if step != _draft { _draft = step }
			}
			.onChange(of: _clarity) { _ in
				// Commit/reset landed: drop the draft so
				// the next drag starts from stored truth.
				_draft = nil
			}
	}
}

extension View {
	func glassClarityEnvironment() -> some View {
		modifier(GlassClarityEnvironment())
	}
}

/// The slider itself, shared by Appearance and Tab Bar
/// settings, with a live preview (mini tab bar + separate
/// circle + glass pill over colour, so the transparency
/// change is visible before leaving Settings).
///
/// Light by design: dragging moves a local `@State` draft,
/// which the preview reads directly (exact, tracks the
/// thumb instantly), and publishes the draft in quantized
/// steps for the root environment + native tab bar, so the
/// real glass everywhere tracks the thumb too. The stored
/// value is written once, when the finger lifts — writing
/// `@AppStorage` on every tick invalidated the whole view
/// tree and restyled the native bar per tick, which is
/// what made this slider feel heavy.
struct GlassTransparencySlider: View {
	@AppStorage(GlassTransparency.key)
	private var _stored = GlassTransparency.defaultClarity

	/// In-flight drag value; nil when not dragging.
	@State private var _draft: Double?
	/// Last quantized step published to the environment /
	/// tab bar, so a drag posts at most 50 times per sweep
	/// instead of once per touch tick.
	@State private var _lastPostedStep: Double?
	/// True while a finger is on the slider. The settled-
	/// draft auto-commit below must never fire mid-drag:
	/// pausing the thumb for a beat used to commit under
	/// the finger, writing AppStorage (whole-tree
	/// invalidation) and clearing the draft mid-gesture.
	@State private var _isEditing = false
	/// The user's actual Home background photo, when one
	/// is saved, so the preview glass sits over the real
	/// background it will live on — not only a stock
	/// gradient. Observed so changing/removing the
	/// background repaints the preview immediately.
	@AppStorage(WasmBackgroundStore.pathKey)
	private var _bgPath = ""
	@AppStorage(WasmBackgroundStore.revisionKey)
	private var _bgRevision = ""
	@State private var _bgImage: UIImage?

	private var _clarity: Double { _draft ?? _stored }

	private var _binding: Binding<Double> {
		Binding(
			get: { _clarity },
			set: {
				let value = GlassTransparency.clamp($0)
				// Soft detent tick crossing the shipped
				// default and at both ends, so the thumb
				// can find home / fully clear / fully
				// frosted without watching the %.
				if let previous = _draft,
				   (previous - GlassTransparency.defaultClarity)
					* (value - GlassTransparency.defaultClarity) < 0
					|| (value == 0 && previous > 0)
					|| (value == 1 && previous < 1) {
					UIImpactFeedbackGenerator(style: .light)
						.impactOccurred(intensity: 0.5)
				}
				_draft = value
				// Live environment + tab bar: a plain
				// notification, quantized to 2% steps. No
				// AppStorage write per tick, so the tree
				// re-renders per step, never per tick.
				let step = GlassTransparency.quantized(value)
				guard step != _lastPostedStep else { return }
				_lastPostedStep = step
				NotificationCenter.default.post(
					name: GlassTransparency.draftNotification,
					object: NSNumber(value: step)
				)
			}
		)
	}

	private func _commit() {
		guard let draft = _draft else { return }
		// Stored first, then clear the draft: clearing
		// first flashed the old stored clarity for a
		// frame in the preview and every glass surface.
		if abs(draft - _stored) > 0.0001 {
			_stored = draft
		}
		_draft = nil
		_lastPostedStep = nil
		// Exact landing for the tab bar: the last drag
		// post was a quantized step up to 1% off.
		NotificationCenter.default.post(
			name: GlassTransparency.draftNotification,
			object: NSNumber(value: draft)
		)
	}

	var body: some View {
		VStack(alignment: .leading, spacing: 12) {
			HStack(spacing: 8) {
				Label(String.localized("Glass Transparency"), systemImage: "circle.lefthalf.filled")
				NewTag(setting: "glass.transparency")
				Spacer()
				if abs(_clarity - GlassTransparency.defaultClarity) > 0.01 {
					Button {
						// One stored write, no animation: animating
						// the stored value would re-invalidate the
						// whole tree on every animation frame.
						_draft = nil
						_lastPostedStep = nil
						_stored = GlassTransparency.defaultClarity
						// Restyle the native bar now too: the
						// draft path is what it listens to
						// live, and reset bypassed it.
						NotificationCenter.default.post(
							name: GlassTransparency.draftNotification,
							object: NSNumber(value: GlassTransparency.defaultClarity))
					} label: {
						Image(systemName: "arrow.counterclockwise")
							.accessibilityLabel(String.localized("Reset"))
					}
					.buttonStyle(.plain)
					.foregroundStyle(.secondary)
				}
				Text(verbatim: "\(Int((_clarity * 100).rounded()))%")
					.foregroundStyle(.secondary)
					.monospacedDigit()
			}

			_preview(clarity: _clarity)

			HStack(spacing: 10) {
				Text(verbatim: .localized("Frosted"))
					.font(.wasm(.caption))
					.foregroundStyle(.secondary)
				Slider(value: _binding, in: 0...1, onEditingChanged: { editing in
					_isEditing = editing
					if !editing { _commit() }
				})
				.accessibilityLabel(String.localized("Glass Transparency"))
				.accessibilityValue("\(Int((_clarity * 100).rounded()))%")
				Text(verbatim: .localized("Clear"))
					.font(.wasm(.caption))
					.foregroundStyle(.secondary)
			}
		}
		.padding(.vertical, 4)
		.task(id: _bgPath + "|" + _bgRevision) {
			guard !_bgPath.isEmpty,
			      let image = WasmBackgroundStore.loadImage(path: _bgPath)
			else {
				_bgImage = nil
				return
			}
			// Preview-sized decode only; the saved file
			// can be 1600px and this row is ~84pt tall.
			_bgImage = await image.preparingThumbnail(
				of: CGSize(width: 720, height: 240)) ?? image
		}
		// Leaving the page mid-drag still lands the value
		// the preview was showing.
		.onDisappear { _commit() }
		// VoiceOver/keyboard adjustment sets the binding
		// without onEditingChanged ever ending, so the
		// value never committed. A settled draft (no
		// change for a beat, finger already up or no
		// finger at all) commits itself; a live drag
		// keeps moving the draft and restarts the wait.
		.task(id: _draft) {
			guard _draft != nil, !_isEditing else { return }
			try? await Task.sleep(nanoseconds: 600_000_000)
			guard !Task.isCancelled else { return }
			_commit()
		}
	}

	/// The preview reads the local draft value directly and
	/// paints its own frost tint from it: the shared glass
	/// helpers alone barely move across most of the range
	/// (a 5-8% wash, and `.clear` Liquid Glass is constant
	/// above 0.34), so the change read as dead. The tint
	/// below runs continuously from near-opaque page colour
	/// at Frosted to nothing at Clear, over the real glass
	/// helpers (kept, fed the same local value through the
	/// environment, scoped to this preview only). No
	/// animation on the value: the preview must sit exactly
	/// where the thumb is, every tick.
	private func _preview(clarity: Double) -> some View {
		return ZStack {
			if let _bgImage {
				// The real saved background, muted the
				// same way Home mutes it, so the glass
				// is judged over what it actually sits
				// on. Link-only backgrounds have no
				// saved file and keep the gradient.
				Color(red: 0.05, green: 0.08, blue: 0.16)
				Image(uiImage: _bgImage)
					.resizable()
					.scaledToFill()
					.saturation(0.55)
					.opacity(0.8)
					.frame(maxWidth: .infinity, maxHeight: .infinity)
					.clipped()
			} else {
				LinearGradient(
					colors: [.teal, .blue, .purple, .pink],
					startPoint: .topLeading,
					endPoint: .bottomTrailing
				)
			}
			HStack(spacing: 10) {
				HStack(spacing: 0) {
					ForEach(["house.fill", "square.stack.3d.up", "square.grid.2x2", "folder"], id: \.self) { icon in
						Image(systemName: icon)
							.font(.wasm(size: 17, weight: .semibold))
							.frame(maxWidth: .infinity)
					}
				}
				.padding(.horizontal, 8)
				.frame(height: 52)
				.foregroundStyle(.primary)
				.modifier(GlassPreviewBarGlass(clarity: clarity))

				Image(systemName: "magnifyingglass")
					.font(.wasm(size: 17, weight: .semibold))
					.frame(width: 52, height: 52)
					.modifier(ClearGlassCircle(interactive: false))

				Text(verbatim: .localized("GET"))
					.font(.wasm(.headline).bold())
					.lineLimit(1)
					.fixedSize(horizontal: true, vertical: false)
					.padding(.horizontal, 14)
					.frame(height: 38)
					.wasmGlassButton(corner: 19)
			}
			.padding(.horizontal, 12)
		}
		.frame(height: 84)
		.clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
		// Exact local value for the preview subtree: the
		// rest of the app follows the same drag through
		// the quantized draft environment, a step behind
		// at most, so preview and real glass agree.
		.environment(\.glassClarity, clarity)
		.animation(nil, value: clarity)
		.accessibilityHidden(true)
	}
}

/// The preview mini tab bar's glass, built exactly like
/// the real floating bar: the capped `tabBarFrost` wash
/// seated *behind* real Liquid Glass (regular tinted on
/// the frosted half, clear on the clear half), rim
/// strength following `edgeScale`. It used to be a flat
/// white wash + fixed stroke with no glass at all, so
/// the preview promised a different bar than the one
/// behind Settings — flatter at Clear, milkier at
/// Frosted. Pre-iOS 26 it carries the same material
/// steps as every other glass surface.
struct GlassPreviewBarGlass: ViewModifier {
	let clarity: Double

	private var _shape: RoundedRectangle {
		RoundedRectangle(cornerRadius: 26, style: .continuous)
	}

	func body(content: Content) -> some View {
		#if compiler(>=6.2)
		if #available(iOS 26.0, *) {
			let glass: Glass = clarity < 0.5
				? .regular.tint(Color(.systemBackground)
					.opacity((0.5 - clarity) * 0.9))
				: .clear
			content
				.background {
					_shape.fill(Color.white.opacity(
						GlassTransparency.tabBarFrost(clarity)))
				}
				.glassEffect(glass, in: .rect(cornerRadius: 26))
				.overlay(_shape.strokeBorder(
					Color.white.opacity(
						0.35 * GlassTransparency.edgeScale(clarity)),
					lineWidth: 1))
		} else { _material(content) }
		#else
		_material(content)
		#endif
	}

	private func _material(_ content: Content) -> some View {
		content
			.background {
				ZStack {
					if let material = GlassTransparency.material(clarity) {
						_shape.fill(material)
					}
					_shape.fill(Color.white.opacity(
						GlassTransparency.tabBarFrost(clarity)))
				}
			}
			.overlay(_shape.strokeBorder(
				Color.white.opacity(
					0.35 * GlassTransparency.edgeScale(clarity)),
				lineWidth: 1))
	}
}
