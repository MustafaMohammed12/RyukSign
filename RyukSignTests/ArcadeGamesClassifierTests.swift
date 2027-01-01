//
//  ArcadeGamesClassifierTests.swift
//  RyukSignTests
//
//  Arcade Games is strictly games: no emulators, apps,
//  tools or stores, however a source files or names them,
//  and never from a stale cache. These examples pin every
//  inclusion rule and hard veto in BuiltInSources.
//

import XCTest
import AltSourceKit
@testable import RyukSign

final class ArcadeGamesClassifierTests: XCTestCase {
	private func app(
		_ name: String,
		id: String? = nil,
		subtitle: String? = nil,
		description: String? = nil,
		category: String? = nil,
		size: Int64? = nil
	) -> ASRepository.App {
		ASRepository.App(
			id: id ?? "com.example.\(name.lowercased().filter { $0.isLetter })",
			name: name,
			subtitle: subtitle,
			developer: "Example",
			version: "1.0",
			downloadURL: URL(string: "https://example.com/app.ipa"),
			localizedDescription: description,
			iconURL: URL(string: "https://example.com/icon.png"),
			size: size,
			category: category
		)
	}

	/// App with a versions array, for current-version
	/// size tests (Version has no memberwise init).
	private func versionedApp(
		_ name: String, appSize: Int64?, versionSize: Int?
	) throws -> ASRepository.App {
		var dict: [String: Any] = [
			"name": name,
			"bundleIdentifier": "com.example.versioned",
			"developerName": "Example",
			"iconURL": "https://example.com/icon.png",
			"category": "Games",
			"version": "1.0",
			"downloadURL": "https://example.com/app.ipa",
		]
		if let appSize { dict["size"] = appSize }
		var version: [String: Any] = [
			"version": "1.0",
			"downloadURL": "https://example.com/app.ipa",
		]
		if let versionSize { version["size"] = versionSize }
		dict["versions"] = [version]
		let data = try JSONSerialization.data(withJSONObject: dict)
		return try JSONDecoder().decode(ASRepository.App.self, from: data)
	}

	private func isGame(
		_ app: ASRepository.App, fromGamesSource: Bool = false
	) -> Bool {
		BuiltInSources.isRealGame(app, fromGamesSource: fromGamesSource)
	}

	// MARK: Included — explicit evidence only

	func testExplicitGamesAndGenresIncluded() {
		XCTAssertTrue(isGame(app("Star Racer", category: "Games")))
		XCTAssertTrue(isGame(app("Star Racer", category: "Video Games")))
		XCTAssertTrue(isGame(app("Star Racer", category: "Games - Action")))
		XCTAssertTrue(isGame(app("Star Racer", category: "Modded Games")))
		XCTAssertTrue(isGame(app("Block Quest", category: "Puzzle")))
		XCTAssertTrue(isGame(app("Block Quest", category: "Role Playing")))
		XCTAssertTrue(isGame(app("Block Quest", category: "Arcade")))
		// A real game whose name merely starts with an
		// emulator's name is not the emulator.
		XCTAssertTrue(isGame(app("Delta Force", category: "Games")))
	}

	func testAmbiguousGenreNeedsExplicitGameHeadline() {
		XCTAssertTrue(isGame(app(
			"Turbo League", subtitle: "A multiplayer soccer game",
			category: "Sports")))
		XCTAssertTrue(isGame(app(
			"Word Wizard Game", category: "Word")))
		// Weak tagline signals are not game evidence.
		XCTAssertFalse(isGame(app(
			"Fit Level Up", subtitle: "Battle your friends, level up daily",
			category: "Sports")))
		XCTAssertFalse(isGame(app(
			"Music Battle", subtitle: "Multiplayer quest levels",
			category: "Music")))
		XCTAssertFalse(isGame(app(
			"Family Photos", subtitle: "Puzzle together",
			category: "Family")))
		XCTAssertFalse(isGame(app("Turbo League", category: "Sports")))
	}

	func testUncategorizedNeedsGamesSourceAndExplicitHeadline() {
		XCTAssertTrue(isGame(
			app("Nebula Game"), fromGamesSource: true))
		XCTAssertFalse(isGame(app("Nebula Game")))
		XCTAssertFalse(isGame(
			app("Nebula Battle Quest"), fromGamesSource: true))
		XCTAssertFalse(isGame(
			app("Nebula", subtitle: "Epic multiplayer battles"),
			fromGamesSource: true))
	}

