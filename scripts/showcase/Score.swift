// Battaille Décisive (EM20) · Shiro SAGISU
// 96-second instrumental cover for AIME. 60 bars at 150 BPM.
// Song credit: https://www.youtube.com/watch?v=Z1DLVgxP_2I
// Cover tempo: https://wikiwiki.jp/taikobyosu/Battaille%20Decisive
// Rhythm and melodic reference: https://www.oocities.org/tdd_evangelion1/downloads.html
// Standalone offline synth. No audio device, recordings, MIDI file or instrument bank.
// swiftc -O scripts/showcase/Score.swift -o /tmp/aime-score && /tmp/aime-score score.wav
import Foundation

typealias Stereo = SIMD2<Double>
let rate = 48_000
let hz = Double(rate)
let beat = 60.0 / 150
let frames = 96 * rate
let tau = 2 * Double.pi
func frame(_ beats: Double) -> Int { Int((beats * beat * hz).rounded()) }
func freq(_ midi: Int) -> Double { 440 * exp2(Double(midi - 69) / 12) }
func pan(_ x: Double) -> Stereo { Stereo(cos((x + 1) * tau / 8), sin((x + 1) * tau / 8)) }
func unit(_ x: Double) -> Double { min(1, max(0, x)) }

var mix = [Stereo](repeating: .zero, count: frames)
var send = [Stereo](repeating: .zero, count: frames)
var seed: UInt64 = 0x41494d45
func noise() -> Double {
    seed ^= seed << 13
    seed ^= seed >> 7
    seed ^= seed << 17
    return Double(Int64(bitPattern: seed)) * 0x1p-63
}

let tableSize = 8192
let sinus = (0..<tableSize).map { sin(tau * Double($0) / Double(tableSize)) }
@inline(__always) func osc(_ phase: Double, _ table: [Double] = sinus) -> Double {
    let x = (phase - floor(phase)) * Double(tableSize)
    let i = Int(x)
    return table[i] + (x - Double(i)) * (table[(i + 1) & (tableSize - 1)] - table[i])
}

// Filter the same deterministic noise source into drum transients, hats and swept air.
struct Band {
    var low = 0.0, band = 0.0
    mutating func next(_ f: Double, _ damping: Double = 0.84) -> Double {
        low += f * band
        band += f * (noise() - low - damping * band)
        return band
    }
}

func hat(_ at: Double, _ level: Double, _ place: Double, open: Bool = false) {
    let start = frame(at), position = pan(place) * level
    var air = Band(), previous = 0.0
    for i in start..<min(frames, start + frame(open ? 0.92 : 0.24)) {
        let t = Double(i - start) / hz
        let x = air.next(0.87, 0.63)
        let shimmer = x - 0.81 * previous
        previous = x
        let y = position * (unit(t * 1150) * 0.127 * shimmer * exp(-(open ? 16 : 61) * t))
        mix[i] += y
        send[i] += y * 0.15
    }
}

func sweep(into at: Double, length: Double, gain: Double) {
    let start = frame(at - length), end = frame(at)
    var l = Band(), r = Band()
    for i in max(start, 0)..<min(frames, end + frame(3.25)) {
        let t = Double(i - end) / hz
        let x = t < 0 ? unit(1 + t / (length * beat)) : exp(-3.9 * t)
        let f = 0.04 + 0.67 * x * x
        let y = Stereo(l.next(f), r.next(f)) * (gain * x * x * 0.119)
        mix[i] += y
        send[i] += y * 0.32
    }
}

// A struck tine with a bright, slightly inharmonic attack and a softer pitched tail.
func key(_ n: Int, _ at: Double, _ len: Double, _ level: Double, _ place: Double = 0, glass: Bool = false) {
    let start = frame(at), f = freq(n), duration = len * beat, width = pan(place) * level
    let decay = glass ? 1.85 : 4.2
    for i in start..<min(frames, start + frame(len + 1.4)) {
        let t = Double(i - start) / hz, p = t * f
        let transient = exp(-t * 14)
        let env = unit(t * 260) * exp(-decay * t - 11 * max(0, t - duration))
        let main = osc(p + (0.024 + 0.09 * transient) * osc(2.003 * p))
        let bell = 0.22 * osc(2.001 * p) + 0.115 * osc(4.012 * p)
        let click = 0.085 * transient * osc(5.95 * p)
        let y = main + bell * (glass ? 1 : transient) + click
        let signal = width * (y * env)
        mix[i] += signal
        send[i] += signal * (glass ? 0.48 : 0.28)
    }
}

