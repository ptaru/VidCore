import SwiftUI
import VidCoreEngine

struct VideoProcessingProfilesSection: View {
    @State private var profiles = Preferences.processingProfiles
    @Environment(\.presentSettingsSheet) private var presentSheet

    var body: some View {
        Section {
            if profiles.isEmpty {
                Text("No profiles. Every video uses the settings below.")
                    .foregroundStyle(.secondary)
            }
            ForEach($profiles) { $profile in
                HStack(alignment: .center, spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(profile.name)
                        Text(profile.ruleSummary)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Toggle("Enable \(profile.name)", isOn: $profile.isEnabled)
                        .labelsHidden()
                    Button {
                        move(profile.id, by: -1)
                    } label: {
                        Image(systemName: "chevron.up")
                            .frame(width: 14, height: 16)
                    }
                    .help("Check this rule earlier")
                    .accessibilityLabel("Move Up")
                    .disabled(profiles.first?.id == profile.id)
                    Button("Edit…") { edit(profile) }
                    Button {
                        profiles.removeAll { $0.id == profile.id }
                    } label: {
                        Image(systemName: "minus.circle")
                            .frame(width: 14, height: 16)
                    }
                    .help("Delete Profile")
                    .accessibilityLabel("Delete Profile")
                }
            }
            Button("Add Profile…") {
                edit(VideoProcessingProfile(name: "Profile \(profiles.count + 1)", settings: Preferences.processing))
            }
        } header: {
            Text("Profiles")
        } footer: {
            Text("Enabled profiles auto-apply when a video opens (first match wins). Disabled profiles remain available as manual presets in the player’s Processing popover.")
                .foregroundStyle(.secondary)
        }
        .onChange(of: profiles) { Preferences.setProcessingProfiles(profiles) }
    }

    private func edit(_ profile: VideoProcessingProfile) {
        presentSheet? {
            VideoProcessingProfileEditor(profile: profile) { edited in
                if let index = profiles.firstIndex(where: { $0.id == edited.id }) {
                    profiles[index] = edited
                } else {
                    profiles.append(edited)
                }
            }
        }
    }

    private func move(_ id: UUID, by offset: Int) {
        guard let index = profiles.firstIndex(where: { $0.id == id }),
              profiles.indices.contains(index + offset) else { return }
        profiles.swapAt(index, index + offset)
    }
}

private struct VideoProcessingProfileEditor: View {
    @State var profile: VideoProcessingProfile
    let onSave: (VideoProcessingProfile) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    TextField("Name", text: $profile.name)
                    Toggle("Apply automatically when rule matches", isOn: $profile.isEnabled)
                }

                if profile.isEnabled {
                    Section {
                        LabeledContent("Width") {
                            HStack {
                                TextField("Minimum", value: $profile.minimumWidth, format: .number)
                                Text("to")
                                TextField("Maximum", value: $profile.maximumWidth, format: .number)
                                Text("px")
                            }
                            .labelsHidden()
                        }
                        LabeledContent("Height") {
                            HStack {
                                TextField("Minimum", value: $profile.minimumHeight, format: .number)
                                Text("to")
                                TextField("Maximum", value: $profile.maximumHeight, format: .number)
                                Text("lines")
                            }
                            .labelsHidden()
                        }
                        LabeledContent("Frame Rate") {
                            HStack {
                                TextField("Minimum", value: $profile.minimumFrameRate, format: .number)
                                Text("to")
                                TextField("Maximum", value: $profile.maximumFrameRate, format: .number)
                                Text("fps")
                            }
                            .labelsHidden()
                        }
                        Picker("Dynamic Range", selection: $profile.dynamicRange) {
                            ForEach(VideoProcessingProfile.DynamicRange.allCases, id: \.self) { Text($0.label).tag($0) }
                        }
                        Picker("Bit Depth", selection: $profile.bitDepth) {
                            ForEach(VideoProcessingProfile.BitDepth.allCases, id: \.self) { Text($0.label).tag($0) }
                        }
                        TextField("Codec", text: $profile.codecs, prompt: Text("e.g. hevc, av1"))
                        TextField("Filename or Path Contains", text: $profile.pathKeywords, prompt: Text("e.g. Anime, DVD"))
                    } header: {
                        Text("Rule")
                    } footer: {
                        Text("Leave fields blank or 0 to match anything. \(profile.ruleSummary).")
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Section {
                        Text("Manual preset — select this profile from the player’s Processing popover.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }
                VideoProcessingControls(settings: $profile.settings)
            }
            .formStyle(.grouped)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Save") {
                    onSave(profile)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(profile.name.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            .padding()
        }
        .frame(width: 560, height: 620)
    }
}
