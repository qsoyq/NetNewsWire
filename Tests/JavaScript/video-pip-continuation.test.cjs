const assert = require('node:assert/strict');
const { readFileSync, mkdtempSync, writeFileSync, rmSync } = require('node:fs');
const { tmpdir } = require('node:os');
const { join, resolve } = require('node:path');
const { execFile, execFileSync } = require('node:child_process');
const { promisify } = require('node:util');
const http = require('node:http');
const { test } = require('node:test');

const source = readFileSync(resolve(__dirname, '../../iOS/Article/VideoPlayerManager.swift'), 'utf8');
const policy = source.slice(source.indexOf('struct VideoAutoplaySession'), source.indexOf('// MARK: - AVPlayerViewControllerDelegate'));
const videoPath = resolve(__dirname, '../NetNewsWire-iOSTests/Resources/video-preview.mp4');

function method(signature) {
    const start = source.indexOf(signature);
    assert.notEqual(start, -1, signature);
    let depth = 0;
    for (let i = source.indexOf('{', start); i < source.length; i++) {
        if (source[i] === '{') depth++;
        if (source[i] === '}' && --depth === 0) return source.slice(start, i + 1).replace(/^private /, '');
    }
    throw new Error(`Unterminated method: ${signature}`);
}

// Keep the real item installation, observers, sampling, and end transitions together.
const methods = [
    'private var canContinuePlayback:', 'private var canRecoverPlayback:',
    'private func handleAudioInterruption(', 'private func resumePendingVideoEnd(',
    'private func handleExplicitPlaybackResume(',
    'private func cancelRecovery(', 'private func installPlaybackItem(',
    'private func requestPlayback(', 'private func startPiPReplacementIfReady(',
    'private func schedulePiPStartupCheck(', 'private func cancelPiPStartupCheck(', 'private func restorePlaybackPosition(',
    'private func playFromRecoverySeekIfEligible(', 'private func schedulePlaybackRetry(',
    'private func samplePlayback(', 'private func commitPlaybackProgress(',
    'private func suspendRecovery(', 'private func handlePlaybackFailure(', 'private func pauseForPiPRecovery(',
    'enum PlaybackFailureAction:', 'enum ExplicitZeroRateAction:', 'enum PiPReplacementStart {', 'enum PlaybackItemSource:',
    'static func playbackFailureAction(', 'static func explicitZeroRateAction(', 'static func isNotFound(',
    'private func skipNotFoundVideo(',
    'private struct PiPCandidate {', 'private struct PiPLookahead {', 'private enum PiPPreparationResult:',
    'private func nextPiPCandidate(', 'private func prepareNextPiPVideo(', 'private func requestPiPHandoff(',
    'private func advancePiPLookahead(', 'private func finishPiPPreparation(',
    'private func cancelPiPPreparation(', 'private func cancelPiPLookahead(',
    'private func startNextVideo(', 'private func observePlayerItemEnd(', 'private func cancelEndedHandoffIfRewound(',
    'private func removeEndObserver(', 'private func observePlaybackDiagnostics(',
    'private func logPlaybackEvent(', 'private var playbackDiagnosticState:', 'private func logPlaybackDiagnostics(',
    'private func handleVideoEnded(', 'enum PlaybackEndAction:',
    'static func playbackEndAction(', 'static func isCurrentPlaybackItem(',
    'private func nextArticleForPlayback('
].map(method).join('\n');