// Membrane modes plus the short transient from the mallet. The octave and
// fifth decay faster than the body. Short repeated strokes damp one another.
func timpani(_ n: Int, _ at: Double, _ level: Double, short: Bool = false) {
    let start = frame(at), f = freq(n) * (1 + 0.0018 * noise())
    let position = pan(n == 40 ? -0.09 : 0.16)
    var mallet = Band()
    for i in start..<min(frames, start + frame(short ? 1.3 : 3.9)) {
        let t = Double(i - start) / hz
        let p = f * t + 0.114 * (1 - exp(-32 * t))
        let body = osc(p) + 0.36 * osc(1.503 * p + 0.09) + 0.40 * osc(2.004 * p)
        let edge = 0.51 * osc(2.487 * p) + 0.21 * osc(2.961 * p) + 0.15 * osc(3.48 * p)
        let transient = 1.84 * mallet.next(0.099, 0.68) * exp(-76 * t)
        let slap = 0.33 * osc(4.62 * p + 0.19) * exp(-23 * t)
        let shell = 0.70 * osc(0.69 * p) * exp(-19 * t)
        let sound = body + edge * exp(-6 * t) + transient + shell + slap
        let env = unit(t * 430) * exp(-(short ? 14.2 : 4.99) * t)
        let y = position * (sound * level * 0.37 * env)
        mix[i] += y
        send[i] += y * 0.47
    }
}
func drum(_ at: Double, _ gain: Double, low: Bool = true) {
    let start = frame(at), f = low ? 46.0 : (gain > 0.6 ? 362 : 235)
    let position = pan(low ? 0 : (gain > 0.6 ? -0.52 : 0.47)) * gain
    var skin = Band()
    for i in start..<min(frames, start + frame(low ? 2.5 : 0.55)) {
        let t = Double(i - start) / hz
        let p = f * t + (low ? 0.81 : 0.23) * (1 - exp(-55 * t))
        let hit = skin.next(low ? 0.11 : 0.38) * exp(-106 * t)
        let shell = osc(p) + 0.34 * osc(p * 1.58) + 0.23 * osc(p * 2.12)
        let env = unit(t * 590) * exp(-(low ? 8.6 : 34) * t)
        let y = position * ((shell + 1.13 * hit) * env * (low ? 0.43 : 0.163))
        mix[i] += y
        send[i] += y * 0.21
    }
}

enum Section: Int { case horn, trombone, trumpet, mute, strings }
var tables: [Int: [Double]] = [:]
// Formants stay at the same absolute frequencies as the pitch changes.
func timbre(_ section: Section, _ note: Int) -> [Double] {
    let id = section.rawValue * 128 + note
    if let w = tables[id] { return w }
    let f = freq(note)
    var w = [Double](repeating: 0, count: tableSize), power = 0.0
    for h in 1...min(68, Int(14200 / f)) {
        let x = Double(h) * f
        func peak(_ center: Double, _ width: Double) -> Double {
            let d = (x - center) / width
            return 1 / (1 + d * d)
        }
        let amp: Double
        switch section {
        case .horn: amp = 0.49 + 1.64 * peak(495, 255) + 0.78 * peak(910, 233)
        case .trombone: amp = 0.64 + 1.50 * peak(680, 310) + 1.15 * peak(1310, 280)
        case .trumpet: amp = 0.72 + 1.42 * peak(1040, 374) + 1.53 * peak(1710, 454)
        case .mute: amp = 0.64 + 1.6 * peak(1320, 279) + 1.71 * peak(2130, 205)
        case .strings: amp = 0.70 + peak(480, 125) + 0.85 * peak(940, 415) + 1.41 * peak(2620, 480)
        }
        let roll = section == .strings ? 5830.0 : (section == .horn ? 2430 : 4180)
        let a = amp * exp(-x / roll) / pow(Double(h), section == .strings ? 0.71 : 0.59)
        let offset = Int((section == .strings ? 4000 : 780) * noise())
        power += a * a
        for i in w.indices { w[i] += a * sinus[(h * i + offset) & (tableSize - 1)] }
    }
    for i in w.indices { w[i] /= sqrt(power) }
    tables[id] = w
    return w
}

