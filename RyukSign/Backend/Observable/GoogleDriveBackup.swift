//
//  GoogleDriveBackup.swift
//  RyukSign
//
//  Real Google Drive backup & restore, Watusi-style: sign in with
//  Google, back up to Drive, restore from Drive. No server side —
//  the app talks straight to Google with OAuth 2.0 + PKCE in
//  ASWebAuthenticationSession (the password goes to Google, never
//  to WasmSign), tokens live in the Keychain, and backups land in
//  a visible "WasmSign Backups" folder in the user's own Drive.
//
//  Scope is drive.file: WasmSign can only see files it created
//  itself, never the rest of the user's Drive.
//
//  The OAuth client ID is the user's own iOS client (Google Cloud
//  console, bundle ID io.wasmsign.ios, Drive API enabled). A
//  sideloaded fork cannot ship one shared client ID, so the ID is
//  pasted once in Backup & Restore and kept in settings; it is not
//  a secret. The redirect scheme is the reversed client ID, which
//  ASWebAuthenticationSession intercepts directly.
//

import AuthenticationServices
import CryptoKit
import Foundation
import Network
import Security

struct DriveBackupFile: Identifiable, Hashable {
	let id: String
	let name: String
	let size: Int64
	let createdTime: Date?
}

@MainActor
final class GoogleDriveBackup: ObservableObject {
	static let shared = GoogleDriveBackup()

	@Published private(set) var isSignedIn = false
	@Published private(set) var accountEmail: String?
	@Published private(set) var accountName: String?
	@Published private(set) var backups: [DriveBackupFile] = []
	@Published private(set) var phaseText: String?
	@Published private(set) var progress: Double?
	@Published var allowsCellular: Bool {
		didSet { UserDefaults.standard.set(allowsCellular, forKey: Self._cellularKey) }
	}

	private static let _clientIDKey = "WasmSign.googleDrive.clientID"
	private static let _emailKey = "WasmSign.googleDrive.email"
	private static let _nameKey = "WasmSign.googleDrive.name"
	private static let _cellularKey = "WasmSign.googleDrive.allowsCellular"
	private static let _lastBackupKey = "WasmSign.googleDrive.lastBackup"
	private static let _folderName = "WasmSign Backups"
	private static let _scope = "openid email https://www.googleapis.com/auth/drive.file"

	private var _accessToken: String?
	private var _accessTokenExpiry = Date.distantPast
	private var _authSession: ASWebAuthenticationSession?
	private var _folderID: String?

	private init() {
		allowsCellular = UserDefaults.standard.object(forKey: Self._cellularKey) as? Bool ?? true
		accountEmail = UserDefaults.standard.string(forKey: Self._emailKey)
		accountName = UserDefaults.standard.string(forKey: Self._nameKey)
		isSignedIn = Self._keychainGet("refreshToken") != nil
	}

	// MARK: - Client ID

	// One iOS OAuth client per bundle ID; selected automatically so
	// both identities (old and new) can sign in.
	private static let _clientIDsByBundle: [String: String] = [
		"io.wasmsign.ios": "378286610923-l7gqts6i0692e403lb8uh5ffdhnk7qcj.apps.googleusercontent.com",
		"ryuk2.anoxclan.com": "378286610923-dde4ju22vohisiu6ig3j6um5u2p11f26.apps.googleusercontent.com", // filled with the old-bundle iOS client
	]

	var clientID: String {
		get {
			if let stored = UserDefaults.standard.string(forKey: Self._clientIDKey), !stored.isEmpty { return stored }
			return Self._clientIDsByBundle[Bundle.main.bundleIdentifier ?? ""] ?? ""
		}
		set {
			let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
			UserDefaults.standard.set(trimmed.isEmpty ? nil : trimmed, forKey: Self._clientIDKey)
			objectWillChange.send()
		}
	}

	var isConfigured: Bool { Self.isValidClientID(clientID) }

	static func isValidClientID(_ value: String) -> Bool {
		let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
		return trimmed.hasSuffix(".apps.googleusercontent.com")
			&& !trimmed.contains(" ")
			&& trimmed.count > ".apps.googleusercontent.com".count + 8
	}