function harness(scenario) {
    return `
import Foundation
import AVFoundation
import Darwin
${policy}
final class Article: Hashable {
    let articleID: String
    let accountID = "account"
    var body: String? = "video"
    var read = false
    init(_ id: String) { articleID = id }
    static func == (lhs: Article, rhs: Article) -> Bool { lhs === rhs }
    func hash(into hasher: inout Hasher) { hasher.combine(articleID) }
}
@MainActor final class NetworkMonitor {
    static let shared = NetworkMonitor()
    var isConnected = true
}
@MainActor final class SceneCoordinator {
    var currentArticle: Article?
    var isArticleQuickSettingsPresented = false
    var nextArticle: Article? { nil }
    func articleFor(_ id: String) -> Article? { nil }
    func findNextArticle(_ article: Article) -> Article? { nil }
    func retainArticleForVideoPlayback(_ article: Article) {}
    func selectNextArticleAfterVideo() { preconditionFailure("Background playback must not navigate") }
    enum Animation { case navigation, scroll }
    func selectArticle(_ article: Article, animations: [Animation]) { currentArticle = article; article.read = true }
}
@MainActor final class UIApplication {
    enum State: Int { case active, background }
    static let shared = UIApplication()
    var applicationState = State.background
}
@MainActor final class AppDefaults {
    static let shared = AppDefaults()
    var pipAutoPlayNextVideo = true
    var autoGotoNextAfterVideo = true
}
@MainActor struct AccountManager {
    static let shared = AccountManager()
    let isSuspended = false
}
struct AppDelegate { func resumeDatabaseProcessingIfNecessary() {} }
let appDelegate = AppDelegate()
enum StatusKey { case read }
func markArticles(_ articles: Set<Article>, statusKey: StatusKey, flag: Bool) { articles.forEach { $0.read = flag } }
enum ErrorLogLevel { case warning, info, error }
enum ArticleMediaLog {
    static func log(_ level: ErrorLogLevel, operation: String, message: String) { print("LOG [\\(level)] \\(operation) \\(message)") }
}
typealias NotificationActionLog = ArticleMediaLog
struct DiagnosticLogger { func info(_ message: String) {} }
final class HandoffPlayer: AVPlayer, @unchecked Sendable {
    var playsToDrop = 0
    override func play() {
        guard playsToDrop == 0 else {
            playsToDrop -= 1
            return
        }
        super.play()
    }
}
final class ControlledSeekItem: AVPlayerItem, @unchecked Sendable {
    var seekCompletion: (@Sendable (Bool) -> Void)?
    var seekPositions: [Double] = []
    override func seek(to time: CMTime, toleranceBefore: CMTime, toleranceAfter: CMTime, completionHandler: (@Sendable (Bool) -> Void)?) {
        seekPositions.append(time.seconds)
        seekCompletion = completionHandler
    }
}
@MainActor final class Harness {
    static let logger = DiagnosticLogger()
    var player: HandoffPlayer? = HandoffPlayer()
    var coordinator: SceneCoordinator? = SceneCoordinator()
    var playbackArticles = [Article("A"), Article("B"), Article("C")]
    var playbackIndex: Int?
    var currentArticleID: String?
    var autoplaySession = VideoAutoplaySession()
    var pendingPlaybackArticle: Article?
    var playbackURL: URL?
    var playbackSessionID = UUID()
    var playbackLogSequence = 0
    var playbackItemSource: PlaybackItemSource = .article
    var loggedBlockedFailure = false
    var loggedStartupWithoutProgress = false
    var playbackRequestID = 0
    var playbackRequestStartUptime: TimeInterval = 0
    var recovery = VideoPlaybackRecovery()
    var consecutiveFailures = 0
    var attemptResolved = false
    var playbackRequested = false
    var pipReplacementStart: PiPReplacementStart?
    var canStartPiPReplacement: Bool { canContinuePlayback && !isPiPStopping }
    var canConfirmPiPStartup: Bool { canRecoverPlayback && !isPiPStopping }
    var continuationDiagnosticState = ""
    var ignoredPauseRequestID: Int?
    var resumePosition: Double = 0
    var pendingSeekPosition: Double?
    var seekingForRecovery = false
    var playAfterRecoverySeek = false
    var audioInterrupted = false
    var recoverySuspendedByInterruption = false
    var pendingVideoEnd = false
    var endedVideoPosition: Double?
    var playbackIntentVersion = 0
    var recoveryTask: Task<Void, Never>?
    var retryTask: Task<Void, Never>?
    var pendingRetryDelay: TimeInterval?
    var pipStartupCheckTask: Task<Void, Never>?
    var pipLookahead: PiPLookahead?
    var pipPreparationTask: Task<Void, Never>?
    var pipPreparingAsset: AVURLAsset?
    var triedPiPLookahead = false
    var isPiPActive = true
    var isPiPStopping = false
    var endObserver: NSObjectProtocol?
    var playerItemStatusObservation: NSKeyValueObservation?
    var playerTimeControlObservation: NSKeyValueObservation?
    var playbackDiagnosticObservers = [NSObjectProtocol]()
    var finished = false
    static func extractFirstVideoURL(from html: String?) -> URL? {
        guard let html else { return nil }
        return html == "video" ? URL(fileURLWithPath: "${videoPath}") : URL(string: html)
    }
    func finishPlaybackSession(reason: String, animated: Bool = true, completion: (() -> Void)? = nil) {
        finished = true
        cancelRecovery()
        removeEndObserver()
        completion?()
    }
    func playInitialVideo(_ url: URL) {
        let article = playbackArticles[0]
        article.read = true
        autoplaySession.begin(article)
        playbackIndex = 0
        currentArticleID = article.articleID
        playbackURL = url
        let item = AVPlayerItem(url: url)
        installPlaybackItem(item)
        requestPlayback(for: item)
    }
    ${methods}
}
Task { try? await Task.sleep(for: .seconds(12)); print("TIMEOUT"); exit(2) }
@MainActor func waitUntil(seconds: Double = 5, _ predicate: () -> Bool) async {
    let clock = ContinuousClock()
    let deadline = clock.now + .seconds(seconds)
    while clock.now < deadline {
        if predicate() { return }
        try? await Task.sleep(for: .milliseconds(10))
    }
    preconditionFailure("Timed out waiting for playback state")
}
Task { @MainActor in
    let manager = Harness()
    manager.player?.isMuted = true
    manager.playInitialVideo(URL(fileURLWithPath: "${videoPath}"))
    ${scenario}
    for _ in 0..<100 {
        if manager.finished { break }
        try? await Task.sleep(for: .milliseconds(50))
    }
    guard manager.finished, manager.currentArticleID == "C", manager.playbackRequestID == 3,
        manager.playbackArticles.allSatisfy({ $0.read }), manager.coordinator?.currentArticle == nil else {
        print("FAILED article=\\(manager.currentArticleID ?? "nil") request=\\(manager.playbackRequestID) interrupted=\\(manager.audioInterrupted) resolved=\\(manager.attemptResolved)")
        exit(1)
    }
    print("three background videos finished exactly once")
    exit(0)
}
// Unlike dispatchMain(), this keeps Foundation's main OperationQueue on the main thread.
RunLoop.main.run()
`;
}