	// MARK: Hard veto — emulators/tools/stores, any filing

	func testEmulatorAndToolVariantsVetoed() {
		for name in [
			"Delta", "Delta Emulator", "PPSSPP Gold", "DolphinOS",
			"UTM SE", "RetroArch", "ManicEmu", "Provenance",
			"Feather", "Feather Pro", "FeatherSign", "ESign++",
			"Scarlet+", "AltStore PAL", "SideStore", "TrollStore",
			"LiveContainer2", "GBox", "Signulous", "Filza",
			"TryBox", "WasmSign",
		] {
			XCTAssertFalse(
				isGame(app(name, category: "Games")),
				"\(name) must never enter Arcade Games")
			XCTAssertFalse(
				isGame(app(name), fromGamesSource: true),
				"\(name) must never enter Arcade Games")
		}
		// Bundle-ID component gives it away under a clean name.
		XCTAssertFalse(isGame(app(
			"Play Everything", id: "com.example.delta",
			category: "Games")))
		XCTAssertFalse(isGame(app(
			"Play Everything", id: "io.altstore.app",
			category: "Arcade")))
	}

	func testEveryKnownEmulatorToolAndAppVetoed() {
		for name in [
			"Citra", "Lime3DS", "Azahar", "Sudachi", "Eden",
			"Suyu", "Skyline", "Egg NS", "NetherSX2",
			"DamonPS2", "ePSXe", "FPse", "DraStic",
			"melonDS", "DeSmuME", "mGBA", "My Boy!",
			"Pizza Boy", "Lemuroid", "Snes9x", "bsnes",
			"SameBoy", "Gambatte", "VisualBoyAdvance",
			"GBA4iOS", "NDS4iOS", "iNDS", "iGBA",
			"Happy Chick", "Vita3K", "Xemu", "MAME",
			"New Delta", "Best PPSSPP", "UTM Virtual Machines",
			"Dopamine", "palera1n", "unc0ver", "checkra1n",
			"iSH", "aShell", "Parallels", "QEMU",
			"FlekStore", "AppCake", "vShare",
			"YouTube Premium", "Spotify++", "Instagram Pro",
			"TikTok Unlocked", "WhatsApp Plus", "CapCut Pro",
		] {
			XCTAssertFalse(
				isGame(app(name, category: "Games")),
				"\(name) must never enter Arcade Games")
		}
		// Developer identity and release notes reveal it too.
		var byDeveloper = app("Play Everything", category: "Games")
		byDeveloper.developer = "Dolphin Emulator Project"
		XCTAssertFalse(isGame(byDeveloper))
		XCTAssertFalse(isGame(app(
			"Play Everything",
			description: "Fast emulation with save states.",
			category: "Games")))
		XCTAssertFalse(isGame(app(
			"Game Booster", category: "Games")))
		XCTAssertFalse(isGame(app(
			"Retro Frontend", category: "Arcade")))
		XCTAssertFalse(isGame(app(
			"Movie Game", subtitle: "Watch movies and TV",
			category: "Games")))
	}

	func testCrossSourceVetoByBundleOrNameAlone() {
		// Same bundle under a different clean name, and
		// same exact name under a different bundle: both
		// revealing copies veto the clean copy.
		let byBundle = BuiltInSources.gamesCatalog(from: [
			ASRepository(id: "a", name: "A", apps: [app(
				"Star Racer", id: "com.example.same",
				category: "Games")]),
			ASRepository(id: "b", name: "B", apps: [app(
				"Retro Player", id: "com.example.same",
				description: "An emulator for classic consoles.",
				category: "Entertainment")]),
		])
		XCTAssertTrue(byBundle.apps.isEmpty)
		let byName = BuiltInSources.gamesCatalog(from: [
			ASRepository(id: "a", name: "A", apps: [app(
				"Retro Player", id: "com.example.clean",
				category: "Games")]),
			ASRepository(id: "b", name: "B", apps: [app(
				"Retro Player", id: "com.example.other",
				description: "An emulator for classic consoles.",
				category: "Entertainment")]),
		])
		XCTAssertTrue(byName.apps.isEmpty)
		// A real game merely starting with an emulator's
		// name still survives.
		XCTAssertTrue(isGame(app("Delta Force", category: "Games")))
	}

