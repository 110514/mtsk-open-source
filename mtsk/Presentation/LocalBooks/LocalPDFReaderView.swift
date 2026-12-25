import PDFKit
import SwiftUI
import UIKit

struct LocalPDFReader: UIViewRepresentable {
    let document: PDFDocument
    let pageIndex: Int
    let background: UIColor
    let onToggleChrome: () -> Void
    let onPage: (Int) -> Void
    func makeCoordinator() -> Coordinator { Coordinator(onPage: onPage, onToggleChrome: onToggleChrome) }
    func makeUIView(context: Context) -> PDFView {
        let view = PDFView()
        view.autoScales = true
        view.displayMode = .singlePageContinuous
        view.displayDirection = .vertical
        view.backgroundColor = background
        view.document = document
        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.tap(_:)))
        tap.cancelsTouchesInView = false
        tap.delegate = context.coordinator
        view.addGestureRecognizer(tap)
        context.coordinator.token = NotificationCenter.default.addObserver(forName: .PDFViewPageChanged, object: view, queue: .main) { [weak view, weak coordinator = context.coordinator] _ in
            guard let view, let page = view.currentPage, let document = view.document else { return }
            coordinator?.onPage(document.index(for: page))
        }
        return view
    }
    func updateUIView(_ view: PDFView, context: Context) {
        context.coordinator.onPage = onPage
        context.coordinator.onToggleChrome = onToggleChrome
        view.backgroundColor = background
        if let current = view.currentPage, document.index(for: current) == pageIndex { return }
        if let page = document.page(at: pageIndex) { view.go(to: page) }
    }
    static func dismantleUIView(_ view: PDFView, coordinator: Coordinator) {
        if let token = coordinator.token { NotificationCenter.default.removeObserver(token) }
    }
    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var onToggleChrome: () -> Void
        var onPage: (Int) -> Void
        var token: NSObjectProtocol?
        init(onPage: @escaping (Int) -> Void, onToggleChrome: @escaping () -> Void) {
            self.onPage = onPage; self.onToggleChrome = onToggleChrome
        }
        @objc func tap(_ recognizer: UITapGestureRecognizer) {
            guard let view = recognizer.view else { return }
            let x = recognizer.location(in: view).x / max(view.bounds.width, 1)
            if x >= 0.3 && x <= 0.7 { onToggleChrome() }
        }
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
    }
}