const deferredEnd = `
    for _ in 0..<100 {
        if (manager.player?.currentTime().seconds ?? 0) > 0.05 { break }
        try? await Task.sleep(for: .milliseconds(10))
    }
    manager.player?.pause()
    try? await Task.sleep(for: .milliseconds(20))
    manager.handleAudioInterruption(began: true, shouldResume: false)
    manager.playbackRequested = true
    NotificationCenter.default.post(name: .AVPlayerItemDidPlayToEndTime, object: manager.player?.currentItem)
    try? await Task.sleep(for: .milliseconds(20))
    precondition(manager.pendingVideoEnd && manager.attemptResolved && manager.playbackRequestID == 1)
`;

function run(scenario) {
    const directory = mkdtempSync(join(tmpdir(), 'nnw-pip-continuation-'));
    try {
        const file = join(directory, 'main.swift');
        writeFileSync(file, harness(scenario));
        return execFileSync('swift', ['-suppress-warnings', file], { encoding: 'utf8', timeout: 30000 });
    } finally {
        rmSync(directory, { recursive: true, force: true });
    }
}

async function runWithCandidates(scenario) {
    const directory = mkdtempSync(join(tmpdir(), 'nnw-pip-candidates-'));
    const fixture = readFileSync(videoPath);
    const requests = [];
    let restored = false;
    const server = http.createServer((req, res) => {
        requests.push(req.url);
        res.setHeader('Cache-Control', 'no-store');
        if (req.url === '/restore') {
            restored = true;
            res.end('ok');
            return;
        }
        if (req.url.startsWith('/missing')) {
            res.writeHead(404).end();
            return;
        }
        if (!restored && req.url === '/stalled.mp4') return;
        if (!restored && req.url === '/unavailable.mp4') {
            res.writeHead(503).end();
            return;
        }
        const range = /^bytes=(\d+)-(\d*)$/.exec(req.headers.range || '');
        const start = range ? Number(range[1]) : 0;
        const end = range?.[2] ? Math.min(Number(range[2]), fixture.length - 1) : fixture.length - 1;
        if (start > end) {
            res.writeHead(416).end();
            return;
        }
        const headers = { 'Content-Type': 'video/mp4', 'Accept-Ranges': 'bytes', 'Content-Length': end - start + 1 };
        if (range) headers['Content-Range'] = `bytes ${start}-${end}/${fixture.length}`;
        const sendVideo = () => res.writeHead(range ? 206 : 200, headers).end(fixture.subarray(start, end + 1));
        if (req.url === '/slow.mp4' && requests.indexOf(req.url) === requests.length - 1) {
            const timer = setTimeout(sendVideo, 4000);
            res.on('close', () => clearTimeout(timer));
        } else {
            sendVideo();
        }
    });
    try {
        await new Promise((done, fail) => { server.once('error', fail); server.listen(0, '127.0.0.1', done); });
        const base = `http://127.0.0.1:${server.address().port}`;
        const file = join(directory, 'main.swift');
        writeFileSync(file, harness(scenario(base)));
        const { stdout } = await promisify(execFile)('swift', ['-suppress-warnings', file], { encoding: 'utf8', timeout: 30000 });
        return { stdout, requests };
    } catch (error) {
        throw new Error(`${error.message}\n${error.stdout ?? ''}`, { cause: error });
    } finally {
        server.closeAllConnections();
        await new Promise(done => server.close(done));
        rmSync(directory, { recursive: true, force: true });
    }
}

test('lookahead filters confirmed 404s before natural end without replacing the live item', async () => {
    const { stdout, requests } = await runWithCandidates(base => `
    let player = manager.player!
    let first = player.currentItem!
    let b = manager.playbackArticles[1]
    let text = Article("text")
    text.body = nil
    let missing = Article("missing-again")
    let c = manager.playbackArticles[2]
    b.body = "${base}/missing.mp4"
    missing.body = "${base}/missing-again.mp4"
    c.body = "${base}/valid.mp4"
    manager.playbackArticles.insert(contentsOf: [text, missing], at: 2)
    player.playImmediately(atRate: 0.25)
    await waitUntil { manager.pipLookahead?.preparedAsset != nil }
    precondition(player.currentItem === first && player.rate > 0)
    precondition(!b.read && !missing.read && !text.read && !c.read)
    precondition(manager.playbackRequestID == 1 && manager.currentArticleID == "A")
    await waitUntil { manager.currentArticleID == "C" && manager.recovery.hasProgress }
    precondition(manager.playbackRequestID == 2 && manager.playbackItemSource == .skipNotFound)
    precondition(b.read && missing.read && !text.read && c.read)
    precondition(!manager.autoplaySession.contains(b) && !manager.autoplaySession.contains(missing))
    precondition(manager.coordinator?.currentArticle == nil)
    exit(0)
    `);
    assert.equal((stdout.match(/result=notFound/g) ?? []).length, 2, stdout);
    assert.doesNotMatch(stdout, /articleID=(B|missing-again) .*event=item-installed/);
    for (const route of ['/missing.mp4', '/missing-again.mp4', '/valid.mp4']) assert.ok(requests.includes(route));
});

