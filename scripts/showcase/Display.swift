// AIME motion graphics. Coordinates use a 1600 × 900 design grid with y down.
import AppKit
import CoreText

let scarlet = 0xff3820, gold = 0xffae39, mint = 0x62ffbe, white = 0xfff4e3, gray = 0xb9b8b0
let dark = 0x090909
let pi = Double.pi
func clamp(_ x: Double) -> Double { min(1, max(0, x)) }
func smooth(_ x: Double) -> Double { let v = clamp(x); return v * v * (3 - 2 * v) }
func fast(_ x: Double) -> Double { 1 - pow(1 - clamp(x), 4) }
func color(_ n: Int, _ a: Double = 1) -> CGColor {
    CGColor(srgbRed: Double(n >> 16 & 255)/255, green: Double(n >> 8 & 255)/255,
            blue: Double(n & 255)/255, alpha: clamp(a))
}
enum Face: String {
    case title = "STSongti-SC-Black", narrow = "DINCondensed-Bold", block = "Impact"
    case regular = "PingFangSC-Medium", bold = "PingFangSC-Semibold", mono = "Menlo-Bold"
    case latin = "HelveticaNeue-Bold", number = "DINAlternate-Bold"
}
private struct Label: Hashable {
    let s: String, type: Face, size: Double, tracking: Double
}
private var lines: [Label: (CTLine, CGRect)] = [:]
private func shape(_ s: String, _ size: Double, _ type: Face, _ tracking: Double) -> (CTLine, CGRect) {
    let key = Label(s:s, type:type, size:size, tracking:tracking)
    if let cached = lines[key] { return cached }
    let font = CTFontCreateWithName(type.rawValue as CFString, size, nil)
    let attributes: [NSAttributedString.Key:Any] = [
        .font: font, .kern: tracking, .init(kCTForegroundColorFromContextAttributeName as String): true]
    let line = CTLineCreateWithAttributedString(NSAttributedString(string:s, attributes:attributes))
    let bounds = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
    if lines.count > 3500 { lines.removeAll(keepingCapacity:true) }
    lines[key] = (line, bounds)
    return (line, bounds)
}

struct Screen {
    let g: CGContext
    let t: Double
    let hit: Double
    var local: Double { t.truncatingRemainder(dividingBy:4) }

    func layer(x: Double = 0, y: Double = 0, zoom: Double = 1, alpha: Double = 1,
               rotation: Double = 0, _ draw: () -> Void) {
        guard alpha > 0 else { return }
        g.saveGState()
        g.translateBy(x:x, y:y)
        if rotation != 0 { g.rotate(by:rotation) }
        g.scaleBy(x:zoom, y:zoom)
        if alpha < 1 { g.setAlpha(alpha) }
        draw()
        g.restoreGState()
    }

