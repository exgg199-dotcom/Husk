// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation
import Combine
import UIKit

/// Manages Google Play authentication, session persistence, searching, browsing, and downloads.
@MainActor
final class PlayStoreManager: ObservableObject {
    static let shared = PlayStoreManager()

    private static let sessionKey = "husk_play_session"

    @Published var session: PlaySession?
    @Published var isLoading = false
    @Published var statusMessage: String?
    @Published var errorMessage: String?

    // Browse / Search state
    @Published var featuredApps: [PlayAPI.PlayApp] = []
    @Published var searchResults: [PlayAPI.PlayApp] = []
    @Published var isSearching = false

    // Download progress: [packageName: fractional progress 0.0 ... 1.0]
    @Published var downloadProgress: [String: Double] = [:]
    // Installing packages
    @Published var installingPackages: Set<String> = []
    // Running downloads by package, so the Store can stop them; their titles for the Downloads list
    private var downloadTasks: [String: Task<Void, Never>] = [:]
    @Published private(set) var downloadTitles: [String: String] = [:]
    private var bgTask: UIBackgroundTaskIdentifier = .invalid

    private func beginBackgroundKeepAlive() {
        guard bgTask == .invalid else { return }
        bgTask = UIApplication.shared.beginBackgroundTask(withName: "Play Store download") { [weak self] in
            Task { @MainActor in
                guard let self, self.bgTask != .invalid else { return }
                UIApplication.shared.endBackgroundTask(self.bgTask)
                self.bgTask = .invalid
            }
        }
    }

    private func endBackgroundKeepAliveIfIdle() {
        guard installingPackages.isEmpty, bgTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(bgTask)
        bgTask = .invalid
    }

    /// Stops a running download; it ends without an error message.
    func cancelDownload(_ pkg: String) {
        downloadTasks[pkg]?.cancel()
        downloadTasks[pkg] = nil
        downloadProgress.removeValue(forKey: pkg)
        installingPackages.remove(pkg)
        downloadTitles.removeValue(forKey: pkg)
        endBackgroundKeepAliveIfIdle()
        HuskLog.log("store", "Cancelled the download of \(pkg)")
    }

    init() {
        loadSavedSession()
    }

    var isSignedIn: Bool {
        session != nil && !(session?.email.isEmpty ?? true)
    }

    // MARK: - Session Persistence

    private func loadSavedSession() {
        if let data = UserDefaults.standard.data(forKey: Self.sessionKey),
           let s = try? JSONDecoder().decode(PlaySession.self, from: data) {
            self.session = s
            Task {
                await refreshSessionIfNeeded()
            }
        }
    }

    func saveSession(_ s: PlaySession) {
        self.session = s
        if let data = try? JSONEncoder().encode(s) {
            UserDefaults.standard.set(data, forKey: Self.sessionKey)
        }
    }

    func signOut() {
        self.session = nil
        self.featuredApps = []
        self.searchResults = []
        self.downloadProgress = [:]
        UserDefaults.standard.removeObject(forKey: Self.sessionKey)
    }

    // MARK: - Login Flow with EmbeddedSetup oauth_token

    /// Trades oauth_token from EmbeddedSetup for full Play Store session
    func signIn(email: String, oauthToken: String) async {
        isLoading = true
        errorMessage = nil
        statusMessage = "Exchanging token with Google…"

        do {
            // 1. Trade oauth_token for aasToken
            let aas = try await PlayAPI.accountToken(email: email, oauthToken: oauthToken)
            var s = PlaySession(email: email, aasToken: aas)

            // 2. Checkin (register device)
            statusMessage = "Registering device with Google Play…"
            let (gsfID, consistency) = try await PlayAPI.checkin()
            s.gsfID = gsfID
            s.consistencyToken = consistency

            // 3. Acquire bearer token for Play Store
            statusMessage = "Authorizing Google Play session…"
            let bearer = try await PlayAPI.playToken(s)
            s.bearer = bearer

            // 4. Upload device config (Pixel 8)
            statusMessage = "Uploading device profile…"
            let configToken = try await PlayAPI.uploadDeviceConfig(s)
            s.deviceConfigToken = configToken

            saveSession(s)
            statusMessage = nil
            isLoading = false

            // Load initial apps
            await loadBrowseApps()
        } catch {
            isLoading = false
            statusMessage = nil
            errorMessage = error.localizedDescription
            HuskLog.log("store", "Sign-in error: \(error.localizedDescription)")
        }
    }

    // MARK: - Aurora Guest Flow

    /// Obtains an anonymous guest session using Aurora's token dispenser server
    func signInAsGuest(customDispenserURL: String? = nil) async {
        isLoading = true
        errorMessage = nil
        statusMessage = "Connecting to Aurora guest server…"

        do {
            let url = customDispenserURL ?? PlayAPI.defaultDispenserURL
            let s = try await PlayAPI.fetchAuroraGuestSession(dispenserURL: url)
            saveSession(s)
            statusMessage = nil
            isLoading = false
            await loadBrowseApps()
        } catch {
            isLoading = false
            statusMessage = nil
            errorMessage = error.localizedDescription
            HuskLog.log("store", "Aurora guest sign-in error: \(error.localizedDescription)")
        }
    }