test('a 503 or no response keeps the article unread and retries its original URL', async () => {
    for (const [route, verdict] of [['unavailable', 'inconclusive'], ['stalled', 'timedOut']]) {
        const { stdout, requests } = await runWithCandidates(base => `
    let player = manager.player!
    let first = player.currentItem!
    let b = manager.playbackArticles[1]
    b.body = "${base}/${route}.mp4"
    player.playImmediately(atRate: 0.1)
    await waitUntil { manager.pipLookahead?.needsRetry == true }
    precondition(player.currentItem === first && !b.read)
    _ = try await URLSession.shared.data(from: URL(string: "${base}/restore")!)
    NotificationCenter.default.post(name: .AVPlayerItemDidPlayToEndTime, object: first)
    await waitUntil { manager.currentArticleID == "B" && manager.recovery.hasProgress }
    precondition(manager.playbackRequestID == 2 && manager.playbackItemSource == .autoNext)
    precondition(manager.playbackURL?.absoluteString == "${base}/${route}.mp4" && b.read)
    exit(0)
    `);
        assert.match(stdout, new RegExp(`result=${verdict} candidate_articleID=B`));
        assert.doesNotMatch(stdout, /result=notFound/);
        assert.ok(requests.lastIndexOf(`/${route}.mp4`) > requests.indexOf('/restore'));
    }
});

test('a slow next video gets more time when its preparation becomes a handoff', async () => {
    const { stdout } = await runWithCandidates(base => `
    let player = manager.player!
    let first = player.currentItem!
    let b = manager.playbackArticles[1]
    b.body = "${base}/slow.mp4"
    player.playImmediately(atRate: 0.1)
    await waitUntil { manager.pipPreparingAsset != nil }
    NotificationCenter.default.post(name: .AVPlayerItemDidPlayToEndTime, object: first)
    await waitUntil { manager.pipLookahead?.source == .autoNext }
    try await Task.sleep(for: .milliseconds(3200))
    precondition(player.currentItem === first && manager.pipPreparingAsset != nil && !b.read)
    await waitUntil { manager.currentArticleID == "B" && manager.recovery.hasProgress }
    precondition(manager.playbackRequestID == 2 && b.read)
    exit(0)
    `);
    assert.match(stdout, /result=ready candidate_articleID=B/);
    assert.doesNotMatch(stdout, /result=timedOut/);
});

test('an error log alone does not skip playback and recovery advance still checks candidates', async () => {
    const { stdout } = await runWithCandidates(base => `
    let player = manager.player!
    let first = player.currentItem!
    let a = manager.playbackArticles[0]
    a.read = false
    let b = manager.playbackArticles[1]
    let c = manager.playbackArticles[2]
    b.body = "${base}/missing.mp4"
    c.body = "${base}/valid.mp4"
    await waitUntil { first.status == .readyToPlay }
    let segmentError = NSError(domain: "CoreMediaErrorDomain", code: -12938)
    manager.handlePlaybackFailure(first, reason: "error-log", error: segmentError)
    precondition(player.currentItem === first && !a.read && !manager.attemptResolved)
    precondition(manager.recovery.retryDelay() == 1 && manager.recovery.retryDelay() == 3)
    manager.handlePlaybackFailure(first, reason: "no-progress-timeout")
    precondition(player.currentItem === first && !a.read && !b.read)
    precondition(manager.pipLookahead?.source == .recoveryAdvance)
    await waitUntil { manager.currentArticleID == "C" && manager.recovery.hasProgress }
    precondition(manager.playbackRequestID == 2 && !a.read && b.read && c.read)
    exit(0)
    `);
    assert.match(stdout, /result=notFound candidate_articleID=B/);
    assert.doesNotMatch(stdout, /articleID=A .*action=skip-not-found|articleID=B .*event=item-installed/);
});

test('exhausted transient preparation does not consume the next article or tear down playback', async () => {
    const { stdout } = await runWithCandidates(base => `
    let player = manager.player!
    let first = player.currentItem!
    let b = manager.playbackArticles[1]
    b.body = "${base}/unavailable.mp4"
    player.playImmediately(atRate: 0.1)
    await waitUntil { manager.pipLookahead?.needsRetry == true }
    NotificationCenter.default.post(name: .AVPlayerItemDidPlayToEndTime, object: first)
    await waitUntil(seconds: 8) { manager.recovery.isSuspended }
    precondition(manager.pipLookahead?.retries == 2)
    precondition(player.currentItem === first && manager.playbackRequestID == 1)
    precondition(!manager.finished && !b.read && !manager.autoplaySession.contains(b))
    exit(0)
    `);
    assert.equal((stdout.match(/result=inconclusive candidate_articleID=B/g) ?? []).length, 3, stdout);
    assert.match(stdout, /reason=candidate-retries-exhausted/);
    assert.doesNotMatch(stdout, /articleID=B .*event=item-installed/);
});

