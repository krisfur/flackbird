import AVFoundation
import Foundation
@testable import SwiftFlac
import Testing

struct LyricsTests {
    @Test func syncedLrcParsingAndActiveLineLookup() throws {
        let raw = "\u{FEFF}[ti:Open the Gate]\r\n[ar:Zach Bryan]\r\n[00:27.09] First line\r\n[00:31.89] Second line\r\n[00:40.00] \r\n[00:50.5] Third line\r\n"
        let lyrics = try #require(Lyrics.parse(raw))
        #expect(lyrics.isSynced)
        #expect(lyrics.lines.map(\.text) == ["First line", "Second line", "", "Third line"])
        #expect(lyrics.lines[0].time == 27.09)
        #expect(lyrics.lines[3].time == 50.5)

        #expect(lyrics.position(at: 0) == .intro)
        #expect(lyrics.position(at: 27.08) == .intro)
        #expect(lyrics.position(at: 27.09) == .line(0))
        #expect(lyrics.position(at: 31.88) == .line(0))
        #expect(lyrics.position(at: 31.89) == .line(1))
        // Instrumental break carries its line index so scroll can target it while staying distinct from intro.
        #expect(lyrics.position(at: 40.00) == .instrumentalBreak(2))
        #expect(lyrics.position(at: 49.99) == .instrumentalBreak(2))
        #expect(lyrics.position(at: 50.50) == .line(3))
        #expect(lyrics.position(at: .nan) == nil)

        #expect(lyrics.activeLineIndex(at: 0) == nil)
        #expect(lyrics.activeLineIndex(at: 27.09) == 0)
        #expect(lyrics.activeLineIndex(at: 40.00) == nil)
        #expect(lyrics.activeLineIndex(at: 50.50) == 3)
        #expect(lyrics.activeLineIndex(at: .nan) == nil)
    }