	func testToolWordsAndPhrasesVetoed() {
		XCTAssertFalse(isGame(app(
			"Retro Player", subtitle: "NES emulator",
			category: "Games")))
		XCTAssertFalse(isGame(app(
			"Retro Player",
			description: "An emulator for classic consoles.",
			category: "Games")))
		XCTAssertFalse(isGame(app(
			"App Hub",
			description: "Sign apps and install IPA files.",
			category: "Games")))
		XCTAssertFalse(isGame(app(
			"Gamepad Mapper", category: "Games")))
		XCTAssertFalse(isGame(app(
			"Wallpaper Quest Game", category: "Games")))
	}

	func testMixedAndNonGameFilingVetoed() {
		for category in [
			"Games & Apps", "Games/Utilities", "Games & Entertainment",
			"Entertainment", "Utilities", "Photo & Video",
			"Productivity", "Social Networking", "Tweaks",
			"Emulators", "Apps", "Tools", "Other", "Modded",
			"Video", "Switch Ports",
		] {
			XCTAssertFalse(
				isGame(app("Star Racer Game", category: category)),
				"category \(category) must veto")
		}
	}

	func testCrossSourceIdentityVeto() {
		// Clean Games filing in one source, but another
		// copy of the same bundle+name says what it is.
		let clean = app(
			"Retro Player", id: "com.example.retro", category: "Games")
		let revealing = app(
			"Retro Player", id: "com.example.retro",
			description: "An emulator for classic consoles.",
			category: "Entertainment")
		let catalog = BuiltInSources.gamesCatalog(from: [
			ASRepository(id: "a", name: "A", apps: [clean]),
			ASRepository(id: "b", name: "B", apps: [revealing]),
		])
		XCTAssertTrue(catalog.apps.isEmpty)
	}

	// MARK: Every emulator variant vetoed (v6.29)

	func testEveryEmulatorVariantVetoed() {
		for name in [
			// The named blockers and their dressing.
			"PojavLauncher", "PojavLaunch", "Pojav Launcher",
			"PPSSPP PSP", "PPSSPP Nightly", "PPSSPPEMU",
			"DolphiniOS", "Dolphin GameCube", "Folium 3DS",
			"Manic EMU", "Delta GBA", "Delta DS", "Delta JIT",
			"Delta Lite", "RetroArch Metal", "RetroArchMetal",
			"UTM HV", "UTMApp", "Provenance TV", "Ignited GBA",
			"AetherSX2 PS2", "PlayCover Nightly",
			"Ryujinx Canary", "Yuzu EA",
			// Generic emulator wording / compounds.
			"GBA Emulator", "PSP Emulator", "Retro EMU",
			"GBAEmulator", "DeltaEmulator", "iEmulator",
			"Gamma PS1", "Eden Switch", "Skyline Switch",
			// Remaining well-known emulators/frontends.
			"OpenEmu", "BizHawk", "DuckStation", "DOSBox",
			"ScummVM", "EmulationStation", "EmuDeck",
			"Mupen64Plus", "Winlator", "John GBA", "Libretro",
			"Citron", "Torzu", "Mobox", "ExaGear",
			"GameNative", "Mednafen", "Flycast", "Redream",
			"Mesen", "FCEUX", "Project64", "Yabause", "iDOS",
		] {
			XCTAssertFalse(
				isGame(app(name, category: "Games")),
				"\(name) must never enter Arcade Games")
			XCTAssertFalse(
				isGame(app(name), fromGamesSource: true),
				"\(name) must never enter Arcade Games")
		}
		// Bundle-ID spellings give it away under a clean name.
		for id in [
			"com.ppsspp.ppssppemu", "org.libretro.retroarch",
			"com.utmapp.utm", "net.kdt.pojavlaunch",
			"com.example.deltagba", "org.dolphin-emu.dolphin",
			"com.rileytestut.delta",
		] {
			XCTAssertFalse(
				isGame(app("Play Everything", id: id, category: "Games")),
				"bundle \(id) must never enter Arcade Games")
		}
		// Generic wording in subtitle/description/category.
		XCTAssertFalse(isGame(app(
			"PSP Player", subtitle: "Play PSP games on iOS",
			category: "Games")))
		XCTAssertFalse(isGame(app(
			"Amethyst", subtitle: "Minecraft launcher",
			category: "Games")))
		XCTAssertFalse(isGame(app(
			"Retro Player",
			description: "Load your ROMs and play classic games.",
			category: "Games")))
		XCTAssertFalse(isGame(app(
			"Retro Player",
			description: "Import ISO files from Files.",
			category: "Games")))
		for category in ["Emulator Games", "Games - Emulators", "Emulation"] {
			XCTAssertFalse(
				isGame(app("Star Racer Game", category: category)),
				"category \(category) must veto")
		}
		// Generic emulator words alone do not kill real
		// games that merely share the word.
		for name in [
			"Delta Force", "Dolphin Tale", "Ignited Racing",
			"Manic Miner", "Gamma Ray", "Skyline Racer",
			"Eden Falls", "Emu Run",
		] {
			XCTAssertTrue(
				isGame(app(name, category: "Games")),
				"\(name) is a real game and must stay")
		}
	}