	/// 123-abc.apps.googleusercontent.com -> com.googleusercontent.apps.123-abc
	static func reversedClientID(_ clientID: String) -> String {
		let prefix = clientID.replacingOccurrences(
			of: ".apps.googleusercontent.com", with: "")
		return "com.googleusercontent.apps.\(prefix)"
	}

	private var _redirectURI: String {
		"\(Self.reversedClientID(clientID)):/oauth2redirect"
	}

	var lastBackupDate: Date? {
		UserDefaults.standard.object(forKey: Self._lastBackupKey) as? Date
	}

	// MARK: - Errors

	enum Failure: LocalizedError {
		case notConfigured
		case notSignedIn
		case cancelled
		case cellularBlocked
		case google(String)
		case badResponse

		var errorDescription: String? {
			switch self {
			case .notConfigured:
				String.localized("Add your Google OAuth client ID first, then sign in.")
			case .notSignedIn:
				String.localized("Sign in with Google first.")
			case .cancelled:
				String.localized("Google sign-in was cancelled.")
			case .cellularBlocked:
				String.localized("Cellular data is off for Google Drive backups. Connect to Wi-Fi or allow cellular data below.")
			case .google(let message):
				message
			case .badResponse:
				String.localized("Google Drive returned an unexpected response. Try again.")
			}
		}
	}

	// MARK: - Sign in / out

	func signIn() async throws {
		guard isConfigured else { throw Failure.notConfigured }
		phaseText = String.localized("Signing in with Google…")
		defer { phaseText = nil }

		let verifier = Self._makeVerifier()
		let state = UUID().uuidString
		var components = URLComponents(string: "https://accounts.google.com/o/oauth2/v2/auth")!
		components.queryItems = [
			URLQueryItem(name: "client_id", value: clientID),
			URLQueryItem(name: "redirect_uri", value: _redirectURI),
			URLQueryItem(name: "response_type", value: "code"),
			URLQueryItem(name: "scope", value: Self._scope),
			URLQueryItem(name: "code_challenge", value: Self._challenge(for: verifier)),
			URLQueryItem(name: "code_challenge_method", value: "S256"),
			URLQueryItem(name: "state", value: state),
			URLQueryItem(name: "access_type", value: "offline"),
			// consent guarantees a refresh token, so backup keeps
			// working without signing in every time.
			URLQueryItem(name: "prompt", value: "consent"),
		]
		guard let authURL = components.url else { throw Failure.badResponse }

		let callback = try await _authenticate(url: authURL)
		let query = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems ?? []
		if let error = query.first(where: { $0.name == "error" })?.value {
			throw error == "access_denied" ? Failure.cancelled : Failure.google(error)
		}
		guard query.first(where: { $0.name == "state" })?.value == state,
			  let code = query.first(where: { $0.name == "code" })?.value, !code.isEmpty
		else { throw Failure.badResponse }

		let tokens = try await _tokenRequest([
			"code": code,
			"client_id": clientID,
			"redirect_uri": _redirectURI,
			"grant_type": "authorization_code",
			"code_verifier": verifier,
		])
		guard let refresh = tokens.refreshToken, !refresh.isEmpty else {
			throw Failure.google(String.localized("Google did not return a refresh token. Sign in again and approve access."))
		}
		Self._keychainSet("refreshToken", refresh)
		_accessToken = tokens.accessToken
		_accessTokenExpiry = Date().addingTimeInterval(TimeInterval(tokens.expiresIn ?? 3600))
		isSignedIn = true
		try await _fetchAccount()
		try await refreshBackups()
	}

	func signOut() {
		Self._keychainSet("refreshToken", nil)
		_accessToken = nil
		_accessTokenExpiry = .distantPast
		_folderID = nil
		isSignedIn = false
		accountEmail = nil
		accountName = nil
		backups = []
		UserDefaults.standard.removeObject(forKey: Self._emailKey)
		UserDefaults.standard.removeObject(forKey: Self._nameKey)
	}

	/// For the encrypted Accounts & Tokens backup component, so a
	/// restore on a fresh install is already signed in to Drive.
	var refreshTokenForBackup: String? { Self._keychainGet("refreshToken") }

