import AnytypeCore
import Combine
import Services
import UIKit
import WebKit
import XCTest
@testable import Anytype

final class LatexEditorNativeQATests: XCTestCase {
    @MainActor
    func testExistingEditorBlockRenderReopenAndUpdate() async throws {
        let oldFlag = FeatureFlags.renderLatexBlocks
        FeatureFlags.update(key: .renderLatexBlocks, value: true)
        defer { FeatureFlags.update(key: .renderLatexBlocks, value: oldFlag) }

        let first = #"\frac{a}{b}"#
        let second = #"\sum_{k=1}^{n}k"# + String(repeating: "+x", count: 100)
        let document = SyntheticLatexDocument()
        let reload = SyntheticEditorReload()
        let blockInfo = document.putFormula(first)
        guard case let .embed(block) = blockInfo.content else {
            return XCTFail("Synthetic fixture must be an existing embed block")
        }
        let model = EmbedBlockViewModel(info: blockInfo, blockContent: block, document: document, collectionController: reload)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousWindow = scene.windows.first(where: { $0.isKeyWindow })
        let window = UIWindow(windowScene: scene)
        let controller = UIViewController()
        window.rootViewController = controller
        window.windowLevel = .alert + 1
        window.backgroundColor = .systemBackground
        window.overrideUserInterfaceStyle = .light
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            previousWindow?.makeKey()
        }

        let mount = { (width: CGFloat) -> UIView in
            let content = model.makeContentConfiguration(maxWidth: width).makeContentView()
            content.translatesAutoresizingMaskIntoConstraints = false
            controller.view.addSubview(content)
            NSLayoutConstraint.activate([
                content.widthAnchor.constraint(equalToConstant: width),
                content.centerXAnchor.constraint(equalTo: controller.view.centerXAnchor),
                content.topAnchor.constraint(equalTo: controller.view.safeAreaLayoutGuide.topAnchor, constant: 24),
                content.heightAnchor.constraint(equalToConstant: 300)
            ])
            controller.view.layoutIfNeeded()
            return content
        }

        let width: CGFloat = UIDevice.current.userInterfaceIdiom == .pad ? 650 : 320
        let host = mount(width)
        let rendered = try await waitForFormula(first, in: host)
        try await assertLocalResources(rendered)
        let lightColor = try await rendered.evaluateJavaScript("getComputedStyle(document.getElementById('formula')).color") as? String
        let attachment = XCTAttachment(image: try await rendered.takeSnapshot(configuration: nil))
        attachment.name = "editor-formula-light"
        attachment.lifetime = .keepAlways
        add(attachment)

        host.removeFromSuperview()
        try await Task.sleep(for: .milliseconds(300))
        let reopened = mount(width)
        _ = try await waitForFormula(first, in: reopened)
        reopened.removeFromSuperview()

        let changed = expectation(description: "Existing embed block update reconfigures editor row")
        reload.onReconfigure = { changed.fulfill() }
        _ = document.putFormula(second)
        await fulfillment(of: [changed], timeout: 5)
        reload.onReconfigure = nil

        window.overrideUserInterfaceStyle = .dark
        let darkHost = mount(width)
        let darkView = try await waitForFormula(second, in: darkHost)
        try await assertLocalResources(darkView)
        let darkColor = try await darkView.evaluateJavaScript("getComputedStyle(document.getElementById('formula')).color") as? String
        XCTAssertNotNil(lightColor)
        XCTAssertNotNil(darkColor)
        XCTAssertNotEqual(lightColor, darkColor)
        let scrollable = try await darkView.evaluateJavaScript("document.getElementById('formula').scrollWidth > document.getElementById('formula').clientWidth")
        XCTAssertEqual(scrollable as? Bool, true)
        let darkAttachment = XCTAttachment(image: try await darkView.takeSnapshot(configuration: nil))
        darkAttachment.name = "editor-formula-dark-wide"
        darkAttachment.lifetime = .keepAlways
        add(darkAttachment)
        darkHost.removeFromSuperview()

