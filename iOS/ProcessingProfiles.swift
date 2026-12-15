import VidCoreEngine
import SwiftUI

@MainActor
@Observable
final class ProcessingProfiles {
    var items: [VideoProcessingProfile] = load("processingProfiles") ?? [] {
        didSet { save(items, key: "processingProfiles") }
    }
    var fallback: VideoProcessingSettings = load("defaultProcessing") ?? .init() {
        didSet { save(fallback, key: "defaultProcessing") }
    }

    func settings(for info: VideoInfo, file: URL) -> VideoProcessingSettings {
        profile(for: info, file: file)?.settings ?? fallback
    }

    func profile(for info: VideoInfo, file: URL) -> VideoProcessingProfile? {
        let context = VideoProcessingProfile.MatchContext(info: info, url: file)
        return items.first { $0.isEnabled && $0.matches(context) }
    }

    private static func load<T: Decodable>(_ key: String) -> T? {
        guard let data = UserDefaults.standard.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    private func save<T: Encodable>(_ value: T, key: String) {
        if let data = try? JSONEncoder().encode(value) { UserDefaults.standard.set(data, forKey: key) }
    }
}

struct ProfileEditor: View {
    @Bindable var profiles: ProcessingProfiles
    let player: MediaPlayer
    @State private var newProfileName = ""
    @State private var editingProfile: EditingProfile?
    @State private var isEditingProfile = false

    private struct EditingProfile {
        var profile: VideoProcessingProfile
        let isNew: Bool
    }

    var body: some View {
        Form {
            Section {
                Button("Use Current Picture as Default") {
                    profiles.fallback = player.pictureAdjustments.processing
                }
                Button("Apply Default to Current Picture") {
                    player.pictureAdjustments.processing = profiles.fallback
                }
                TextField("Profile name", text: $newProfileName)
                    .textInputAutocapitalization(.words)
                Button("Save Current Picture as Profile") {
                    saveCurrentPictureAsProfile()
                }
                .disabled(newProfileName.trimmingCharacters(in: .whitespaces).isEmpty)
            } header: {
                Text("Current Processing")
            } footer: {
                Text("Use the current picture’s processing as the default, or apply the default to it now. Profiles apply when their rule matches or when chosen from the player’s Processing panel.")
            }
            Section {
                if profiles.items.isEmpty {
                    Text("No profiles yet.").foregroundStyle(.secondary)
                }
                ForEach($profiles.items) { $item in
                    HStack(alignment: .center, spacing: 12) {
                        Button {
                            beginEditing(item)
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.name)
                                    .foregroundStyle(.primary)
                                Text(item.ruleSummary)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        Toggle("Enable \(item.name)", isOn: $item.isEnabled)
                            .labelsHidden()
                            .accessibilityLabel("Enable \(item.name)")
                    }
                }
                .onDelete { profiles.items.remove(atOffsets: $0) }
                .onMove { profiles.items.move(fromOffsets: $0, toOffset: $1) }
                Button {
                    beginEditing(
                        VideoProcessingProfile(
                            name: "Profile \(profiles.items.count + 1)",
                            settings: profiles.fallback),
                        isNew: true)
                } label: {
                    Label("Add Profile", systemImage: "plus")
                }
            } header: {
                Text("Profiles")
            } footer: {
                Text("Tap a profile to edit it. Swipe left to delete, or tap Edit to reorder and delete. Enabled profiles apply automatically when a file opens (first match wins); disabled profiles remain manual presets in the player’s Processing panel.")
            }
        }
        .navigationTitle("Profiles")
        .toolbar { EditButton() }
        .navigationDestination(isPresented: $isEditingProfile) {
            if let editingProfile {
                ProcessingProfileForm(
                    profile: editingProfile.profile,
                    isNew: editingProfile.isNew,
                    player: player
                ) { saved in
                    save(saved)
                }
            }
        }
    }

    private func beginEditing(_ profile: VideoProcessingProfile, isNew: Bool = false) {
        editingProfile = EditingProfile(profile: profile, isNew: isNew)
        isEditingProfile = true
    }

    private func save(_ profile: VideoProcessingProfile) {
        if let index = profiles.items.firstIndex(where: { $0.id == profile.id }) {
            profiles.items[index] = profile
        } else {
            profiles.items.append(profile)
        }
    }

    private func saveCurrentPictureAsProfile() {
        let name = newProfileName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        profiles.items.append(
            VideoProcessingProfile(name: name, settings: player.pictureAdjustments.processing))
        newProfileName = ""
    }
}

private struct ProcessingProfileForm: View {
    @State var profile: VideoProcessingProfile
    let isNew: Bool
    let player: MediaPlayer
    let onSave: (VideoProcessingProfile) -> Void
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focusedField: Field?

    private enum Field: Hashable {
        case name, minWidth, maxWidth, minHeight, maxHeight
        case minFrameRate, maxFrameRate, codecs, pathKeywords
    }