	func testCrossSourceEmulatorVariantVeto() {
		// Clean copy under one dressing, revealing copy
		// under emulator dressing, different bundles: the
		// identity name still links them.
		let catalog = BuiltInSources.gamesCatalog(from: [
			ASRepository(id: "a", name: "A", apps: [app(
				"Retro Player", id: "com.example.clean",
				category: "Games")]),
			ASRepository(id: "b", name: "B", apps: [app(
				"Retro Player Emulator", id: "com.example.other",
				category: "Entertainment")]),
		])
		XCTAssertTrue(catalog.apps.isEmpty)
		// An unrelated real game in the same rebuild stays.
		let mixed = BuiltInSources.gamesCatalog(from: [
			ASRepository(id: "a", name: "A", apps: [
				app("Retro Player", id: "com.example.clean",
				    category: "Games"),
				app("Star Racer", id: "com.example.racer",
				    category: "Games"),
			]),
			ASRepository(id: "b", name: "B", apps: [
				app("Retro Player Emulator", id: "com.example.other",
				    category: "Entertainment"),
				app("PojavLauncher", id: "net.kdt.pojavlaunch",
				    category: "Games"),
			]),
		])
		XCTAssertEqual(mixed.apps.map(\.currentName), ["Star Racer"])
	}

	// MARK: Broken tiny-size entries excluded

	func testTinyKnownSizeExcludedUnknownStays() throws {
		let floor = BuiltInSources.gamesMinimumDownloadSize
		// Bytes / few-KB rows are broken placeholders.
		for size: Int64 in [1, 512, 4_096, 50_000, floor - 1] {
			XCTAssertFalse(
				isGame(app("Star Racer", category: "Games", size: size)),
				"size \(size) must be excluded as broken")
		}
		// At/above the floor, unknown, and 0/negative
		// placeholder values (sources emit those for
		// "not given") all stay.
		for size: Int64? in [floor, 5_000_000, nil, 0, -1] {
			XCTAssertTrue(
				isGame(app("Star Racer", category: "Games", size: size)),
				"size \(String(describing: size)) must stay")
		}
		// Current-version size counts too, whichever
		// field claims the broken tiny size.
		XCTAssertFalse(isGame(try versionedApp(
			"Star Racer", appSize: nil, versionSize: 512)))
		XCTAssertFalse(isGame(try versionedApp(
			"Star Racer", appSize: 5_000_000, versionSize: 512)))
		XCTAssertFalse(isGame(try versionedApp(
			"Star Racer", appSize: 512, versionSize: 5_000_000)))
		XCTAssertTrue(isGame(try versionedApp(
			"Star Racer", appSize: nil, versionSize: 5_000_000)))
		XCTAssertTrue(isGame(try versionedApp(
			"Star Racer", appSize: nil, versionSize: nil)))
		XCTAssertTrue(isGame(try versionedApp(
			"Star Racer", appSize: nil, versionSize: 0)))
	}

	func testTinyCopyDoesNotVetoSaneCopy() {
		// Tiny size is per-entry brokenness, not identity:
		// the same game's sane copy from another source
		// still enters, the broken copy does not.
		let catalog = BuiltInSources.gamesCatalog(from: [
			ASRepository(id: "a", name: "A", apps: [app(
				"Star Racer", id: "com.example.racer",
				category: "Games", size: 512)]),
			ASRepository(id: "b", name: "B", apps: [app(
				"Star Racer", id: "com.example.racer",
				category: "Games", size: 5_000_000)]),
		])
		XCTAssertEqual(catalog.apps.map(\.currentName), ["Star Racer"])
		XCTAssertEqual(catalog.apps.first?.size, 5_000_000)
		// Only the broken copy anywhere: nothing enters.
		let brokenOnly = BuiltInSources.gamesCatalog(from: [
			ASRepository(id: "a", name: "A", apps: [app(
				"Star Racer", id: "com.example.racer",
				category: "Games", size: 512)]),
		])
		XCTAssertTrue(brokenOnly.apps.isEmpty)
	}