    @discardableResult
    func text(_ s: String, _ x: Double, _ y: Double, _ size: Double, _ ink: Int = white,
              _ face: Face = .bold, align: Double = 0, space: Double = 0, max: Double = 2000,
              opacity: Double = 1, stretch: Double = 1) -> Double {
        if s.isEmpty { return 0 }
        let (line, bounds) = shape(s,size,face,space)
        let w = min(bounds.width * stretch,max)
        if opacity > 0 && bounds.width > 0 {
            g.saveGState()
            g.translateBy(x:x - w * align, y:y)
            g.scaleBy(x:w/bounds.width,y:-1)
            g.textMatrix = .identity
            g.textPosition = CGPoint(x:-bounds.minX,y:-bounds.midY)
            g.setFillColor(color(ink,opacity))
            CTLineDraw(line,g)
            g.restoreGState()
        }
        return w
    }
    func box(_ x: Double, _ y: Double, _ w: Double, _ h: Double, _ ink: Int,
             _ a: Double = 1, radius: Double = 0, edge: Double = 0) {
        let rect = CGRect(x:x,y:y,width:w,height:h)
        if radius == 0 && edge == 0 { g.setFillColor(color(ink,a)); g.fill(rect); return }
        g.addPath(CGPath(roundedRect:rect,cornerWidth:radius,cornerHeight:radius,transform:nil))
        if edge > 0 {
            g.setStrokeColor(color(ink,a)); g.setLineWidth(edge); g.strokePath()
        } else { g.setFillColor(color(ink,a)); g.fillPath() }
    }
    func path(_ points: [CGPoint], _ ink: Int, _ a: Double = 1, _ width: Double = 2) {
        g.beginPath()
        g.addLines(between:points)
        if width <= 0 { g.setFillColor(color(ink,a)); g.fillPath() }
        else { g.setStrokeColor(color(ink,a)); g.setLineWidth(width); g.strokePath() }
    }
    func line(_ x: Double,_ y: Double,_ X: Double,_ Y: Double,_ ink: Int,_ a: Double = 1,_ w: Double = 2) {
        path([CGPoint(x:x,y:y),CGPoint(x:X,y:Y)],ink,a,w)
    }
    func arc(_ x:Double,_ y:Double,_ r:Double,_ start:Double,_ span:Double,
             _ ink:Int,_ alpha:Double = 1,_ w:Double = 2) {
        g.setLineWidth(w); g.setStrokeColor(color(ink,alpha))
        g.addArc(center:CGPoint(x:x,y:y),radius:r,startAngle:start,endAngle:start+span,clockwise:false)
        g.strokePath()
    }
    func glow(_ x:Double,_ y:Double,_ r:Double,_ ink:Int,_ a:Double) {
        let center = CGPoint(x:x,y:y)
        let gradient = CGGradient(colorsSpace:CGColorSpace(name:CGColorSpace.sRGB),
                                  colors:[color(ink,a),color(ink,0)] as CFArray,locations:nil)!
        g.drawRadialGradient(gradient,startCenter:center,startRadius:0,endCenter:center,endRadius:r,options:[])
    }

    func caution(_ x:Double,_ y:Double,_ w:Double,_ h:Double,_ ink:Int, _ speed:Double = 48) {
        layer(x:x,y:y) {
            g.clip(to:CGRect(x:0,y:0,width:w,height:h))
            let d = h*1.35
            let start = (speed*t).truncatingRemainder(dividingBy:d) - d*2
            for i in 0...Int(w/d)+5 {
                let a = start+Double(i)*d
                path([CGPoint(x:a,y:h),CGPoint(x:a+h*0.68,y:0),
                      CGPoint(x:a+h*0.68+d*0.62,y:0),CGPoint(x:a+d*0.62,y:h)],ink,1,0)
            }
        }
    }

