import OSLog
import SwiftUI
import WebKit

/// Why a load stopped, in terms the shell can put in front of a player.
enum GameWebLoadFailure: Equatable {
    case offline
    case unreachable(String)

    /// Returns nil for the cancellation WebKit reports when we deliberately stop
    /// a navigation ourselves, which is not a failure the player should see.
    init?(_ error: Error) {
        let error = error as NSError

        let isOurOwnCancellation = (error.domain == NSURLErrorDomain && error.code == NSURLErrorCancelled)
            || (error.domain == "WebKitErrorDomain" && error.code == 102)
        if isOurOwnCancellation { return nil }

        let offlineCodes = [
            NSURLErrorNotConnectedToInternet,
            NSURLErrorDataNotAllowed,
            NSURLErrorInternationalRoamingOff,
            NSURLErrorNetworkConnectionLost,
        ]
        if error.domain == NSURLErrorDomain, offlineCodes.contains(error.code) {
            self = .offline
        } else {
            self = .unreachable(error.localizedDescription)
        }
    }

    var title: String {
        switch self {
        case .offline: "You're Offline"
        case .unreachable: "Can't Reach the Game"
        }
    }

    var message: String {
        switch self {
        case .offline:
            "Jeffopoly Deal needs an internet connection to play. Check your connection and try again."
        case .unreachable(let detail):
            detail
        }
    }
}

/// Hosts the shared React gameplay client.
///
/// Navigation is pinned to the gameplay surface: the client leaving it is how it
/// hands control back to the shell, and any other link opens in the system
/// browser instead of silently replacing the game.
struct GameWebView: UIViewRepresentable {
    let entryURL: URL
    /// Changing this re-loads the entry URL; the retry button bumps it.
    let reloadToken: Int
    /// Games found on the local network, pushed into the client's start page.
    let nearbyGames: [NearbyGamesService.NearbyGame]
    /// APNs token, which only the shell can hold. The client registers it.
    let pushToken: String?
    /// Why push is or is not working on this device, reported onward for support.
    let pushDiagnostics: String
    /// Bumped when the app returns to the foreground, so the client can check a
    /// connection that iOS may have frozen or killed while suspended.
    let foregroundToken: Int
    /// A game a notification tap asked for, if any.
    let requestedGameCode: String?
    let onLoadingChanged: (Bool) -> Void
    let onFailure: (GameWebLoadFailure) -> Void
    let onGameContext: (GameBridge.GameContext) -> Void
    /// Called once a requested game has been handed to the client.
    let onRequestedGameHandled: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.allowsInlineMediaPlayback = true
        configuration.mediaTypesRequiringUserActionForPlayback = []
        // A persistent data store keeps the client's own localStorage across
        // launches, matching how the same code behaves in a browser.
        configuration.websiteDataStore = .default()
        configuration.userContentController.add(
            context.coordinator.bridge,
            name: GameBridge.handlerName
        )