test('a pending candidate cannot replace playback after pause, PiP stop, disabled continuation or a new item', async () => {
    for (const cancel of [
        `player.pause()
         NotificationCenter.default.post(name: AVPlayer.rateDidChangeNotification, object: player,
             userInfo: [AVPlayer.rateDidChangeReasonKey: AVPlayer.RateDidChangeReason.setRateCalled.rawValue])`,
        'manager.isPiPStopping = true',
        'AppDefaults.shared.pipAutoPlayNextVideo = false',
        `manager.installPlaybackItem(AVPlayerItem(url: URL(fileURLWithPath: "${videoPath}")))`
    ]) {
        const { stdout } = await runWithCandidates(base => `
    let player = manager.player!
    let first = player.currentItem!
    let b = manager.playbackArticles[1]
    b.body = "${base}/slow.mp4"
    player.playImmediately(atRate: 0.1)
    await waitUntil { manager.pipPreparingAsset != nil }
    NotificationCenter.default.post(name: .AVPlayerItemDidPlayToEndTime, object: first)
    await waitUntil { manager.pipLookahead?.source != nil }
    ${cancel}
    let retained = player.currentItem
    let requestID = manager.playbackRequestID
    try await Task.sleep(for: .milliseconds(4500))
    precondition(player.currentItem === retained && manager.playbackRequestID == requestID && !b.read)
    exit(0)
    `);
        assert.doesNotMatch(stdout, /articleID=B .*event=item-installed/, cancel);
    }
});

test('production AVPlayer observers continue three background videos without article navigation', () => {
    assert.match(run(''), /three background videos finished exactly once/);
});

test('a not-found handoff records the parent request, ready play command and actual progress', () => {
    const output = run(`
    let unavailable = manager.player!.currentItem!
    let error = NSError(domain: "CoreMediaErrorDomain", code: -12938)
    manager.handlePlaybackFailure(unavailable, reason: "failed-to-end", error: error)
    manager.handlePlaybackFailure(unavailable, reason: "late-failure", error: error)
    await waitUntil { manager.currentArticleID == "B" }
    precondition(manager.playbackRequested)
    precondition(manager.playbackRequestID == 2)
    `);
    const [skip, installed, play, progress] = [
        /request=1 .*articleID=A .*action=skip-not-found reason=failed-to-end reported_http_404=false/,
        /request=2 .*articleID=B origin=skip-not-found .*event=item-installed previous_request=1/,
        /request=2 .*articleID=B .*event=play-command item_status=1 .*trigger=replacement-ready-/,
        /request=2 .*articleID=B .*event=first-progress .*progress=true/
    ].map(pattern => {
        const line = output.split('\n').find(line => pattern.test(line));
        assert.ok(line, `Missing ${pattern} in:\n${output}`);
        const [, session, sequence] = /session=([^ ]+) request=\d+ seq=(\d+)/.exec(line);
        return { session, sequence: Number(sequence) };
    });
    assert.ok([installed, play, progress].every(event => event.session === skip.session));
    assert.ok(skip.sequence < installed.sequence && installed.sequence < play.sequence && play.sequence < progress.sequence);
    assert.doesNotMatch(output, /trigger=pip-startup-retry/);
    assert.match(output, /three background videos finished exactly once/);
});

function dropHandoffStart(count) {
    return `
    let player = manager.player!
    let unavailable = player.currentItem!
    player.playsToDrop = ${count}
    manager.handlePlaybackFailure(unavailable, reason: "failed-to-end", error: NSError(domain: "CoreMediaErrorDomain", code: -12938))
    for _ in 0..<100 {
        if manager.pipStartupCheckTask != nil { break }
        try? await Task.sleep(for: .milliseconds(10))
    }
    precondition(manager.playbackRequestID == 2 && manager.pipStartupCheckTask != nil)
    precondition(player.currentItem?.status == .readyToPlay && player.timeControlStatus == .paused)
    `;
}

test('dropped ready play gets one startup retry and continues the same request', () => {
    const output = run(dropHandoffStart(1));
    assert.equal((output.match(/trigger=pip-startup-retry/g) ?? []).length, 1, output);
    assert.match(output, /\[warning\].*request=2 .*articleID=B .*event=play-command .*trigger=pip-startup-retry/);
    assert.match(output, /request=2 .*articleID=B .*event=first-progress/);
    assert.match(output, /three background videos finished exactly once/);
});

test('a second dropped play does not retry again or mark the replacement read', () => {
    const output = run(`${dropHandoffStart(2)}
    try? await Task.sleep(for: .milliseconds(1100))
    precondition(player.playsToDrop == 0 && player.timeControlStatus == .paused)
    precondition(manager.pipStartupCheckTask == nil && manager.playbackRequestID == 2 && !manager.playbackArticles[1].read)
    exit(0)
    `);
    assert.equal((output.match(/trigger=pip-startup-retry/g) ?? []).length, 1, output);
});