    // Three animated planes of the app's A mark. No imported artwork.
    func emblem(_ x:Double,_ y:Double,_ scale:Double,_ angle:Double,_ ink:Int) {
        let planes:[[Double]] = [[-161,141,-31,-142,24,-142,-103,141],
                                 [-28,-142,31,-142,161,141,103,141],
                                 [-49,97,49,97,49,141,-49,141]]
        layer(x:x,y:y,zoom:scale) {
            for j in (0...10).reversed() {
                let z = -Double(j)*6
                for (i,coords) in planes.enumerated() {
                    let face:[CGPoint] = stride(from:0,to:8,by:2).map { n in
                        let u = coords[n], v = coords[n+1]
                        let d = 1 + (u*sin(angle)+z*cos(angle))/800
                        return CGPoint(x:(u*cos(angle)-z*sin(angle))/d, y:(v+z*0.2)/d)
                    }
                    if j == 0 { path(face,i == 2 ? mint : ink,1,0) }
                    else { path(face+[face[0]],i == 2 ? mint : gold,0.4,1.5) }
                }
            }
        }
    }
    func dial(_ x:Double,_ y:Double,_ r:Double,_ ink:Int) {
        layer(x:x,y:y,zoom:r/360) {
            for i in 0..<8 {
                let a = Double(i)
                let v = t * (i%2==0 ? 0.33 : -0.29) + a*1.37
                let sr = 220 + a*21
                arc(0,0,sr,0,2*pi,ink,0.26,1.2)
                for j in 0..<3 { arc(0,0,sr,v+Double(j)*pi*2/3,0.32+a/9,ink,0.58,i == 5 ? 12:3) }
            }
            for i in 0..<144 {
                let a = Double(i)*pi/72 + t/15
                let d:Double = i%6==0 ? 382:370
                line(cos(a)*358,sin(a)*358,cos(a)*d,sin(a)*d,ink,0.85,i%6==0 ? 4:1.4)
            }
            for a in [0.0,pi/2,pi,1.5*pi] {
                layer(rotation:a) {
                    path([CGPoint(x:391,y:-12),CGPoint(x:391,y:12),CGPoint(x:375,y:0)],gold,1,0)
                    line(185,0,354,0,gold,0.6,2)
                }
            }
        }
    }
    func field(_ ink:Int) {
        box(0,0,1600,900,dark)
        glow(1220+sin(t*0.7)*120,320,750,ink,0.095+hit*0.04)
        for i in 0..<27 {
            let x = Double(i)*64+(t*8).truncatingRemainder(dividingBy:64)
            line(x,0,x,900,ink,0.093,1)
        }
        for i in 0..<16 {
            let y = Double(i)*64+(t*5).truncatingRemainder(dividingBy:64)
            line(0,y,1600,y,ink,0.093,1)
        }
        if t >= 4 && t < 88 {
            // Edge-only readout: leave the captured input window unobstructed.
            for i in [-1.0, 1.0] {
                let x = 800+1100*i
                for j in 0..<4 {
                    let radius = 362.0 + Double(j)*18 + 5*hit
                    arc(x,450,radius,t*i/3,pi*1.8,scarlet,0.24,j == 1 ? 6:1.5)
                }
                for j in -9...9 {
                    let a = Double(j)*0.057 + (t*0.12).truncatingRemainder(dividingBy:0.057)
                    let d = 378+11*hit
                    line(x-i*d*cos(a),450+d*sin(a),x-i*(d+15)*cos(a),450+(d+15)*sin(a),scarlet,0.34,2)
                }
            }
        }
        let sweep = (t*240).truncatingRemainder(dividingBy:1100)-100
        for j in 0..<12 { box(0,sweep-Double(j)*6,1600,6,ink,0.003*Double(12-j)) }
        line(0,sweep,1600,sweep,ink,0.20,1.5)
    }

    func surround(_ scene:Int) {
        let sections = [(1,"CONTEXT","本机选词"),(4,"PINYIN","拼音引擎"),(7,"PREDICTION","智能候选"),
                        (10,"AI ACTIONS","云端动作"),(11,"PRIVACY","本机脱敏"),(13,"DICTATION","语音听写"),
                        (15,"LEXICON","词库管理"),(17,"SETTINGS","输入设置"),(19,"CONTROLS","交互控制"),(21,"APPEARANCE","候选外观")]
        let (_,en,cn) = sections.first(where: {scene <= $0.0}) ?? sections.last!
        box(0,0,1600,81,0x070707)
        box(0,819,1600,81,0x070707)
        line(62,80,1538,80,scarlet,0.75)
        line(62,820,1538,820,scarlet,0.75)
        emblem(84,40,0.13,0,white)
        text("AIME",120,42,38,white,.narrow,space:2)
        text("／   "+cn,237,42,25,gold)
        text(en,454,43,26,gold,.narrow,space:3)
        let elapsed = Int(t)
        text(String(format:"%02d:%02d",elapsed/60,elapsed%60),1538,43,36,white,.mono,align:1)
        for i in 0..<26 {
            let n = Double(i)
            let height = 4+(hit+0.42)*abs(sin(t*8+n*0.17)*cos(n*0.76+t*4))*24
            box(1166+n*7,41-height/2,4,height,scarlet)
        }
        text(String(format:"%02d",scene),64,859,40,scarlet,.number)
        text("/ 21",115,863,22,gray,.mono)
        for i in 1...21 {
            let x = 226+Double(i-1)*53
            box(x,854,47,11,i < scene ? scarlet:0x3a2824)
            if i == scene { box(x,854,47*local/4,11,gold) }
        }
        caution(1380,849,158,21,scarlet)
    }
}
