import Foundation

struct Poem: Decodable { let paragraphs: [String] }
let args = CommandLine.arguments
let source = URL(fileURLWithPath: args[1])
var lines: [String: String] = [:]
var ambiguous = Set<String>()

func add(_ start: String, _ mark: Character, _ end: String) {
    guard (4...16).contains(start.count), (2...20).contains(end.count),
          (start + end).unicodeScalars.allSatisfy(\.properties.isIdeographic) else { return }
    let tail = String(mark) + end
    if let old = lines[start], old != tail { ambiguous.insert(start) }
    lines[start] = tail
}

func collect(_ text: String) {
    var previous = "", current = ""
    var mark: Character = "，"
    for char in text + "。" {
        if "，。！？；、".contains(char) {
            if current.isEmpty { continue }
            add(previous, mark, current)
            (previous, mark, current) = (current, char, "")
        } else if !char.isWhitespace {
            current.append(char)
        }
    }
}

for file in ["tang.json", "song.json"] {
    let data = try Data(contentsOf: source.appendingPathComponent(file))
    let poems = try JSONDecoder().decode([Poem].self, from: data)
    for poem in poems {
        let full = poem.paragraphs.joined()
        collect(full.applyingTransform(StringTransform("Traditional-Simplified"), reverse: false) ?? full)
    }
}
// Alternate readings of public-domain poems in the bundled Wanxiang prediction dictionary.
var first = true
for row in try String(contentsOfFile: args[2], encoding: .utf8).split(whereSeparator: \.isNewline) where row.hasPrefix("S;") {
    let fields = row.split(separator: "\t")
    guard fields.count >= 2 else { continue }
    if fields[1] == "-" { first = true; continue }
    add(String(fields[0].dropFirst(2)), first ? "，" : "。", String(fields[1]))
    first.toggle()
}
for row in try String(contentsOfFile: args[3], encoding: .utf8).split(whereSeparator: \.isNewline) where row.contains("，") {
    let fields = row.split(separator: " ", maxSplits: 2)
    if fields.count == 3, fields[1].contains("，") { collect(String(fields[1])) }
}
for key in ambiguous { lines[key] = nil }
guard lines.count > 2000 else { throw CocoaError(.fileReadCorruptFile) }
let encoded = try JSONSerialization.data(withJSONObject: lines, options: .sortedKeys)
try encoded.write(to: URL(fileURLWithPath: args[4]))