    @Test func stackedTimestampsOffsetAndEnhancedLrc() throws {
        let raw = """
        [offset:+500]
        [00:00.20] Clamped to zero
        [00:10.00][01:10.00] <00:10.00>Repeated <00:10.50>chorus <3
        [00:30:25] Colon centiseconds
        [00:20] Whole seconds
        """
        let lyrics = try #require(Lyrics.parse(raw))
        #expect(lyrics.isSynced)
        #expect(lyrics.lines.map(\.text) == [
            "Clamped to zero",
            "Repeated chorus <3",
            "Whole seconds",
            "Colon centiseconds",
            "Repeated chorus <3",
        ])
        #expect(lyrics.lines[0].time == 0)
        #expect(lyrics.lines[1].time == 9.5)
        #expect(lyrics.lines[2].time == 19.5)
        #expect(lyrics.lines[3].time == 29.75)
        #expect(lyrics.lines[4].time == 69.5)
    }

    @Test func plainLyricsPreserveSectionHeadersAndStanzas() throws {
        let raw = "\n\n[Intro: Spoken]\nFirst verse line 1\n\n\n\n[Chorus: Artist]\nSecond verse\n\n"
        let lyrics = try #require(Lyrics.parse(raw))
        #expect(!lyrics.isSynced)
        #expect(lyrics.lines.map(\.text) == [
            "[Intro: Spoken]",
            "First verse line 1",
            "",
            "[Chorus: Artist]",
            "Second verse",
        ])
        #expect(lyrics.activeLineIndex(at: 10) == nil)

        #expect(Lyrics.parse("   \n\r\n\t ") == nil)
        #expect(Lyrics.parse("[ti:Only Header]\n[ar:Nobody]\n[#comment]\n") == nil)
        #expect(Lyrics.parse("[00:10.00] \n[00:20.00] ") == nil)
    }

    @Test func flacVorbisLyricsPreferenceDuplicateKeysAndOptOut() throws {
        let store = try TestStore()
        let entries = [
            Data("TITLE=Ballad".utf8),
            Data("UNSYNCEDLYRICS=Plain version".utf8),
            Data("LYRICS=   \n  ".utf8),
            Data("LYRICS=Plain lyrics first".utf8),
            Data("LYRICS=[00:05.00] Synced version".utf8),
        ]
        let file = try store.file("song.flac", data: flacWithComments(entries))
        let withLyrics = FlacMetadata.read(from: file)
        #expect(withLyrics.lyrics?.isSynced == true)
        #expect(withLyrics.lyrics?.lines.first?.text == "Synced version")

        let withoutLyrics = FlacMetadata.read(from: file, readArtwork: false, readLyrics: false)
        #expect(withoutLyrics.title == "Ballad")
        #expect(withoutLyrics.lyrics == nil)
    }

    @Test func flacLyricsSurviveTruncatedTrailingComment() throws {
        let store = try TestStore()
        let first = Data("LYRICS=[00:05.00] Kept line".utf8)
        var comments = integer(0, littleEndian: true) + integer(2, littleEndian: true)
        comments += integer(first.count, littleEndian: true) + first
        comments += integer(1000, littleEndian: true) // truncated second entry
        var data = Data("fLaC".utf8)
        data.append(4 | 0x80)
        data += integer(comments.count).dropFirst()
        data += comments
        let file = try store.file("truncated.flac", data: data)
        let tags = FlacMetadata.read(from: file)
        #expect(tags.lyrics?.isSynced == true)
        #expect(tags.lyrics?.lines.first?.text == "Kept line")
    }

    @Test func mp3AndM4aEmbeddedLyrics() async throws {
        let store = try TestStore()

        // Strip existing ID3v2 header from fixture MP3 and prepend an ID3v2.4 header with two
        // USLT frames (plain first, synced second) to verify multi-item lookup prefers synced.
        let mp3Source = try Data(contentsOf: fixture("tagged.mp3"))
        let mp3Audio: Data
        if mp3Source.starts(with: Data("ID3".utf8)), mp3Source.count >= 10 {
            let tagSize = (Int(mp3Source[6]) << 21) | (Int(mp3Source[7]) << 14)
                | (Int(mp3Source[8]) << 7) | Int(mp3Source[9])
            mp3Audio = mp3Source.dropFirst(10 + tagSize)
        } else {
            mp3Audio = mp3Source
        }
        func syncsafe(_ value: Int) -> Data {
            Data([
                UInt8((value >> 21) & 0x7F),
                UInt8((value >> 14) & 0x7F),
                UInt8((value >> 7) & 0x7F),
                UInt8(value & 0x7F),
            ])
        }
        func usltFrame(descriptor: String, text: String) -> Data {
            // ID3v2.4 USLT: encoding 3 (UTF-8), language "eng", descriptor + NUL, text.
            let payload = Data([3]) + Data("eng".utf8) + Data(descriptor.utf8) + Data([0]) + Data(text.utf8)
            return Data("USLT".utf8) + syncsafe(payload.count) + Data([0, 0]) + payload
        }
        let frames = usltFrame(descriptor: "plain", text: "Plain MP3 lyrics")
            + usltFrame(descriptor: "synced", text: "[00:01.00] Hello MP3")
        let mp3URL = try store.file("lyrics.mp3", data: Data("ID3".utf8) + Data([4, 0, 0]) + syncsafe(frames.count) + frames + mp3Audio)
        let mp3Meta = await loadMetadata(from: mp3URL, includeArtwork: false, includeLyrics: true)
        #expect(mp3Meta.lyrics?.isSynced == true)
        #expect(mp3Meta.lyrics?.lines.first?.text == "Hello MP3")
        #expect(await loadMetadata(from: mp3URL, includeArtwork: false, includeLyrics: false).lyrics == nil)

        // Export fixture M4A with an iTunes ©lyr metadata item via AVAssetExportSession.
        let m4aURL = store.root.appendingPathComponent("lyrics.m4a")
        let asset = try AVURLAsset(url: fixture("tagged.m4a"))
        let exporter = try #require(AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough))
        let item = AVMutableMetadataItem()
        item.identifier = .iTunesMetadataLyrics
        item.value = "[00:02.00] Hello M4A" as NSString
        exporter.metadata = [item]
        try await exporter.export(to: m4aURL, as: .m4a)
        let m4aMeta = await loadMetadata(from: m4aURL, includeArtwork: false, includeLyrics: true)
        #expect(m4aMeta.lyrics?.isSynced == true)
        #expect(m4aMeta.lyrics?.lines.first?.text == "Hello M4A")
    }

    @Test func sidecarLrcResolutionAndPrecedence() async throws {
        let store = try TestStore()
        let plainFlac = try store.file("plain.flac", data: flacWithComments([Data("LYRICS=Plain embedded".utf8)]))
        _ = try store.file("plain.lrc", data: Data("[00:02.00] Synced sidecar".utf8))

        let skipped = await loadMetadata(from: plainFlac, includeArtwork: false, includeLyrics: false)
        #expect(skipped.lyrics == nil)

        let syncedWins = await loadMetadata(from: plainFlac, includeArtwork: false, includeLyrics: true)
        #expect(syncedWins.lyrics?.isSynced == true)
        #expect(syncedWins.lyrics?.lines.first?.text == "Synced sidecar")

        // Synced embedded lyrics stay preferred over a plain sidecar file.
        let syncedFlac = try store.file("synced.flac", data: flacWithComments([Data("LYRICS=[00:04.00] Synced embedded".utf8)]))
        _ = try store.file("synced.lrc", data: Data("Plain sidecar".utf8))
        let embeddedWins = await loadMetadata(from: syncedFlac, includeArtwork: false, includeLyrics: true)
        #expect(embeddedWins.lyrics?.isSynced == true)
        #expect(embeddedWins.lyrics?.lines.first?.text == "Synced embedded")

        // Latin-1 and UTF-16 BOM sidecars decode cleanly without mojibake.
        let latinFlac = try store.file("latin.flac", data: flacWithComments([]))
        let latinData = try #require("[00:01.00] Café".data(using: .isoLatin1))
        _ = try store.file("latin.lrc", data: latinData)
        let latinLoaded = await loadMetadata(from: latinFlac, includeArtwork: false, includeLyrics: true)
        #expect(latinLoaded.lyrics?.lines.first?.text == "Café")

        let utf16Flac = try store.file("utf16.flac", data: flacWithComments([]))
        let utf16Data = try #require("[00:03.00] Hello".data(using: .utf16))
        _ = try store.file("utf16.lrc", data: utf16Data)
        let utf16Loaded = await loadMetadata(from: utf16Flac, includeArtwork: false, includeLyrics: true)
        #expect(utf16Loaded.lyrics?.lines.first?.text == "Hello")

        // Symlinked and uppercase .LRC sidecars both resolve cleanly.
        let symlinkTarget = try store.file("shared/target.LRC", data: Data("[00:06.00] Linked lyric".utf8))
        let linkedFlac = try store.file("linked.flac", data: flacWithComments([]))
        let symlinkURL = store.root.appendingPathComponent("linked.LRC")
        try FileManager.default.createSymbolicLink(at: symlinkURL, withDestinationURL: symlinkTarget)
        let linkedLoaded = await loadMetadata(from: linkedFlac, includeArtwork: false, includeLyrics: true)
        #expect(linkedLoaded.lyrics?.lines.first?.text == "Linked lyric")
    }

    @Test @MainActor func livePlaybackTimeTracksTransportWhilePlaying() async throws {
        let store = try TestStore()
        let transport = FakeTransport()
        let player = testPlayer(store, transport: transport)
        let tracks = testTracks(root: store.root)
        player.play(tracks[0], in: tracks)
        try await eventually { player.isPlaying }
        transport.currentTime = 42.35
        #expect(player.livePlaybackTime == 42.35)
        player.togglePlayPause()
        transport.currentTime = 99
        #expect(player.livePlaybackTime == 42.35)
    }

    private func integer(_ value: Int, littleEndian: Bool = false) -> Data {
        let bytes = (0 ..< 4).map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) }
        return Data(littleEndian ? bytes : bytes.reversed())
    }

    private func flacWithComments(_ entries: [Data]) -> Data {
        var comments = integer(0, littleEndian: true) + integer(entries.count, littleEndian: true)
        for entry in entries {
            comments += integer(entry.count, littleEndian: true) + entry
        }
        var data = Data("fLaC".utf8)
        data.append(4 | 0x80)
        data += integer(comments.count).dropFirst()
        data += comments
        return data
    }
}
