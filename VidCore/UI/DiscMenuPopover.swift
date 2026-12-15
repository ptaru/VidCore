import SwiftUI
import VidCoreEngine

struct DiscMenuPopover: View {
    @Bindable var viewModel: PlayerViewModel
    @Binding var isPresented: Bool

    var body: some View {
        let canSwitch = !viewModel.isSwitchingDiscTitle && viewModel.player.canSwitchTracks
        let angles = viewModel.selectedDiscTitle.map { title in
            viewModel.discTitles.filter { $0.playlistName == title.playlistName }
        } ?? []
        let menu = viewModel.discMenu
        let navigating = viewModel.discMenuActive || menu.isRunning

        VStack(alignment: .leading, spacing: 0) {
            if navigating || viewModel.supportsDiscMenu {
                VStack(alignment: .leading, spacing: 0) {
                    MenuSectionHeader(title: "Disc Menu")
                    Divider()
                }
                .background(.ultraThinMaterial)

                VStack(alignment: .leading, spacing: 0) {
                    if navigating {
                        ForEach(DiscCommand.menuCommands(for: menu.state)) { command in
                            DiscActionRow(title: command.title, systemImage: command.systemImage) {
                                isPresented = false
                                menu.send(command.action)
                            }
                        }
                        DiscActionRow(title: "Restart Disc", systemImage: "arrow.counterclockwise") {
                            isPresented = false
                            Task { await menu.restart(for: viewModel) }
                        }
                    } else {
                        DiscActionRow(title: "Open Disc Menu", systemImage: "opticaldisc") {
                            isPresented = false
                            menu.start(for: viewModel)
                        }
                    }
                }
            }

            if !viewModel.discTitles.isEmpty {
                if navigating || viewModel.supportsDiscMenu {
                    Divider()
                }
                VStack(alignment: .leading, spacing: 0) {
                    // While the disc's menu is in charge, picking a title plays it on its own.
                    MenuSectionHeader(title: navigating ? "Play Title Without Menu" : "Titles")
                    Divider()
                }
                .background(.ultraThinMaterial)

                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        let main = viewModel.mainDiscTitleID
                        ForEach(viewModel.discTitles.filter { $0.angle == 1 }) { title in
                            let isSelected = !navigating && viewModel.selectedDiscTitle?.playlistName == title.id
                            let duration = Duration.seconds(title.duration)
                                .formatted(.time(pattern: .hourMinuteSecond))
                            DiscSelectionRow(
                                title: title.id,
                                subtitle: title.id == main ? "\(duration) · Main title" : duration,
                                isSelected: isSelected
                            ) {
                                isPresented = false
                                Task { await viewModel.selectDiscTitle(title.id) }
                            }
                            .disabled(!canSwitch)
                        }
                    }
                }
                .frame(maxHeight: 240)
            }

            if angles.count > 1 {
                Divider()
                VStack(alignment: .leading, spacing: 0) {
                    MenuSectionHeader(title: "Angle")
                    Divider()
                }
                .background(.ultraThinMaterial)

                VStack(alignment: .leading, spacing: 0) {
                    ForEach(angles) { angle in
                        DiscSelectionRow(
                            title: "Angle \(angle.angle)",
                            subtitle: nil,
                            isSelected: angle.id == viewModel.selectedPlaylistID
                        ) {
                            isPresented = false
                            Task { await viewModel.selectDiscAngle(angle.id) }
                        }
                        .disabled(!canSwitch)
                    }
                }
            }
        }
        .padding(.bottom, 6)
    }
}

struct DiscCommand: Identifiable {
    let action: HDMVMenuAction
    let title: String
    let systemImage: String
    var id: Int { action.rawValue }

    /// The menu commands the disc accepts now, most useful first.
    @MainActor
    static func menuCommands(for state: DiscNavigationState?) -> [DiscCommand] {
        guard let state else { return [] }
        var commands: [DiscCommand] = []
        func add(_ action: HDMVMenuAction, _ title: String, _ image: String) {
            if state.available.contains(action) { commands.append(DiscCommand(action: action, title: title, systemImage: image)) }
        }
        add(.resume, "Resume Playback", "play.circle")
        add(.`return`, state.isDVD ? "Go Back" : "Hide Pop-up Menu", "chevron.backward.circle")
        add(.topMenu, state.isDVD ? "Title Menu" : "Top Menu", "house")
        if state.isDVD {
            add(.rootMenu, "Root Menu", "list.bullet.rectangle")
            add(.chapterMenu, "Chapter Menu", "list.number")
            add(.audioMenu, "Audio Menu", "waveform")
            add(.subtitleMenu, "Subtitle Menu", "captions.bubble")
            add(.angleMenu, "Angle Menu", "rectangle.on.rectangle.angled")
        } else if !state.available.contains(.`return`) {
            add(.popup, "Pop-up Menu", "list.bullet.rectangle")
        }
        return commands
    }
}

extension PlayerViewModel {
    /// The longest angle-1 title, which is almost always the feature.
    var mainDiscTitleID: String? {
        discTitles.filter { $0.angle == 1 }.max { $0.duration < $1.duration }?.id
    }

    /// Switches angle: through the disc when its navigation runs, otherwise directly.
    func selectDiscAngle(_ id: String) async {
        guard let title = discTitles.first(where: { $0.id == id }) else { return }
        if discMenu.isRunning {
            await discMenu.selectAngle(title, viewModel: self)
        } else {
            await selectDiscTitle(id)
        }
    }
}

struct DiscActionRow: View {
    let title: String
    let systemImage: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: systemImage)
                    .foregroundColor(.secondary)
                    .font(.system(size: 14))
                    .frame(width: 18)

                Text(title)
                    .font(.system(size: 13))
                    .foregroundColor(.primary)

                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

struct DiscSelectionRow: View {
    let title: String
    let subtitle: String?
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .foregroundColor(isSelected ? .accentColor : .secondary)
                    .font(.system(size: 16))

                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 13, weight: isSelected ? .semibold : .regular))
                        .foregroundColor(isSelected ? .primary : .secondary)
                        .lineLimit(1)

                    if let subtitle {
                        Text(subtitle)
                            .font(.system(size: 11))
                            .foregroundColor(.secondary)
                    }
                }

                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .contentShape(Rectangle())
            .background(isSelected ? Color.accentColor.opacity(0.1) : Color.clear)
        }
        .buttonStyle(.plain)
    }
}
