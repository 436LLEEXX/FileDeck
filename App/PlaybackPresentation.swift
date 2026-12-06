import SwiftUI
import UIKit

extension View {
    /// A dedicated UIKit full-screen host owns rotation and has no sheet dismissal gesture.
    func videoPlayer<Item: Identifiable>(item: Binding<Item?>,
                                       media: (Item) -> (url: URL, title: String)) -> some View {
        background {
            PlaybackPresenter(media: item.wrappedValue.map(media), onClose: { item.wrappedValue = nil })
                .allowsHitTesting(false)
        }
    }
}

private struct PlaybackPresenter: UIViewControllerRepresentable {
    let media: (url: URL, title: String)?
    let onClose: () -> Void

    func makeUIViewController(context: Context) -> PlaybackAnchor { PlaybackAnchor() }

    func updateUIViewController(_ anchor: PlaybackAnchor, context: Context) {
        anchor.media = media
        anchor.onClose = onClose
        // Present after SwiftUI finishes updating the underlying screen.
        if media != nil {
            Task { @MainActor [weak anchor] in anchor?.presentPlayback() }
        }
    }
}

private final class PlaybackAnchor: UIViewController {
    var media: (url: URL, title: String)?
    var onClose: (() -> Void)?
    private weak var playback: PlaybackHost?

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        presentPlayback()
    }

    func presentPlayback() {
        guard playback == nil, let media, let scene = viewIfLoaded?.window?.windowScene else { return }
        let screen = BTPlayerScreen(url: media.url, title: media.title, close: { [weak self] in
            self?.closePlayback()
        }, setLandscape: { [weak self] landscape in
            self?.playback?.rotate(landscape: landscape)
        })
        let host = PlaybackHost(rootView: screen, initialOrientation: Self.orientation(of: scene))
        host.modalPresentationStyle = .fullScreen
        host.isModalInPresentation = true
        playback = host
        present(host, animated: true)
    }

    private func closePlayback() {
        guard let host = playback, !host.isBeingDismissed else { return }
        let scene = host.view.window?.windowScene
        let restore = host.requestedOrientation != nil ? host.initialOrientation : nil
        media = nil
        onClose?()
        host.dismiss(animated: true) { [weak self, weak scene] in
            self?.playback = nil
            if let restore, let scene, restore != .unknown, restore != Self.orientation(of: scene) {
                scene.requestGeometryUpdate(.iOS(interfaceOrientations: UIInterfaceOrientationMask(rawValue: 1 << restore.rawValue)))
            }
        }
    }

    private static func orientation(of scene: UIWindowScene) -> UIInterfaceOrientation {
        if #available(iOS 26.0, *) { return scene.effectiveGeometry.interfaceOrientation }
        return scene.interfaceOrientation
    }
}

private final class PlaybackHost: UIHostingController<BTPlayerScreen> {
    let initialOrientation: UIInterfaceOrientation
    private(set) var requestedOrientation: UIInterfaceOrientationMask?

    init(rootView: BTPlayerScreen, initialOrientation: UIInterfaceOrientation) {
        self.initialOrientation = initialOrientation
        super.init(rootView: rootView)
    }

    @MainActor required dynamic init?(coder aDecoder: NSCoder) { return nil }

    override var supportedInterfaceOrientations: UIInterfaceOrientationMask {
        requestedOrientation ?? .allButUpsideDown
    }

    override var preferredInterfaceOrientationForPresentation: UIInterfaceOrientation {
        initialOrientation == .unknown ? .portrait : initialOrientation
    }

    func rotate(landscape: Bool) {
        guard let scene = view.window?.windowScene else { return }
        let mask: UIInterfaceOrientationMask = landscape ? .landscape : .portrait
        requestedOrientation = mask
        setNeedsUpdateOfSupportedInterfaceOrientations()
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { [weak self] error in
            dlog("[player] 屏幕方向切换失败：\(error.localizedDescription)")
            self?.requestedOrientation = nil
            self?.setNeedsUpdateOfSupportedInterfaceOrientations()
        }
    }
}