        FeatureFlags.update(key: .renderLatexBlocks, value: false)
        let disabled = mount(width)
        try await Task.sleep(for: .seconds(1))
        XCTAssertNil(findWebView(in: disabled), "Feature flag off must retain placeholder without rendering")
        disabled.removeFromSuperview()
    }

    @MainActor
    private func waitForFormula(_ formula: String, in view: UIView) async throws -> WKWebView {
        for _ in 0..<120 {
            if let webView = findWebView(in: view),
               let annotation = try? await webView.evaluateJavaScript("document.querySelector('#formula annotation')?.textContent"),
               annotation as? String == formula,
               webView.bounds.height > 1 {
                return webView
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTFail("The real editor embed view never rendered the expected source")
        throw NSError(domain: "LatexNativeQA", code: 1)
    }

    @MainActor
    private func findWebView(in view: UIView) -> WKWebView? {
        if let webView = view as? WKWebView { return webView }
        for subview in view.subviews {
            if let webView = findWebView(in: subview) { return webView }
        }
        return nil
    }

    @MainActor
    private func assertLocalResources(_ webView: WKWebView) async throws {
        XCTAssertEqual(webView.url?.isFileURL, true)
        let externalCount = try await webView.evaluateJavaScript("performance.getEntriesByType('resource').filter(e => /^https?:/.test(e.name)).length")
        XCTAssertEqual((externalCount as? NSNumber)?.intValue, 0)
        let policy = try await webView.evaluateJavaScript("document.querySelector('meta[http-equiv=Content-Security-Policy]').content")
        XCTAssertTrue((policy as? String)?.contains("connect-src 'none'") == true)
        let math = try await webView.evaluateJavaScript("document.querySelectorAll('#formula math').length")
        XCTAssertEqual((math as? NSNumber)?.intValue, 1)
    }
}

private final class SyntheticLatexDocument: BaseDocumentProtocol, @unchecked Sendable {
    let infoContainer: any InfoContainerProtocol = InfoContainer()
    let detailsStorage = ObjectDetailsStorage()
    var children: [BlockInformation] { infoContainer.get(id: "synthetic-formula").map { [$0] } ?? [] }
    let parsedProperties = ParsedProperties.empty
    let objectId = "synthetic-qa-page"
    let spaceId = "synthetic-qa-space"
    let isLocked = true
    let isEmpty = false
    let isOpened = true
    let mode = DocumentMode.handling
    let details: ObjectDetails? = nil
    var permissions: ObjectPermissions { ObjectPermissions() }
    let syncStatus: SpaceSyncStatus? = nil
    private let events = PassthroughSubject<[BaseDocumentUpdate], Never>()

    var syncPublisher: AnyPublisher<[BaseDocumentUpdate], Never> { events.eraseToAnyPublisher() }

    func subscibeFor(update: [BaseDocumentUpdate]) -> AnyPublisher<[BaseDocumentUpdate], Never> {
        events.filter { emitted in emitted.contains(where: update.contains) }.eraseToAnyPublisher()
    }

    @discardableResult
    func putFormula(_ formula: String) -> BlockInformation {
        var block = BlockLatex()
        block.text = formula
        block.processor = .latex
        let info = BlockInformation(id: "synthetic-formula", content: .embed(block), backgroundColor: nil,
                                    horizontalAlignment: .center, childrenIds: [],
                                    configurationData: BlockInformationMetadata(backgroundColor: nil), fields: [:])
        infoContainer.add(info)
        events.send([.block(blockId: info.id)])
        return info
    }

    @MainActor func open() async throws {}
    @MainActor func update() async throws {}
    @MainActor func close() async throws {}
}

@MainActor
private final class SyntheticEditorReload: EditorCollectionReloadable {
    var onReconfigure: (() -> Void)?
    func reconfigure(items: [EditorItem]) {
        let callback = onReconfigure
        onReconfigure = nil
        callback?()
    }
    func itemDidChangeFrame(item: EditorItem) {}
    func scrollToItem(_ item: EditorItem) {}
    func scrollToTopBlock(blockId: String) {}
    func scrollToTextViewIfNotVisible(textView: UITextView) {}
    func textBlockDidBeginEditing(firstResponderView: UIView) {}
    func textBlockWillBeginEditing() {}
    func blockDidFinishEditing() {}
}
