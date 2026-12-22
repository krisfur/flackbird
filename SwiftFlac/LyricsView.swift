import SwiftUI

/// Displays synced (time-highlighted, tap-to-seek) or plain scrolling lyrics.
struct LyricsView: View {
    let lyrics: Lyrics?
    let isLoading: Bool
    let isPlaying: Bool
    let playbackTime: () -> TimeInterval
    let scrubTime: TimeInterval?
    let onSeek: (TimeInterval) -> Void

    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        if let lyrics {
            if lyrics.isSynced {
                syncedContent(for: lyrics)
            } else {
                plainContent(for: lyrics)
            }
        } else if !isLoading {
            VStack(spacing: 8) {
                Image(systemName: "quote.bubble")
                    .font(.title2)
                    .foregroundStyle(.tertiary)
                Text("No Lyrics")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            Color.clear
        }
    }

    private func syncedContent(for lyrics: Lyrics) -> some View {
        let animating = isPlaying && scenePhase != .background && scrubTime == nil
        return TimelineView(.animation(minimumInterval: 0.1, paused: !animating)) { _ in
            let currentTime = scrubTime ?? playbackTime()
            SyncedLyricsScrollView(
                lyrics: lyrics,
                position: lyrics.position(at: currentTime),
                onSeek: onSeek
            )
            .equatable()
        }
    }

