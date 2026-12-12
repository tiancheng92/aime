import AppKit
import ImageIO

private let skins = ["极光流纱","量子电路","霓虹频谱","冰蓝光轨","琥珀点阵"]
private let inks = [0x62f5cf,0xb6f367,0xff87d8,0x71cdff,0xffbd68]

extension Screen {
    func poster(_ still: Bool) {
        let time = still ? 3.0 : t
        let p = fast((time-1.55)/0.68)
        field(scarlet)
        glow(1165,432,620,scarlet,0.36+0.09*hit)
        layer(x:1160+420*(1-p), y:420,zoom:0.8+0.2*p) {
            dial(0,0,350,scarlet)
            emblem(0,0,1.28,sin(time*1.7)*0.25+(1-p)*4,white)
        }
        caution(0,0,1600,22,scarlet)
        caution(0,878,1600,22,scarlet)
        layer(x:-560*(1-p),alpha:p) {
            box(78,108,280,43,scarlet)
            text("AIME    /    01",218,130,30,dark,.narrow,align:0.5,space:4)
            text("INPUT  SYSTEM    ·    macOS",391,131,28,gold,.narrow,space:3)
            text("AIME",68,341,322,white,.block,space:-4,max:736,stretch:1.12)
            text("输入作战",73,579,151,scarlet,.title,space:3,max:712)
            text("AI 原生中英文输入法",85,733,44,white,.bold,space:4)
        }
        if still {
            box(1084,773,422,68,scarlet)
            path([CGPoint(x:1114,y:789),CGPoint(x:1114,y:825),CGPoint(x:1141,y:807)],dark,1,0)
            text("播放演示",1162,806,33,dark)
            text("01:36",1472,806,35,dark,.mono,align:1)
        } else {
            text("A I M E     /     INPUT  CONTROL",1514,822,25,gold,.narrow,align:1,space:3)
        }
    }

    func alarm() {
        field(scarlet)
        let u = t / 1.6
        let a = 0.85+hit*0.15
        let move = t*195
        for i in -1...3 {
            let x = Double(i)*670-move
            text("INPUT  SIGNAL",x,119,104,scarlet,.block,max:620,opacity:a)
            text("INPUT  SIGNAL",x,783,104,scarlet,.block,max:620,opacity:a)
        }
        caution(0,210,1600,25,scarlet,210)
        caution(0,665,1600,25,scarlet,-210)
        box(0,247,1600,406,scarlet,a)
        let d = fast(t/0.28)
        layer(x:800,y:410,zoom:1+0.45*(1-d)) {
            text("输入信号接入",0,0,211,dark,.title,align:0.5,space:-3)
        }
        text("A I M E     /     STANDBY",195,587,45,dark,.narrow,space:4)
        text(String(format:"T − %04d", max(0,Int(1600*(1-u)))),1415,587,46,dark,.mono,align:1)
        box(0,638,1600*u,15,mint)
    }

    func banner(_ s:String, _ tag:String) {
        let p = fast(local/0.26)
        box(72,135,12,90*p,scarlet)
        text(s,111-(1-p)*140,172,75,white,.title,max:1060,opacity:p)
        text(tag,1524,190,35,gold,.narrow,align:1,space:3,max:331,opacity:p)
    }
    func note(_ s:String) {
        let p = fast((local-0.25)/0.34)
        text(s,800,747+(1-p)*26,35,white,.regular,align:0.5,space:1,max:1440,opacity:p)
    }
    func enter(_ i:Int, _ draw: () -> Void) {
        let p = fast((local-0.15*Double(i))/0.34)
        layer(x:45*(1-p),alpha:p,draw)
    }
    func row(_ i:Int, _ a:String, _ b:String, _ hint:String = "") {
        let y = 329+Double(i)*136
        enter(i+1) {
            line(101,y+67,1499,y+67,0xfc6b30,0.43,1.4)
            text(a,139,y,41,white,.bold,max:440)
            text("→",620,y,47,scarlet,.bold)
            text(b,745,y,50,mint,.bold,max:510)
            text(hint,1467,y,31,gold,.regular,align:1,max:260)
        }
    }

}