test('explicit pause, interruption, PiP closing and request replacement suppress startup retry', () => {
    for (const cancel of [
        `NotificationCenter.default.post(name: AVPlayer.rateDidChangeNotification, object: player,
            userInfo: [AVPlayer.rateDidChangeReasonKey: AVPlayer.RateDidChangeReason.setRateCalled.rawValue])
        precondition(manager.pipStartupCheckTask == nil, "Pause must cancel before the queued rate handler runs")`,
        'manager.handleAudioInterruption(began: true, shouldResume: false)',
        'manager.isPiPStopping = true',
        'AppDefaults.shared.pipAutoPlayNextVideo = false',
        `manager.installPlaybackItem(AVPlayerItem(url: URL(fileURLWithPath: "${videoPath}")))`
    ]) {
        const output = run(`${dropHandoffStart(1)}
        ${cancel}
        try? await Task.sleep(for: .milliseconds(300))
        precondition(player.timeControlStatus == .paused && manager.pipStartupCheckTask == nil)
        exit(0)
        `);
        assert.doesNotMatch(output, /trigger=pip-startup-retry/, cancel);
    }
});

test('a ready but paused PiP handoff warns once without changing playback', () => {
    const output = run(`
    manager.player?.pause()
    let replacement = AVPlayerItem(url: URL(fileURLWithPath: "${videoPath}"))
    manager.installPlaybackItem(replacement, source: .skipNotFound)
    for _ in 0..<100 {
        if replacement.status == .readyToPlay { break }
        try? await Task.sleep(for: .milliseconds(10))
    }
    precondition(replacement.status == .readyToPlay && manager.player?.timeControlStatus == .paused)
    manager.playbackRequested = true
    manager.playbackRequestStartUptime -= 6
    manager.samplePlayback(replacement)
    manager.samplePlayback(replacement)
    precondition(manager.player?.timeControlStatus == .paused && manager.playbackRequestID == 2)
    precondition(manager.playbackRequested && !manager.recovery.hasProgress && manager.retryTask == nil)
    exit(0)
    `);
    const warnings = output.split('\n').filter(line => line.includes('event=pip-startup-paused-without-progress '));
    assert.equal(warnings.length, 1, output);
    assert.match(warnings[0], /\[warning\].*request=2 .*event=pip-startup-paused-without-progress item_status=1 time_control=0 .*requested=true .*progress=false/);
});

test('Play then Pause in the same batch stops a still-loading replacement', () => {
    const output = run(`
    let player = manager.player!
    let replacement = AVPlayerItem(url: URL(fileURLWithPath: "${videoPath}"))
    manager.installPlaybackItem(replacement, source: .skipNotFound)
    manager.requestPlayback(for: replacement, waitForPiPReadiness: true)
    precondition(manager.pipReplacementStart == .deferred && replacement.status == .unknown)
    let info = [AVPlayer.rateDidChangeReasonKey: AVPlayer.RateDidChangeReason.setRateCalled.rawValue]
    player.play()
    precondition(player.rate > 0)
    NotificationCenter.default.post(name: AVPlayer.rateDidChangeNotification, object: player, userInfo: info)
    player.pause()
    NotificationCenter.default.post(name: AVPlayer.rateDidChangeNotification, object: player, userInfo: info)
    await waitUntil { replacement.status == .readyToPlay }
    try await Task.sleep(for: .milliseconds(250))
    precondition(!manager.playbackRequested && player.rate == 0 && replacement.currentTime().seconds == 0)
    exit(0)
    `);
    assert.doesNotMatch(output, /request=2 .*event=play-command/);
});

test('recovery seek cannot play after pause or an incomplete seek', () => {
    for (const pause of [true, false]) {
        const output = run(`
    let player = manager.player!
    let item = ControlledSeekItem(url: URL(fileURLWithPath: "${videoPath}"))
    player.pause()
    manager.installPlaybackItem(item, restoring: 0.2, source: .retry)
    manager.requestPlayback(for: item)
    await waitUntil { item.seekCompletion != nil && manager.seekingForRecovery }
    item.seekCompletion?(${pause})
    if ${pause} {
        NotificationCenter.default.post(name: AVPlayer.rateDidChangeNotification, object: player,
            userInfo: [AVPlayer.rateDidChangeReasonKey: AVPlayer.RateDidChangeReason.setRateCalled.rawValue])
    }
    try await Task.sleep(for: .milliseconds(100))
    precondition(player.rate == 0 && !manager.seekingForRecovery)
    exit(0)
    `);
        assert.match(output, /event=seek-play-blocked/);
        assert.doesNotMatch(output, /trigger=seek-completed/);
    }
});

test('an interrupted retry resumes once at the same URL without spending another retry', async () => {
    const { stdout } = await runWithCandidates(base => `
    let player = manager.player!
    manager.playInitialVideo(URL(string: "${base}/unavailable.mp4")!)
    let failedItem = player.currentItem!
    await waitUntil { manager.retryTask != nil }
    let requestID = manager.playbackRequestID
    precondition(manager.recovery.retries == 1 && manager.pendingRetryDelay == 1)
    manager.handleAudioInterruption(began: true, shouldResume: false)
    precondition(manager.retryTask == nil && manager.pendingRetryDelay == 1)
    _ = try await URLSession.shared.data(from: URL(string: "${base}/restore")!)
    try await Task.sleep(for: .milliseconds(1200))
    precondition(player.currentItem === failedItem)
    manager.handleAudioInterruption(began: false, shouldResume: true)
    precondition(manager.retryTask != nil && manager.recovery.retries == 1)
    await waitUntil { manager.playbackItemSource == .retry && manager.recovery.hasProgress }
    precondition(manager.playbackRequestID == requestID + 1 && manager.currentArticleID == "A")
    precondition(manager.pendingRetryDelay == nil && manager.recovery.retries == 1)
    exit(0)
    `);
    assert.equal((stdout.match(/origin=retry .*event=item-installed/g) ?? []).length, 1, stdout);
});