	func restoreAccount(clientID: String?, refreshToken: String?, email: String?) {
		if let clientID, Self.isValidClientID(clientID) { self.clientID = clientID }
		if let refreshToken, !refreshToken.isEmpty {
			Self._keychainSet("refreshToken", refreshToken)
			isSignedIn = true
		}
		if let email, !email.isEmpty {
			accountEmail = email
			UserDefaults.standard.set(email, forKey: Self._emailKey)
		}
	}

	private func _authenticate(url: URL) async throws -> URL {
		try await withCheckedThrowingContinuation { continuation in
			let session = ASWebAuthenticationSession(
				url: url,
				callbackURLScheme: Self.reversedClientID(clientID)
			) { [weak self] callback, error in
				Task { @MainActor in self?._authSession = nil }
				if let error {
					if (error as? ASWebAuthenticationSessionError)?.code == .canceledLogin {
						continuation.resume(throwing: Failure.cancelled)
					} else {
						continuation.resume(throwing: error)
					}
				} else if let callback {
					continuation.resume(returning: callback)
				} else {
					continuation.resume(throwing: Failure.badResponse)
				}
			}
			session.presentationContextProvider = _GoogleAuthContext.shared
			session.prefersEphemeralWebBrowserSession = false
			_authSession = session
			if !session.start() {
				_authSession = nil
				continuation.resume(throwing: Failure.google(
					String.localized("Could not open the Google sign-in page.")))
			}
		}
	}

	private func _fetchAccount() async throws {
		let token = try await _validAccessToken()
		var request = URLRequest(url: URL(string: "https://openidconnect.googleapis.com/v1/userinfo")!)
		request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
		let (data, response) = try await _session().data(for: request)
		guard (response as? HTTPURLResponse)?.statusCode == 200,
			  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
		else { return }
		accountEmail = json["email"] as? String
		accountName = json["name"] as? String
		UserDefaults.standard.set(accountEmail, forKey: Self._emailKey)
		UserDefaults.standard.set(accountName, forKey: Self._nameKey)
	}

	// MARK: - Tokens

	private struct _Tokens: Decodable {
		let accessToken: String
		let expiresIn: Int?
		let refreshToken: String?

		enum CodingKeys: String, CodingKey {
			case accessToken = "access_token"
			case expiresIn = "expires_in"
			case refreshToken = "refresh_token"
		}
	}

	private func _tokenRequest(_ fields: [String: String]) async throws -> _Tokens {
		var request = URLRequest(url: URL(string: "https://oauth2.googleapis.com/token")!)
		request.httpMethod = "POST"
		request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
		request.httpBody = Data(Self._formEncode(fields).utf8)
		let (data, response) = try await _session().data(for: request)
		guard (response as? HTTPURLResponse)?.statusCode == 200 else {
			throw Failure.google(Self._googleError(data) ?? String.localized("Google sign-in failed. Check the client ID and try again."))
		}
		guard let tokens = try? JSONDecoder().decode(_Tokens.self, from: data) else {
			throw Failure.badResponse
		}
		return tokens
	}

	private func _validAccessToken(forceRefresh: Bool = false) async throws -> String {
		if !forceRefresh, let _accessToken, Date() < _accessTokenExpiry.addingTimeInterval(-60) {
			return _accessToken
		}
		guard isConfigured else { throw Failure.notConfigured }
		guard let refresh = Self._keychainGet("refreshToken") else { throw Failure.notSignedIn }
		let tokens = try await _tokenRequest([
			"client_id": clientID,
			"grant_type": "refresh_token",
			"refresh_token": refresh,
		])
		_accessToken = tokens.accessToken
		_accessTokenExpiry = Date().addingTimeInterval(TimeInterval(tokens.expiresIn ?? 3600))
		if let rotated = tokens.refreshToken, !rotated.isEmpty {
			Self._keychainSet("refreshToken", rotated)
		}
		return tokens.accessToken
	}

	// MARK: - Drive requests

	private var _cachedSession: URLSession?
	private var _cachedSessionCellular: Bool?

	/// One session, rebuilt only when the cellular switch
	/// flips: _api used to mint a fresh URLSession per call
	/// (every 8 MiB upload chunk included) and never
	/// invalidate any of them.
	private func _session() -> URLSession {
		if let _cachedSession, _cachedSessionCellular == allowsCellular {
			return _cachedSession
		}
		_cachedSession?.invalidateAndCancel()
		let config = URLSessionConfiguration.ephemeral
		config.allowsCellularAccess = allowsCellular
		config.waitsForConnectivity = false
		config.timeoutIntervalForRequest = 120
		let session = URLSession(configuration: config)
		_cachedSession = session
		_cachedSessionCellular = allowsCellular
		return session
	}