// Keep the original AppKit drawing for every example, including the controls and
// candidate highlights. A clip holds only its latest decoded frame and timestamps.
private final class Capture {
    let source: CGImageSource
    var ends = [Double]()
    var current = -1
    var image: CGImage?
    init(_ filename:String) {
        let url = URL(fileURLWithPath:"docs/assets/"+filename)
        guard let src = CGImageSourceCreateWithURL(url as CFURL,nil) else { fatalError("Missing \(url)") }
        source = src
        for i in 0..<CGImageSourceGetCount(src) {
            let info = CGImageSourceCopyPropertiesAtIndex(src,i,nil) as? [CFString:Any]
            // Input is captured on a clear AppKit surface as RGBA PNG frames.
            // The settings theme picker retains its own background and GIF timing.
            let png = info?[kCGImagePropertyPNGDictionary] as? [CFString:Any]
            let gif = info?[kCGImagePropertyGIFDictionary] as? [CFString:Any]
            let pngDelay = png?[kCGImagePropertyAPNGUnclampedDelayTime] as? Double
                ?? png?[kCGImagePropertyAPNGDelayTime] as? Double
            let gifDelay = gif?[kCGImagePropertyGIFUnclampedDelayTime] as? Double
                ?? gif?[kCGImagePropertyGIFDelayTime] as? Double
            let delay = pngDelay ?? gifDelay ?? 0.1
            ends.append((ends.last ?? 0) + delay)
        }
    }
    func frame(_ time:Double) -> CGImage {
        let i = ends.firstIndex(where: {time < $0}) ?? (ends.count-1)
        if i != current {
            image = CGImageSourceCreateImageAtIndex(source,i,[kCGImageSourceShouldCacheImmediately:true] as CFDictionary)
            current = i
        }
        return image!
    }
}
private var assets = [String: Capture]()

extension Screen {
    func shot(_ name:String, _ time:Double = 0, x:Double = 800, y:Double = 469,
              width:Double = 1360, height:Double = 452, crop:CGRect? = nil, detail:Bool = false) {
        let clip = assets[name] ?? Capture(name)
        assets[name] = clip
        var image = clip.frame(time)
        if let crop {
            let w = Double(image.width), h = Double(image.height)
            image = image.cropping(to:CGRect(x:w*crop.minX,y:h*crop.minY,
                                             width:w*crop.width,height:h*crop.height).integral)!
        }
        let w = Double(image.width), h = Double(image.height)
        let scale = min(width/w,height/h)
        let p = fast(local/0.35)
        let zoom = (0.96+p*0.04)*(1+0.021*smooth(local/4))
        let u = w*scale/2, v = h*scale/2
        layer(x:x,y:y+(1-p)*19,zoom:zoom) {
            // Brackets and time marks stay outside the actual window.
            for i in [-1.0,1.0] {
                for j in [-1.0,1.0] {
                    let X = i*(u+12), Y = j*(v+12)
                    let len = 35+21*hit
                    line(X,Y,X-i*len,Y,gold,0.94,3)
                    line(X,Y,X,Y-j*len,gold,0.94,3)
                }
                if detail {
                    for k in -6...6 {
                        let X = i*(u+35), Y = Double(k)*19
                        line(X,Y,X+i*(k%3 == 0 ? 37:18),Y,scarlet,0.77,3)
                    }
                }
            }
            g.scaleBy(x:1,y:-1)
            g.interpolationQuality = .high
            g.draw(image,in:CGRect(x:-u,y:-v,width:u*2,height:v*2))
        }
    }

