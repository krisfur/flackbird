import AVFoundation
import MediaPlayer
@testable import SwiftFlac
import Testing

@MainActor
struct PlaybackTests {
    @Test func queueBoundariesAndPreviousRestart() async throws {
        let store = try TestStore()
        let transport = FakeTransport()
        let player = testPlayer(store, transport: transport)
        let tracks = testTracks(root: store.root)
        player.play(tracks[1], in: tracks)
        try await eventually { player.duration == 120 && transport.plays == 1 }
        #expect(player.queue == tracks)
        player.updatePlaybackTime(4)
        player.previous()
        #expect(player.currentTrack == tracks[1])
        #expect(transport.seeks.last == 0 && player.currentTime == 0)
        player.previous()
        #expect(player.currentTrack == tracks[0])
        player.previous()
        #expect(!player.isPlaying && player.currentTrack == tracks[0])
        player.play(tracks[2], in: tracks)
        player.trackFinished()
        #expect(!player.isPlaying && player.currentTrack == tracks[2])
        player.play(Track(url: store.root.appendingPathComponent("absent.flac")), in: tracks)
        #expect(player.currentTrack == tracks[2])
    }

    @Test func playAfterQueueEndsRestartsTheLastTrack() async throws {
        let store = try TestStore()
        let transport = AudioRendererTransport()
        transport.outputVolume = 0
        let player = PlayerController(transport: transport, defaults: store.defaults, systemIntegration: false, activate: {})
        let tracks = try ["sample.flac", "tagged.flac"].map { try Track(url: fixture($0)) }
        player.play(tracks[1], in: tracks)
        try await eventually { !player.isPlaying && player.currentTime == 2 }

        player.togglePlayPause()
        #expect(player.nowPlayingInfo?[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? Double == 0)
        try await eventually { player.isPlaying && player.livePlaybackTime > 0.1 && player.livePlaybackTime < 2 }
        #expect(player.currentTrack == tracks[1] && player.queue == tracks)
        #expect(store.defaults.double(forKey: "sessionTime") == 0)
        player.togglePlayPause()
    }

    @Test func playAfterPausingNearTheEndResumesInPlace() async throws {
        let store = try TestStore()
        let transport = FakeTransport()
        let player = testPlayer(store, transport: transport)
        let tracks = testTracks(root: store.root)
        player.play(tracks[2], in: tracks)
        try await eventually { player.duration == 120 && transport.plays == 1 }
        transport.currentTime = 119.5
        player.togglePlayPause()
        player.togglePlayPause()
        try await eventually { transport.plays == 2 }
        #expect(transport.seeks.isEmpty && player.currentTime == 119.5)
    }

    @Test func repeatAndShufflePreserveTheSelectedTrack() throws {
        let store = try TestStore()
        let transport = FakeTransport()
        let player = testPlayer(store, transport: transport)
        let tracks = testTracks(root: store.root)
        player.play(tracks[2], in: tracks)
        player.cycleRepeatMode()
        player.next()
        #expect(player.currentTrack == tracks[0])
        player.previous()
        #expect(player.currentTrack == tracks[2])
        player.cycleRepeatMode()
        player.trackFinished()
        #expect(player.currentTrack == tracks[2] && player.isPlaying)
        #expect(transport.seeks.last == 0)
        player.toggleShuffle()
        #expect(player.currentTrack == tracks[2])
        #expect(Set(player.queue) == Set(tracks))
        #expect(player.queue.count == tracks.count)
        player.toggleShuffle()
        #expect(player.queue == tracks && player.currentTrack == tracks[2])
        player.cycleRepeatMode()
        #expect(player.repeatMode == .off)
    }

