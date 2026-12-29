//
//  FRButton.swift
//  Feather
//
//  Created by samara on 16.04.2025.
//

import SwiftUI

public struct NBButton: View {
	private var _title: String
	private var _icon: String
	private var _style: NBToolbarMenuStyle
	private var _horizontalPadding: CGFloat
	
	public init(
		_ title: String = "",
		systemImage: String = "",
		style: NBToolbarMenuStyle = .icon,
		horizontalPadding: CGFloat = 12
	) {
		self._title = title
		self._icon = systemImage
		self._style = style
		self._horizontalPadding = horizontalPadding
	}
	
	public var body: some View {
		switch _style {
		case .icon:
			Image(systemName: _icon)
				.font(.nbWasm(.caption)).bold()
				.foregroundStyle(Color.nbAction)
				.frame(width: 29, height: 29)
				.nbGlass(in: Circle())
			
		case .text:
			Text(_title)
				.font(.nbWasm(.footnote)).bold()
				.foregroundStyle(Color.nbAction)
				.padding(.horizontal, _horizontalPadding)
				.frame(height: 29)
				.nbGlass(in: Capsule())
		}
    }
}


/// Inverted white/black clear glass for the small
/// toolbar-style buttons — same ground + edge as the
/// app's glass buttons, replacing the old grey fill.
@MainActor
private extension View {
	@ViewBuilder
	func nbGlass<S: Shape>(in shape: S) -> some View {
		if #available(iOS 26.0, *) {
			self
				.background(Color.nbGlassSurface.opacity(0.55), in: shape)
				.glassEffect(.clear.interactive(), in: shape)
				.overlay(shape.strokeBorder(Color.nbAction.opacity(0.14), lineWidth: 0.7))
		} else {
			self
				.background {
					ZStack {
						shape.fill(.ultraThinMaterial)
						shape.fill(Color.nbGlassSurface.opacity(0.55))
					}
				}
				.overlay(shape.strokeBorder(Color.nbAction.opacity(0.14), lineWidth: 0.7))
		}
	}
}