	private func _checkCellular() async throws {
		guard !allowsCellular else { return }
		let expensive = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
			let monitor = NWPathMonitor()
			let queue = DispatchQueue(label: "wasmsign.drive.path")
			var resumed = false
			monitor.pathUpdateHandler = { path in
				guard !resumed else { return }
				resumed = true
				monitor.cancel()
				continuation.resume(returning: path.isExpensive)
			}
			monitor.start(queue: queue)
			queue.asyncAfter(deadline: .now() + 2) {
				guard !resumed else { return }
				resumed = true
				monitor.cancel()
				continuation.resume(returning: false)
			}
		}
		if expensive { throw Failure.cellularBlocked }
	}

	/// Authenticated Drive API call with one forced token refresh on 401.
	private func _api(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
		for attempt in 0..<2 {
			var authed = request
			authed.setValue("Bearer \(try await _validAccessToken(forceRefresh: attempt > 0))",
							forHTTPHeaderField: "Authorization")
			let (data, response) = try await _session().data(for: authed)
			guard let http = response as? HTTPURLResponse else { throw Failure.badResponse }
			if http.statusCode == 401, attempt == 0 { continue }
			return (data, http)
		}
		throw Failure.badResponse
	}

	private func _ensureFolder() async throws -> String {
		if let _folderID { return _folderID }
		var components = URLComponents(string: "https://www.googleapis.com/drive/v3/files")!
		components.queryItems = [
			URLQueryItem(name: "q", value: "name = '\(Self._folderName)' and mimeType = 'application/vnd.google-apps.folder' and trashed = false"),
			URLQueryItem(name: "fields", value: "files(id,name)"),
			URLQueryItem(name: "spaces", value: "drive"),
		]
		guard let listURL = components.url else { throw Failure.badResponse }
		var request = URLRequest(url: listURL)
		request.httpMethod = "GET"
		let (data, http) = try await _api(request)
		if http.statusCode == 200,
		   let list = try? JSONDecoder().decode(_FileList.self, from: data),
		   let folder = list.files.first {
			_folderID = folder.id
			return folder.id
		}

		var create = URLRequest(url: URL(string: "https://www.googleapis.com/drive/v3/files?fields=id")!)
		create.httpMethod = "POST"
		create.setValue("application/json", forHTTPHeaderField: "Content-Type")
		create.httpBody = try JSONSerialization.data(withJSONObject: [
			"name": Self._folderName,
			"mimeType": "application/vnd.google-apps.folder",
		])
		let (created, createHTTP) = try await _api(create)
		guard createHTTP.statusCode == 200 || createHTTP.statusCode == 201,
			  let file = try? JSONDecoder().decode(_DriveFile.self, from: created)
		else {
			throw Failure.google(Self._googleError(created) ?? String.localized("Could not create the WasmSign Backups folder in Google Drive."))
		}
		_folderID = file.id
		return file.id
	}

	func refreshBackups() async throws {
		guard isSignedIn else { backups = []; return }
		let folder = try await _ensureFolder()
		var components = URLComponents(string: "https://www.googleapis.com/drive/v3/files")!
		components.queryItems = [
			URLQueryItem(name: "q", value: "'\(folder)' in parents and trashed = false"),
			URLQueryItem(name: "orderBy", value: "createdTime desc"),
			URLQueryItem(name: "pageSize", value: "50"),
			URLQueryItem(name: "fields", value: "files(id,name,size,createdTime)"),
			URLQueryItem(name: "spaces", value: "drive"),
		]
		guard let listURL = components.url else { throw Failure.badResponse }
		var request = URLRequest(url: listURL)
		request.httpMethod = "GET"
		let (data, http) = try await _api(request)
		guard http.statusCode == 200,
			  let list = try? JSONDecoder().decode(_FileList.self, from: data)
		else {
			throw Failure.google(Self._googleError(data) ?? String.localized("Could not list Google Drive backups."))
		}
		backups = list.files.map {
			DriveBackupFile(id: $0.id, name: $0.name,
							size: Int64($0.size ?? "0") ?? 0,
							createdTime: Self._parseDate($0.createdTime))
		}
	}

	// MARK: - Upload (resumable, chunked)

	/// Uploads a finished .ryukbackup file. Resumable protocol:
	/// initiate, then PUT 8 MiB chunks (a multiple of 256 KiB);
	/// 308 answers carry the server offset, and a dropped chunk is
	/// resumed from the offset Google reports, never from zero.
	func uploadBackup(fileURL: URL) async throws -> DriveBackupFile {
		try await _checkCellular()
		let folder = try await _ensureFolder()
		let size = Int64((try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
		guard size > 0 else { throw Failure.badResponse }

		phaseText = String.localized("Uploading to Google Drive…")
		progress = 0
		defer { phaseText = nil; progress = nil }

		var initiate = URLRequest(url: URL(string:
			"https://www.googleapis.com/upload/drive/v3/files?uploadType=resumable&fields=id,name,size,createdTime")!)
		initiate.httpMethod = "POST"
		initiate.setValue("application/json", forHTTPHeaderField: "Content-Type")
		initiate.setValue("application/octet-stream", forHTTPHeaderField: "X-Upload-Content-Type")
		initiate.setValue("\(size)", forHTTPHeaderField: "X-Upload-Content-Length")
		initiate.httpBody = try JSONSerialization.data(withJSONObject: [
			"name": fileURL.lastPathComponent,
			"parents": [folder],
			"mimeType": "application/octet-stream",
			"appProperties": ["wasmsignBackup": "1", "appVersion": Bundle.main.version],
		])
		let (initData, initHTTP) = try await _api(initiate)
		guard initHTTP.statusCode == 200,
			  let sessionURI = initHTTP.value(forHTTPHeaderField: "Location"),
			  let sessionURL = URL(string: sessionURI)
		else {
			throw Failure.google(Self._googleError(initData) ?? String.localized("Google Drive refused the upload. Try again."))
		}

		let chunkSize: Int64 = 8 * 1024 * 1024
		var offset: Int64 = 0
		var failures = 0

		while offset < size {
			try Task.checkCancellation()
			let length = min(chunkSize, size - offset)
			// Read off the main actor with the throwing API:
			// readData(ofLength:) raises an ObjC exception on
			// a read error (an uncatchable crash), and an
			// 8 MiB synchronous read froze the Working overlay
			// between chunks.
			let chunkOffset = offset
			let chunk = try await Task.detached(priority: .userInitiated) {
				let handle = try FileHandle(forReadingFrom: fileURL)
				defer { try? handle.close() }
				try handle.seek(toOffset: UInt64(chunkOffset))
				var data = Data()
				data.reserveCapacity(Int(length))
				while Int64(data.count) < length {
					guard let part = try handle.read(
						upToCount: Int(length) - data.count),
						!part.isEmpty else { break }
					data.append(part)
				}
				return data
			}.value
			guard Int64(chunk.count) == length else { throw Failure.badResponse }

			var put = URLRequest(url: sessionURL)
			put.httpMethod = "PUT"
			put.setValue("\(length)", forHTTPHeaderField: "Content-Length")
			put.setValue("bytes \(offset)-\(offset + length - 1)/\(size)",
						 forHTTPHeaderField: "Content-Range")
			put.httpBody = chunk

			do {
				let (data, http) = try await _api(put)
				switch http.statusCode {
				case 200, 201:
					progress = 1
					UserDefaults.standard.set(Date(), forKey: Self._lastBackupKey)
					guard let file = try? JSONDecoder().decode(_DriveFile.self, from: data) else {
						throw Failure.badResponse
					}
					let result = DriveBackupFile(
						id: file.id, name: file.name,
						size: Int64(file.size ?? "\(size)") ?? size,
						createdTime: Self._parseDate(file.createdTime) ?? Date())
					try? await refreshBackups()
					return result
				case 308:
					failures = 0
					offset = Self._resumeOffset(from: http) ?? (offset + length)
					progress = Double(offset) / Double(size)
				case 404:
					throw Failure.google(String.localized("The Google Drive upload session expired. Start the backup again."))
				default:
					throw Failure.google(Self._googleError(data) ?? String.localized("Google Drive upload failed (error %lld).", arguments: http.statusCode))
				}
			} catch let error as Failure {
				throw error
			} catch {
				// Network drop mid-chunk: ask Google how much it
				// has and resume from there.
				failures += 1
				guard failures <= 5 else { throw error }
				try await Task.sleep(nanoseconds: UInt64(failures) * 1_000_000_000)
				offset = try await _uploadOffset(sessionURL: sessionURL, total: size) ?? offset
				progress = Double(offset) / Double(size)
			}
		}
		throw Failure.badResponse
	}

	private func _uploadOffset(sessionURL: URL, total: Int64) async throws -> Int64? {
		var query = URLRequest(url: sessionURL)
		query.httpMethod = "PUT"
		query.setValue("0", forHTTPHeaderField: "Content-Length")
		query.setValue("bytes */\(total)", forHTTPHeaderField: "Content-Range")
		let (_, http) = try await _api(query)
		if http.statusCode == 308 { return Self._resumeOffset(from: http) ?? 0 }
		return nil
	}

	/// "Range: bytes=0-8388607" -> next offset 8388608.
	static func _resumeOffset(from http: HTTPURLResponse) -> Int64? {
		guard let range = http.value(forHTTPHeaderField: "Range"),
			  let dash = range.lastIndex(of: "-"),
			  let end = Int64(range[range.index(after: dash)...])
		else { return nil }
		return end + 1
	}

	// MARK: - Download / delete

	/// Streams the backup to a temp file (backups can be gigabytes,
	/// so nothing is held in memory) and returns its URL.
	func downloadBackup(_ file: DriveBackupFile) async throws -> URL {
		try await _checkCellular()
		phaseText = String.localized("Downloading from Google Drive…")
		progress = 0
		defer { phaseText = nil; progress = nil }

		let token = try await _validAccessToken()
		guard let downloadURL = URL(string:
			"https://www.googleapis.com/drive/v3/files/\(Self._pathEscaped(file.id))?alt=media")
		else { throw Failure.badResponse }
		var request = URLRequest(url: downloadURL)
		request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")

		let destination = FileManager.default.uniqueTemporaryDirectory("WasmDriveRestore")
			.appendingPathComponent(file.name.hasSuffix(".ryukbackup") ? file.name : "\(file.name).ryukbackup")
		try FileManager.default.createDirectory(
			at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)

		let delegate = _DriveDownloadDelegate(destination: destination) { [weak self] fraction in
			Task { @MainActor in self?.progress = fraction }
		}
		let session = URLSession(configuration: _session().configuration,
								 delegate: delegate, delegateQueue: nil)
		defer { session.invalidateAndCancel() }
		try await delegate.download(request: request, session: session)
		progress = 1
		return destination
	}

	func deleteBackup(_ file: DriveBackupFile) async throws {
		guard let deleteURL = URL(string:
			"https://www.googleapis.com/drive/v3/files/\(Self._pathEscaped(file.id))")
		else { throw Failure.badResponse }
		var request = URLRequest(url: deleteURL)
		request.httpMethod = "DELETE"
		let (data, http) = try await _api(request)
		guard http.statusCode == 204 || http.statusCode == 200 else {
			throw Failure.google(Self._googleError(data) ?? String.localized("Could not delete that backup from Google Drive."))
		}
		backups.removeAll { $0.id == file.id }
	}

	// MARK: - Wire models / helpers

	private struct _DriveFile: Decodable {
		let id: String
		let name: String
		let size: String?
		let createdTime: String?
	}

	private struct _FileList: Decodable {
		let files: [_DriveFile]
	}

	/// Drive ids are URL-safe in practice; escape anyway so an
	/// odd id can never break (or bend) the request URL.
	static func _pathEscaped(_ value: String) -> String {
		value.addingPercentEncoding(
			withAllowedCharacters: .alphanumerics.union(
				CharacterSet(charactersIn: "-._~"))) ?? value
	}

	static func _parseDate(_ value: String?) -> Date? {
		guard let value else { return nil }
		let formatter = ISO8601DateFormatter()
		formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
		return formatter.date(from: value) ?? ISO8601DateFormatter().date(from: value)
	}

	static func _googleError(_ data: Data) -> String? {
		guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
		if let error = json["error"] as? [String: Any],
		   let message = error["message"] as? String, !message.isEmpty {
			return message
		}
		if let description = json["error_description"] as? String, !description.isEmpty {
			return description
		}
		if let error = json["error"] as? String, !error.isEmpty { return error }
		return nil
	}

	static func _formEncode(_ fields: [String: String]) -> String {
		let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
		return fields.sorted { $0.key < $1.key }.map { key, value in
			"\(key.addingPercentEncoding(withAllowedCharacters: allowed) ?? key)=\(value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value)"
		}.joined(separator: "&")
	}

	static func _makeVerifier() -> String {
		var bytes = [UInt8](repeating: 0, count: 48)
		_ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
		return _base64URL(Data(bytes))
	}

	static func _challenge(for verifier: String) -> String {
		_base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
	}

	static func _base64URL(_ data: Data) -> String {
		data.base64EncodedString()
			.replacingOccurrences(of: "+", with: "-")
			.replacingOccurrences(of: "/", with: "_")
			.replacingOccurrences(of: "=", with: "")
	}

	// MARK: - Keychain

	private static let _keychainService = "RyukSign.GoogleDrive"

	static func _keychainGet(_ account: String) -> String? {
		var query: [String: Any] = [
			kSecClass as String: kSecClassGenericPassword,
			kSecAttrService as String: _keychainService,
			kSecAttrAccount as String: account,
		]
		query[kSecReturnData as String] = true
		query[kSecMatchLimit as String] = kSecMatchLimitOne
		var out: CFTypeRef?
		guard SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess,
			  let data = out as? Data,
			  let value = String(data: data, encoding: .utf8), !value.isEmpty
		else { return nil }
		return value
	}

	static func _keychainSet(_ account: String, _ value: String?) {
		let query: [String: Any] = [
			kSecClass as String: kSecClassGenericPassword,
			kSecAttrService as String: _keychainService,
			kSecAttrAccount as String: account,
		]
		SecItemDelete(query as CFDictionary)
		guard let value, !value.isEmpty, let data = value.data(using: .utf8) else { return }
		var item = query
		item[kSecValueData as String] = data
		item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
		SecItemAdd(item as CFDictionary, nil)
	}
}

private final class _GoogleAuthContext: NSObject, ASWebAuthenticationPresentationContextProviding {
	static let shared = _GoogleAuthContext()
	func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
		UIApplication.shared.connectedScenes
			.compactMap { ($0 as? UIWindowScene)?.keyWindow }
			.first ?? ASPresentationAnchor()
	}
}