    private func plainContent(for lyrics: Lyrics) -> some View {
        ScrollView(.vertical, showsIndicators: false) {
            LazyVStack(alignment: .leading, spacing: 10) {
                ForEach(lyrics.lines) { line in
                    if line.text.isEmpty {
                        Spacer()
                            .frame(height: 12)
                    } else {
                        Text(line.text)
                            .font(.body)
                            .foregroundStyle(.primary)
                            .multilineTextAlignment(.leading)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            .padding(.top, 20)
            .padding(.bottom, 36)
        }
        .id(lyrics)
        .modifier(LyricsFadeMask())
    }
}

private struct SyncedLyricsScrollView: View, Equatable {
    let lyrics: Lyrics
    let position: Lyrics.Position?
    let onSeek: (TimeInterval) -> Void

    @Environment(\.scenePhase) private var scenePhase
    @State private var manualScrollPause = false
    @State private var needsResyncOnForeground = false
    @State private var resumeTask: Task<Void, Never>?
    @State private var lastScrollOffset: CGFloat?
    @State private var ignoreOffsetUntil = Date.distantPast

    /// Ignore the seek closure so the 10 Hz timeline only redraws this view when the
    /// active position actually transitions.
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.lyrics == rhs.lyrics && lhs.position == rhs.position
    }

    private var activeTime: TimeInterval? {
        guard case let .line(index) = position, lyrics.lines.indices.contains(index) else { return nil }
        return lyrics.lines[index].time
    }

    private var scrollTargetID: Int? {
        switch position {
        case .intro: lyrics.lines.first?.id
        case let .line(index), let .instrumentalBreak(index): index
        case nil: nil
        }
    }

    var body: some View {
        GeometryReader { geo in
            ScrollViewReader { proxy in
                scrollView(verticalInset: max(24, geo.size.height * 0.35), proxy: proxy)
                    .onAppear {
                        scrollToTarget(using: proxy, animated: false)
                    }
                    .onChange(of: lyrics) {
                        resumeTask?.cancel()
                        manualScrollPause = false
                        needsResyncOnForeground = false
                        lastScrollOffset = nil
                        if let target = scrollTargetID ?? lyrics.lines.first?.id {
                            ignoreOffsetUntil = Date().addingTimeInterval(0.2)
                            proxy.scrollTo(target, anchor: .center)
                        }
                    }
                    .onChange(of: position) { _, _ in
                        guard !manualScrollPause else { return }
                        scrollToTarget(using: proxy, animated: true)
                    }
                    .onChange(of: scenePhase) { _, phase in
                        if phase == .background {
                            resumeTask?.cancel()
                            if manualScrollPause {
                                manualScrollPause = false
                                needsResyncOnForeground = true
                            }
                        } else if phase == .active, needsResyncOnForeground {
                            needsResyncOnForeground = false
                            scrollToTarget(using: proxy, animated: false)
                        }
                    }
                    .overlay(alignment: .bottomTrailing) {
                        if manualScrollPause, scrollTargetID != nil {
                            Button {
                                resumeAutoScroll(using: proxy)
                            } label: {
                                Label("Sync", systemImage: "arrow.up.and.down.text.horizontal")
                                    .font(.caption.weight(.medium))
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                    .background(.regularMaterial, in: Capsule())
                            }
                            .buttonStyle(.plain)
                            .padding(.trailing, 8)
                            .padding(.bottom, 12)
                            .transition(.opacity)
                        }
                    }
                    .animation(.easeInOut(duration: 0.2), value: manualScrollPause)
            }
        }
        .onDisappear {
            resumeTask?.cancel()
        }
    }

    @ViewBuilder
    private func scrollView(verticalInset: CGFloat, proxy: ScrollViewProxy) -> some View {
        if #available(iOS 18.0, macOS 15.0, *) {
            ScrollView(.vertical, showsIndicators: false) {
                linesStack(verticalInset: verticalInset, proxy: proxy)
            }
            .modifier(LyricsFadeMask())
            .onScrollPhaseChange { _, newPhase in
                switch newPhase {
                case .interacting:
                    manualScrollPause = true
                    resumeTask?.cancel()
                case .idle where manualScrollPause:
                    scheduleAutoScrollResume(using: proxy)
                default:
                    break
                }
            }
        } else {
            ScrollView(.vertical, showsIndicators: false) {
                linesStack(verticalInset: verticalInset, proxy: proxy)
                    .background {
                        GeometryReader { geo in
                            Color.clear.preference(
                                key: ScrollOffsetKey.self,
                                value: geo.frame(in: .named("lyricsScroll")).minY
                            )
                        }
                    }
            }
            .coordinateSpace(name: "lyricsScroll")
            .modifier(LyricsFadeMask())
            .onPreferenceChange(ScrollOffsetKey.self) { offset in
                defer { lastScrollOffset = offset }
                guard let previous = lastScrollOffset, abs(offset - previous) > 1 else { return }
                guard Date() >= ignoreOffsetUntil else { return }
                manualScrollPause = true
                scheduleAutoScrollResume(using: proxy)
            }
        }
    }

    private func linesStack(verticalInset: CGFloat, proxy: ScrollViewProxy) -> some View {
        LazyVStack(alignment: .leading, spacing: 4) {
            ForEach(lyrics.lines) { line in
                if line.text.isEmpty {
                    Spacer()
                        .frame(height: 16)
                        .id(line.id)
                } else {
                    let isActive = activeTime != nil && line.time == activeTime
                    Button {
                        guard let time = line.time else { return }
                        resumeTask?.cancel()
                        manualScrollPause = false
                        onSeek(time)
                        ignoreOffsetUntil = Date().addingTimeInterval(0.55)
                        withAnimation(.easeInOut(duration: 0.35)) {
                            proxy.scrollTo(line.id, anchor: .center)
                        }
                    } label: {
                        Text(line.text)
                            .font(.title3.weight(isActive ? .bold : .semibold))
                            .foregroundStyle(isActive ? Color.primary : Color.secondary.opacity(0.55))
                            .multilineTextAlignment(.leading)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, 6)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .id(line.id)
                    .animation(.easeOut(duration: 0.2), value: isActive)
                    .accessibilityAddTraits(isActive ? .isSelected : [])
                }
            }
        }
        .padding(.vertical, verticalInset)
    }

    private func scrollToTarget(using proxy: ScrollViewProxy, animated: Bool) {
        guard let target = scrollTargetID else { return }
        ignoreOffsetUntil = Date().addingTimeInterval(animated ? 0.55 : 0.2)
        if animated {
            withAnimation(.easeInOut(duration: 0.35)) {
                proxy.scrollTo(target, anchor: .center)
            }
        } else {
            proxy.scrollTo(target, anchor: .center)
        }
    }

    private func resumeAutoScroll(using proxy: ScrollViewProxy) {
        resumeTask?.cancel()
        manualScrollPause = false
        scrollToTarget(using: proxy, animated: true)
    }

    private func scheduleAutoScrollResume(using proxy: ScrollViewProxy) {
        resumeTask?.cancel()
        resumeTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled else { return }
            manualScrollPause = false
            scrollToTarget(using: proxy, animated: true)
        }
    }
}

private struct ScrollOffsetKey: PreferenceKey {
    static let defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

private struct LyricsFadeMask: ViewModifier {
    func body(content: Content) -> some View {
        content.mask(
            LinearGradient(
                stops: [
                    .init(color: .clear, location: 0),
                    .init(color: .black, location: 0.08),
                    .init(color: .black, location: 0.88),
                    .init(color: .clear, location: 1),
                ],
                startPoint: .top,
                endPoint: .bottom
            )
        )
    }
}
