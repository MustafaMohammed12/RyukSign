//
//  TabBarCollapse.swift
//  RyukSign
//
//  Created by Ryuk
//

import SwiftUI

/// Where the tab bar is while it's collapsed, nil when it's open
final class TabBarCollapse: ObservableObject {
	static let shared = TabBarCollapse()

	@Published private(set) var frame: CGRect?

	private weak var _bar: UITabBar?
	private var _views: [UIView] = []
	private var _observations: [NSKeyValueObservation] = []

	/// There's no API for this. The bar swaps a wide and a small view, if that ever changes it counts as open
	func watch(_ bar: UITabBar) {
		if bar !== _bar || _views != bar.subviews {
			_bar = bar
			_views = bar.subviews
			_observations = _views.map { view in
				view.observe(\.isHidden, options: .new) { [weak self] view, change in
					// Both are up while they trade places
					if change.newValue == false { self?._showed(view) } else { DispatchQueue.main.async { self?.watch(bar) } }
				}
			}
		}
		let visible = _views.filter { !$0.isHidden }
		if let current = visible.first(where: { !_isSmall($0) }) ?? visible.first { _showed(current) }
	}

	private func _isSmall(_ view: UIView) -> Bool {
		view.bounds.width < (_bar?.bounds.width ?? 0) / 3
	}

	private func _showed(_ view: UIView) {
		guard let bar = _bar, bar.bounds.width > 0 else { return }
		let new = _isSmall(view) ? view.convert(view.bounds, to: nil) : nil
		if new != frame { DispatchQueue.main.async { self.frame = new } }
	}
}

struct TabBarFinder: UIViewRepresentable {
	func makeUIView(context: Context) -> FinderView { FinderView { TabBarCollapse.shared.watch($0.tabBar) } }
	// Re-find on every SwiftUI update: the tab controller can
	// be rebuilt under the same window (tab set / separate
	// role changes), and a finder that only ran on
	// didMoveToWindow kept pointing at the dead controller —
	// the long-press and retap gestures then silently died
	// until relaunch. Install/watch are identity-guarded, so
	// re-finding the same controller costs a responder walk.
	func updateUIView(_ view: FinderView, context: Context) { view.refresh() }

	final class FinderView: UIView {
		private let _found: (UITabBarController) -> Void

		init(found: @escaping (UITabBarController) -> Void) {
			_found = found
			super.init(frame: .zero)
		}

		required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

		override func didMoveToWindow() {
			super.didMoveToWindow()
			isUserInteractionEnabled = false
			refresh()
		}

		override func didMoveToSuperview() {
			super.didMoveToSuperview()
			// Reparented into a rebuilt tab hierarchy without
			// leaving the window: didMoveToWindow never fires.
			if window != nil { refresh() }
		}

		private var _refreshQueued = false

		func refresh() {
			// Coalesce: updateUIView can fire per scroll frame.
			guard !_refreshQueued else { return }
			_refreshQueued = true
			DispatchQueue.main.async { [weak self] in
				self?._refreshQueued = false
				self?._find()
			}
		}

		private func _find() {
			var responder: UIResponder? = self
			while let current = responder {
				if let controller = current as? UITabBarController ?? (current as? UIViewController)?.tabBarController {
					return _found(controller)
				}
				responder = current.next
			}
		}
	}
}
