import AppKit
import SwiftUI
import VidCoreEngine

struct AboutView: View {
    private var version: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "1.0"
        let build = info?["CFBundleVersion"] as? String ?? ""
        return build.isEmpty ? "Version \(short)" : "Version \(short) (\(build))"
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 6) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .frame(width: 72, height: 72)
                Text("VidCore").font(.title2.bold())
                Text(version).font(.callout).foregroundStyle(.secondary)
                Text("VidCore is free software distributed under the GNU Lesser General Public License v2.1 or later.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal)
                if let license = Bundle.main.url(forResource: "VidCore", withExtension: "txt") {
                    Button("GNU Lesser General Public License") { NSWorkspace.shared.open(license) }
                        .buttonStyle(.link)
                        .font(.caption)
                }
            }
            .padding(.vertical, 16)

            Divider()

            List {
                Section {
                    ForEach(Acknowledgement.all) { item in
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(alignment: .firstTextBaseline) {
                                Text(item.name).bold()
                                Text(item.version).foregroundStyle(.secondary)
                                Spacer()
                                Text(item.license).font(.caption).foregroundStyle(.secondary)
                            }
                            Text(item.role)
                                .font(.caption)
                                .fixedSize(horizontal: false, vertical: true)
                            Text(item.notice)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            HStack(spacing: 12) {
                                Link("Website", destination: item.homepage)
                                if let file = item.licenseFileURL {
                                    Button("Licence") { NSWorkspace.shared.open(file) }
                                        .buttonStyle(.link)
                                } else {
                                    Link("Licence", destination: item.licenseURL)
                                }
                            }
                            .font(.caption)
                        }
                        .padding(.vertical, 2)
                    }
                } header: {
                    Text("Acknowledgements")
                } footer: {
                    Text("Add-ons downloaded in Settings → Add-ons are installed with their own licence files.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .listStyle(.inset)
        }
        .frame(width: 440, height: 560)
    }
}