test('a recovery seek that finishes during an interruption plays only when resumption is allowed', () => {
    for (const shouldResume of [true, false]) {
        const output = run(`
    let player = manager.player!
    let item = ControlledSeekItem(url: URL(fileURLWithPath: "${videoPath}"))
    player.pause()
    manager.installPlaybackItem(item, restoring: 0.2, source: .retry)
    manager.requestPlayback(for: item)
    await waitUntil { item.seekCompletion != nil && manager.seekingForRecovery }
    manager.handleAudioInterruption(began: true, shouldResume: false)
    item.seekCompletion?(true)
    await waitUntil { !manager.seekingForRecovery }
    precondition(manager.playAfterRecoverySeek && player.rate == 0)
    manager.handleAudioInterruption(began: false, shouldResume: ${shouldResume})
    if ${shouldResume} {
        await waitUntil { player.currentItem === item && manager.recovery.hasProgress }
        precondition(!manager.playAfterRecoverySeek)
    } else {
        try await Task.sleep(for: .milliseconds(200))
        precondition(!manager.playbackRequested && player.rate == 0)
    }
    exit(0)
    `);
        assert.equal((output.match(/trigger=seek-completed/g) ?? []).length, shouldResume ? 1 : 0, output);
    }
});

test('explicit Play after a nonresuming interruption consumes the saved position once', () => {
    const output = run(`
    let player = manager.player!
    let item = ControlledSeekItem(url: URL(fileURLWithPath: "${videoPath}"))
    player.pause()
    manager.installPlaybackItem(item, restoring: 0.2, source: .retry)
    manager.requestPlayback(for: item)
    manager.handleAudioInterruption(began: true, shouldResume: false)
    await waitUntil { item.status == .readyToPlay }
    manager.handleAudioInterruption(began: false, shouldResume: false)
    precondition(player.rate == 0 && item.seekPositions.isEmpty && manager.pendingSeekPosition == 0.2)
    player.play()
    await waitUntil { item.seekCompletion != nil }
    precondition(item.seekPositions == [0.2] && manager.pendingSeekPosition == nil)
    item.seekCompletion?(true)
    await waitUntil { !manager.seekingForRecovery }
    manager.handleAudioInterruption(began: true, shouldResume: false)
    manager.handleAudioInterruption(began: false, shouldResume: true)
    precondition(player.currentItem === item && item.seekPositions == [0.2])
    exit(0)
    `);
    assert.equal((output.match(/trigger=seek-completed/g) ?? []).length, 1, output);
});

test('explicit playback after an interruption clears stale state and preserves background continuation', () => {
    assert.match(run(`
    try? await Task.sleep(for: .milliseconds(200))
    manager.handleAudioInterruption(began: true, shouldResume: false)
    manager.player?.pause()
    try? await Task.sleep(for: .milliseconds(100))
    if let item = manager.player?.currentItem { manager.requestPlayback(for: item) }
    `), /three background videos finished exactly once/);
});

test('actual playback progress clears an unpaired interruption without an explicit rate change', () => {
    assert.match(run(`
    try? await Task.sleep(for: .milliseconds(200))
    manager.handleAudioInterruption(began: true, shouldResume: false)
    `), /three background videos finished exactly once/);
});

test('a consumed end notification resumes exactly once when the interruption ends', () => {
    assert.match(run(`${deferredEnd}
    manager.handleAudioInterruption(began: false, shouldResume: true)
    await waitUntil { manager.playbackRequestID == 2 }
    precondition(!manager.pendingVideoEnd && manager.currentArticleID == "B" && manager.playbackRequestID == 2)
    manager.handleAudioInterruption(began: false, shouldResume: true)
    precondition(manager.playbackRequestID == 2)
    `), /three background videos finished exactly once/);
});

test('interruption end without shouldResume waits for explicit Play before advancing', () => {
    assert.match(run(`${deferredEnd}
    manager.handleAudioInterruption(began: false, shouldResume: false)
    try? await Task.sleep(for: .milliseconds(100))
    precondition(manager.pendingVideoEnd && manager.playbackRequestID == 1)
    manager.player?.play()
    `), /three background videos finished exactly once/);
});

test('an end notification delivered after an interruption cannot override no-resume', () => {
    assert.match(run(`
    let first = manager.player!.currentItem!
    await waitUntil { first.currentTime().seconds > 0.05 }
    manager.handleAudioInterruption(began: true, shouldResume: false)
    manager.player?.pause()
    manager.handleAudioInterruption(began: false, shouldResume: false)
    NotificationCenter.default.post(name: .AVPlayerItemDidPlayToEndTime, object: first)
    await waitUntil { manager.pendingVideoEnd }
    precondition(!manager.playbackRequested && manager.playbackRequestID == 1)
    manager.player?.play()
    `), /three background videos finished exactly once/);
});