	// MARK: Cached catalog

	func testStaleCacheWithoutEvidenceRefused() {
		// Older cache shape: non-games forced under "games",
		// no classifier version or original evidence.
		let stale = """
		{"name":"Arcade Games","identifier":"wasm.builtin.arcade-games",
		 "apps":[{"name":"Delta","bundleIdentifier":"com.example.delta",
		          "iconURL":"https://example.com/i.png","category":"games",
		          "downloadURL":"https://example.com/a.ipa","version":"1.0"}]}
		"""
		XCTAssertNil(
			BuiltInSources.sanitizedCachedGamesCatalog(Data(stale.utf8)))
	}

	func testCurrentCacheRefilteredWithOriginalEvidence() throws {
		let version = BuiltInSources.gamesClassifierVersion
		let cached = """
		{"name":"Arcade Games","identifier":"wasm.builtin.arcade-games",
		 "wasmArcadeClassifierVersion":\(version),
		 "apps":[
		  {"name":"Star Racer","bundleIdentifier":"com.example.racer",
		   "iconURL":"https://example.com/i.png","category":"games",
		   "downloadURL":"https://example.com/a.ipa","version":"1.0",
		   "wasmOriginalCategory":"Racing","wasmFromGamesSource":false},
		  {"name":"Delta Emulator","bundleIdentifier":"com.example.delta",
		   "iconURL":"https://example.com/i.png","category":"games",
		   "downloadURL":"https://example.com/b.ipa","version":"1.0",
		   "wasmOriginalCategory":"Games","wasmFromGamesSource":true},
		  {"name":"Fit Level Up","bundleIdentifier":"com.example.fit",
		   "iconURL":"https://example.com/i.png","category":"games",
		   "downloadURL":"https://example.com/c.ipa","version":"1.0",
		   "wasmOriginalCategory":"Sports","wasmFromGamesSource":true},
		  {"name":"PojavLauncher","bundleIdentifier":"net.kdt.pojavlaunch",
		   "iconURL":"https://example.com/i.png","category":"games",
		   "downloadURL":"https://example.com/d.ipa","version":"1.0",
		   "wasmOriginalCategory":"Games","wasmFromGamesSource":true},
		  {"name":"Broken Bytes","bundleIdentifier":"com.example.broken",
		   "iconURL":"https://example.com/i.png","category":"games",
		   "downloadURL":"https://example.com/e.ipa","version":"1.0",
		   "size":512,
		   "wasmOriginalCategory":"Games","wasmFromGamesSource":true},
		  {"name":"Broken Version","bundleIdentifier":"com.example.brokenv",
		   "iconURL":"https://example.com/i.png","category":"games",
		   "downloadURL":"https://example.com/f.ipa","version":"1.0",
		   "versions":[{"version":"1.0","size":512,
		     "downloadURL":"https://example.com/f.ipa"}],
		   "wasmOriginalCategory":"Games","wasmFromGamesSource":true},
		  {"name":"Unknown Size","bundleIdentifier":"com.example.unknown",
		   "iconURL":"https://example.com/i.png","category":"games",
		   "downloadURL":"https://example.com/g.ipa","version":"1.0",
		   "wasmOriginalCategory":"Games","wasmFromGamesSource":false}
		 ]}
		"""
		let catalog = try XCTUnwrap(
			BuiltInSources.sanitizedCachedGamesCatalog(Data(cached.utf8)))
		// Emulators and broken tiny-size rows never paint
		// from cache; unknown size stays.
		XCTAssertEqual(
			catalog.apps.map(\.currentName),
			["Star Racer", "Unknown Size"])
		// A cache written by the previous classifier is
		// refused outright, however clean it looks.
		let staleVersion = cached.replacingOccurrences(
			of: "\"wasmArcadeClassifierVersion\":\(version)",
			with: "\"wasmArcadeClassifierVersion\":\(version - 1)")
		XCTAssertNil(
			BuiltInSources.sanitizedCachedGamesCatalog(
				Data(staleVersion.utf8)))
	}
}