    private var trimmedName: String {
        profile.name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        Form {
            Section {
                TextField("Name", text: $profile.name)
                    .textInputAutocapitalization(.words)
                    .focused($focusedField, equals: .name)
                Toggle("Apply automatically when rule matches", isOn: $profile.isEnabled)
            } header: {
                Text("Profile")
            } footer: {
                if trimmedName.isEmpty {
                    Text("Enter a name for the profile.")
                        .foregroundStyle(.red)
                }
            }

            if profile.isEnabled {
                Section {
                    intBoundsRow(
                        "Width", unit: "px",
                        minimum: $profile.minimumWidth, maximum: $profile.maximumWidth,
                        minFocus: .minWidth, maxFocus: .maxWidth)
                    intBoundsRow(
                        "Height", unit: "lines",
                        minimum: $profile.minimumHeight, maximum: $profile.maximumHeight,
                        minFocus: .minHeight, maxFocus: .maxHeight)
                    doubleBoundsRow(
                        "Frame Rate", unit: "fps",
                        minimum: $profile.minimumFrameRate, maximum: $profile.maximumFrameRate,
                        minFocus: .minFrameRate, maxFocus: .maxFrameRate)
                    Picker("Dynamic Range", selection: $profile.dynamicRange) {
                        ForEach(VideoProcessingProfile.DynamicRange.allCases, id: \.self) {
                            Text($0.label).tag($0)
                        }
                    }
                    Picker("Bit Depth", selection: $profile.bitDepth) {
                        ForEach(VideoProcessingProfile.BitDepth.allCases, id: \.self) {
                            Text($0.label).tag($0)
                        }
                    }
                    TextField("Codec", text: $profile.codecs, prompt: Text("e.g. hevc, av1"))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .focused($focusedField, equals: .codecs)
                    TextField(
                        "Filename or Path Contains", text: $profile.pathKeywords,
                        prompt: Text("e.g. Anime, DVD"))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .focused($focusedField, equals: .pathKeywords)
                } header: {
                    Text("Rule")
                } footer: {
                    Text("Leave fields blank or 0 to match anything. \(profile.ruleSummary).")
                        .foregroundStyle(.secondary)
                }
            } else {
                Section {
                    Text("Manual preset — select this profile from the player’s Processing panel.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }

            Section {
                Button("Update from Current Picture") {
                    profile.settings = player.pictureAdjustments.processing
                }
                Button("Apply Now") {
                    player.pictureAdjustments.processing = profile.settings
                }
            } header: {
                Text("Current Picture")
            } footer: {
                Text("Update copies the current picture’s processing settings into this profile. Apply changes the current picture now.")
                    .foregroundStyle(.secondary)
            }

            VideoProcessingControls(settings: $profile.settings, usesInlineNavigation: true)
        }
        .scrollDismissesKeyboard(.interactively)
        .navigationTitle(isNew ? "New Profile" : "Edit Profile")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(true)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") {
                    focusedField = nil
                    dismiss()
                }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") {
                    var saved = profile
                    saved.name = trimmedName
                    focusedField = nil
                    onSave(saved)
                    dismiss()
                }
                .disabled(trimmedName.isEmpty)
            }
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("Done") { focusedField = nil }
            }
        }
    }

    private func intBoundsRow(
        _ title: String, unit: String,
        minimum: Binding<Int>, maximum: Binding<Int>,
        minFocus: Field, maxFocus: Field
    ) -> some View {
        LabeledContent(title) {
            HStack(spacing: 6) {
                TextField("Minimum", value: minimum, format: .number)
                    .keyboardType(.numberPad)
                    .multilineTextAlignment(.trailing)
                    .frame(width: 56)
                    .focused($focusedField, equals: minFocus)
                    .accessibilityLabel("Minimum \(title)")
                Text("to").foregroundStyle(.secondary)
                TextField("Maximum", value: maximum, format: .number)
                    .keyboardType(.numberPad)
                    .multilineTextAlignment(.trailing)
                    .frame(width: 56)
                    .focused($focusedField, equals: maxFocus)
                    .accessibilityLabel("Maximum \(title)")
                Text(unit).foregroundStyle(.secondary)
            }
        }
    }

    private func doubleBoundsRow(
        _ title: String, unit: String,
        minimum: Binding<Double>, maximum: Binding<Double>,
        minFocus: Field, maxFocus: Field
    ) -> some View {
        LabeledContent(title) {
            HStack(spacing: 6) {
                TextField("Minimum", value: minimum, format: .number)
                    .keyboardType(.decimalPad)
                    .multilineTextAlignment(.trailing)
                    .frame(width: 60)
                    .focused($focusedField, equals: minFocus)
                    .accessibilityLabel("Minimum \(title)")
                Text("to").foregroundStyle(.secondary)
                TextField("Maximum", value: maximum, format: .number)
                    .keyboardType(.decimalPad)
                    .multilineTextAlignment(.trailing)
                    .frame(width: 60)
                    .focused($focusedField, equals: maxFocus)
                    .accessibilityLabel("Maximum \(title)")
                Text(unit).foregroundStyle(.secondary)
            }
        }
    }
}

struct WatermarkSelection: View {
    let player: MediaPlayer
    @State private var rect: CGRect = .zero

    var body: some View {
        GeometryReader { proxy in
            Color.black.opacity(0.12)
                .overlay(alignment: .topLeading) {
                    Rectangle().stroke(.yellow, lineWidth: 2)
                        .frame(width: rect.width, height: rect.height).offset(x: rect.minX, y: rect.minY)
                }
                .gesture(DragGesture(minimumDistance: 3).onChanged { drag in
                    let start = drag.startLocation
                    let end = drag.location
                    rect = CGRect(x: min(start.x, end.x), y: min(start.y, end.y),
                                  width: abs(end.x - start.x), height: abs(end.y - start.y))
                        .intersection(CGRect(origin: .zero, size: proxy.size))
                }.onEnded { _ in
                    guard rect.width >= 8, rect.height >= 8 else { return }
                    player.isSelectingWatermarkRegion = false
                    player.estimateWatermark(in: rect.applying(CGAffineTransform(
                        scaleX: 1 / proxy.size.width, y: 1 / proxy.size.height)))
                })
        }
        .aspectRatio(player.effectiveDisplayAspectRatio, contentMode: .fit)
    }
}