    /// Refresh Play Store bearer token if needed
    func refreshSessionIfNeeded() async {
        if await refreshToken() != nil {
            await loadBrowseApps()
        }
    }

    /// Renews the bearer token (or Aurora guest session) and saves it, returning the refreshed session.
    private func refreshToken() async -> PlaySession? {
        guard var s = session else { return nil }
        if s.isAnonymous {
            do {
                let fresh = try await PlayAPI.fetchAuroraGuestSession()
                saveSession(fresh)
                return fresh
            } catch {
                errorMessage = error.localizedDescription
                HuskLog.log("store", "Failed to refresh Aurora guest token: \(error.localizedDescription)")
                return nil
            }
        }
        guard !s.aasToken.isEmpty else { return nil }
        do {
            let bearer = try await PlayAPI.playToken(s)
            s.bearer = bearer
            saveSession(s)
            return s
        } catch {
            HuskLog.log("store", "Failed to refresh Play token: \(error.localizedDescription)")
            return nil
        }
    }

    // MARK: - Store Browsing & Searching

    func loadBrowseApps() async {
        guard let s = session, !s.bearer.isEmpty else { return }
        if !featuredApps.isEmpty { return }
        isLoading = true
        do {
            let apps = try await PlayAPI.browse(session: s)
            self.featuredApps = apps
            self.isLoading = false
        } catch {
            self.isLoading = false
            HuskLog.log("store", "Failed to browse apps: \(error.localizedDescription)")
        }
    }

    func search(query: String) async {
        guard let s = session, !s.bearer.isEmpty else { return }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            searchResults = []
            isSearching = false
            return
        }
        isSearching = true
        do {
            let results = try await PlayAPI.search(query: trimmed, session: s)
            self.searchResults = results
            self.isSearching = false
        } catch {
            self.isSearching = false
            HuskLog.log("store", "Failed to search '\(query)': \(error.localizedDescription)")
        }
    }

    func fetchDetails(for packageName: String) async -> PlayAPI.PlayApp? {
        guard let s = session, !s.bearer.isEmpty else { return nil }
        return try? await PlayAPI.details(packageName: packageName, session: s)
    }

    // MARK: - Download & Install Flow

    func downloadAndInstall(app: PlayAPI.PlayApp) {
        guard let initialSession = session else { return }
        let pkg = app.id
        guard downloadProgress[pkg] == nil else { return }

        downloadProgress[pkg] = 0.02
        installingPackages.insert(pkg)
        downloadTitles[pkg] = app.title
        beginBackgroundKeepAlive()

        downloadTasks[pkg] = Task {
            defer { self.endBackgroundKeepAliveIfIdle() }
            do {
                var currentSession = self.session ?? initialSession
                var downloadedFiles: [URL] = []

                for attempt in 0..<2 {
                    do {
                        // If versionCode is 0, fetch details first to get current versionCode
                        var versionCode = app.versionCode
                        if versionCode == 0 {
                            do {
                                if let fresh = try await PlayAPI.details(packageName: pkg, session: currentSession), fresh.versionCode > 0 {
                                    versionCode = fresh.versionCode
                                } else {
                                    versionCode = 1
                                }
                            } catch let err as PlayError where err.isSessionExpired {
                                throw err
                            } catch {
                                versionCode = 1
                            }
                        }

                        HuskLog.log("store", "Starting download for \(pkg) (vc: \(versionCode), attempt: \(attempt + 1))")
                        downloadedFiles = try await PlayAPI.downloadApp(
                            packageName: pkg,
                            versionCode: versionCode,
                            session: currentSession
                        ) { [weak self] p in
                            guard let self, self.installingPackages.contains(pkg) else { return }
                            self.downloadProgress[pkg] = max(self.downloadProgress[pkg] ?? 0, p)
                        }
                        break
                    } catch let err as PlayError where err.isSessionExpired && attempt == 0 {
                        HuskLog.log("store", "Session expired during download of \(pkg); refreshing token and retrying")
                        if let refreshed = await self.refreshToken() {
                            currentSession = refreshed
                            if self.installingPackages.contains(pkg) { self.downloadProgress[pkg] = 0.02 }
                            continue
                        }
                        throw err
                    }
                }

                try Task.checkCancellation()
                HuskLog.log("store", "Downloaded \(downloadedFiles.count) files for \(pkg), handing to IncomingFiles")
                self.downloadProgress.removeValue(forKey: pkg)
                self.installingPackages.remove(pkg)
                self.downloadTasks[pkg] = nil
                self.downloadTitles.removeValue(forKey: pkg)

                // Move rather than copy: avoids duplicating large games on limited storage and cleans up temp staging.
                IncomingFiles.shared.receive(downloadedFiles, move: true)
            } catch {
                self.downloadProgress.removeValue(forKey: pkg)
                self.installingPackages.remove(pkg)
                self.downloadTasks[pkg] = nil
                self.downloadTitles.removeValue(forKey: pkg)
                if Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled { return }
                let msg = "Failed to download \(app.title): \(error.localizedDescription)"
                self.errorMessage = msg
                AndroidHost.shared.say("Download failed", msg, good: false)
                HuskLog.log("store", "Download error for \(pkg): \(error.localizedDescription)")
            }
        }
    }
}