    func list(_ items:[String]) {
        for (i,s) in items.enumerated() {
            enter(i+1) {
                let y = 308+Double(i)*101
                let on = Int(local) == i
                box(94,y-21,on ? 15:6,42,on ? mint:scarlet)
                text(s,133,y,39,on ? mint:white,.bold,max:505)
            }
        }
    }
    func settings(_ file:String,_ items:[String]) {
        shot("settings-"+file+".png",x:1092,width:797,height:451,detail:true)
        list(items)
    }
    func input(_ n:Int) {
        let u = local
        switch n {
        case 1:
            banner("同样的拼音，两种答案","LOCAL  /  CORE ML")
            shot("showcase/demo-typing.png",u*1.51,crop:CGRect(x:0.048,y:0.31,width:0.69,height:0.45))
            note(u < 1.65 ? "请检查数学  +  gongshi     →     公式" : "请核对学校  +  gongshi     →     公示")
        case 2:
            banner("万象拼音，全拼与双拼","WANXIANG")
            shot("showcase/demo-pinyin.png",u*0.91, crop:CGRect(x:0.048,y:0.35,width:0.51,height:0.38))
            note(u < 2 ? "全拼    /    nihao    →    你好    ·    也支持简拼" : "小鹤双拼    /    nihc    →    你好    ·    也支持微软、搜狗双拼")
        case 3:
            banner("拼错了，也能认出来","CORRECTION")
            shot("showcase/demo-pinyin.png",3.79+u*0.40,crop:CGRect(x:0.047,y:0.35,width:0.62,height:0.38))
            note("换位、漏键和错音纠正    /    可选模糊音    /    标注正确读音")
        case 4:
            banner("拆字、算式和日期","QUICK  INPUT")
            shot("showcase/demo-pinyin.png",5.53+u*1.36, crop:CGRect(x:0.046,y:0.35,width:0.85,height:0.46))
            note(["u 拆字    /    三个木，拼出森","v 模式    /    计算算式、数字转大写","rq 日期    /    sj 时间    /    xq 星期"][min(2,Int(u/1.33))])
        case 5:
            banner("整句建议，按 Tab 接受","SENTENCE")
            if u < 1.6 {
                shot("showcase/trial-ai-suggestion.png",width:1370,detail:true)
            } else {
                shot("showcase/trial-ai-suggestion.png",width:1360,crop:CGRect(x:0.39,y:0.454,width:0.56,height:0.29),detail:true)
            }
            note("只转换当前输入    /    保留手选词    /    Esc 收起")
        case 6:
            banner("多打两个字，纠正同音词","RECHECK")
            shot("showcase/demo-correction.png",0.88+u*1.82, crop:CGRect(x:0.059,y:0.355,width:0.76,height:0.38))
            note(u < 1.8 ? "选中文字，也可按 ⌘\u{60} 反查拼音，重新选词":"结合后文提出修改，按 Tab 才替换")
        default:
            banner("选完一个词，再接下一个","PREDICTION")
            shot("showcase/demo-prediction.png",0.47+u*1.33, crop:CGRect(x:0.059,y:0.355,width:0.64,height:0.38))
            note("开启连续预测后，按数字选词    /    空格仍输入空格")
        }
    }

    func actions(_ n:Int) {
        let u = local
        switch n {
        case 8:
            banner("英文模式，先写再转","DIRECT  INPUT")
            shot("showcase/demo-english-convert.png",u*2.28,width:1400,crop:CGRect(x:0.033,y:0.29,width:0.936,height:0.585))
            note("轻按中英键转换，再按换词    /    ⌥ Esc 恢复原文")
        case 9:
            banner("双按中英键，呼出动作菜单","ACTION  MENU")
            shot("showcase/demo-action-menu.png",0.78+u*0.94,crop:CGRect(x:0.04,y:0.28,width:0.8,height:0.66))
            note(u < 1.8 ? "1 转换    /    2 润色    /    3 解释    /    4 翻译" : "只读解释卡片    /    回车复制    /    Esc 关闭")
        case 10:
            banner("选中原句，双向翻译","TRANSLATION")
            shot("showcase/demo-action-menu.png",5.0+u*1.03,crop:CGRect(x:0.04,y:0.285,width:0.915,height:0.57))
            note("按 4 替换选区    /    动作可排序，另可新增 5 个自定义功能")
        case 11:
            banner("发出文字前，先在本机脱敏","LOCAL  FILTER")
            row(0,"原文","检查 \u{60}git status\u{60}","本机")
            row(1,"发送","检查 ⟦ X7 ⟧","占位符示意")
            row(2,"还原","检查 \u{60}git status\u{60}。","本机")
            let y = 329+136*Double(min(2,Int(u/1.2)))
            box(96,y-35,7,70,mint)
            box(110,y-42,1380,84,mint,0.045+hit*0.025)
            note("替换识别出的代码、命令、路径、网址与密钥")
        case 12:
            banner("长按 Fn 说话，松手上屏","DICTATION")
            shot("showcase/demo-dictation.png",0.80+u*1.12, crop:CGRect(x:0.05,y:0.29,width:0.875,height:0.53))
            note("Apple 设备端识别    /    云端识别裁剪首尾静音，失败回退本机")
        default:
            banner("听写结束，后台整理口语","VOICE  EDIT")
            settings("dictation",["本机去除多余语气词","AI 参考词库修正专名","补标点、整理口语","保留最近 10 条听写"])
            note("听写时切换输入框，结果会复制到剪贴板")
        }
    }

