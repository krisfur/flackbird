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
        Group {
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
    }

    private func syncedContent(for lyrics: Lyrics) -> some View {
        let animating = isPlaying && scenePhase != .background && scrubTime == nil
        return TimelineView(.animation(minimumInterval: 0.1, paused: !animating)) { _ in
            let currentTime = scrubTime ?? playbackTime()
            SyncedLyricsScrollView(
                lyrics: lyrics,
                activeIndex: lyrics.activeLineIndex(at: currentTime),
                onSeek: onSeek
            )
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
        .lyricsFadeMask()
    }
}

private struct SyncedLyricsScrollView: View {
    let lyrics: Lyrics
    let activeIndex: Int?
    let onSeek: (TimeInterval) -> Void

    @State private var manualScrollPause = false
    @State private var resumeTask: Task<Void, Never>?

    var body: some View {
        GeometryReader { geo in
            ScrollViewReader { proxy in
                scrollView(verticalInset: max(24, geo.size.height * 0.35), proxy: proxy)
                    .onAppear {
                        scrollToActive(using: proxy, animated: false)
                    }
                    .onChange(of: lyrics) {
                        resumeTask?.cancel()
                        manualScrollPause = false
                        if let target = activeIndex ?? lyrics.lines.first?.id {
                            proxy.scrollTo(target, anchor: .center)
                        }
                    }
                    .onChange(of: activeIndex) { _, newIndex in
                        guard !manualScrollPause, let newIndex else { return }
                        withAnimation(.easeInOut(duration: 0.35)) {
                            proxy.scrollTo(newIndex, anchor: .center)
                        }
                    }
                    .overlay(alignment: .bottomTrailing) {
                        if manualScrollPause, activeIndex != nil {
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
        let base = ScrollView(.vertical, showsIndicators: false) {
            LazyVStack(alignment: .leading, spacing: 4) {
                ForEach(lyrics.lines) { line in
                    if line.text.isEmpty {
                        Spacer()
                            .frame(height: 16)
                            .id(line.id)
                    } else {
                        let isActive = line.id == activeIndex
                        Button {
                            guard let time = line.time else { return }
                            resumeTask?.cancel()
                            manualScrollPause = false
                            onSeek(time)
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
        .lyricsFadeMask()

        if #available(iOS 18.0, macOS 15.0, *) {
            base.onScrollPhaseChange { _, newPhase in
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
            base.simultaneousGesture(
                DragGesture(minimumDistance: 8)
                    .onChanged { _ in
                        manualScrollPause = true
                        resumeTask?.cancel()
                    }
                    .onEnded { _ in
                        scheduleAutoScrollResume(using: proxy)
                    }
            )
        }
    }

    private func scrollToActive(using proxy: ScrollViewProxy, animated: Bool) {
        guard let activeIndex else { return }
        if animated {
            withAnimation(.easeInOut(duration: 0.35)) {
                proxy.scrollTo(activeIndex, anchor: .center)
            }
        } else {
            proxy.scrollTo(activeIndex, anchor: .center)
        }
    }

    private func resumeAutoScroll(using proxy: ScrollViewProxy) {
        resumeTask?.cancel()
        manualScrollPause = false
        scrollToActive(using: proxy, animated: true)
    }

    private func scheduleAutoScrollResume(using proxy: ScrollViewProxy) {
        resumeTask?.cancel()
        resumeTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled else { return }
            manualScrollPause = false
            scrollToActive(using: proxy, animated: true)
        }
    }
}

extension View {
    fileprivate func lyricsFadeMask() -> some View {
        mask(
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