// Players have separate intonation, vibrato, timing, breath and stereo seating.
func play(_ section: Section, _ note: Int, _ at: Double, _ beats: Double, _ gain: Double, _ place: Double) {
    let f = freq(note), w = timbre(section, note)
    let strings = section == .strings, count = strings ? 6 : 3
    let level = gain / sqrt(Double(count))
    for player in 0..<count {
        let seat = Double(player) / Double(count - 1) * 2 - 1
        let start = frame(at) + Int((1.0 + noise()) * (strings ? 401 : 270))
        let length = beats * beat * (1.0 + noise() * 0.026)
        let pitch = f * (1 + (strings ? 0.0045 : 0.0029) * (seat + noise() * 0.56))
        let vibRate = 5.14 + 0.74 * noise(), phase = noise()
        let attack = min(length * 0.39, strings ? 0.049 : 0.023) * (1 + noise() * 0.14)
        let release = strings ? 0.26 : 0.20
        let width = pan(place + seat * (strings ? 0.51 : 0.29)) * level
        let end = min(frames, start + Int((length + release) * hz))
        var filtered = 0.0, breath = Band()
        let edge = strings ? 0.91 : (section == .horn ? 0.57 : 0.74)
        for i in start..<end {
            let t = Double(i - start) / hz
            let vib = osc(t * vibRate + phase) * unit(t * 6)
            let bend = strings ? 0.00031 * vib : 0.000145 * vib + 0.0011 * exp(-52 * t)
            let p = (t + bend) * pitch + phase
            let env = unit(t / attack) * exp(-7 * max(0, t - length) / release)
            let stress = exp(-8.1 * t)
            let swell = unit(t * 4.8) * unit((length - t) * 2.7)
            let push = 0.72 + 0.28 * stress + 0.24 * swell + 0.051 * vib
            let air = breath.next(strings ? 0.38 : 0.19, 0.78)
            let bite = (strings ? 0.16 : 0.134) * air * (0.24 + exp(-36 * t))
            // Open front and a mellow tail as bow or breath pressure falls.
            let color = 0.12 + edge * env * (0.44 + 0.45 * stress + 0.26 * swell)
            filtered += color * (osc(p, w) - filtered)
            let y = width * ((filtered + bite) * push * env)
            mix[i] += y
            send[i] += y * (strings ? 0.57 : 0.445)
        }
    }
}

// Ostinato in two-bar cells. The dotted attacks and answering pair are
// interlocked with the offbeat brass. Every second ending has a short roll.
let dotted = [0.0, 1.5, 3.0, 4.5]
for cell in 0..<29 {
    let t = Double(cell * 8), opening = cell < 2, full = cell >= 20
    let gain = opening ? 1.12 : (cell == 16 ? 0.82 : 0.94)
    for (j, k) in dotted.enumerated() {
        timpani(40, t + k, gain * [1.0, 0.81, 0.94, 0.83][j])
    }
    timpani(43, t + 6, gain * 1.04)
    if cell % 2 == 0 {
        timpani(43, t + 7, gain * 0.96)
    } else {
        for j in 0..<3 {
            timpani(43, t + 7.39 + Double(j) * 0.175, 0.36 + Double(j) * 0.15, short: true)
        }
        sweep(into: t + 8, length: 2.5, gain: full ? 0.82 : 0.63)
    }
    if opening { continue }
    for k in [0.0, 6, 7] { drum(t + k, k == 0 ? 0.88 : 0.68) }
    for j in 0..<16 {
        let k = Double(j) * 0.5
        let accent = j % 3 == 0
        hat(t + k + 0.012, accent ? 0.77 : 0.41, -0.32, open: j == 11 && cell % 2 == 1)
        if (8...15).contains(cell) || full {
            drum(t + k + noise() * 0.012, j % 3 == 2 ? 0.73 : 0.47, low: false)
        }
    }
}
for cut in [0, 20, 80, 140, 180, 220, 232] {
    let t = Double(cut)
    if cut % 8 != 0 || cut == 0 { drum(t, 0.84) }
    sweep(into: t, length: cut == 0 ? 0.0 : 1.1, gain: cut == 0 ? 0.44 : 0.69)
}