/// Streams a Drive download to disk with progress. The temp file
/// URLSession hands over is moved into place before the delegate
/// returns, as the system requires.
private final class _DriveDownloadDelegate: NSObject, URLSessionDownloadDelegate {
	private let _destination: URL
	private let _onProgress: (Double) -> Void
	private var _continuation: CheckedContinuation<Void, Error>?

	init(destination: URL, onProgress: @escaping (Double) -> Void) {
		_destination = destination
		_onProgress = onProgress
	}

	func download(request: URLRequest, session: URLSession) async throws {
		try await withCheckedThrowingContinuation { continuation in
			_continuation = continuation
			session.downloadTask(with: request).resume()
		}
	}

	func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
					didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
					totalBytesExpectedToWrite: Int64) {
		guard totalBytesExpectedToWrite > 0 else { return }
		_onProgress(Double(totalBytesWritten) / Double(totalBytesExpectedToWrite))
	}

	func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
					didFinishDownloadingTo location: URL) {
		if let http = downloadTask.response as? HTTPURLResponse, http.statusCode != 200 {
			_continuation?.resume(throwing: GoogleDriveBackup.Failure.google(
				String.localized("Google Drive download failed (error %lld).", arguments: http.statusCode)))
			_continuation = nil
			return
		}
		do {
			try? FileManager.default.removeItem(at: _destination)
			try FileManager.default.moveItem(at: location, to: _destination)
			_continuation?.resume()
		} catch {
			_continuation?.resume(throwing: error)
		}
		_continuation = nil
	}

	func urlSession(_ session: URLSession, task: URLSessionTask,
					didCompleteWithError error: Error?) {
		guard let error else { return }
		_continuation?.resume(throwing: error)
		_continuation = nil
	}
}
