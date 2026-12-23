import SwiftUI
import UIKit

struct CopyButton: View {
    var title = "Copy All"
    var copiedTitle = "Copied"
    let text: () -> String
    @State private var copied = false

    var body: some View {
        Button {
            UIPasteboard.general.string = text()
            copied = true
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(1))
                copied = false
            }
        } label: {
            Label(copied ? copiedTitle : title, systemImage: copied ? "checkmark" : "doc.on.doc")
        }
        .accessibilityLabel(copied ? copiedTitle : title)
    }
}
