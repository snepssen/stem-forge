import Testing
@testable import StemForgeKit

@Suite struct ComponentsTests {
    @Test func ffmpegLicenceFollowsTheBuild() throws {
        let gpl3 = try #require(FFmpegInfo.parse("""
            ffmpeg version 9.0.2 Copyright (c) 2000-2026 the FFmpeg developers
            configuration: --prefix=/x --enable-version3 --enable-gpl --enable-libx264
            """, path: "/x/ffmpeg"))
        #expect(gpl3.version == "9.0.2")
        #expect(gpl3.license == "GPL-3.0-or-later")

        let lgpl = try #require(FFmpegInfo.parse("ffmpeg version n7.1\nconfiguration: --enable-shared", path: "f"))
        #expect(lgpl.license == "LGPL-2.1-or-later")

        let nonfree = try #require(FFmpegInfo.parse("ffmpeg version 6\nconfiguration: --enable-gpl --enable-nonfree", path: "f"))
        #expect(nonfree.license == "Non-free build")

        #expect(FFmpegInfo.parse("sox: SoX v14", path: "f") == nil)
    }
}
