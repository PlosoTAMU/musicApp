import Foundation
import Combine
import CryptoKit
import UIKit
import FirebaseCore
import FirebaseAuth
import FirebaseFirestore

/// Top-level entry point — shared-secret model.
///
/// The home secret deterministically derives an email/password pair; every
/// device that knows the secret signs into the SAME Firebase account, so all
/// state (session singleton, library, audio) lives under one uid. No pairing,
/// no codes: devices find each other automatically on launch.
///
///   let sync = SyncSessionManager(player: audioPlayer, library: { allTracks })
///   try await sync.connect(secret: "our house phrase")   // once; auto after
///   try await sync.playHere()                             // fenced takeover
@MainActor
final class SyncSessionManager: ObservableObject {

    @Published private(set) var isConnected = false

    let engine: PlaybackSyncEngine
    let coordinator: SessionCoordinator

    private let player: AudioPlayerManager
    private let resolver: LibraryTrackResolver
    private var uid: String = ""
    private(set) var replicator: LibraryReplicator?
    private(set) var playlistSync: PlaylistSync?
    private(set) var settingsSync: SettingsSync?
    private var routeMonitor: RouteHandoffMonitor?

    private static let secretKey = "sync.home.secret"
    private var forwarding = Set<AnyCancellable>()
    /// Background-execution assertion held while a voluntary seat release is
    /// in flight (appDidEnterBackground). Ended on completion OR expiry — an
    /// expired task that is never ended gets the app terminated.
    private var releaseBgTask: UIBackgroundTaskIdentifier = .invalid

    private func endReleaseTask() {
        guard releaseBgTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(releaseBgTask)
        releaseBgTask = .invalid
    }

