import WebKit
import XCTest
@testable import JeffopolyDeal

@MainActor
final class GameWebViewTests: XCTestCase, WKNavigationDelegate {
    private var coordinator: GameWebView.Coordinator!
    private var loadingChanges: [Bool] = []
    private var failures: [GameWebLoadFailure] = []
    private lazy var revealed = expectation(description: "Revealed the client")
    private var loaded: XCTestExpectation!
    private var loadedNavigation: WKNavigation?

    /// Run against an in-memory document without loading the site or a saved game.
    private func makeWebView(timeoutMilliseconds: Int? = nil, onOpen: (() -> Void)? = nil) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = self
        let view = host(onOpen: onOpen)
        coordinator = timeoutMilliseconds.map {
            GameWebView.Coordinator(view, firstRenderTimeoutMilliseconds: $0)
        } ?? view.makeCoordinator()
        return webView
    }

    private func host(onOpen: (() -> Void)? = nil) -> GameWebView {
        GameWebView(
            entryURL: URL(string: "https://example.invalid")!,
            reloadToken: 0, nearbyGames: [], pushToken: nil, pushDiagnostics: "",
            foregroundToken: 0, requestedGameCode: onOpen == nil ? nil : "TEST",
            onLoadingChanged: { [weak self] loading in
                self?.loadingChanges.append(loading)
                if !loading { self?.revealed.fulfill() }
            },
            onFailure: { [weak self] in self?.failures.append($0) },
            onGameContext: { _ in },
            onRequestedGameHandled: { onOpen?() }
        )
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        loadedNavigation = navigation
        loaded.fulfill()
    }

    private func loadDocument(_ start: () -> Void) async throws -> WKNavigation {
        loadedNavigation = nil
        loaded = expectation(description: "Loaded synthetic page")
        start()
        await fulfillment(of: [loaded], timeout: 10)
        return try XCTUnwrap(loadedNavigation)
    }

    private func pageHTML(_ content: String) -> String {
        """
            <div id="root">\(content)</div>
            <script>
                window.jeffopolyNative = {
                    setNearbyGames() {}, setPushDiagnostics() {}, setSafeAreaInsets() {},
                    openGame() { window.opened = true; }
                };
            </script>
            """
    }

    /// Forward the real navigation to the coordinator, bypassing the app's origin policy for about:blank.
    private func load(_ content: String, in webView: WKWebView) async throws -> WKNavigation {
        return try await loadDocument {
            let navigation = webView.loadHTMLString(pageHTML(content), baseURL: nil)
            coordinator.webView(webView, didStartProvisionalNavigation: navigation)
        }
    }

    func testStartPageNeedsNoGameAndLaterPlayDoesNotRearmCover() async throws {
        let webView = makeWebView()
        let navigation = try await load("<div class=startPage><div class=startPageContent></div></div>", in: webView)
        coordinator.webView(webView, didFinish: navigation)
        await fulfillment(of: [revealed], timeout: 3)
        _ = try await webView.evaluateJavaScript("""
            document.getElementById("root").innerHTML = '<div class="gamePage"><div class="loading"></div></div>';
            """)
        _ = try await webView.evaluateJavaScript("document.querySelector('.loading').className = 'lobby'")
        XCTAssertEqual(loadingChanges, [true, false])
    }

    func testRejoinKeepsCoverWhileBridgeDeliversAndBoardLoads() async throws {
        let opened = expectation(description: "Delivered openGame")
        let webView = makeWebView { opened.fulfill() }
        let navigation = try await load("", in: webView)
        coordinator.webView(webView, didFinish: navigation)
        await fulfillment(of: [opened], timeout: 3)
        let delivered = try await webView.evaluateJavaScript("window.opened")
        XCTAssertEqual(delivered as? Bool, true)
        XCTAssertEqual(loadingChanges, [true])

        _ = try await webView.evaluateJavaScript("""
            document.getElementById("root").innerHTML = '<div class="gamePage"><div class="loading">Connecting...</div></div>';
            """)
        _ = try await webView.evaluateJavaScript("document.querySelector('.loading').textContent = 'Loading...'")
        XCTAssertEqual(loadingChanges, [true])
        _ = try await webView.evaluateJavaScript("document.querySelector('.loading').className = 'gameHeader'")
        await fulfillment(of: [revealed], timeout: 3)
        XCTAssertEqual(loadingChanges, [true, false])
    }

    func testExpiredGameCanReturnToStartWithoutGameContext() async throws {
        let webView = makeWebView()
        let navigation = try await load("<div class=gamePage><div class=loading></div></div>", in: webView)
        coordinator.webView(webView, didFinish: navigation)
        _ = try await webView.evaluateJavaScript("""
            document.getElementById("root").innerHTML = '<div class="startPage"><div class="startPageContent"></div></div>';
            """)
        await fulfillment(of: [revealed], timeout: 3)
        XCTAssertEqual(loadingChanges, [true, false])
    }

    func testOldLoadCannotUncoverRetryAndConnectionErrorIsVisible() async throws {
        let webView = makeWebView()
        let first = try await load("<div class=gamePage><div class=loading></div></div>", in: webView)
        coordinator.webView(webView, didFinish: first)
        let retry = try await load("<div class=gamePage><div class=errorMessage></div><button>Back</button></div>", in: webView)
        coordinator.webView(webView, didFail: first, withError: URLError(.cancelled))
        XCTAssertEqual(loadingChanges, [true, true])
        coordinator.webView(webView, didFinish: retry)
        await fulfillment(of: [revealed], timeout: 3)
        XCTAssertEqual(loadingChanges, [true, true, false])
        XCTAssertTrue(failures.isEmpty)
    }

    func testOfflineFailureLiftsCoverAndReportsFailure() async throws {
        let webView = makeWebView()
        let navigation = try await load("", in: webView)
        coordinator.webView(
            webView, didFailProvisionalNavigation: navigation, withError: URLError(.notConnectedToInternet)
        )
        await fulfillment(of: [revealed], timeout: 3)
        XCTAssertEqual(loadingChanges, [true, false])
        XCTAssertEqual(failures, [.offline])
    }

    func testCancelledNavigationKeepsRejoinCoveredUntilRender() async throws {
        try await checkCancelledNavigation(renderBeforeCancellation: false)
    }

    func testCancelledNavigationRevealsRejoinThatRenderedWhileProvisional() async throws {
        try await checkCancelledNavigation(renderBeforeCancellation: true)
    }

    private func checkCancelledNavigation(renderBeforeCancellation: Bool) async throws {
        let webView = makeWebView()
        let first = try await load("<div class=gamePage><div class=loading></div></div>", in: webView)
        coordinator.webView(webView, didFinish: first)
        coordinator.webView(webView, didStartProvisionalNavigation: nil)

        // An invite arrives while the original document is still connecting.
        let opened = expectation(description: "Delivered to the covered page")
        coordinator.parent = host { opened.fulfill() }
        coordinator.pushInboundState(in: webView)
        let showLobby = "document.querySelector('.loading').className = 'lobby'"
        if renderBeforeCancellation {
            _ = try await webView.evaluateJavaScript(showLobby)
        }
        let openedEarly = try await webView.evaluateJavaScript("!!window.opened")
        XCTAssertEqual(openedEarly as? Bool, false)
        XCTAssertEqual(loadingChanges, [true, true])

        coordinator.webView(webView, didFailProvisionalNavigation: nil, withError: URLError(.cancelled))
        await fulfillment(of: [opened], timeout: 3)
        let delivered = try await webView.evaluateJavaScript("window.opened")
        XCTAssertEqual(delivered as? Bool, true)

        if !renderBeforeCancellation {
            XCTAssertEqual(loadingChanges, [true, true])
            _ = try await webView.evaluateJavaScript(showLobby)
        }
        await fulfillment(of: [revealed], timeout: 3)
        XCTAssertEqual(loadingChanges, [true, true, false])
        XCTAssertTrue(failures.isEmpty)
    }

    func testCancelledClientNavigationRestoresFinishedPageAndBridge() async throws {
        let webView = makeWebView()
        let first = try await load("<div class=startPage><div></div></div>", in: webView)
        coordinator.webView(webView, didFinish: first)
        await fulfillment(of: [revealed], timeout: 3)

        // The provisional request never replaces the live document.
        revealed = expectation(description: "Restored the prior page")
        coordinator.webView(webView, didStartProvisionalNavigation: nil)
        coordinator.webView(webView, didFailProvisionalNavigation: nil, withError: URLError(.cancelled))
        let opened = expectation(description: "Delivered to the restored bridge")
        coordinator.parent = host { opened.fulfill() }
        coordinator.pushInboundState(in: webView)
        await fulfillment(of: [revealed, opened], timeout: 3)
        let delivered = try await webView.evaluateJavaScript("window.opened")
        XCTAssertEqual(delivered as? Bool, true)
        XCTAssertEqual(loadingChanges, [true, false, true, false])
        XCTAssertTrue(failures.isEmpty)
    }

    func testCommittedCancellationCannotRestoreBridgeEvenAfterAnotherCancellation() async throws {
        let webView = makeWebView()
        let replacement = try await replaceFinishedPage(in: webView)

        // didFail itself establishes that the replacement passed the provisional stage.
        revealed = expectation(description: "Stopped loading the cancelled replacement")
        coordinator.webView(webView, didFail: replacement, withError: URLError(.cancelled))
        await fulfillment(of: [revealed], timeout: 3)
        try await assertNoBridgeDelivery(in: webView)

        try await cancelNextProvisionalNavigation(in: webView)
        XCTAssertEqual(loadingChanges, [true, false, true, false, true, false])
    }

    func testProvisionalCancellationAfterCommitCannotRestorePreviousBridge() async throws {
        let webView = makeWebView()
        let replacement = try await replaceFinishedPage(in: webView)
        let delegate: WKNavigationDelegate = coordinator
        delegate.webView?(webView, didCommit: replacement)

        // Another navigation interrupts the replacement before it finishes.
        try await cancelNextProvisionalNavigation(in: webView)
        XCTAssertEqual(loadingChanges, [true, false, true, true, false])
    }

    private func replaceFinishedPage(in webView: WKWebView) async throws -> WKNavigation {
        let first = try await load("<div class=startPage><div></div></div>", in: webView)
        coordinator.webView(webView, didFinish: first)
        await fulfillment(of: [revealed], timeout: 3)

        // Leave a callable bridge in the replacement without forwarding didFinish.
        let replacement = try await load("", in: webView)
        coordinator.parent = host { XCTFail("Consumed an invite using the previous page's identity") }
        return replacement
    }

    private func cancelNextProvisionalNavigation(in webView: WKWebView) async throws {
        revealed = expectation(description: "Stopped loading the provisional navigation")
        coordinator.webView(webView, didStartProvisionalNavigation: nil)
        coordinator.webView(webView, didFailProvisionalNavigation: nil, withError: URLError(.cancelled))
        await fulfillment(of: [revealed], timeout: 3)
        try await assertNoBridgeDelivery(in: webView)
        XCTAssertTrue(failures.isEmpty)
    }

    private func assertNoBridgeDelivery(in webView: WKWebView) async throws {
        coordinator.pushInboundState(in: webView)
        // Allow a queued readiness probe to complete before checking for its openGame call.
        let available = try await webView.evaluateJavaScript("typeof window.jeffopolyNative.openGame === 'function'")
        XCTAssertEqual(available as? Bool, true)
        let delivered = try await webView.evaluateJavaScript("!!window.opened")
        XCTAssertEqual(delivered as? Bool, false)
    }

    func testMissingNavigationObjectStillAllowsBridgeDelivery() async throws {
        let opened = expectation(description: "Delivered without a navigation object")
        let webView = makeWebView { opened.fulfill() }
        _ = try await loadDocument {
            coordinator.webView(webView, didStartProvisionalNavigation: nil)
            webView.loadHTMLString(pageHTML("<div class=startPage><div></div></div>"), baseURL: nil)
        }
        coordinator.webView(webView, didFinish: nil)
        await fulfillment(of: [revealed, opened], timeout: 3)
        let delivered = try await webView.evaluateJavaScript("window.opened")
        XCTAssertEqual(delivered as? Bool, true)
        XCTAssertEqual(loadingChanges, [true, false])
    }

    func testUnrecognizedMarkupFallsBackToWebContent() async throws {
        let webView = makeWebView(timeoutMilliseconds: 50)
        let navigation = try await load("<div class=unknown></div>", in: webView)
        let start = ContinuousClock.now
        coordinator.webView(webView, didFinish: navigation)
        XCTAssertEqual(loadingChanges, [true])
        await fulfillment(of: [revealed], timeout: 3)
        XCTAssertGreaterThanOrEqual(start.duration(to: .now), .milliseconds(40))
        XCTAssertEqual(loadingChanges, [true, false])
        XCTAssertTrue(failures.isEmpty)
    }

    func testRendererTerminationReloadsEntryAndWaitsForNewPage() async throws {
        let webView = makeWebView()
        let html = pageHTML("<div class=gamePage><div class=loading></div></div>")
        let entry = try XCTUnwrap(URL(string: "data:text/html;base64," + Data(html.utf8).base64EncodedString()))
        let first = try await loadDocument {
            coordinator.loadIfNeeded(entry, token: 0, in: webView)
        }
        coordinator.webView(webView, didFinish: first)
        let replacement = try await loadDocument {
            coordinator.webViewWebContentProcessDidTerminate(webView)
        }
        XCTAssertFalse(first === replacement)
        XCTAssertEqual(webView.url, entry)
        coordinator.webView(webView, didFinish: replacement)
        XCTAssertEqual(loadingChanges, [true, true])
        _ = try await webView.evaluateJavaScript("document.querySelector('.loading').className = 'gameHeader'")
        await fulfillment(of: [revealed], timeout: 3)
        XCTAssertEqual(loadingChanges, [true, true, false])
        XCTAssertTrue(failures.isEmpty)
    }
}
