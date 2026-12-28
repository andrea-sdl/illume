import AVFoundation
import CoreImage
import CryptoKit
import Foundation
import XCTest
@testable import illume
@testable import LumeKit

private extension GraphicsProject {
    /// Renders as the only layer of a recipe.
    func movie(access: GraphicsAccess, cache: URL) async throws -> URL {
        var fingerprints = [URL: String]()
        return try await movie(access: access, cache: cache, fingerprints: &fingerprints)
    }
}

final class GraphicsTests: XCTestCase {
    private var root = URL(fileURLWithPath: "/")
    private let manager = FileManager.default

    override func setUpWithError() throws {
        root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try manager.removeItem(at: root) }

    private func write(_ text: String, to path: String, executable: Bool = false) throws {
        let file = root.appendingPathComponent(path)
        try manager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
        if executable { try manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path) }
    }

    private func recipe(_ layers: String, mode: String = "sdr") throws -> Recipe {
        try JSONDecoder().decode(Recipe.self, from: Data(#"{"mode":"\#(mode)","clips":[{"file":"v.mov"}],"layers":[\#(layers)]}"#.utf8))
    }

    private func project(_ name: String = "intro", composition: String? = nil, fps: Int? = nil) throws -> GraphicsProject {
        try GraphicsProject(name: name, root: root, composition: composition, fps: fps)
    }

    func testLayerRules() throws {
        XCTAssertNoThrow(try recipe(#"{"project":"intro"}"#).check())
        XCTAssertNoThrow(try recipe(#"{"project":"intro","composition":"parts/title.html"}"#).check())
        for layer in [#"{"text":"No style"}"#, #"{"style":"a","composition":"Title"}"#,
                      #"{"project":"intro","file":"b.mov"}"#, #"{"project":"intro","composition":"--config=x"}"#,
                      #"{"project":"intro","composition":"../x.html"}"#, #"{"project":"intro","composition":"/x.html"}"#] {
            XCTAssertThrowsError(try recipe(layer).check(), layer)
        }
        // A recipe must not choose which file stands in for the rendered project.
        XCTAssertNil(try recipe(#"{"project":"intro","rendered":"file:///private.mov"}"#).layers?.first?.rendered)
    }

    func testProjectsNeedPermission() throws {
        let graphics = try recipe(#"{"project":"intro"},{"project":"intro"},{"project":"old","enabled":false}"#)
        XCTAssertEqual(graphics.projects, ["intro"])
        XCTAssertThrowsError(try GraphicsAccess.denied.check(graphics))
        XCTAssertNoThrow(try GraphicsAccess(allowed: true).check(graphics))
        XCTAssertNoThrow(try GraphicsAccess.denied.check(try recipe(#"{"style":"a"}"#)))
    }

    func testProjectsStayInsideTheAllowedFolders() throws {
        try write("", to: "media/v.mov")
        try write("", to: "media/intro/index.html")
        try write("", to: "private/index.html")
        let media = root.appendingPathComponent("media")
        try manager.createSymbolicLink(at: media.appendingPathComponent("link"),
                                       withDestinationURL: root.appendingPathComponent("private"))
        let scope = try MediaScope(paths: [media.path])
        XCTAssertNoThrow(try scope.validate(try recipe(#"{"project":"intro"}"#), at: media))
        for name in ["../private", "link", root.path + "/private"] {
            XCTAssertThrowsError(try scope.validate(try recipe(#"{"project":"\#(name)"}"#), at: media), name)
        }
    }

    func testChoosesTheTool() throws {
        try write("", to: "intro/index.html")
        XCTAssertEqual(try project().tool, .hyperframes)
        XCTAssertThrowsError(try project(composition: "missing.html"))
        XCTAssertThrowsError(try project("missing"))
        let output = URL(fileURLWithPath: "/tmp/a.mov")
        XCTAssertEqual(try project(fps: 25).arguments(to: output).suffix(2), ["--fps", "25"])

        try write(#"{"dependencies":{"remotion":"4.0.0"}}"#, to: "react/package.json")
        XCTAssertThrowsError(try project("react"), "Remotion needs a composition")
        let react = try project("react", composition: "Title")
        XCTAssertEqual(react.tool, .remotion)
        XCTAssertEqual(react.arguments(to: output).prefix(3), ["render", "Title", "/tmp/a.mov"])
    }

    func testFindsTheInstalledTool() throws {
        try write("", to: "intro/index.html")
        XCTAssertThrowsError(try project().findTool(["ILLUME_HYPERFRAMES": "hyperframes"]))
        try write("#!/bin/sh\n", to: "bin/hyperframes", executable: true)
        XCTAssertEqual(try project().findTool(["PATH": root.path + "/bin"]).path, root.path + "/bin/hyperframes")
        try write("#!/bin/sh\n", to: "node_modules/.bin/hyperframes", executable: true)
        XCTAssertEqual(try project().findTool(["PATH": root.path + "/bin"]).path, root.path + "/node_modules/.bin/hyperframes")
        XCTAssertEqual(try project().findTool(["ILLUME_HYPERFRAMES": root.path + "/bin/hyperframes"]).path,
                       root.path + "/bin/hyperframes")
    }

    func testRendersAgainOnlyAfterAChange() async throws {
        try write("one", to: "intro/index.html")
        // Stands in for HyperFrames. Writes its own files into the project, as the real one does.
        try write("""
        #!/bin/sh
        echo run >> "$PWD/../runs"
        mkdir -p .hyperframes renders && date > .hyperframes/log && date > renders/old.mov
        while [ "$1" != --output ]; do shift; done
        cp index.html "$2"
        if grep -q broken index.html; then echo "Line 3 is broken"; echo "    at main (index.js:1)"; exit 2; fi
        """, to: "node_modules/.bin/hyperframes", executable: true)
        let cache = root.appendingPathComponent("cache")
        let access = GraphicsAccess(allowed: true)
        func runs() throws -> Int { try String(contentsOf: root.appendingPathComponent("runs"), encoding: .utf8).split(separator: "\n").count }

        let first = try await project().movie(access: access, cache: cache)
        XCTAssertEqual(try String(contentsOf: first, encoding: .utf8), "one")
        let same = try await project().movie(access: access, cache: cache)
        XCTAssertEqual(same, first)
        XCTAssertEqual(try runs(), 1)

        try write("changed", to: "intro/index.html")
        let second = try await project().movie(access: access, cache: cache)
        XCTAssertNotEqual(second, first)
        XCTAssertEqual(try runs(), 2)

        try write("broken page", to: "intro/index.html")
        do {
            _ = try await project().movie(access: access, cache: cache)
            XCTFail("Expected the tool's error")
        } catch {
            XCTAssertEqual(String(describing: error), "intro: hyperframes failed\nLine 3 is broken")
        }
        XCTAssertEqual(try manager.contentsOfDirectory(atPath: cache.path).count, 2, "Left a partial movie")
    }

    /// Stands in for HyperFrames. Copies the chosen composition and logs each run.
    private func installCopyingTool(also command: String = "") throws {
        try write("""
        #!/bin/sh
        while [ $# -gt 0 ]; do
          case "$1" in --output) output="$2";; --composition) page="$2";; esac
          shift
        done
        echo "$page" >> "$PWD/../runs"
        cp "$page" "$output"
        \(command)
        """, to: "node_modules/.bin/hyperframes", executable: true)
    }

    private func runs() throws -> [String] {
        try String(contentsOf: root.appendingPathComponent("runs"), encoding: .utf8).split(separator: "\n").map(String.init)
    }

    func testLayersOfOneProjectKeepTheirOwnMovies() async throws {
        try write("A", to: "intro/a.html")
        try write("B", to: "intro/b.html")
        try installCopyingTool()
        let cache = root.appendingPathComponent("cache")
        func shown() async throws -> [String] {
            var cut = try recipe(["a", "b", "a"].map { #"{"project":"intro","composition":"\#($0).html","end":1}"# }.joined(separator: ","))
            try await cut.renderGraphics(root: root, duration: 1, access: GraphicsAccess(allowed: true), cache: cache)
            return try (cut.layers ?? []).map { try String(contentsOf: XCTUnwrap($0.rendered), encoding: .utf8) }
        }
        let first = try await shown(), second = try await shown()
        XCTAssertEqual(first, ["A", "B", "A"])
        XCTAssertEqual(second, first)
        XCTAssertEqual(try runs(), ["a.html", "b.html"])
    }

    func testLaterLayersSeeFilesThatChangedDuringARender() async throws {
        try write("A", to: "intro/a.html")
        try write("old", to: "other/b.html")
        // Rendering the first project also edits the second one.
        try installCopyingTool(also: #"[ "$page" = a.html ] && echo changed > ../other/b.html; exit 0"#)
        let cache = root.appendingPathComponent("cache")
        let access = GraphicsAccess(allowed: true)
        // The old version of the second project is already in the cache.
        _ = try await project("other", composition: "b.html").movie(access: access, cache: cache)
        var cut = try recipe(#"""
        {"project":"other","composition":"b.html","end":1},{"project":"intro","composition":"a.html","end":1},
        {"project":"other","composition":"b.html","end":1}
        """#)
        try await cut.renderGraphics(root: root, duration: 1, access: access, cache: cache)
        let shown = try (cut.layers ?? []).map { try String(contentsOf: XCTUnwrap($0.rendered), encoding: .utf8) }
        XCTAssertEqual(shown, ["old", "A", "changed\n"])
    }

    func testAnEditBetweenLayersIsNotStoredAsTheOldVersion() async throws {
        try write("A", to: "intro/a.html")
        try write("old", to: "intro/b.html")
        try installCopyingTool()
        let cache = root.appendingPathComponent("cache"), page = root.appendingPathComponent("intro/b.html")
        let access = GraphicsAccess(allowed: true)
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        try manager.setAttributes([.modificationDate: date], ofItemAtPath: page.path)
        let title = try project(composition: "a.html"), name = try project(composition: "b.html")
        let movie = try await title.movie(access: access, cache: cache)

        var fingerprints = [URL: String]()
        let reused = try await title.movie(access: access, cache: cache, fingerprints: &fingerprints)
        XCTAssertEqual(reused, movie)
        try write("new", to: "intro/b.html")
        let again = try await title.movie(access: access, cache: cache, fingerprints: &fingerprints)
        XCTAssertEqual(again, movie, "Layers that are already rendered share one reading of the project")
        let new = try await name.movie(access: access, cache: cache, fingerprints: &fingerprints)
        XCTAssertEqual(try String(contentsOf: new, encoding: .utf8), "new")

        // Going back to the first version, as a restored backup does, must not show the edit.
        try write("old", to: "intro/b.html")
        try manager.setAttributes([.modificationDate: date], ofItemAtPath: page.path)
        let old = try await name.movie(access: access, cache: cache)
        XCTAssertEqual(try String(contentsOf: old, encoding: .utf8), "old")
    }

    func testSkipsGraphicsThatAreOffScreen() throws {
        let layers = #"{"project":"a","end":2},{"project":"b","start":2,"end":4},{"project":"c","start":5},{"style":"s"}"#
        func shown(_ first: Double, _ last: Double, fps: String = "30") throws -> [Int] {
            let json = #"{"mode":"sdr","fps":\#(fps),"clips":[{"file":"v.mov"}],"layers":[\#(layers)]}"#
            var cut = try JSONDecoder().decode(Recipe.self, from: Data(json.utf8))
            cut.skipGraphics(before: first, after: last)
            return (cut.layers ?? []).indices.filter { cut.layers?[$0].enabled != false }
        }
        XCTAssertEqual(try shown(1, 1), [0, 3])
        XCTAssertEqual(try shown(3, 3), [1, 3])
        XCTAssertEqual(try shown(4.5, 4.5), [3])
        XCTAssertEqual(try shown(9, 9), [2, 3], "Without an end, a graphic may still be on screen")
        XCTAssertEqual(try shown(1, 6), [0, 1, 2, 3])
        // Between two frames, the picture comes from the earlier one.
        XCTAssertEqual(try shown(2.01, 2.01), [0, 1, 3])
        XCTAssertEqual(try shown(2.5, 2.5, fps: "null"), [0, 1, 3])
        XCTAssertEqual(try shown(.nan, .nan), [0, 1, 2, 3])
    }

    func testCancellationStopsTheTool() async throws {
        try write("", to: "intro/index.html")
        // The child must stop too, like a browser started by the real tool.
        try write("#!/bin/sh\nsleep 30 &\necho $! > ../child\nwait\n", to: "node_modules/.bin/hyperframes", executable: true)
        let cache = root.appendingPathComponent("cache"), child = root.appendingPathComponent("child")
        let project = try project()
        let task = Task { try await project.movie(access: GraphicsAccess(allowed: true), cache: cache) }
        var id: pid_t?
        for _ in 0..<200 where id == nil {
            try await Task.sleep(for: .milliseconds(20))
            id = (try? String(contentsOf: child, encoding: .utf8)).flatMap { pid_t($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        }
        let started = try XCTUnwrap(id)
        task.cancel()
        let result = await task.result
        XCTAssertThrowsError(try result.get()) { XCTAssertTrue($0 is CancellationError) }
        for _ in 0..<100 where kill(started, 0) == 0 { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertNotEqual(kill(started, 0), 0, "The tool's child is still running")
    }

    func testFingerprintMatchesBaselineAcrossFilesSymlinksAndSkippedDirs() throws {
        // Regular files, nested paths, hidden files/dirs, and skipped dirs.
        try write("<html>intro</html>", to: "intro/index.html")
        try write("export const x = 1;", to: "intro/src/components/Title.ts")
        try write("nested", to: "intro/assets/sub/icon.svg")
        try write("ignored-nm", to: "intro/node_modules/pkg/index.js")
        try write("ignored-renders", to: "intro/renders/old.mov")
        try write("ignored-out", to: "intro/out/bundle.js")
        try write("ignored-dist", to: "intro/dist/app.js")
        try write("ignored-file-named-out", to: "intro/misc/out")
        try write("ignored-git", to: "intro/.git/HEAD")
        try write("ignored-hidden-file", to: "intro/.DS_Store")
        try write("ignored-hidden-dir", to: "intro/.hyperframes/log")

        // External symlink targets.
        try write("logo-v1", to: "shared/logo.png")
        try write("inside-linked-dir", to: "shared_dir/secret.txt")

        let intro = root.appendingPathComponent("intro")
        try manager.createSymbolicLink(at: intro.appendingPathComponent("assets/logo.png"),
                                       withDestinationURL: root.appendingPathComponent("shared/logo.png"))
        try manager.createSymbolicLink(atPath: intro.appendingPathComponent("assets/logo_rel.png").path,
                                       withDestinationPath: "../../shared/logo.png")
        try manager.createSymbolicLink(at: intro.appendingPathComponent("assets/logo_chain.png"),
                                       withDestinationURL: intro.appendingPathComponent("assets/logo.png"))
        try manager.createSymbolicLink(at: intro.appendingPathComponent("assets/index_link.html"),
                                       withDestinationURL: intro.appendingPathComponent("index.html"))
        try manager.createSymbolicLink(at: intro.appendingPathComponent("assets/linked_dir"),
                                       withDestinationURL: root.appendingPathComponent("shared_dir"))
        try manager.createSymbolicLink(at: intro.appendingPathComponent("assets/broken.png"),
                                       withDestinationURL: root.appendingPathComponent("shared/does_not_exist.png"))

        // Reference baseline implementation resolving every entry's path.
        func baselineFingerprint(of folder: URL) throws -> String {
            let keys: [URLResourceKey] = [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey]
            let files = try XCTUnwrap(manager.enumerator(at: folder, includingPropertiesForKeys: keys,
                                                         options: [.skipsHiddenFiles, .producesRelativePathURLs]))
            var rows = [String]()
            for case let file as URL in files {
                if ["node_modules", "renders", "out", "dist"].contains(file.lastPathComponent) {
                    files.skipDescendants()
                    continue
                }
                guard let info = try? file.resolvingSymlinksInPath().resourceValues(forKeys: Set(keys)),
                      info.isDirectory != true else { continue }
                rows.append("\(file.relativePath)\t\(info.fileSize ?? 0)\t\(info.contentModificationDate?.timeIntervalSince1970 ?? 0)")
            }
            let joined = rows.sorted().joined(separator: "\n")
            return SHA256.hash(data: Data(joined.utf8)).map { String(format: "%02x", $0) }.joined()
        }

        let proj = try project()
        let initial = try proj.fingerprint()
        XCTAssertEqual(initial, try baselineFingerprint(of: proj.folder))

        // Edits inside skipped or hidden directories must not change the fingerprint.
        try write("updated-nm", to: "intro/node_modules/pkg/extra.js")
        try write("updated-renders", to: "intro/renders/new.mov")
        try write("updated-out", to: "intro/out/new.js")
        try write("updated-dist", to: "intro/dist/new.js")
        try write("updated-git", to: "intro/.git/index")
        try write("updated-linked-dir", to: "shared_dir/another.txt")
        XCTAssertEqual(try proj.fingerprint(), initial)

        // Editing the target of a symlinked file must change the fingerprint and match baseline.
        try write("logo-v2-longer-content", to: "shared/logo.png")
        let afterTargetEdit = try proj.fingerprint()
        XCTAssertNotEqual(afterTargetEdit, initial)
        XCTAssertEqual(afterTargetEdit, try baselineFingerprint(of: proj.folder))

        // Updating only the mtime of a symlink target (same byte size) must also change the fingerprint.
        let bumpedDate = Date(timeIntervalSince1970: 1_800_000_000)
        try manager.setAttributes([.modificationDate: bumpedDate],
                                  ofItemAtPath: root.appendingPathComponent("shared/logo.png").path)
        let afterTargetTouch = try proj.fingerprint()
        XCTAssertNotEqual(afterTargetTouch, afterTargetEdit)
        XCTAssertEqual(afterTargetTouch, try baselineFingerprint(of: proj.folder))

        // Editing a nested regular file must change the fingerprint and match baseline.
        try write("export const x = 222;", to: "intro/src/components/Title.ts")
        let afterRegularEdit = try proj.fingerprint()
        XCTAssertNotEqual(afterRegularEdit, afterTargetTouch)
        XCTAssertEqual(afterRegularEdit, try baselineFingerprint(of: proj.folder))
    }

    func testPreviewVersionFollowsTheProject() async throws {
        try write("", to: "intro/index.html")
        let path = root.appendingPathComponent("cut.json")
        try write(#"{"mode":"sdr","clips":[{"file":"v.mov"}],"layers":[{"project":"intro"}]}"#, to: "cut.json")
        let before = try await Preview.version(of: path)
        try write("", to: "intro/node_modules/a.js")
        let unchanged = try await Preview.version(of: path)
        XCTAssertEqual(unchanged, before)
        try write("new", to: "intro/index.html")
        let after = try await Preview.version(of: path)
        XCTAssertNotEqual(after, before)
        XCTAssertEqual(try Preview.projects(in: path), ["intro"])
    }

    func testPreviewVersionFollowsEveryLayer() async throws {
        for file in ["intro/a.html", "intro/dist/b.html", "titles/index.html"] { try write("", to: file) }
        let path = root.appendingPathComponent("cut.json")
        try write(#"""
        {"mode":"sdr","clips":[{"file":"v.mov"}],"layers":[{"project":"intro","composition":"a.html"},
          {"project":"intro","composition":"dist/b.html"},{"project":"titles"}]}
        """#, to: "cut.json")
        var versions = [try await Preview.version(of: path)]
        let unchanged = try await Preview.version(of: path)
        XCTAssertEqual(unchanged, versions[0])
        try write("new", to: "titles/index.html")
        versions.append(try await Preview.version(of: path))
        try write("new", to: "intro/a.html")
        versions.append(try await Preview.version(of: path))
        // Fingerprints skip dist, but this layer can no longer be drawn.
        try manager.removeItem(at: root.appendingPathComponent("intro/dist/b.html"))
        versions.append(try await Preview.version(of: path))
        try manager.removeItem(at: root.appendingPathComponent("titles"))
        versions.append(try await Preview.version(of: path))
        XCTAssertEqual(Set(versions).count, versions.count)
    }

    @MainActor func testNotesNameTheGraphic() throws {
        try write(#"{"low":{"kind":"video","x":0,"y":0,"width":0.5,"height":0.25}}"#, to: "styles.json")
        try write(#"""
        {"mode":"sdr","clips":[{"file":"v.mov"}],"styles":"styles.json","layers":[
          {"project":"intro","start":2,"end":6},
          {"project":"titles","composition":"Name","style":"low","start":4,"end":8,"sourceStart":1.5},
          {"project":"hidden","enabled":false}]}
        """#, to: "cut.json")
        let recipe: Recipe = try LumeKit.load(root.appendingPathComponent("cut.json"))
        let graphics = try PlacedGraphic.list(recipe, root: root, duration: 10)
        func note(at time: Double, from start: Double? = nil, stroke: [CGPoint] = []) throws -> [GraphicReference]? {
            let session = Session()
            session.movie = root.appendingPathComponent(UUID().uuidString)
            session.graphics = graphics
            session.anchor = start
            session.point = time
            session.draft = "Slower"
            var drawing = NoteStroke()
            stroke.forEach { drawing.append($0, in: CGRect(x: 0, y: 0, width: 1000, height: 1000)) }
            if !stroke.isEmpty { session.strokes = [drawing] }
            session.save()
            return try XCTUnwrap(session.notes.first).graphics
        }
        let intro = GraphicReference(layer: 0, project: "intro", composition: nil, seconds: 3)
        let title = GraphicReference(layer: 1, project: "titles", composition: "Name", seconds: 2.5)
        XCTAssertNil(try note(at: 1))
        XCTAssertEqual(try note(at: 5), [intro, title])
        XCTAssertEqual(try note(at: 5, stroke: [CGPoint(x: 100, y: 900), CGPoint(x: 200, y: 900)]), [intro, title])
        XCTAssertEqual(try note(at: 5, stroke: [CGPoint(x: 700, y: 100), CGPoint(x: 800, y: 200)]), [intro], "Drawn outside the title")
        XCTAssertEqual(try note(at: 3, from: 1)?.map(\.seconds), [0], "The range starts before the graphic")
        XCTAssertNil(try note(at: 8.5))
    }

    func testGraphicsWhiteFollowsBT2408() {
        XCTAssertEqual(graphicsSignal(1, 1, 1, mode: .pq)[0], 0.58, accuracy: 0.002)
        XCTAssertEqual(graphicsSignal(1, 1, 1, mode: .hlg)[1], 0.75, accuracy: 0.002)
        for mode in [Mode.pq, .hlg] {
            XCTAssertEqual(graphicsSignal(0, 0, 0, mode: mode)[2], 0, accuracy: 0.001)
        }
        XCTAssertNil(Cube(whiteFor: .sdr))
    }

    func testTransparentVideoBlends() async throws {
        // Half red over blue, blended on stored values as a browser does.
        let result = try await composite(mode: "sdr", transfer: AVVideoTransferFunction_ITU_R_709_2,
                                         primaries: AVVideoColorPrimaries_ITU_R_709_2, matrix: AVVideoYCbCrMatrix_ITU_R_709_2)
        let red = 0.2126 * 0.5 * 255, blue = 0.0722 * 0.5 * 255
        XCTAssertEqual(result.covered, 16 + (red + blue) * 219 / 255, accuracy: 3)
        XCTAssertEqual(result.clear, 16 + 0.0722 * 219, accuracy: 3)
    }

    func testStandardGraphicsOnHLG() async throws {
        let result = try await composite(mode: "hlg", transfer: AVVideoTransferFunction_ITU_R_2100_HLG,
                                         primaries: AVVideoColorPrimaries_ITU_R_2020, matrix: AVVideoYCbCrMatrix_ITU_R_2020,
                                         color: [255, 255, 255, 255])
        XCTAssertEqual(result.covered, 16 + 0.75 * 219, accuracy: 3)
        XCTAssertEqual(result.clear, 16 + 0.0593 * 219, accuracy: 3)
    }

    /// Luma where the graphic covers a blue clip, and where it is clear.
    private func composite(mode: String, transfer: String, primaries: String, matrix: String,
                           color: [UInt8] = [0, 0, 255, 128]) async throws -> (covered: Double, clear: Double) {
        try XCTSkipIf(MTLCreateSystemDefaultDevice() == nil, "Rendering needs Metal")
        let blue: [UInt8] = [255, 0, 0, 255]
        try await movie("v.mov", codec: mode == "sdr" ? .proRes422 : .hevc, transfer, primaries, matrix, left: blue, right: blue)
        try await movie("g.mov", codec: .proRes4444, AVVideoTransferFunction_ITU_R_709_2, AVVideoColorPrimaries_ITU_R_709_2,
                        AVVideoYCbCrMatrix_ITU_R_709_2, left: color, right: [0, 0, 0, 0])
        try write(#"{"full":{"kind":"video"}}"#, to: "styles.json")
        try write(#"{"mode":"\#(mode)","styles":"styles.json","clips":[{"file":"v.mov"}],"layers":[{"style":"full","file":"g.mov"}]}"#, to: "cut.json")
        let output = root.appendingPathComponent("result.mov")
        _ = try await export(root.appendingPathComponent("cut.json"), to: output)
        let asset = AVURLAsset(url: output)
        let track = try await asset.loadTracks(withMediaType: .video).first
        let frames = AVAssetReaderTrackOutput(track: try XCTUnwrap(track), outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange])
        let reader = try AVAssetReader(asset: asset)
        reader.add(frames)
        XCTAssertTrue(reader.startReading())
        let pixels = try XCTUnwrap(CMSampleBufferGetImageBuffer(try XCTUnwrap(frames.copyNextSampleBuffer())))
        CVPixelBufferLockBaseAddress(pixels, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
        let row = CVPixelBufferGetBytesPerRowOfPlane(pixels, 0) * 90
        let y = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(pixels, 0)).assumingMemoryBound(to: UInt8.self)
        return (Double(y[row + 80]), Double(y[row + 240]))
    }

    /// A 320 × 180 movie with two halves of BGRA color, stored without conversion of tags.
    private func movie(_ name: String, codec: AVVideoCodecType, _ transfer: String, _ primaries: String, _ matrix: String,
                       left: [UInt8], right: [UInt8]) async throws {
        let writer = try AVAssetWriter(outputURL: root.appendingPathComponent(name), fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: codec, AVVideoWidthKey: 320, AVVideoHeightKey: 180,
            AVVideoColorPropertiesKey: [AVVideoColorPrimariesKey: primaries, AVVideoTransferFunctionKey: transfer,
                                        AVVideoYCbCrMatrixKey: matrix]])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: 320, kCVPixelBufferHeightKey as String: 180])
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        for frame in 0..<15 {
            while !input.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 1_000_000) }
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, try XCTUnwrap(adaptor.pixelBufferPool), &buffer)
            let pixels = try XCTUnwrap(buffer)
            for (key, value) in [(kCVImageBufferColorPrimariesKey, primaries), (kCVImageBufferTransferFunctionKey, transfer),
                                 (kCVImageBufferYCbCrMatrixKey, matrix), (kCVImageBufferAlphaChannelModeKey, kCVImageBufferAlphaChannelMode_StraightAlpha as String)] {
                CVBufferSetAttachment(pixels, key, value as CFString, .shouldPropagate)
            }
            CVPixelBufferLockBaseAddress(pixels, [])
            let bytes = try XCTUnwrap(CVPixelBufferGetBaseAddress(pixels)).assumingMemoryBound(to: UInt8.self)
            for row in 0..<180 {
                for column in 0..<320 {
                    for channel in 0..<4 {
                        bytes[row * CVPixelBufferGetBytesPerRow(pixels) + column * 4 + channel] = (column < 160 ? left : right)[channel]
                    }
                }
            }
            CVPixelBufferUnlockBaseAddress(pixels, [])
            XCTAssertTrue(adaptor.append(pixels, withPresentationTime: CMTime(value: Int64(frame), timescale: 30)))
        }
        input.markAsFinished()
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed)
    }
}