        let webView = KeyboardAccessoryFreeWebView(frame: .zero, configuration: configuration)
        // Distinguishes app traffic from browser and PWA traffic in server-side
        // telemetry, which otherwise cannot tell them apart now that both reach
        // the hub through the same JavaScript client.
        webView.configuration.applicationNameForUserAgent = GameWebURL.userAgentSuffix
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        webView.allowsBackForwardNavigationGestures = false
        webView.allowsLinkPreview = false
        webView.scrollView.bounces = false
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.scrollView.backgroundColor = .clear

        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        context.coordinator.parent = self
        context.coordinator.loadIfNeeded(entryURL, token: reloadToken, in: webView)
        context.coordinator.pushInboundState(in: webView)
        // Insets are not final on the first pass; catch the settled values.
        DispatchQueue.main.async { context.coordinator.refreshSafeArea(in: webView) }
    }

    static func dismantleUIView(_ webView: WKWebView, coordinator: Coordinator) {
        webView.configuration.userContentController.removeScriptMessageHandler(
            forName: GameBridge.handlerName
        )
        webView.stopLoading()
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        var parent: GameWebView

        /// Owned here so it lives exactly as long as the web view it serves.
        let bridge: GameBridge
        private let haptics = HapticEngine()

        /// Give each load its own identity even when WebKit passes nil for
        /// WKNavigation. A finished page can still receive bridge inputs, and
        /// its asynchronous callbacks cannot affect the next page.
        private final class PageLoad {
            let navigation: WKNavigation?
            var canReveal = false

            init(_ navigation: WKNavigation?) { self.navigation = navigation }
        }

        private let firstRenderTimeoutMilliseconds: Int
        private var loaded: (url: URL, token: Int)?
        private var currentLoad: PageLoad?
        private var finishedLoad: PageLoad?
        private var pushedNearbyGames: String?
        private var pushedPushToken: String?
        private var pushedDiagnostics: String?
        private var pushedSafeArea: String?
        private var pushedForegroundToken: Int?
        private var pushedGameCode: String?
        private var inboundRetries = 0
        private var reportedInboundGiveUp = false

        init(_ parent: GameWebView, firstRenderTimeoutMilliseconds: Int = 10_000) {
            self.parent = parent
            self.firstRenderTimeoutMilliseconds = firstRenderTimeoutMilliseconds
            self.bridge = GameBridge(haptics: haptics)
            super.init()
            haptics.prepare()
            bridge.onGameContext = { [weak self] context in
                self?.parent.onGameContext(context)
            }
        }

        // MARK: - Loading

        /// `url` is where gameplay *starts*, not a binding. Once loaded, the web
        /// client owns navigation — re-loading because the shell learned the
        /// resolved game code would drop the player out of the game they just
        /// created. Only an explicit retry (a new token) reloads.
        func loadIfNeeded(_ url: URL, token: Int, in webView: WKWebView) {
            guard let loaded else {
                startLoad(url, token: token, in: webView)
                return
            }
            guard loaded.token != token else { return }
            startLoad(url, token: token, in: webView)
        }

        private static let log = Logger(subsystem: "net.steinbok.jeffopolydeal", category: "webview")

        private func startLoad(_ url: URL, token: Int, in webView: WKWebView) {
            Self.log.debug("loading game client")
            loaded = (url, token)
            finishedLoad = nil
            resetPushedState()
            parent.onLoadingChanged(true)
            currentLoad = PageLoad(webView.load(URLRequest(url: url)))
        }

        /// A fresh page knows none of what we told the last one.
        private func resetPushedState() {
            pushedNearbyGames = nil
            pushedPushToken = nil
            pushedDiagnostics = nil
            pushedSafeArea = nil
            pushedForegroundToken = nil
            pushedGameCode = nil
            inboundRetries = 0
            reportedInboundGiveUp = false
        }

        // MARK: - Inbound state

        /// Hands the client everything only the shell can know. Each value is
        /// sent once per change, so a re-render never replays a notification tap
        /// or re-registers a token that has not moved.
        func pushInboundState(in webView: WKWebView) {
            guard let page = finishedLoad, page === currentLoad else { return }

            // The client installs window.jeffopolyNative from a module script,
            // which is deferred and so has usually not run when didFinish fires.
            // Anything sent before then went nowhere: the optional call was a
            // silent no-op and the value was marked delivered regardless. Wait
            // for the client to exist, then send, and only record what landed.
            webView.evaluateJavaScript("typeof window.jeffopolyNative === 'object'") { [weak self] ready, _ in
                guard let self, self.currentLoad === page else { return }
                guard (ready as? Bool) == true else {
                    self.scheduleInboundRetry(in: webView)
                    return
                }
                self.deliverInboundState(in: webView)
            }
        }

        /// The module had not run yet. Try again shortly rather than dropping
        /// state on the floor.
        private func scheduleInboundRetry(in webView: WKWebView) {
            guard inboundRetries < 40 else {
                // Ten seconds without the client appearing means something is
                // badly wrong. Say so loudly: this failing quietly is exactly
                // what made the push-token loss so hard to find.
                if !reportedInboundGiveUp {
                    reportedInboundGiveUp = true
                    Self.log.error(
                        "inbound bridge never became ready; nearby games, push token and deep links will not reach the client")
                }
                return
            }
            if inboundRetries == 1 {
                Self.log.notice("inbound bridge not ready yet; retrying")
            }
            inboundRetries += 1
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self, weak webView] in
                guard let self, let webView else { return }
                self.pushInboundState(in: webView)
            }
        }

        private func deliverInboundState(in webView: WKWebView) {
            if let json = encode(parent.nearbyGames), json != pushedNearbyGames {
                pushedNearbyGames = json
                call("setNearbyGames(\(json))", in: webView)
            }

            if let token = parent.pushToken, token != pushedPushToken {
                pushedPushToken = token
                Self.log.info("handing APNs token to the client, length \(token.count, privacy: .public)")
                call("setPushToken(\(quoted(token)))", in: webView)
            }

            // env(safe-area-inset-*) reads 0 on the client's first layout and
            // only corrects afterwards, which is too late for anything sized
            // once. Measure it here, where it is already known, and hand it over.
            let insets = webView.window?.safeAreaInsets ?? webView.safeAreaInsets
            let safeArea = "{\"top\":\(Int(insets.top)),\"bottom\":\(Int(insets.bottom))}"
            if safeArea != pushedSafeArea, insets.bottom > 0 || insets.top > 0 {
                pushedSafeArea = safeArea
                Self.log.info("pushing safe area \(safeArea, privacy: .public)")
                webView.evaluateJavaScript("JSON.stringify({api:typeof window.jeffopolyNative, fn:typeof (window.jeffopolyNative||{}).setSafeAreaInsets, v:document.documentElement.style.getPropertyValue('--native-safe-bottom')})") { v, _ in
                    Self.log.info("VERIFY \(String(describing: v), privacy: .public)")
                }
                call("setSafeAreaInsets(\(safeArea))", in: webView)
            }

            if parent.pushDiagnostics != pushedDiagnostics {
                pushedDiagnostics = parent.pushDiagnostics
                call("setPushDiagnostics(\(quoted(parent.pushDiagnostics)))", in: webView)
            }

            if parent.foregroundToken != pushedForegroundToken {
                let isFirst = pushedForegroundToken == nil
                pushedForegroundToken = parent.foregroundToken
                // The first value is just the launch state, not a return.
                if !isFirst { call("setLifecycle(\"active\")", in: webView) }
            }

            if let code = parent.requestedGameCode, code != pushedGameCode {
                pushedGameCode = code
                call("openGame(\(quoted(code)))", in: webView)
                parent.onRequestedGameHandled()
            }
        }

        private func encode(_ games: [NearbyGamesService.NearbyGame]) -> String? {
            let payload = games.map { ["gameCode": $0.gameCode, "hostName": $0.hostName] }
            guard let data = try? JSONSerialization.data(withJSONObject: payload) else { return nil }
            return String(data: data, encoding: .utf8)
        }

        /// JSON-encodes a string so a stray quote cannot break out of the call.
        private func quoted(_ value: String) -> String {
            guard let data = try? JSONSerialization.data(withJSONObject: [value]),
                  let json = String(data: data, encoding: .utf8)
            else { return "\"\"" }
            return String(json.dropFirst().dropLast())
        }

        private func call(_ expression: String, in webView: WKWebView) {
            webView.evaluateJavaScript("window.jeffopolyNative?.\(expression)")
        }

        // MARK: - Navigation policy

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
        ) {
            // Sub-frames are the client's own business; only police the main frame
            // and new-window navigations (where targetFrame is nil).
            if let targetFrame = navigationAction.targetFrame, !targetFrame.isMainFrame {
                decisionHandler(.allow)
                return
            }

            guard let url = navigationAction.request.url else {
                decisionHandler(.cancel)
                return
            }

            // The client owns everything on our origin now, start page included.
            guard GameWebURL.isSameOrigin(url) else {
                decisionHandler(.cancel)
                openExternally(url)
                return
            }
            decisionHandler(.allow)
        }

        func webView(
            _ webView: WKWebView,
            createWebViewWith configuration: WKWebViewConfiguration,
            for navigationAction: WKNavigationAction,
            windowFeatures: WKWindowFeatures
        ) -> WKWebView? {
            // target="_blank" has no window to open into; send it to Safari.
            if let url = navigationAction.request.url {
                openExternally(url)
            }
            return nil
        }

        private func openExternally(_ url: URL) {
            guard let scheme = url.scheme?.lowercased(), ["http", "https", "mailto"].contains(scheme) else { return }
            UIApplication.shared.open(url)
        }

        // MARK: - Load lifecycle

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            currentLoad = PageLoad(navigation)
            parent.onLoadingChanged(true)
        }

        func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
            guard let page = currentLoad, navigation === page.navigation else { return }
            // The previous document is gone, even if this load never finishes.
            finishedLoad = nil
        }

        /// Safe-area insets are not final at didFinish, so push again once the
        /// layout settles. Goes through pushInboundState, not straight to
        /// delivery: the client may still not exist, and bypassing that check
        /// is how inbound values get dropped silently.
        func refreshSafeArea(in webView: WKWebView) {
            pushInboundState(in: webView)
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            guard let page = currentLoad, navigation === page.navigation else { return }
            finishedLoad = page
            resetPushedState()
            pushInboundState(in: webView)

            // Navigation can finish before React mounts or RejoinGame returns.
            // Keep delivering bridge inputs (including openGame) under the cover.
            // A retry or renderer restart supersedes the old document's result.
            webView.callAsyncJavaScript(
                Self.waitForFirstRender,
                arguments: ["timeoutMilliseconds": firstRenderTimeoutMilliseconds],
                in: nil, in: .defaultClient
            ) { [weak self] _ in
                // This page may finish rendering during a provisional navigation
                // and become current again if that navigation is cancelled.
                page.canReveal = true
                guard let self, self.currentLoad === page else { return }
                self.parent.onLoadingChanged(false)
            }
        }

        /// GamePage renders a direct .loading child until the player and board
        /// are ready. StartPage (including an expired session) and connection
        /// errors are usable immediately. Observe just this document's first
        /// render, with a fallback if the independently deployed markup changes.
        private static let waitForFirstRender = """
            const root = document.getElementById("root");
            if (!root) return;
            await new Promise(resolve => {
                const observer = new MutationObserver(check);
                const timeout = setTimeout(finish, timeoutMilliseconds);
                function finish() {
                    observer.disconnect();
                    clearTimeout(timeout);
                    resolve();
                }
                function check() {
                    const page = root.querySelector(".startPage, .gamePage");
                    if (page?.firstElementChild && !page.querySelector(":scope > .loading")) finish();
                }
                observer.observe(root, { subtree: true, childList: true, attributeFilter: ["class"] });
                check();
            });
            """

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            report(error, for: navigation)
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            report(error, for: navigation, restoringIn: webView)
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            // The renderer was jettisoned, usually under memory pressure. Reload
            // rather than leaving the player staring at a blank game.
            guard let loaded else { return }
            startLoad(loaded.url, token: loaded.token, in: webView)
        }

        private func report(_ error: Error, for navigation: WKNavigation?, restoringIn webView: WKWebView? = nil) {
            guard let page = currentLoad, navigation === page.navigation else { return }
            // didFail also establishes a commit if we missed didCommit.
            if webView == nil { finishedLoad = nil }
            let failure = GameWebLoadFailure(error)
            if failure == nil, let webView, let restored = finishedLoad {
                // A cancelled provisional navigation leaves the previous document
                // running. Resume its bridge even if its first render is pending.
                currentLoad = restored
                pushInboundState(in: webView)
                guard restored.canReveal else { return }
            } else {
                currentLoad = nil
            }
            parent.onLoadingChanged(false)
            if let failure { parent.onFailure(failure) }
        }
    }
}
