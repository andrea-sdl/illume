import Foundation

/// The fields an object in a recipe accepts. A misspelled field stops the
/// command, because ignoring it would render the wrong movie without a word.
struct Fields {
    let names: [String]
    var nested = [String: Fields]()
    /// Allowed but not used, so error messages never suggest them.
    let notes: Set<String>

    init<Key: CodingKey & CaseIterable>(_ keys: Key.Type, nested: [String: Fields] = [:], notes: Set<String> = []) {
        names = keys.allCases.map(\.stringValue)
        self.nested = nested
        self.notes = notes
    }

    func problems(in value: Any, at path: String = "") -> [String] {
        if let list = value as? [Any] {
            return list.enumerated().flatMap { problems(in: $1, at: "\(path)[\($0)]") }
        }
        guard let object = value as? [String: Any] else { return [] }
        return object.keys.sorted().filter { !notes.contains($0) }.flatMap { key -> [String] in
            let place = path.isEmpty ? key : "\(path).\(key)"
            guard names.contains(key) else { return ["Unknown field \(place)." + suggestion(for: key)] }
            guard let fields = nested[key], let child = object[key] else { return [] }
            return fields.problems(in: child, at: place)
        }
    }

    private func suggestion(for key: String) -> String {
        let ranked = names.map { ($0, editDistance(key.lowercased(), $0.lowercased())) }.min { $0.1 < $1.1 }
        guard let (name, distance) = ranked, distance <= max(1, min(3, key.count / 2)) else {
            return " Use one of: \(names.joined(separator: ", "))."
        }
        return " Did you mean \(name)?"
    }
}

/// Typing mistakes between two words. Swapping two neighbors counts as one.
func editDistance(_ first: String, _ second: String) -> Int {
    let a = Array(first), b = Array(second)
    var table = [[Int]](repeating: [Int](repeating: 0, count: b.count + 1), count: a.count + 1)
    for i in 0...a.count { table[i][0] = i }
    for j in 0...b.count { table[0][j] = j }
    for i in a.indices {
        for j in b.indices {
            let change = a[i] == b[j] ? 0 : 1
            var best = min(table[i][j+1] + 1, table[i+1][j] + 1, table[i][j] + change)
            if i > 0, j > 0, a[i] == b[j-1], a[i-1] == b[j] { best = min(best, table[i-1][j-1] + 1) }
            table[i+1][j+1] = best
        }
    }
    return table[a.count][b.count]
}

protocol Checked: Decodable {
    static var fields: Fields { get }
}

func decodeChecked<T: Checked>(_ data: Data, from name: String) throws -> T {
    try decode(data, from: name) { T.fields.problems(in: $0) }
}
func loadRecipe(_ url: URL) throws -> Recipe {
    try require(!["mov", "mp4", "m4a", "m4v", "wav"].contains(url.pathExtension.lowercased()),
                "\(url.lastPathComponent) is not a recipe. To look at a movie, name it as a clip in a new recipe")
    return try decodeChecked(Data(contentsOf: url), from: url.lastPathComponent)
}
func loadStyles(_ recipe: Recipe, root: URL) throws -> [String: Look] {
    guard let name = recipe.styles else { return [:] }
    return try decode(Data(contentsOf: root.appendingPathComponent(name)), from: name) { value in
        guard let styles = value as? [String: Any] else { return [] }
        return styles.keys.sorted().flatMap { Look.fields.problems(in: styles[$0] ?? [:], at: $0) }
    }
}

private func decode<T: Decodable>(_ data: Data, from name: String, problems: (Any) -> [String]) throws -> T {
    let value: Any
    do {
        value = try JSONSerialization.jsonObject(with: data)
    } catch {
        let reason = (error as NSError).userInfo[NSDebugDescriptionErrorKey] as? String
        throw Failure("\(name) is not valid JSON. \(reason ?? "")")
    }
    let found = problems(value)
    try require(found.isEmpty, ([name + ":"] + found).joined(separator: "\n"))
    do {
        return try JSONDecoder().decode(T.self, from: data)
    } catch let error as DecodingError {
        throw Failure("\(name): \(explain(error))")
    }
}

private func explain(_ error: DecodingError) -> String {
    func place(_ path: [CodingKey]) -> String {
        path.reduce("") { result, key in
            if let index = key.intValue { return result + "[\(index)]" }
            return result.isEmpty ? key.stringValue : result + "." + key.stringValue
        }
    }
    switch error {
    case .keyNotFound(let key, let context): return "Missing field \(place(context.codingPath + [key]))"
    case .typeMismatch(_, let context), .valueNotFound(_, let context), .dataCorrupted(let context):
        return "Invalid value in \(place(context.codingPath)). \(context.debugDescription)"
    @unknown default: return String(describing: error)
    }
}
