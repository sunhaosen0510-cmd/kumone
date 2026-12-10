import Foundation
import Testing
@testable import KumoneCore

@Suite("Audio source track matcher tests")
struct AudioSourceTrackMatcherTests {
    @Test func acceptsMatchingTitleArtistAndDuration() throws {
        let track = try makeTrack(name: "Blue Moon (Live)", artist: "Example Artist", durationMS: 180_000)

        #expect(AudioSourceTrackMatcher.matches(
            track: track,
            title: "Blue Moon - Live",
            artist: "Example Artist / Guest",
            durationMS: 183_000
        ))
    }

    @Test func rejectsWrongArtistVersionOrDuration() throws {
        let track = try makeTrack(name: "Blue Moon (Live)", artist: "Example Artist", durationMS: 180_000)

        #expect(!AudioSourceTrackMatcher.matches(
            track: track,
            title: "Blue Moon (Live)",
            artist: "Another Artist",
            durationMS: 180_000
        ))
        #expect(!AudioSourceTrackMatcher.matches(
            track: track,
            title: "Blue Moon (Remix)",
            artist: "Example Artist",
            durationMS: 180_000
        ))
        #expect(!AudioSourceTrackMatcher.matches(
            track: track,
            title: "Blue Moon (Live)",
            artist: "Example Artist",
            durationMS: 186_000
        ))
    }

    @Test func acceptsParentheticalDecorationsAndBilingualArtists() throws {
        let englishTrack = try makeTrack(name: "Big Big World", artist: "Emilia", durationMS: 205_000)
        #expect(AudioSourceTrackMatcher.score(
            track: englishTrack,
            title: "Big Big World (Complete version originally performed by Emilia)",
            artist: "Emilia",
            durationMS: 204_000
        ) != nil)

        let bilingualTrack = try makeTrack(name: "寂寞烟火", artist: "朱婧汐 Akini Jing", durationMS: 273_000)
        #expect(AudioSourceTrackMatcher.score(
            track: bilingualTrack,
            title: "寂寞烟火",
            artist: "朱婧汐",
            durationMS: 274_000
        ) != nil)
        #expect(AudioSourceTrackMatcher.keyword(for: bilingualTrack) == "寂寞烟火 朱婧汐")

        // Ensure non-conflict marker "demo" never false-positives on words like "Demons".
        let demons = try makeTrack(name: "Demons", artist: "Imagine Dragons", durationMS: 177_000)
        #expect(AudioSourceTrackMatcher.score(
            track: demons,
            title: "Demons (Remastered)",
            artist: "Imagine Dragons",
            durationMS: 177_000
        ) != nil)
    }

    @Test func rejectsShortTrialStreams() {
        #expect(!AudioSourceTrackMatcher.isAcceptableResolvedDuration(trackDurationMS: 240_000, resolvedDurationMS: 60_000))
        #expect(!AudioSourceTrackMatcher.isAcceptableResolvedDuration(trackDurationMS: 200_000, resolvedDurationMS: 30_000))
        #expect(AudioSourceTrackMatcher.isAcceptableResolvedDuration(trackDurationMS: 205_000, resolvedDurationMS: 204_000))
        #expect(AudioSourceTrackMatcher.isAcceptableResolvedDuration(trackDurationMS: 205_000, resolvedDurationMS: nil))

        // Rejects disguised 60-second VIP preview MP3 (~961 KB for a 4m33s track)
        #expect(!AudioSourceTrackMatcher.isAcceptableFileSize(trackDurationMS: 273_000, byteCount: 961_483))
        #expect(AudioSourceTrackMatcher.isAcceptableFileSize(trackDurationMS: 242_000, byteCount: 3_866_774))
        #expect(AudioSourceTrackMatcher.isAcceptableFileSize(trackDurationMS: 242_000, byteCount: nil))
        #expect(AudioSourceTrackMatcher.isAcceptableFileSize(trackDurationMS: 45_000, byteCount: 400_000))
    }

    @Test func scoresBilibiliVideoCandidatesStrictly() throws {
        let track = try makeTrack(name: "1000x", artist: "BROODS", durationMS: 242_000)

        let validScore = AudioSourceTrackMatcher.scoreVideo(
            track: track,
            videoTitle: "【Hi-Res】<em class=\"keyword\">BROODS</em> - 1000x (Official Audio)",
            author: "MusicChannel",
            durationMS: 243_000
        )
        #expect(validScore != nil)

        // Handles HTML entities (&#x27;) and colloquial contractions ("Gonna" vs "Going to")
        let westlife = try makeTrack(
            name: "Nothing's Going to Change My Love for You",
            artist: "Westlife",
            durationMS: 229_000
        )
        #expect(AudioSourceTrackMatcher.scoreVideo(
            track: westlife,
            videoTitle: "「西城男孩」Nothing&#x27;s Gonna Change My Love For You - Westlife【Hi-Res】",
            author: "MusicHD",
            durationMS: 229_000
        ) != nil)

        // Rejects long compilation / MV video (> 10s delta)
        #expect(AudioSourceTrackMatcher.scoreVideo(
            track: track,
            videoTitle: "BROODS - 1000x",
            author: "Uploader",
            durationMS: 546_000
        ) == nil)

        // Rejects cover / piano versions
        #expect(AudioSourceTrackMatcher.scoreVideo(
            track: track,
            videoTitle: "BROODS - 1000x 吉他翻唱",
            author: "CoverGuy",
            durationMS: 242_000
        ) == nil)
    }

    private func makeTrack(name: String, artist: String, durationMS: Int) throws -> Track {
        let data = Data(
            """
            {
              "id": 1,
              "name": "\(name)",
              "ar": [{"id": 2, "name": "\(artist)"}],
              "al": {"id": 3, "name": "Album", "picUrl": null},
              "dt": \(durationMS)
            }
            """.utf8
        )
        return try JSONDecoder().decode(Track.self, from: data)
    }
}
