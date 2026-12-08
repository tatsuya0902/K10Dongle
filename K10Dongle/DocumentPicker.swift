import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// ファイル選択を UIKit の UIDocumentPickerViewController で
/// 直接出すための橋渡し。
///
/// SwiftUI の fileImporter では、実機で「ピッカーは開いて
/// ファイルも見える (グレーアウトもしていない) のに、タップが
/// 選択に結びつかない」症状が出たため、表示と受け渡しを
/// UIKit 側に寄せた。対象形式は広く取り、形式が合っているかは
/// 選んだあとのアプリ側の検証で確かめる。
struct DocumentPicker: UIViewControllerRepresentable {
    var contentTypes: [UTType]
    var onPick: (URL) -> Void
    var onCancel: () -> Void

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(
            forOpeningContentTypes: contentTypes)
        picker.delegate = context.coordinator
        picker.allowsMultipleSelection = false
        return picker
    }

    func updateUIViewController(
        _ uiViewController: UIDocumentPickerViewController,
        context: Context
    ) {
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(onPick: onPick, onCancel: onCancel)
    }

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        private let onPick: (URL) -> Void
        private let onCancel: () -> Void

        init(onPick: @escaping (URL) -> Void, onCancel: @escaping () -> Void) {
            self.onPick = onPick
            self.onCancel = onCancel
        }

        func documentPicker(
            _ controller: UIDocumentPickerViewController,
            didPickDocumentsAt urls: [URL]
        ) {
            if let url = urls.first {
                onPick(url)
            }
        }

        func documentPickerWasCancelled(
            _ controller: UIDocumentPickerViewController
        ) {
            onCancel()
        }
    }
}