    @Test func explicitModeChangesPersistAndKeepTheQueue() throws {
        let store = try TestStore()
        let player = testPlayer(store)
        let tracks = testTracks(root: store.root)
        player.play(tracks[1], in: tracks)
        player.setShuffle(true)
        let shuffled = player.queue
        player.setShuffle(true)
        #expect(player.queue == shuffled && player.currentTrack == tracks[1])
        player.setShuffle(false)
        #expect(player.queue == tracks && player.currentTrack == tracks[1])
        player.play(tracks[2], in: tracks, shuffled: true)
        #expect(player.isShuffling && player.currentTrack == tracks[2] && Set(player.queue) == Set(tracks))
        player.setRepeatMode(.one)
        let restored = testPlayer(store)
        #expect(restored.isShuffling && restored.repeatMode == .one)
    }

    @Test(arguments: [RepeatMode.off, .all, .one]) func repeatModeMapsToRemoteCommands(mode: RepeatMode) {
        #expect(RepeatMode(mode.remoteType) == mode)
    }

    @Test func seekClampsAndScrubbingIntoTheLastSecondAdvances() async throws {
        let store = try TestStore()
        let transport = FakeTransport()
        let player = testPlayer(store, transport: transport)
        let tracks = testTracks(root: store.root)
        player.play(tracks[0], in: tracks)
        try await eventually { player.duration == 120 }
        player.seek(to: -.infinity)
        #expect(transport.seeks.isEmpty)
        player.seek(to: -5)
        #expect(transport.seeks.last == 0)
        player.seek(to: 40)
        #expect(player.currentTime == 40)
        #expect(player.nowPlayingInfo?[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? Double == 40)
        #expect(store.defaults.double(forKey: "sessionTime") == 40)
        player.next()
        try await eventually { player.duration == 120 }
        player.updatePlaybackTime(12)
        #expect(player.currentTime == 12)
        player.seek(to: 119)
        #expect(player.currentTrack == tracks[2])
        #expect(transport.loads.map(\.url) == [tracks[0].url, tracks[1].url, tracks[2].url])
        player.seek(to: 20)
        player.play(tracks[0], in: tracks)
        try await eventually { player.displayTitle == "Song 1" }
        #expect(player.currentTime == 0 && transport.loads.last?.time == 0)
    }

    @Test func repeatOneRepublishesTheResetOnceAudioIsReady() async throws {
        let store = try TestStore()
        let transport = FakeTransport()
        let player = testPlayer(store, transport: transport)
        let tracks = testTracks(root: store.root)
        player.play(tracks[0], in: tracks)
        try await eventually { player.duration == 120 }
        player.setRepeatMode(.one)
        player.trackFinished()
        // Stopped at the end first, so the lock screen re-anchors when playback restarts.
        #expect(player.nowPlayingInfo?[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? Double == 120)
        #expect(player.nowPlayingInfo?[MPNowPlayingInfoPropertyPlaybackRate] as? Double == 0)
        #expect(player.isPlaying && transport.seeks.last == 0)
        // A progress tick racing the restart must not leave the lock screen at the end.
        player.updatePlaybackTime(119)
        transport.onEvent?(.ready)
        #expect(player.currentTime == 0)
        #expect(player.nowPlayingInfo?[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? Double == 0)
        #expect(player.nowPlayingInfo?[MPNowPlayingInfoPropertyPlaybackRate] as? Double == 1)
    }

    @Test func backgroundReadsTheTransportClock() async throws {
        let store = try TestStore()
        let transport = FakeTransport()
        let player = testPlayer(store, transport: transport)
        let tracks = testTracks(root: store.root)
        player.play(tracks[1], in: tracks)
        try await eventually { player.duration == 120 }
        transport.currentTime = 10
        player.setBackgrounded(true)
        #expect(store.defaults.double(forKey: "sessionTime") == 10)
        // No progress ticks in the background, so Previous asks the transport.
        transport.currentTime = 20
        player.previous()
        #expect(player.currentTrack == tracks[1] && transport.seeks.last == 0)
        transport.currentTime = 30
        player.setBackgrounded(false)
        #expect(player.currentTime == 30)
        // Termination saves the playing position.
        transport.currentTime = 45
        player.saveCurrentPosition()
        #expect(store.defaults.double(forKey: "sessionTime") == 45)
    }

