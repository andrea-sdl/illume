import Foundation

/// Restrict agent requests to explicitly selected local directories.
/// The direct CLI continues to accept the user's own paths.
public struct MediaScope: Sendable {
    public let roots: [URL]

    public init(paths: [String]) throws {
        let directories = paths.isEmpty ? [FileManager.default.currentDirectoryPath] : paths
        roots = try directories.map { path in
            let directory = URL(fileURLWithPath: path).resolvingSymlinksInPath()
            let info = try directory.resourceValues(forKeys: [.isDirectoryKey])
            try require(info.isDirectory == true && directory.path != "/", "Choose a project directory with --root")
            return directory
        }
    }

    public func validate(_ url: URL, output: Bool = false, sidecar: Bool = false) throws {
        let manager = FileManager.default
        try require(url.isFileURL && !url.path.contains("\0"), "Expected local file")
        let parent = url.deletingLastPathComponent().resolvingSymlinksInPath()
        try require(roots.contains { parent.path == $0.path || parent.path.hasPrefix($0.path + "/") },
                    "Outside configured media roots")
        let exists = manager.fileExists(atPath: url.path)
        let link = (try? manager.destinationOfSymbolicLink(atPath: url.path)) != nil
        if output {
            try require(!exists && !link, "Output must be a new file")
            return
        }
        if sidecar && !exists && !link { return }
        let path = url.resolvingSymlinksInPath()
        try require(roots.contains { path.path.hasPrefix($0.path + "/") }, "Outside configured media roots")
        let info = try path.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        try require(info.isRegularFile == true, "Expected regular file")
        if sidecar || ["json","cube"].contains(path.pathExtension.lowercased()) {
            try require((info.fileSize ?? Int.max) <= 32 * 1024 * 1024, "Metadata exceeds 32 MiB")
        }
    }

    func validate(_ recipe: Recipe, at folder: URL) throws {
        try require(recipe.clips.count <= 4096 && (recipe.layers?.count ?? 0) <= 10000 &&
                    (recipe.audioTracks?.count ?? 0) <= 1000, "Timeline too large")
        var assets = [recipe.styles,recipe.lut,recipe.pqLUT,recipe.focus,recipe.stabilization]
        for clip in recipe.clips { assets.append(contentsOf: [clip.file, clip.soundtrack]) }
        assets += (recipe.audioTracks ?? []).map(\.file)
        for layer in recipe.layers ?? [] {
            try require((layer.text?.utf8.count ?? 0) <= 4096 && (layer.keyframes?.count ?? 0) <= 4096, "Layer too large")
            assets.append(layer.file)
        }
        for name in Set(assets.compactMap({ $0 })) {
            try checkRelative(name)
            try validate(folder.appendingPathComponent(name))
        }
        for name in recipe.projects {
            try checkRelative(name)
            let project = folder.appendingPathComponent(name).resolvingSymlinksInPath()
            try require(roots.contains { project.path == $0.path || project.path.hasPrefix($0.path + "/") },
                        "Outside configured media roots")
        }
    }

    private func checkRelative(_ name: String) throws {
        try require(!name.hasPrefix("/") && !name.split(separator: "/").contains(".."), "Use relative media paths")
    }
}
