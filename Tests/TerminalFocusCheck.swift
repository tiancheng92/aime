import Foundation

@main
struct TerminalFocusCheck {
    static func main() {
        typealias Field = TerminalFocus.Element
        typealias Cursor = TerminalFocus.Cursor
        let cell = CGRect(x: -320, y: 870, width: 9, height: 20)
        precondition(Cursor.appKitRect(cell, primaryTop: 1169) == CGRect(x: -320, y: 279, width: 9, height: 20))
        let upper = CGRect(x: 210, y: -320, width: 12, height: 24)
        precondition(Cursor.appKitRect(upper, primaryTop: 1169)?.minY == 1465)
        for rect in [CGRect.zero, CGRect(x: 1, y: 1, width: 500, height: 30),
                     CGRect(x: 1, y: 1, width: 9, height: 500), CGRect(x: CGFloat.nan, y: 1, width: 9, height: 20)] {
            precondition(Cursor.appKitRect(rect, primaryTop: 1169) == nil)
        }
        precondition(Field(role: "AXTextField", classes: ["xterm-helper-textarea"], label: "Terminal input").isTerminal)
        precondition(Field(role: "AXTextArea", classes: ["xterm-helper-textarea"], label: "本地化名称").isTerminal)
        precondition(Field(role: "AXTextArea", identifier: "TerminalTextView").isTerminal)
        precondition(Field(role: "AXTextArea", help: "Terminal content area").isTerminal)
        precondition(Field(role: "AXTextField", domID: "terminal-input").isTerminal)
        precondition(Field(role: "AXGroup", subrole: "AXApplicationLog", roleDescription: "Terminal").isTerminal)
        precondition(Field(role: "AXTextField", label: "终端输入").isTerminal)
        for field in [
            Field(role: "AXWindow", label: "Terminal input"),
            Field(role: "AXButton", identifier: "terminal-input"),
            Field(role: "AXTextField", subrole: "AXSecureTextField", classes: ["xterm-helper-textarea"]),
            Field(role: "AXTextField", subrole: "AXSearchField", label: "Terminal input"),
            Field(role: "AXTextArea", classes: ["inputarea"], label: "Terminal input"),
            Field(role: "AXTextArea", identifier: "TerminalView", classes: ["cm-content"]),
            Field(role: "AXTextArea", classes: ["fake-xterm-helper-textarea"]),
            Field(role: "AXTextField", subrole: "AXSecureTextField", help: "Terminal content area"),
            Field(role: "AXGroup", classes: ["terminal", "xterm"], label: "Terminal"),
            Field(role: "AXTextArea", identifier: "Terminal", label: "terminal search"),
            Field(role: "AXTextArea"), Field(role: "AXTextField", label: "shell")
        ] { precondition(!field.isTerminal) }

        let zero = NSRange(location: 0, length: 0)
        let size = winsize(ws_row: 15, ws_col: 211, ws_xpixel: 1688, ws_ypixel: 270)
        let grid = TerminalCell(size)!
        precondition(grid.width == 8 && grid.height == 18)
        precondition(TerminalCell(winsize()) == nil)
        precondition(TerminalCell(winsize(ws_row: 15, ws_col: 211, ws_xpixel: 0, ws_ypixel: 0)) == nil)
        let unavailable = NSRange(location: NSNotFound, length: 0)
        let selection = NSRange(location: 0, length: 1)
        let rounded = TerminalCell(winsize(ws_row: 10, ws_col: 80, ws_xpixel: 720, ws_ypixel: 240))!
        func check(_ expected: Bool?, cells: Set<TerminalCell> = [rounded], allow: Bool = false,
                   marked: NSRange = unavailable, selected: NSRange = zero,
                   x: [CGFloat] = [233.5, 243.1, 252.7], height: CGFloat = 24,
                   rowChange: CGFloat = 0, hit: Int? = 0, shouldHitTest: Bool = true) {
            var calls = 0, hits = 0
            let result = TerminalFocus.matchesGrid(cells, allowUnconfirmedPTY: allow,
                                                    marked: marked, selection: selected, caret: { index in
                precondition(index == calls && index < x.count)
                calls += 1
                return NSRect(x: x[index], y: 100 + CGFloat(index) * rowChange, width: 1, height: height)
            }, characterIndex: { point in
                hits += 1
                precondition(abs(point.x - (x[0] + 0.5 + 2 * (x[1] - x[0]))) < 0.01)
                precondition(point.y == 100 + height / 2)
                return hit
            })
            precondition(result == expected && calls == x.count && hits == (shouldHitTest ? 1 : 0))
        }
        // Same line height, font and open PTY. An empty editor clamps the first
        // offset. A populated one gives a real index even at the start of a line.
        check(true)
        check(true, cells: [grid], x: [-850, -842, -834], height: 18, hit: NSNotFound)
        check(false, x: [254.46, 254.46], shouldHitTest: false)
        check(false, x: [254.46, 264.06, 264.06], shouldHitTest: false)
        check(false, x: [254.46, 264.06, 273.66], hit: 2)
        check(false, selected: selection, x: [], shouldHitTest: false)
        check(false, selected: NSRange(location: 1, length: 0), x: [], shouldHitTest: false)
        // Never infer a focus change from transient IMK errors or a composition.
        check(nil, marked: selection, selected: selection, x: [], shouldHitTest: false)
        check(nil, selected: unavailable, x: [], shouldHitTest: false)
        check(nil, selected: NSRange(location: 0, length: NSNotFound), x: [], shouldHitTest: false)
        check(nil, x: [0], height: 0, shouldHitTest: false)
        check(nil, x: [0, .nan], shouldHitTest: false)
        check(nil, x: [0, 8, .infinity], shouldHitTest: false)
        check(nil, x: [0, 8], rowChange: 24, shouldHitTest: false)
        check(nil, x: [0, 2], shouldHitTest: false)
        check(nil, x: [0, 8, 20], shouldHitTest: false)
        check(nil, hit: nil)
        check(nil, hit: -1)
        // A missing PTY requires an explicit opt-in and the measured zero hit.
        check(nil, cells: [], x: [], shouldHitTest: false)
        check(true, cells: [], allow: true)
        check(nil, cells: [], allow: true, hit: NSNotFound)
        check(false, cells: [], allow: true, hit: 2)
        check(nil, cells: [grid], allow: true)
        check(nil, cells: [grid, rounded], allow: true, x: [0, 11, 22])
        check(nil, cells: [grid, rounded], x: [0, 7, 14])
        check(true, cells: [grid, rounded], x: [0, 10, 20])
        // Exercise the same metadata-only path on a disposable PTY owned by this process.
        var master: Int32 = -1, slave: Int32 = -1, dimensions = size
        precondition(openpty(&master, &slave, nil, nil, &dimensions) == 0)
        defer { close(slave); close(master) }
        var metadata = stat()
        precondition(fstat(slave, &metadata) == 0)
        precondition(TerminalCell.geometry(device: metadata.st_rdev) == grid)
        print("终端控件、普通编辑器、搜索和安全输入排除、自绘网格光标判定通过。")
    }
}