// Brass interjections frame the principal theme. High strings sweep down
// between the phrases while the cellos play the five-note pickup.
for cell in [2, 3, 4, 5, 6, 7, 16, 17, 18, 19, 28] {
    let t = Double(cell * 8)
    let light = cell < 4 || cell == 16
    for k in dotted {
        play(.trombone, 40, t + k, 0.31, 0.151, 0.18)
        if !light {
            play(.strings, 40, t + k, 0.38, 0.108, 0.31)
            key(28, t + k, 0.67, 0.18)
        }
        for off in [0.5, 1.0] {
            let x = t + k + off
            play(.horn, 58, x, 0.19, 0.112, -0.27)
            play(.horn, 62, x, 0.19, 0.109, -0.21)
            play(.trombone, 58, x, 0.18, 0.068, 0.25)
            if !light {
                play(.mute, 70, x, 0.17, 0.052, 0.26)
                play(.mute, 71, x, 0.18, 0.045, -0.04)
                play(.mute, 74, x, 0.19, 0.063, 0.19)
            }
        }
    }
    for k in [6.0, 7.0] {
        play(.trombone, 47, t + k, 0.38, 0.152, 0.24)
        for n in [53, 57, 60] { play(.horn, n, t + k, 0.39, 0.113, -0.16) }
    }
    if cell % 2 == 1 {
        for (j, n) in [53, 52, 47, 48, 41].enumerated() {
            let x = t + 5.5 + Double(j) / 2
            play(.strings, n, x, 0.49, 0.157, 0.29)
            play(.strings, n + 12, x, 0.47, 0.081, -0.28)
        }
    } else if !light && cell != 28 {
        let steps = [6.0, 6.5, 6.667, 6.833, 7.0, 7.5, 7.667, 7.833, 8, 9.5, 11, 12.5]
        for (j, n) in [77, 76, 74, 72, 71, 69, 67, 65, 64, 64, 64, 64].enumerated() {
            let len = j == 8 ? 1.19 : (j == 0 || j == 4 ? 0.34 : 0.15)
            play(.strings, n, t + steps[j], len, 0.117, -0.37)
            play(.strings, n + 12, t + steps[j], len, 0.051, 0.12)
        }
    }
}
for t in [16.0, 32, 48, 64, 144, 160, 224] {
    for (j, n) in [73, 74, 77].enumerated() {
        play(.mute, n, t - 2.46, 2.30, 0.050, -0.27 + Double(j) * 0.22)
    }
    for j in 0..<10 { hat(t - 2 + Double(j) * 0.133, 0.18 + Double(j) * 0.042, 0.28) }
}
for t in [64.0, 96, 160, 192] {
    for j in 0..<25 {
        let n = [52, 53, 55, 56, 58, 59, 61, 62][j % 8] + 12 * (j / 8)
        key(n, t - 2 + Double(j) / 12, 0.53, 0.078, Double(j) / 20 - 0.65)
    }
}

