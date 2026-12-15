/// Verify the C layout and snapshot lifetime without an IMK client or dictionary.
@main
@MainActor
enum CompositionBridgeCheck {
    static func main() {
        let first = CompositionBridge(), other = CompositionBridge()
        precondition(first.reconvert("xi''an'hao"))
        precondition(other.insert("g") && other.insert(";") && !other.insert(";"))
        let original = first.rawInput
        precondition(first.move(left: true, boundary: 7) == .move)
        precondition(first.selectingPrefix && first.candidateInput == "xi''an")
        precondition(first.remainderForPunctuation("an") == "an'hao")
        precondition(first.remainderForPunctuation("stale") == nil)
        precondition(first.choose("错误", remainder: "stale") == .unchanged)
        precondition(first.choose("西", remainder: "an") == .edit)
        precondition(first.converted == "西" && first.spelling == "an'hao")
        precondition(first.move(left: true, boundary: 2) == .move)
        precondition(first.choose("安", remainder: "") == .edit)
        precondition(first.converted == "西安" && first.spelling == "hao" && first.rawInput == original)
        precondition(first.move(left: true, boundary: 0) == .move)
        precondition(first.delete(backward: true))
        precondition(first.converted == "西" && first.caret == 3 && first.spelling == "an'hao")
        precondition(first.move(left: true, boundary: 0) == .move)
        precondition(first.move(left: true, boundary: nil) == .edit)
        precondition(!first.hasSegments && first.caret == 4 && first.spelling == original)
        precondition(first.choose("西安好", remainder: "") == .commit && first.rawInput == original)
        first.reset()
        precondition(first.rawInput.isEmpty && other.rawInput == "g;")
        precondition(first.reconvert("abcdef"))
        precondition(first.choose("👩‍💻", remainder: "f") == .edit)
        precondition(first.delete(backward: true) && first.converted.isEmpty && first.spelling == "abcde")
        precondition(original == "xi''an'hao")
        print("Rust 输入会话及 Swift 快照检查通过。")
    }
}
