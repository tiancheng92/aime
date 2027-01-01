import AppKit

/// Keep the system appearance live in cached text and control attributes.
/// The bevel and face are resolved separately when the layer palette changes.
struct CandidateSkin {
    let accent: NSColor
    let ink: NSColor
    let actionTint: NSColor
    let light: NSColor
    let secondary: NSColor
    let print: NSColor
    let paper: NSColor
    let radius: CGFloat
    let darkFace: [Int]
    let lightFace: [Int]

    fileprivate init(_ bright: Int, _ deep: Int, ink: (Int, Int), action: Int, secondary: Int, print: Int, paper: Int,
                     radius: CGFloat, dark: [Int], light: [Int]) {
        self.accent = Self.dynamic(bright, deep)
        self.ink = Self.dynamic(ink.0, ink.1)
        self.actionTint = Self.color(action)
        self.light = Self.color(bright)
        self.secondary = Self.color(secondary)
        self.print = Self.color(print)
        self.paper = Self.color(paper)
        self.radius = radius
        darkFace = dark
        lightFace = light
    }

    static func color(_ rgb: Int, _ alpha: CGFloat = 1) -> NSColor {
        NSColor(srgbRed: CGFloat((rgb >> 16) & 255) / 255,
                green: CGFloat((rgb >> 8) & 255) / 255,
                blue: CGFloat(rgb & 255) / 255, alpha: alpha)
    }

    private static func dynamic(_ dark: Int, _ light: Int) -> NSColor {
        NSColor(name: nil) { appearance in
            color(appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light)
        }
    }

    fileprivate static let ice = CandidateSkin(
        0x62dcff, 0x005889, ink: (0xffffff, 0x062942), action: 0x0066a4, secondary: 0x5894ff, print: 0x335fb2, paper: 0xe2f0fe,
        radius: 7, dark: [0x304f65, 0x203e55, 0x122c43, 0x0c2339, 0x164563],
        light: [0xedfbff, 0xd1edff, 0xb3dfff, 0xa3d6fa, 0xd2f3ff])
    fileprivate static let amber = CandidateSkin(
        0xffc456, 0x824400, ink: (0xfff1cd, 0x422105), action: 0x984d00, secondary: 0xff873c, print: 0xb9530a, paper: 0xfff0d9,
        radius: 5.5, dark: [0x62421d, 0x402a13, 0x2f1f10, 0x211609, 0x4d3010],
        light: [0xfff6df, 0xffebc1, 0xffdf9f, 0xfbd28e, 0xffedb8])
    fileprivate static let aurora = CandidateSkin(
        0x62ffce, 0x006457, ink: (0xeafffa, 0x052e30), action: 0x006e62, secondary: 0xa489ff, print: 0x6643bd, paper: 0xe0f4f2,
        radius: 14, dark: [0x22544d, 0x103f40, 0x102e38, 0x20274d, 0x41396b],
        light: [0xe9fff7, 0xbff6e7, 0xb5ecea, 0xcddeff, 0xe6dcff])
    fileprivate static let circuit = CandidateSkin(
        0xbdff43, 0x356200, ink: (0xf5ffdc, 0x1d3004), action: 0x466900, secondary: 0x2afe89, print: 0x008953, paper: 0xedf6da,
        radius: 1, dark: [0x364b20, 0x29381a, 0x1b2a15, 0x131e10, 0x273d1b],
        light: [0xf6ffdf, 0xe5f8ba, 0xd4efaa, 0xc0e99b, 0xe5ffc6])
    fileprivate static let spectrum = CandidateSkin(
        0xff89dd, 0x93146b, ink: (0xffeffe, 0x340e42), action: 0x9b227a, secondary: 0x688bff, print: 0x4146bb, paper: 0xf7e9fb,
        radius: 8.5, dark: [0x573357, 0x3e214c, 0x301b40, 0x211b43, 0x372762],
        light: [0xffedfc, 0xf9d6fa, 0xeec8ff, 0xd5cafa, 0xdbdeff])
    fileprivate static let graphite = CandidateSkin(
        0xd9dce0, 0x41464d, ink: (0xffffff, 0x17191c), action: 0x474c52, secondary: 0xabb0b6, print: 0x63686e, paper: 0xfaf9f6,
        radius: 7, dark: [0x46494e], light: [0xe0e2e5])
}

extension CandidateTheme {
    var skin: CandidateSkin {
        switch self {
        case .ice: return .ice
        case .amber: return .amber
        case .aurora: return .aurora
        case .circuit: return .circuit
        case .spectrum: return .spectrum
        case .graphite: return .graphite
        }
    }

    @MainActor var accent: NSColor { skin.accent }
    @MainActor var selectionInk: NSColor { skin.ink }
    @MainActor var actionTint: NSColor { skin.actionTint }
}
