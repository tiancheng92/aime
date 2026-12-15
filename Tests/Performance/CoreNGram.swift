import Foundation

/// One process per backend. Load the real PQ16 table without running tokenization or Core ML.
@main
private enum CoreNGram {
    private typealias Buffer = UnsafeMutableBufferPointer<Float16>

    private struct Batch {
        let scene: String
        let elements: Int
        let variants: Int
        let iterations: Int
        let write: (Int, Buffer) -> Bool
    }

    private struct SequenceInput {
        let ids: [Int32]
        let prefix: Int
        let markers: [Int32]
    }

    static func main() throws {
        let args = CommandLine.arguments
        precondition(args.count == 2 && args[1].hasPrefix("/"), "Usage: CoreNGram /absolute/path/to/Rime")
        let url = URL(fileURLWithPath: args[1], isDirectory: true).appendingPathComponent("zhiyi_ngram.bin")
        var checks = [Int]()
        var metrics = [[String: Any]]()
        let initialUsage = usage()
        let start = DispatchTime.now().uptimeNanoseconds
        guard let table = ZhiyiNGramTable(url: url) else { throw CocoaError(.fileReadCorruptFile) }
        let initUS = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000
        var initial = memory("ngram_init", since: initialUsage)
        initial["init_us"] = initUS
        metrics.append(initial)
        precondition(table.rows <= Int32.max && table.vocabSize > 5 && table.vocabSize <= Int32.max)

        var seed: UInt64 = 0x1234_9876_FEDC_4321
        func next(_ bound: Int) -> Int32 {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int32((seed >> 24) % UInt64(bound))
        }
        let buffer = Buffer.allocate(capacity: 256 * 128)
        buffer.initialize(repeating: 0)
        defer { buffer.deinitialize(); buffer.deallocate() }
        let firstRows = (0..<256).map { _ in next(table.rows) }
        let firstBuffer = Buffer(rebasing: buffer.prefix(256 * 64))
        let beforeFirst = usage()
        let firstStart = DispatchTime.now().uptimeNanoseconds
        let ok = table.writeRows(firstRows, to: firstBuffer)
        let firstUS = Double(DispatchTime.now().uptimeNanoseconds - firstStart) / 1_000
        precondition(ok)
        var first = memory("ngram_first", since: beforeFirst)
        first["first_us"] = firstUS
        first["rows"] = firstRows.count
        metrics.append(first)
        checks.append(Int(truncatingIfNeeded: digest(firstBuffer)))

        // Generate all inputs before timing. The scan wraps at the real table boundary.
        var batches = [Batch]()
        func rows(_ name: String, _ inputs: [[Int32]]) {
            batches.append(Batch(scene: "ngram_" + name, elements: 256 * 64, variants: inputs.count,
                                 iterations: 4_096) { i, output in
                table.writeRows(inputs[i], to: output)
            })
        }
        rows("fixed", [Array(repeating: firstRows[0], count: 256)])
        rows("scan", (0..<4_096).map { i in (0..<256).map { Int32((i * 256 + $0) % table.rows) } })
        rows("random", (0..<4_096).map { _ in (0..<256).map { _ in next(table.rows) } })

        // Zhiyi uses BOS=2, EOS=1 and MASK=4. Every marker starts a new candidate history.
        func sequences(context: Int, slots: Int = 0, widths: [Int] = []) -> [SequenceInput] {
            (0..<128).map { _ in
                var ids: [Int32] = [2]
                for _ in 0..<context { ids.append(5 + next(table.vocabSize - 5)) }
                ids.append(1)
                let prefix = ids.count
                var markers = [Int32]()
                if !widths.isEmpty {
                    precondition(widths.count == 12)
                    ids += Array(repeating: 4, count: slots) + [1]
                    for width in widths {
                        markers.append(Int32(ids.count))
                        for _ in 0..<width { ids.append(5 + next(table.vocabSize - 5)) }
                    }
                    ids.append(1)
                }
                return SequenceInput(ids: ids, prefix: prefix, markers: markers)
            }
        }
        func tokens(_ name: String, bucket: Int, inputs: [SequenceInput]) {
            precondition(inputs.allSatisfy { $0.ids.count <= bucket })
            batches.append(Batch(scene: "ngram_" + name, elements: bucket * 128, variants: inputs.count,
                                 iterations: bucket <= 32 ? 4_096 : 2_048) { i, output in
                let x = inputs[i]
                return table.writeTokens(x.ids, prefix: x.prefix, markers: x.markers, to: output)
            })
        }
        tokens("tokens_32", bucket: 32, inputs: sequences(context: 4, slots: 2,
               widths: [1, 2, 1, 2, 3, 1, 1, 2, 1, 2, 3, 1]))
        tokens("tokens_128", bucket: 128, inputs: sequences(context: 76, slots: 6,
               widths: [1, 2, 3, 4, 5, 1, 2, 3, 4, 5, 1, 2]))
        tokens("tokens_256", bucket: 256, inputs: sequences(context: 128, slots: 16,
               widths: [6, 7, 8, 9, 6, 7, 8, 9, 6, 7, 8, 9]))
        tokens("predict_32", bucket: 32, inputs: sequences(context: 28))
        tokens("predict_128", bucket: 128, inputs: sequences(context: 118))
        let prediction = sequences(context: 128)
        tokens("predict_160", bucket: 160, inputs: prediction)
        // The longest prediction has 130 actual IDs. Stress larger padding separately.
        tokens("predict_256_padding", bucket: 256, inputs: prediction)
        batches.append(Batch(scene: "ngram_extra", elements: 4 * 64, variants: prediction.count,
                             iterations: 4_096) { i, output in
            let x = prediction[i]
            return table.writeExtra(x.ids, prefix: x.prefix, to: output)
        })

        // Warm every distinct input and hash every Float16 bit pattern, including padding.
        // Repeat with the same fixtures and output storage to observe retained process memory.
        for pass in 0..<2 {
            let before = usage()
            for (index, batch) in batches.enumerated() {
                let output = Buffer(rebasing: buffer.prefix(batch.elements))
                var hash: UInt64 = 0xcbf2_9ce4_8422_2325
                for i in 0..<batch.variants {
                    output.update(repeating: Float16(bitPattern: pass == 0 ? 0x7e01 : 0x7e02))
                    precondition(batch.write(i, output), batch.scene)
                    hash = digest(output, seed: hash)
                }
                let check = Int(truncatingIfNeeded: hash)
                if pass == 0 { checks.append(check) }
                else { precondition(check == checks[index + 1], "Incomplete or unstable output in " + batch.scene) }
            }
            metrics.append(memory(pass == 0 ? "ngram_warm" : "ngram_repeated", since: before))
        }

        for batch in batches {
            let output = Buffer(rebasing: buffer.prefix(batch.elements))
            let n = batch.iterations
            var samples = [UInt64]()
            samples.reserveCapacity(n)
            let before = usage()
            let cpuStart = clock()
            for i in 0..<n {
                let variant = i % batch.variants
                let begin = DispatchTime.now().uptimeNanoseconds
                let success = batch.write(variant, output)
                samples.append(DispatchTime.now().uptimeNanoseconds - begin)
                precondition(success, batch.scene)
            }
            let cpu = Double(clock() - cpuStart) * 1e9 / Double(CLOCKS_PER_SEC) / Double(n)
            let after = usage()
            samples.sort()
            func percentile(_ p: Int) -> UInt64 { samples[(n * p - 1) / 100] }
            metrics.append(["scene": batch.scene, "n": n, "cpu_ns": cpu,
                            "p50_ns": percentile(50), "p95_ns": percentile(95),
                            "p99_ns": percentile(99), "max_ns": samples[n - 1],
                            "minflt": after.ru_minflt - before.ru_minflt, "majflt": after.ru_majflt - before.ru_majflt])
        }
        let result: [String: Any] = ["checks": checks, "metrics": metrics]
        let output = try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys])
        print(String(decoding: output, as: UTF8.self))
    }

    private static func digest(_ output: Buffer, seed: UInt64 = 0xcbf2_9ce4_8422_2325) -> UInt64 {
        var hash = seed
        for value in output { hash = (hash ^ UInt64(value.bitPattern)) &* 0x100_0000_01b3 }
        return hash
    }

    private static func usage() -> rusage {
        var value = rusage()
        precondition(getrusage(RUSAGE_SELF, &value) == 0)
        return value
    }

    private static func memory(_ scene: String, since before: rusage) -> [String: Any] {
        let after = usage()
        var heap = malloc_statistics_t(), info = rusage_info_v4()
        malloc_zone_statistics(nil, &heap)
        let status = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0)
            }
        }
        precondition(status == 0)
        return ["scene": scene, "heap_bytes": heap.size_in_use, "phys_bytes": Int(info.ri_phys_footprint),
                "peak_phys_bytes": Int(info.ri_lifetime_max_phys_footprint), "peak_rss_bytes": after.ru_maxrss,
                "minflt": after.ru_minflt - before.ru_minflt, "majflt": after.ru_majflt - before.ru_majflt]
    }
}