    @Test func scrubToEndOfLastTrackKeepsTimeUpdating() async throws {
        let store = try TestStore()
        let transport = FakeTransport()
        let player = testPlayer(store, transport: transport)
        let tracks = testTracks(root: store.root)
        player.play(tracks[2], in: tracks)
        try await eventually { player.duration == 120 }
        player.seek(to: 50)
        player.seek(to: 119.5)
        #expect(!player.isPlaying && player.currentTrack == tracks[2])
        player.updatePlaybackTime(30)
        #expect(player.currentTime == 30)
    }

    @Test(arguments: [false, true]) func failedQueueTerminatesEvenWithRepeat(repeatOne: Bool) throws {
        let store = try TestStore()
        let player = testPlayer(store)
        let tracks = testTracks(root: store.root)
        player.cycleRepeatMode()
        if repeatOne {
            player.cycleRepeatMode()
        }
        player.play(tracks[0], in: tracks)
        player.currentTrackFailed()
        #expect(player.currentTrack == tracks[1])
        player.currentTrackFailed()
        #expect(player.currentTrack == tracks[2])
        player.currentTrackFailed()
        #expect(!player.isPlaying)
        player.play(tracks[0], in: tracks)
        #expect(player.isPlaying)
    }

    @Test func unplayableFilesSkipAheadThenStop() async throws {
        let store = try TestStore()
        let tracks = try (1 ... 3).map { try Track(url: store.file("\($0).flac", data: Data("not audio".utf8))) }
        let player = PlayerController(transport: AudioRendererTransport(), defaults: store.defaults, systemIntegration: false,
                                      activate: {}, metadataLoader: { _ in TrackMetadata() })
        player.play(tracks[0], in: tracks)
        try await eventually { !player.isPlaying }
        #expect(player.currentTrack == tracks[2])
    }

    @Test func interruptionsRespectResumePermissionAndPriorState() throws {
        let store = try TestStore()
        let player = testPlayer(store)
        let tracks = testTracks(root: store.root)
        player.play(tracks[0], in: tracks)
        player.handleInterruption(began: true, shouldResume: false)
        #expect(!player.isPlaying)
        player.handleInterruption(began: false, shouldResume: false)
        #expect(!player.isPlaying)
        player.handleInterruption(began: true, shouldResume: false)
        player.handleInterruption(began: false, shouldResume: true)
        #expect(!player.isPlaying)
        player.togglePlayPause()
        player.handleInterruption(began: true, shouldResume: false)
        player.handleInterruption(began: false, shouldResume: true)
        #expect(player.isPlaying)
    }

    @Test func metadataFromPreviousItemCannotReplaceCurrentPayload() async throws {
        let store = try TestStore()
        let gate = AsyncGate<TrackMetadata>()
        let tracks = testTracks(root: store.root)
        let player = PlayerController(transport: FakeTransport(), defaults: store.defaults, systemIntegration: false,
                                      activate: {}, metadataLoader: { track in
                                          if track == tracks[0] {
                                              return await gate.wait()
                                          }
                                          return TrackMetadata(title: "Current", artist: "Artist", album: "Album")
                                      })
        player.play(tracks[0], in: tracks)
        await gate.waitUntilEntered()
        #expect(player.nowPlayingSource == nil)
        // Scanned tags fill in while metadata loads, so the credits never blank.
        #expect(player.displayArtist == "Artist" && player.displayAlbum == "Album")
        let oldMetadata = player.metadataTask
        player.next()
        try await eventually { player.nowPlaying.title == "Current" }
        #expect(player.nowPlayingSource == tracks[1].url)
        await gate.finish(TrackMetadata(title: "Obsolete"))
        await oldMetadata?.value
        player.togglePlayPause()
        #expect(player.nowPlayingInfo?[MPMediaItemPropertyTitle] as? String == "Current")
        #expect(player.nowPlayingInfo?[MPNowPlayingInfoPropertyPlaybackRate] as? Double == 0)
    }
}