    init(player: AudioPlayerManager, library: @escaping () -> [Track]) {
        if FirebaseApp.app() == nil { FirebaseApp.configure() }
        self.player = player
        self.coordinator = SessionCoordinator(db: Firestore.firestore())
        let resolver = LibraryTrackResolver(library: library)
        self.resolver = resolver
        self.engine = PlaybackSyncEngine(
            player: player,
            coordinator: coordinator,
            resolver: resolver
        )
        // Bluetooth handoff: headphone route changes drive pause/beacon/takeover.
        self.routeMonitor = RouteHandoffMonitor(
            player: player, coordinator: coordinator, engine: engine)

        // Remote mode: while another device owns playback, every local play
        // funnels through play(_:) and is routed to the owner instead of
        // starting audio here; queue/playlist auto-start branches append to
        // the shared queue rather than blasting audio on this device.
        player.playRouter = { [weak engine] track in
            engine?.routePlayIfRemote(track) ?? false
        }
        // "Remote playback" = a live remote owner that is mid-track. A live
        // but IDLE owner must not suppress auto-start: the play(first) that
        // follows goes through playRouter and starts over there — twin of
        // desktop queueMany's sessionIdle branch.
        player.sessionHasRemotePlayback = { [weak engine] in
            (engine?.hasLiveRemoteOwner ?? false) &&
            engine?.coordinator.remote?.playback.track != nil
        }

        // Views observe syncManager; changes actually happen on the nested
        // coordinator/engine. Forward their objectWillChange so role flips and
        // mirror updates re-render SwiftUI without each view observing both.
        coordinator.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &forwarding)
        engine.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &forwarding)
    }

    /// Derivation must match desktop/src/firebase.ts byte-for-byte.
    static func deriveCreds(secret: String) -> (email: String, password: String) {
        func sha(_ s: String) -> String {
            SHA256.hash(data: Data(s.utf8)).map { String(format: "%02x", $0) }.joined()
        }
        return (email: "\(sha("pulsor-home-v1|" + secret).prefix(24))@pulsor.app",
                password: sha("pulsor-key-v1|" + secret))
    }

    private var connectRetryTask: Task<Void, Never>?
    private var connectRetryDelay: TimeInterval = 5

    /// Silent auto-connect with a previously saved secret (call at app launch).
    /// Idempotent: safe to call more than once without double-attaching listeners.
    /// A failure (launched offline, flaky network) retries with backoff — sync
    /// must come alive when the network does, not stay dead until relaunch.
    func connectIfConfigured() async {
        guard !isConnected,
              let secret = UserDefaults.standard.string(forKey: Self.secretKey) else { return }
        do {
            try await connect(secret: secret)
            connectRetryDelay = 5
        } catch {
            scheduleConnectRetry()
        }
    }

    private func scheduleConnectRetry() {
        connectRetryTask?.cancel()
        let delay = connectRetryDelay
        connectRetryDelay = min(connectRetryDelay * 2, 60)
        connectRetryTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await self?.connectIfConfigured()
        }
    }

    /// Maps a Firebase auth failure to something a human can act on — twin of
    /// desktop firebase.ts's `authError`. iOS used to funnel EVERY auth failure
    /// into `SyncError.corrupt` ("could not connect"), so a typo'd secret and a
    /// dead network read identically, and any transient sign-in error triggered
    /// a pointless createUser attempt (sync-audit-4 M12).
    ///
    /// AuthErrorCode is an Int-backed enum, so `AuthErrorCode.<case>.rawValue`
    /// is the Int that lands in NSError.code.
    private static func authError(_ e: Error) -> SyncError {
        // Our own errors are already precise — a withTimeout failure must keep
        // saying "timed out", not get flattened into "could not connect".
        if let sync = e as? SyncError { return sync }
        switch (e as NSError).code {
        case AuthErrorCode.operationNotAllowed.rawValue:
            return .auth("Email/Password sign-in is disabled — enable it: Firebase console → Authentication → Sign-in method.")
        case AuthErrorCode.networkError.rawValue:
            return .auth("Can't reach Firebase — check the internet connection.")
        case AuthErrorCode.emailAlreadyInUse.rawValue,
             AuthErrorCode.wrongPassword.rawValue,
             // With email-enumeration protection on, a wrong password comes
             // back as invalidCredential. Reaching here means we already know
             // the account EXISTS (createUser said emailAlreadyInUse), so the
             // only remaining explanation is a different secret.
             AuthErrorCode.invalidCredential.rawValue:
            return .auth("Secret mismatch — this home exists but the secret differs.")
        default:
            return .corrupt
        }
    }

    /// Only these mean "no such account yet, create it". Anything else is a
    /// real failure and must NOT provoke a createUser — twin of desktop's
    /// `user-not-found` / `invalid-credential` check. Our own SyncErrors
    /// (notably a timeout) never qualify.
    private static func isMissingAccount(_ e: Error) -> Bool {
        if e is SyncError { return false }
        let code = (e as NSError).code
        return code == AuthErrorCode.userNotFound.rawValue
            || code == AuthErrorCode.invalidCredential.rawValue
    }

    func connect(secret: String) async throws {
        let creds = Self.deriveCreds(secret: secret)
        func signIn() async throws -> String {
            try await Self.withTimeout(label: "Sign-in") {
                try await Auth.auth().signIn(withEmail: creds.email,
                                             password: creds.password).user.uid
            }
        }
        do {
            uid = try await signIn()
        } catch let signInErr {
            guard Self.isMissingAccount(signInErr) else {
                throw Self.authError(signInErr)
            }
            // First device ever creates the home account.
            do {
                uid = try await Self.withTimeout(label: "Sign-in") {
                    try await Auth.auth().createUser(withEmail: creds.email,
                                                     password: creds.password).user.uid
                }
            } catch let createErr {
                // Sub-second race with another device that just created the
                // account first (sync-audit-3.md F6). Retry signIn once —
                // the password is deterministic from the same secret.
                guard (createErr as NSError).code
                        == AuthErrorCode.emailAlreadyInUse.rawValue else {
                    throw Self.authError(createErr)
                }
                try? await Task.sleep(nanoseconds: 500_000_000)
                do {
                    uid = try await signIn()
                } catch {
                    throw Self.authError(error)
                }
            }
        }
        let coordinator = self.coordinator
        let attachUID = uid
        try await Self.withTimeout(label: "Session load") {
            try await coordinator.attach(uid: attachUID)
        }
        replicator?.activate(uid: uid)
        playlistSync?.activate(uid: uid)
        settingsSync?.activate(uid: uid)
        PlayHistory.shared.attach(uid: uid)
        UserDefaults.standard.set(secret, forKey: Self.secretKey)
        isConnected = true
    }

    /// A hung connect stage must surface as an error, not an eternal freeze —
    /// twin of desktop ui.ts's withTimeout. Doesn't cancel the underlying call;
    /// if it completes late, state heals on the next retry/relaunch.
    private static func withTimeout<T: Sendable>(
        seconds: TimeInterval = 25, label: String,
        _ operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                throw SyncError.timeout(label)
            }
            let result = try await group.next()!
            group.cancelAll()
            return result
        }
    }

    /// Wire two-way playlist replication:
    ///   sync.attachPlaylists(manager: playlistManager,
    ///                        download: { downloadManager.getDownload(byID: $0) })
    func attachPlaylists(manager: PlaylistManager,
                         download: @escaping (UUID) -> Download?) {
        playlistSync = PlaylistSync(db: coordinator.db, manager: manager,
                                    resolver: resolver, download: download)
        if !uid.isEmpty { playlistSync?.activate(uid: uid) }
    }

    func attachReplication(downloads: AnyPublisher<[Download], Never>,
                           failedDownloads: AnyPublisher<[FailedDownload], Never>,
                           metaChanges: AnyPublisher<Download, Never>,
                           deletions: AnyPublisher<Download, Never>,
                           findDuplicate: @escaping (String) -> Download?,
                           startDownload: @escaping (String, String, DownloadSource, String) -> Void,
                           applyMeta: @escaping (String, TrackMeta) -> Void,
                           applyDeletion: @escaping (String) -> Void) {
        replicator = LibraryReplicator(db: coordinator.db, downloads: downloads,
                                       failedDownloads: failedDownloads,
                                       metaChanges: metaChanges, deletions: deletions,
                                       findDuplicate: findDuplicate, startDownload: startDownload,
                                       applyMeta: applyMeta, applyDeletion: applyDeletion)
        if !uid.isEmpty { replicator?.activate(uid: uid) }
        // Invalidate the resolver's keyed index whenever the library changes so
        // handleRemote's O(N) queue resolution stays cache-hit under sync bursts
        // (sync-audit-3.md F8). removeDuplicates on the id-set skips no-op fires
        // (progress ticks etc.); rename/crop still fire because their ids-set is
        // unchanged but the byName index needs a rebuild.
        //
        // The same signal re-resolves playlist entries: a cloud track that was
        // a ghost until its download finished must appear in the playlist now,
        // not whenever the cloud doc next happens to change (sync-audit-4 B3).
        // refreshResolution updates the cloud mirror and the local list in one
        // pass, so the playlist observer sees no delta and nothing re-uploads.
        downloads
            .removeDuplicates { $0.map(\.id) == $1.map(\.id)
                             && $0.map(\.name) == $1.map(\.name) }
            .sink { [weak self] _ in
                self?.resolver.invalidate()
                self?.engine.refreshMirrorResolution()
                self?.playlistSync?.refreshResolution()
            }
            .store(in: &forwarding)
    }

    /// Wire two-way effects-settings sync:
    ///   sync.attachSettings(player: audioPlayer)
    func attachSettings(player: AudioPlayerManager) {
        settingsSync = SettingsSync(db: coordinator.db, player: player,
                                    ownsAudio: { [weak self] in self?.coordinator.role.isOwner ?? false })
        if !uid.isEmpty { settingsSync?.activate(uid: uid) }
    }

    /// Handoff: this device becomes the owner and audio continues here.
    func playHere() async throws {
        try await engine.takeOverHere()
    }

    /// The app is leaving the foreground. An owner that is PAUSED gets
    /// suspended by iOS within seconds (no background audio to keep it alive),
    /// stops heartbeating, and reads as a dead owner to every other device for
    /// leaseTTLMs — a phantom "playing on your other device" nobody can
    /// control. Hand the seat back now, paused at the current position, so the
    /// desktop reads "Paused · Play Here to continue" at once (sync-audit-5
    /// S8). A PLAYING owner keeps running under background audio and keeps the
    /// seat. Pressing play here later re-claims through the normal isPlaying
    /// path (a fresh epoch), so nothing is lost. Wrapped in a background task
    /// so the transaction gets its round trip before suspension.
    func appDidEnterBackground() {
        guard coordinator.role.isOwner, !player.isPlaying else { return }
        let final = engine.currentPlaybackSnapshot()
        let coordinator = self.coordinator
        endReleaseTask()   // a previous release still pending → don't stack
        releaseBgTask = UIApplication.shared.beginBackgroundTask(withName: "sync.releaseSeat") { [weak self] in
            self?.endReleaseTask()
        }
        Task { @MainActor [weak self] in
            await coordinator.releaseSeat(final: final)
            self?.endReleaseTask()
        }
    }

    /// Forget the home secret; back to setup.
    ///
    /// Every sub-syncer is detached, not just the coordinator: the library,
    /// playlist and settings listeners were left attached to the old uid, so a
    /// "forgotten" home kept receiving this device's writes until relaunch
    /// (sync-audit-4 M9).
    func forgetHome() {
        connectRetryTask?.cancel(); connectRetryTask = nil
        UserDefaults.standard.removeObject(forKey: Self.secretKey)
        replicator?.deactivate()
        playlistSync?.deactivate()
        settingsSync?.deactivate()
        PlayHistory.shared.detach()
        coordinator.detach()
        uid = ""
        isConnected = false
        try? Auth.auth().signOut()
    }
}
