#!/usr/bin/env python3
"""CI-only patch: the real project links ffmpeg-kit from a folder outside the
repo (../ffmpeg-kit-ios-full). That build is retired upstream, so CI drops the
ffmpeg frameworks and swaps in a stub. compressAudio() then returns its input
unchanged; nothing in the screens or tests under CI needs ffmpeg.
Never run this on a developer machine: it edits the project in place."""
import pathlib, re, sys

root = pathlib.Path(sys.argv[1] if len(sys.argv) > 1 else ".")
pbx = root / "musicApp.xcodeproj/project.pbxproj"
src = pbx.read_text()
pat = re.compile(r"(ffmpegkit|libavcodec|libavdevice|libavfilter|libavformat|libavutil|libswresample|libswscale)\.xcframework")
kept = [l for l in src.splitlines(keepends=True) if not pat.search(l)]
pbx.write_text("".join(kept))
print(f"pbxproj: dropped {len(src.splitlines()) - len(kept)} ffmpeg lines")

ep = root / "musicApp/EmbeddedPython.swift"
ep.write_text(ep.read_text().replace("import ffmpegkit\n", "", 1))
(root / "musicApp/CIFFmpegStub.swift").write_text('''// CI ONLY - written by ci/patch_for_ci.py, never committed.
final class CIReturnCode { func isValueSuccess() -> Bool { false } }
final class CIFFmpegSession {
    func getReturnCode() -> CIReturnCode? { nil }
    func getFailStackTrace() -> String? { "ffmpeg stubbed in CI" }
}
enum FFmpegKit { static func execute(_ command: String) -> CIFFmpegSession? { nil } }
''')
print("ffmpeg stub written")