// First pass: horns and trombones answered by bowed strings. Second pass:
// full brass in octaves with string offbeats and trumpet grace notes.
let subject: [(Double, Int, Double)] = [
    (1,52,0.84), (2,59,0.87), (3,57,0.34), (3.5,59,0.32), (4,62,0.84),
    (5,60,0.31), (5.5,59,0.48), (6.5,57,0.45), (7.5,59,1.82),
    (9.5,64,0.75), (10.5,62,0.71), (11.5,64,0.27)
]
let call = [(12.0,67,0.83), (13,65,0.31), (13.5,64,0.44), (14.5,62,0.42)]
let reply = [(12.5,69,0.67), (13.5,71,0.41), (14,72,0.39), (14.5,74,0.82), (15.5,76,1.58)]
for t in [64.0, 96, 160, 192] {
    let full = t >= 160
    for (offset, chord) in [[64,68,71], [67,71,74], [64,68,71], [59,64,68]].enumerated() {
        let x = t + 8 * Double(offset)
        let answer = offset < 2 ? [65,69,72] : [62,66,69]
        for k in dotted {
            play(.trombone, 40, x + k, 0.29, 0.108, 0.22)
            if full { key(28, x + k, 0.48, 0.16) }
        }
        let rhythm: [Double] = dotted.flatMap { [$0 + 0.5, $0 + 1.0] }
        for k in rhythm + [6.0, 7.0] {
            for (j, n) in (k < 6 ? chord : answer).enumerated() {
                play(full ? .strings : .mute, n, x + k, k < 6 ? 0.19 : 0.31, full ? 0.078 : 0.057, Double(j - 1) * 0.33)
            }
        }
        for k in [0.0, 6] {
            key(k == 0 ? 28 : 35, x + k, k == 0 ? 5.67 : 1.71, 0.195, 0, glass: true)
            for n in k == 0 ? chord : answer { key(n - 12, x + k, 1.85, 0.105, 0.18) }
        }
    }
    for (k, n, len) in subject + call + [(15.5, full ? 64 : 59, full ? 5.9 : 1.64)] {
        play(.horn, n, t + k, len, 0.217, -0.12)
        play(.trombone, n, t + k, len, 0.130, 0.18)
        if full {
            play(.trumpet, n + 12, t + k, len, 0.160, 0.09)
            play(.trumpet, n + 24, t + k, len, 0.065, -0.17)
        }
    }
    if full {
        for (j, n) in [65, 67, 69, 70].enumerated() {
            play(.trumpet, n, t + 1.52 + Double(j) * 0.112, 0.095, 0.115, 0.14)
        }
    }
    for (k, n, len) in subject + reply {
        play(.strings, n, t + 16 + k, len, 0.174, 0.21)
        play(.strings, n + 12, t + 16 + k, len, 0.166, -0.31)
        if full { play(.horn, n, t + 16 + k, len, 0.129, 0.02) }
    }
}

// Final tutti on E. A little over three seconds remain for the hall to decay.
drum(232, 1.04)
timpani(40, 232, 1.12)
key(28, 232, 3.0, 0.24, 0, glass: true)
for n in [40, 47, 52, 59, 64, 76] {
    play(.strings, n, 232, 2.54, 0.111, n < 60 ? 0.29 : -0.32)
    play(n < 52 ? .trombone : .horn, n, 232, 2.27, 0.123, 0.12)
}

// Stereo hall. Four non-coincident delays with an orthogonal feedback matrix.
// The high and low ends decay more quickly than the middle of the spectrum.
func hall() {
    var lines = [1559, 1867, 2207, 2671].map { [Stereo](repeating: .zero, count: $0) }
    var pos = [0, 0, 0, 0]
    var damp = [Stereo](repeating: .zero, count: 4), sub = damp
    var low = Stereo.zero
    for i in mix.indices {
        if i >= 947 {
            let x = send[i - 947]
            let a = lines[0][pos[0]], b = lines[1][pos[1]]
            let c = lines[2][pos[2]], d = lines[3][pos[3]]
            let parallel = a + b, opposite = a - b
            let sum = c + d, diff = c - d
            let taps = [parallel + sum, opposite + diff, parallel - sum, opposite - diff]
            for j in 0..<4 {
                damp[j] += (taps[j] - damp[j]) * 0.65
                sub[j] += (damp[j] - sub[j]) * 0.011
                let feedback = (damp[j] - sub[j] * 0.52) * 0.432
                let signal = feedback + x * [1.0, -0.74, 0.81, 0.77][j]
                lines[j][pos[j]] = j % 2 == 0 ? signal : Stereo(signal.y, signal.x)
                pos[j] = (pos[j] + 1) % lines[j].count
            }
            mix[i] += (a - c + Stereo(b.y + d.y, b.x + d.x)) * 0.36 + x * 0.21
        }
        low += (mix[i] - low) * 0.0026
        let fade = unit(Double(frames - 1 - i) / (1.0 * hz))
        let mid = 0.5 * (mix[i].x + mix[i].y)
        let side = 0.77 * (mix[i].x - mix[i].y)
        mix[i] = (Stereo(mid + side, mid - side) - low) * fade
    }
}

