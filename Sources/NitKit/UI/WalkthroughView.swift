import AVKit
import SwiftUI

/// The whole session: its recording, and everything said, line by line, with the highlights where they happened.
struct WalkthroughView: View {
    @ObservedObject var model: SessionReviewModel
    let pinShortcut: String
    /// Nil when there is no recording.
    @State private var player: AVPlayer?

    var body: some View {
        let entries = TimelineEntry.entries(of: model.session, highlights: model.session.pins)
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                if let title = model.session.title {
                    Text(title).font(.system(size: 20, weight: .semibold)).textSelection(.enabled)
                }
                if let summary = model.session.summary { SummaryBlock(model: model, summary: summary) }
                if let notice = model.rewriteNotice, model.noticePinID == nil { Note(notice) }
                if let player {
                    PlayerView(player: player)
                        .containerRelativeFrame(.vertical) { height, _ in min(max(height * 0.55, 230), 560) }
                        .clipShape(.rect(cornerRadius: NitTheme.cardRadius, style: .continuous))
                        .accessibilityLabel("Session recording")
                }
                if model.isTranscribing {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Transcribing walkthrough…")
                    }
                    .foregroundStyle(NitTheme.inkSecondary)
                    .accessibilityElement(children: .combine)
                } else if let notice = model.notice {
                    Note(notice)
                }
                if !model.session.exportsWalkthrough {
                    Text(model.session.pins.isEmpty
                        ? "You left out a highlight before you deleted it. The walkthrough covers it too, so nothing is copied or shipped."
                        : model.selectedCount == 0
                        ? "Every highlight is unchecked, so nothing is copied or shipped."
                        : model.session.pins.contains { $0.isSelectedForExport && $0.drawsOnWholeSession }
                            ? "Only the checked highlights are copied and shipped, without the walkthrough. Their text goes back to what you said about each one."
                            : "Only the checked highlights are copied and shipped, without the walkthrough.")
                        .font(.system(size: 12))
                        .foregroundStyle(NitTheme.inkSecondary)
                }
                if entries.isEmpty, player == nil, !model.isTranscribing {
                    ContentUnavailableView(
                        "Nothing was captured",
                        systemImage: "waveform",
                        description: Text("Talk while you use your app, and press \(pinShortcut) to draw on what you see.")
                            .foregroundStyle(NitTheme.inkSecondary)
                    )
                } else {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(entries) { entry in
                            TimelineRow(model: model, entry: entry, onSeek: player.map { player in { Self.seek(player, to: $0) } })
                        }
                    }
                }
            }
            .padding(.horizontal, 24)
            .padding(.top, 8)
            .padding(.bottom, 24)
        }
        .onAppear { player = MarkdownExporter.recording(of: model.session, in: model.directory).map(AVPlayer.init(url:)) }
        .onDisappear {
            player?.pause()
            player?.replaceCurrentItem(with: nil)
            player = nil
        }
    }

    private static func seek(_ player: AVPlayer, to offset: TimeInterval) {
        player.seek(to: CMTime(seconds: offset, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
    }
}

/// What the whole walkthrough comes down to.
private struct SummaryBlock: View {
    @ObservedObject var model: SessionReviewModel
    let summary: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 16) {
                FieldLabel("Summary")
                Spacer(minLength: 0)
                if model.canRewriteAll {
                    Button("Rewrite", action: model.rewriteAll)
                        .help("Rewrite the walkthrough with \(model.writerName)")
                        .disabled(model.isRewriting)
                }
                Button("Remove", action: model.removeSummary).help("Remove the summary from this session")
            }
            .buttonStyle(TactileButtonStyle(.ghost, fontSize: 12))
            Text(summary).font(.system(size: 14)).lineSpacing(4).textSelection(.enabled)
        }
    }
}

/// AppKit's own player, for the full-screen button SwiftUI's `VideoPlayer` doesn't offer.
private struct PlayerView: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .inline
        view.showsFullScreenToggleButton = true
        view.player = player
        return view
    }

    func updateNSView(_ view: AVPlayerView, context: Context) { view.player = player }

    static func dismantleNSView(_ view: AVPlayerView, coordinator: ()) { view.player = nil }
}

private struct TimelineRow: View {
    @ObservedObject var model: SessionReviewModel
    let entry: TimelineEntry
    /// Shows this moment in the recording. Nil without one.
    let onSeek: ((TimeInterval) -> Void)?

    var body: some View {
        HoverReader { isHovered in
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                time(isHovered: isHovered)
                content(isHovered: isHovered)
            }
            .padding(.vertical, 4)
        }
    }

    @ViewBuilder
    private func content(isHovered: Bool) -> some View {
        switch entry.moment {
        case .said(let segment):
            TextField("Not exported", text: model.transcriptBinding(segment.id), axis: .vertical)
                .textFieldStyle(.plain)
                .lineSpacing(3)
                .accessibilityLabel("Said at \(TimelineEntry.timestamp(entry.offset))")
            Button("Remove this line", systemImage: "xmark") { model.removeTranscriptSegment(segment.id) }
                .labelStyle(.iconOnly)
                .buttonStyle(IconButtonStyle(size: 22))
                .help("Remove this line")
                .opacity(isHovered ? 1 : 0)
        case .went(let event):
            Text(event.summary)
                .font(.system(size: 12))
                .foregroundStyle(NitTheme.inkSecondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(event.summary)
            Spacer(minLength: 0)
        case .highlighted(let pin):
            Button { model.selectedPinID = pin.id } label: {
                HStack(spacing: 6) {
                    Text("#\(pin.index)").foregroundStyle(NitTheme.ember).monospacedDigit()
                    Text(pin.displayTitle).lineLimit(1)
                }
                .font(.system(size: 12.5, weight: .medium))
                .padding(.horizontal, 10)
                .frame(height: 26)
                .background(isHovered ? NitTheme.selection : NitTheme.hover, in: .capsule)
                .contentShape(.capsule)
            }
            .buttonStyle(.plain)
            .help("Open highlight \(pin.index)")
            .accessibilityLabel("Highlight \(pin.index), \(pin.displayTitle)")
            Spacer(minLength: 0)
        }
    }

    private func time(isHovered: Bool) -> some View {
        Button { onSeek?(entry.offset) } label: {
            Text(TimelineEntry.timestamp(entry.offset))
                .font(.system(size: 12).monospacedDigit())
                .foregroundStyle(isHovered && onSeek != nil ? NitTheme.ink : NitTheme.inkSecondary)
                .frame(width: 52, alignment: .leading)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .allowsHitTesting(onSeek != nil)
        .help(onSeek == nil ? "" : "Show this moment in the recording")
    }
}