test('interruption recovery does not depend on the end callback already running', () => {
    assert.match(run(`
    let first = manager.player!.currentItem!
    await waitUntil { first.currentTime().seconds > 0.05 }
    NotificationCenter.default.post(name: .AVPlayerItemDidPlayToEndTime, object: first)
    manager.handleAudioInterruption(began: true, shouldResume: false)
    manager.handleAudioInterruption(began: false, shouldResume: true)
    precondition(!manager.attemptResolved && !manager.recovery.isSuspended)
    `), /three background videos finished exactly once/);
});

test('the last Pause supersedes Play while an end handoff is pending', () => {
    assert.match(run(`
    let player = manager.player!
    let first = player.currentItem!
    await waitUntil { manager.pipLookahead?.preparedAsset != nil }
    player.pause()
    await waitUntil { !manager.playbackRequested }
    NotificationCenter.default.post(name: .AVPlayerItemDidPlayToEndTime, object: first)
    await waitUntil { manager.pendingVideoEnd }
    let info = [AVPlayer.rateDidChangeReasonKey: AVPlayer.RateDidChangeReason.setRateCalled.rawValue]
    player.play()
    precondition(player.rate > 0)
    NotificationCenter.default.post(name: AVPlayer.rateDidChangeNotification, object: player, userInfo: info)
    player.pause()
    NotificationCenter.default.post(name: AVPlayer.rateDidChangeNotification, object: player, userInfo: info)
    try await Task.sleep(for: .milliseconds(150))
    precondition(player.currentItem === first && manager.pendingVideoEnd && !manager.playbackRequested)
    player.play()
    `), /three background videos finished exactly once/);
});

test('rewinding while the next video is preparing cancels the consumed end handoff', async () => {
    const { stdout } = await runWithCandidates(base => `
    let player = manager.player!
    let first = player.currentItem!
    manager.playbackArticles[1].body = "${base}/slow.mp4"
    player.playImmediately(atRate: 0.25)
    await waitUntil { manager.pipPreparingAsset != nil && first.currentTime().seconds > 0.2 }
    NotificationCenter.default.post(name: .AVPlayerItemDidPlayToEndTime, object: first)
    await waitUntil { manager.attemptResolved && manager.pipLookahead?.source == .autoNext }
    await player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero)
    await waitUntil { !manager.attemptResolved }
    precondition(player.currentItem === first && manager.pipLookahead?.source == nil)
    precondition(manager.playbackRequestID == 1 && !manager.playbackArticles[1].read)
    await waitUntil(seconds: 7) { manager.currentArticleID == "B" && manager.recovery.hasProgress }
    precondition(manager.playbackRequestID == 2)
    exit(0)
    `);
    assert.equal((stdout.match(/request=1 .*action=playNextVideo/g) ?? []).length, 2, stdout);
});

test('a user pause while continuation is deferred prevents automatic resumption', () => {
    assert.match(run(`${deferredEnd}
    manager.playbackRequested = false
    manager.handleAudioInterruption(began: false, shouldResume: true)
    precondition(manager.pendingVideoEnd && manager.playbackRequestID == 1)
    manager.player?.play()
    `), /three background videos finished exactly once/);
});

test('cancelled sessions cannot be revived by an interruption end', () => {
    assert.match(run(`${deferredEnd}
    manager.cancelRecovery()
    manager.handleAudioInterruption(began: false, shouldResume: true)
    precondition(!manager.pendingVideoEnd && manager.playbackRequestID == 1)
    print("cancelled continuation stayed cancelled")
    exit(0)
    `), /cancelled continuation stayed cancelled/);
});

test('PiP exit, disabled continuation and quick settings prevent deferred navigation', () => {
    for (const disable of [
        'manager.isPiPActive = false',
        'AppDefaults.shared.pipAutoPlayNextVideo = false',
        'manager.coordinator?.isArticleQuickSettingsPresented = true'
    ]) {
        assert.match(run(`${deferredEnd}
        ${disable}
        manager.handleAudioInterruption(began: false, shouldResume: true)
        precondition(manager.finished && !manager.pendingVideoEnd && manager.playbackRequestID == 1)
        print("ineligible continuation finished without navigation")
        exit(0)
        `), /ineligible continuation finished without navigation/);
    }
});

test('resuming recovery preserves retry limits and accumulated waiting', () => {
    assert.match(run(`
    var state = VideoPlaybackRecovery()
    state.startAttempt(now: 0)
    precondition(state.retryDelay() == 1)
    state.suspend()
    state.resume(now: 100, mediaTime: 10)
    precondition(!state.isSuspended && state.retries == 1 && state.recoveryWait == 1)
    precondition(state.sample(now: 101, mediaTime: 11, playing: true, waiting: false) == .progress)
    precondition(state.retryDelay() == 3)
    precondition(state.retryDelay() == nil)
    print("recovery budget preserved")
    exit(0)
    `), /recovery budget preserved/);
});