struct Biquad {
    let b0, b1, b2, a1, a2: Double
    var z1 = Stereo.zero, z2 = Stereo.zero
    mutating func next(_ x: Stereo) -> Stereo {
        let y = x * b0 + z1
        z1 = x * b1 - y * a1 + z2
        z2 = x * b2 - y * a2
        return y
    }
}

// BS.1770 K weighting at 48 kHz. Accumulate 400 ms blocks every 100 ms.
func loudness() -> Double {
    var shelf = Biquad(b0: 1.53512485958697, b1: -2.69169618940638, b2: 1.19839281085285,
                       a1: -1.69065929318241, a2: 0.73248077421585)
    var high = Biquad(b0: 1, b1: -2, b2: 1, a1: -1.99004745483398, a2: 0.99007225036621)
    var energy = [Double](), sum = 0.0
    let hop = rate / 10
    for i in mix.indices {
        let y = high.next(shelf.next(mix[i]))
        sum += y.x * y.x + y.y * y.y
        if (i + 1) % hop == 0 { energy.append(sum / Double(hop)); sum = 0 }
    }
    let blocks = (3..<energy.count).map { energy[($0 - 3)...$0].reduce(0,+) * 0.25 }
    func average(_ threshold: Double) -> Double {
        let active = blocks.filter { $0 > threshold }
        return active.reduce(0,+) / Double(active.count)
    }
    let floor = pow(10, (-70 + 0.691) / 10)
    return -0.691 + 10 * log10(average(max(floor, average(floor) * 0.1)))
}

func master() {
    hall()
    let gain = pow(10, (-15.0 - loudness()) / 20)
    var limiter = [Double](repeating: 1, count: frames)
    var reduction = 0.0
    for i in mix.indices.reversed() {
        mix[i] *= gain
        let peak = max(abs(mix[i].x), abs(mix[i].y))
        reduction = max(1 - 0.823 / max(0.823, peak), reduction * 0.993)
        limiter[i] = 1 - reduction
    }
    var g = 1.0, maximum = 0.0
    for i in mix.indices {
        g = min(limiter[i], g + (1 - g) * 0.00034)
        mix[i] *= g
        maximum = max(maximum, abs(mix[i].x), abs(mix[i].y))
    }
    print(String(format: "EM20 • %.2f s • %.2f LUFS • %.2f dBFS", Double(frames) / hz, loudness(), 20 * log10(maximum)))
}

func writeWAV(_ file: String) throws {
    let bytes = frames * 4
    var wav = Data(capacity: bytes + 44)
    func tag(_ s: String) { wav.append(contentsOf: s.utf8) }
    func field<T: FixedWidthInteger>(_ n: T) {
        withUnsafeBytes(of: n.littleEndian) { wav.append(contentsOf: $0) }
    }
    tag("RIFF"); field(UInt32(bytes + 36)); tag("WAVEfmt "); field(UInt32(16))
    field(UInt16(1)); field(UInt16(2)); field(UInt32(rate)); field(UInt32(rate * 4))
    field(UInt16(4)); field(UInt16(16)); tag("data"); field(UInt32(bytes))
    func pcm(_ x: Double) -> Int16 { Int16((x * 32767 + (noise() - noise()) * 0.5).rounded()).littleEndian }
    var samples = [Int16]()
    samples.reserveCapacity(frames * 2)
    for x in mix { samples.append(pcm(x.x)); samples.append(pcm(x.y)) }
    samples.withUnsafeBytes { wav.append(contentsOf: $0) }
    try wav.write(to: URL(fileURLWithPath: file), options: .atomic)
}
master()
try writeWAV(CommandLine.arguments.dropFirst().first ?? "score.wav")