    func controls(_ n:Int) {
        let u = local
        switch n {
        case 14:
            banner("让常用词跟着你","PERSONAL  DICTIONARY")
            settings("dictionary",["自动学习、导入导出","支持简拼与句中补全","AI 记住手动纠正","Emoji 与英文补全"])
            note("个人词示例    /    qdzs    →    乔丹之石")
        case 15:
            banner("一次导入，整批术语可用","MCP  /  STDIO")
            settings("mcp",["内置 MCP 服务","导入个人用词","按需启用专业词库","54 组可选"])
            note("Codex  /  Claude Code     →     import_words     →     本机个人词库")
        case 16:
            banner("切应用，自动切中英文","APP  RULES")
            settings(u < 1.6 ? "app-rules":"browser-rules",["按应用设置中英文","地址栏优先英文","按网站域名切换","⌃ 空格临时切换"])
            note("可设置登录与解锁时恢复 AIME")
        case 17:
            banner("云端可选，用量可查","AI  SERVICES")
            settings(u < 1.6 ? "ai":"usage",["DeepSeek","OpenAI 兼容接口","云端优先，失败回退","用量与费用趋势导出"])
            note("拼音和本机 AI 无需密钥    /    图中为演示数据")
        case 18:
            banner("展开网格，找到那个字","CANDIDATES")
            list(["=  展开或下移","−  上移或收起","方向键移动","鼠标悬停与点击"])
            shot("showcase/demo-candidate-grid.png",u*1.45,x:1092,width:800,height:455,
                 crop:CGRect(x:0.069,y:0.227,width:0.585,height:0.71),detail:true)
            note("普通候选按空格确认    /    [  ] 以词定字    /    可开启成对标点")
        case 19:
            banner("把常用动作放到顺手的键上","SHORTCUTS")
            settings("shortcuts",["一个手势可设两组键","单按、双按、长按","⌘ F 搜索设置","右上角打开试打"])
            note("转换、动作菜单、反查与听写各自绑定    /    听写使用长按")
        case 20:
            banner("五款动态候选窗","APPEARANCE")
            shot("demo-themes.gif",0.14+u*2.18,width:1410,detail:true)
            note("主题同步到候选词、整句建议、动作菜单和听写声波")
        default:
            banner("跟随系统，切换深浅外观","DARK    /    LIGHT")
            let idx = min(4,Int(u/0.8))
            let y = Double(135+idx*192)/1120
            shot("candidate-themes.png",y:471,width:1495,height:238,
                 crop:CGRect(x:0.0,y:y,width:1,height:192.0/1120))
            text("深色",630,322,36,white,.bold,align:0.5)
            text("浅色",1205,322,36,white,.bold,align:0.5)
            for j in 0..<5 {
                text(skins[j],240+Double(j)*279,690,j==idx ? 43:32,j==idx ? inks[j]:gray,.bold,align:0.5)
            }
        }
    }

    func endCard() {
        field(scarlet)
        if t < 92 {
            let v = t-88
            layer(x:800,y:450,zoom:1+v*0.09) { dial(0,0,410,scarlet) }
            box(0,274,1600,352,dark,0.95)
            let copy = ["收到拼音信号","候选已锁定","确认上屏"][min(2,Int(v/1.2))]
            text(copy,800,417,165,white,.title,align:0.5,space:4)
            text("INPUT    /    \(v < 2.4 ? "PROCESSING":"COMPLETE")",800,567,46,mint,.narrow,align:0.5,space:6)
            caution(0,245,1600,29,scarlet)
            caution(0,626,1600,29,scarlet)
        } else {
            let p = fast((t-92)/0.50)
            layer(x:800,y:421,zoom:1.15-p*0.15,alpha:p) {
                emblem(-383,0,0.76,0.36*sin(t-92),scarlet)
                text("AIME",-171,0,270,white,.block,space:4)
                text("AI 原生中英文输入法    /    macOS",0,214,42,white,.bold,align:0.5,space:3)
                text("BATTAILLE DÉCISIVE  (EM20)     /     SHIRO SAGISU     /     INSTRUMENTAL COVER",0,382,26,gold,.narrow,align:0.5,space:3)
            }
            box(0,0,1600,900,0,smooth((t-95.40)/0.60))
        }
    }
    func frame() {
        let n = Int(t/4)
        if t < 1.6 { alarm() }
        else if n == 0 { poster(false) }
        else if n >= 22 { endCard() }
        else {
            field(n < 8 || n > 13 ? gold:scarlet)
            let v = fast(local/0.24)
            layer(x:800,y:450,zoom:1+0.032*(1-v)) {
                layer(x:-800,y:-450) {
                    if n < 8 { input(n) }
                    else if n < 14 { actions(n) }
                    else { controls(n) }
                }
            }
            surround(n)
        }
        // The sweep is short, never a full-screen white flash.
        let phase = t.truncatingRemainder(dividingBy:8)
        if t > 0.5 && (phase < 0.16 || phase > 7.84) {
            let p = (phase < 1 ? phase:phase-8)/0.32+0.5
            layer(x:2400*p-500,y:-120,rotation:0.29) {
                box(0,0,460,1240,scarlet)
                box(474,0,37,1240,gold)
                text("A I M E",227,622,111,dark,.block,align:0.5,max:400)
            }
        }
    }
}
