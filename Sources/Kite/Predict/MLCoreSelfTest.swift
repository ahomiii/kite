#if DEBUG
import AppKit

/// Self-test of TinyNet, SampleStore and Trainer (owner: ML core): `-KiteMLCoreSelfTest YES`
/// in a background run (`-KiteBackground YES -KiteDataDir <tmp>`). Prints "ok"/"FAIL" lines,
/// measured timings and "MLCORE SELFTEST: n passed, m failed", exits 0 only when nothing
/// failed. Runs on a utility queue; needs no window and no network, touches no defaults,
/// and keeps its files in a temporary folder it deletes.
@MainActor
enum MLCoreSelfTest {
    static func runIfRequested(_ app: AppDelegate) {
        guard AppDelegate.isBackground, LaunchArguments.bool("KiteMLCoreSelfTest") else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 120) {
            print("  FAIL timed out")
            print("MLCORE SELFTEST: timed out")
            fflush(stdout)
            exit(1)
        }
        DispatchQueue.global(qos: .utility).async {
            let runner = Runner()
            runner.run()
            print("MLCORE SELFTEST: \(runner.passed) passed, \(runner.failed) failed")
            fflush(stdout)
            exit(runner.failed == 0 ? 0 : 1)
        }
    }

    private final class Runner {
        var passed = 0, failed = 0
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("KiteMLCoreSelfTest-\(UUID().uuidString)", isDirectory: true)

        func check(_ condition: Bool, _ name: String) {
            if condition { passed += 1; print("  ok   \(name)") } else { failed += 1; print("  FAIL \(name)") }
            fflush(stdout)
        }

        func note(_ text: String) {
            print("  ..   \(text)")
            fflush(stdout)
        }

        func run() {
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            shapes()
            gradients()
            learning()
            habit()
            objectives()
            feedback()
            files()
            netWriter()
            sampleStore()
            inferenceTiming()
        }

        // MARK: Shapes and inference

        func shapes() {
            let a = TinyNet(sizes: [24, 32, 16, 1], seed: 1)
            let b = TinyNet(sizes: [30, 32, 16, 3], seed: 1)
            check(a.parameterCount == 1_345, "Net A 24-32-16-1 has 1,345 parameters (\(a.parameterCount))")
            check(b.parameterCount == 1_571, "Net B 30-32-16-3 has 1,571 parameters (\(b.parameterCount))")
            check(bits(TinyNet(sizes: [24, 32, 16, 1], seed: 1).parameters) == bits(a.parameters), "same seed, identical weights")
            check(TinyNet(sizes: [24, 32, 16, 1], seed: 2).parameters != a.parameters, "different seed, different weights")
            let limit = (6 / Float(24)).squareRoot()
            check(a.parameters[0..<(24 * 32)].allSatisfy { abs($0) <= limit } && a.parameters[(24 * 32)..<(24 * 32 + 32)].allSatisfy { $0 == 0 },
                  "He-uniform weights within ±√(6/fan-in), biases 0")

            // Hot path, convenience and batch forward agree.
            var random = TinyNet.Random(seed: 3)
            let input = (0..<30).map { _ in random.nextFloat() * 2 - 1 }
            let convenience = b.predict(input)
            let ws = TinyNet.Workspace(for: b)
            for i in 0..<30 { ws.input[i] = input[i] }
            b.predict(ws)
            let tape = TinyNet.Tape(sizes: b.sizes, maxRows: 4)
            for row in 0..<4 { for i in 0..<30 { tape.inputs[row * 30 + i] = input[i] } }
            let batch = b.forward(rows: 4, tape: tape)
            let batchRow = Array(UnsafeBufferPointer(start: batch + 3 * 3, count: 3))
            check(Array(ws.output) == convenience && zip(batchRow, convenience).allSatisfy { abs($0 - $1) <= 1e-5 },
                  "hot path, predict([Float]) and batch forward agree")
        }

        // MARK: Gradients

        /// Analytic gradient (backward) vs central finite differences of the summed loss.
        func gradientCheck(_ net: TinyNet, inputs: [Float], targets: [Float], targetWidth: Int, loss: Trainer.Loss) -> (error: Float, analytic: [Float]) {
            let rows = inputs.count / net.inputCount
            let outputs = net.outputCount
            let tape = TinyNet.Tape(sizes: net.sizes, maxRows: rows)
            let dOutput = UnsafeMutablePointer<Float>.allocate(capacity: rows * outputs)
            defer { dOutput.deallocate() }
            func total(_ n: TinyNet) -> Double {
                for i in 0..<inputs.count { tape.inputs[i] = inputs[i] }
                let out = n.forward(rows: rows, tape: tape)
                var sum: Double = 0
                targets.withUnsafeBufferPointer { t in
                    for row in 0..<rows {
                        sum += Double(loss(out + row * outputs, t.baseAddress! + row * targetWidth, dOutput + row * outputs))
                    }
                }
                return sum
            }
            _ = total(net)
            var analytic = [Float](repeating: 0, count: net.parameterCount)
            analytic.withUnsafeMutableBufferPointer { net.backward(tape: tape, rows: rows, dOutput: dOutput, gradient: $0.baseAddress!) }
            let epsilon: Float = 1e-3
            var difference: Double = 0, normA: Double = 0, normN: Double = 0
            for i in 0..<net.parameterCount {
                var plus = net.parameters, minus = net.parameters
                plus[i] += epsilon
                minus[i] -= epsilon
                let numeric = (total(TinyNet(sizes: net.sizes, parameters: plus)!)
                               - total(TinyNet(sizes: net.sizes, parameters: minus)!)) / Double(2 * epsilon)
                difference += (Double(analytic[i]) - numeric) * (Double(analytic[i]) - numeric)
                normA += Double(analytic[i]) * Double(analytic[i])
                normN += numeric * numeric
            }
            return (Float(difference.squareRoot() / max(normA.squareRoot(), normN.squareRoot(), 1e-9)), analytic)
        }

        func gradients() {
            var random = TinyNet.Random(seed: 21)
            let rows = 6
            let netA = TinyNet(sizes: [5, 7, 4, 1], seed: 5)
            let inputsA = (0..<(rows * 5)).map { _ in random.nextFloat() * 2 - 1 }
            let targetsA = (0..<rows).map { Float($0 % 2) }
            let bce = gradientCheck(netA, inputs: inputsA, targets: targetsA, targetWidth: 1, loss: Trainer.binaryCrossEntropy)
            check(bce.error < 1e-2, "BCE gradient matches finite differences (relative error \(fmt(bce.error, 5)))")

            let netB = TinyNet(sizes: [5, 7, 4, 3], seed: 6)
            let inputsB = (0..<(rows * 5)).map { _ in random.nextFloat() * 2 - 1 }
            let targetsB: [Float] = (0..<rows).flatMap { row -> [Float] in [Float(row % 3 == 0 ? 0 : 1), random.nextFloat()] }
            let landing = gradientCheck(netB, inputs: inputsB, targets: targetsB, targetWidth: 2, loss: Trainer.landingLoss)
            check(landing.error < 1e-2, "landing-loss gradient matches finite differences (relative error \(fmt(landing.error, 5)))")

            // Not ended on a tab: nothing flows into μ or log σ (their output-layer weights and biases).
            let masked: [Float] = (0..<rows).flatMap { _ -> [Float] in [0, random.nextFloat()] }
            let none = gradientCheck(netB, inputs: inputsB, targets: masked, targetWidth: 2, loss: Trainer.landingLoss)
            let lastWeights = netB.parameterCount - 4 * 3 - 3
            var muSigma: [Float] = []
            for unit in 0..<4 { muSigma += [none.analytic[lastWeights + unit * 3], none.analytic[lastWeights + unit * 3 + 1]] }
            muSigma += [none.analytic[netB.parameterCount - 3], none.analytic[netB.parameterCount - 2]]
            check(none.error < 1e-2 && muSigma.allSatisfy { $0 == 0 } && none.analytic.contains { $0 != 0 },
                  "landing loss, not ended on a tab: gate gradient only (relative error \(fmt(none.error, 5)))")

            // log σ clamp: past the range only a gradient pointing back in passes.
            var gradient = [Float](repeating: 0, count: 3)
            let low: [Float] = [0.5, -8, 0], onTarget: [Float] = [1, 0.5], far: [Float] = [1, 0.9]
            _ = gradient.withUnsafeMutableBufferPointer { Trainer.landingLoss(low, onTarget, $0.baseAddress!) }
            let blocked = gradient[1]
            _ = gradient.withUnsafeMutableBufferPointer { Trainer.landingLoss(low, far, $0.baseAddress!) }
            check(blocked == 0 && gradient[1] < 0, "log σ below its range: only a gradient back into the range passes")
        }

        // MARK: Grouped and weighted objectives, calibration

        func objectives() {
            // Listwise softmax: analytic dLoss/dz against finite differences, with and without "none".
            func groupCheck(_ z: [Float], _ labels: [Float], none: Bool) -> Float {
                let loss = Trainer.softmaxGroup(label: 0, none: none)
                var gradient = [Float](repeating: 0, count: z.count)
                func value(_ z: [Float]) -> Double {
                    var g = [Float](repeating: 0, count: z.count)
                    return Double(z.withUnsafeBufferPointer { zp in labels.withUnsafeBufferPointer { lp in
                        g.withUnsafeMutableBufferPointer { loss(zp.baseAddress!, lp.baseAddress!, z.count, 1, 1, $0.baseAddress!) } } })
                }
                _ = z.withUnsafeBufferPointer { zp in labels.withUnsafeBufferPointer { lp in
                    gradient.withUnsafeMutableBufferPointer { loss(zp.baseAddress!, lp.baseAddress!, z.count, 1, 1, $0.baseAddress!) } } }
                var worst: Float = 0
                for i in z.indices {
                    var plus = z, minus = z
                    plus[i] += 1e-2; minus[i] -= 1e-2
                    let numeric = Float((value(plus) - value(minus)) / 2e-2)
                    worst = max(worst, abs(numeric - gradient[i]))
                }
                return worst
            }
            let z: [Float] = [0.3, -1.2, 2.0, 0.7]
            check(groupCheck(z, [0, 0, 1, 0], none: true) < 2e-3 && groupCheck(z, [0, 1, 0, 0], none: false) < 2e-3
                  && groupCheck(z, [0, 0, 0, 0], none: true) < 2e-3,
                  "listwise softmax gradient matches finite differences (picked row, no none, nothing picked)")
            var g4 = [Float](repeating: 9, count: 4)
            let nothing = z.withUnsafeBufferPointer { zp in [Float](repeating: 0, count: 4).withUnsafeBufferPointer { lp in
                g4.withUnsafeMutableBufferPointer { Trainer.softmaxGroup(label: 0, none: false)(zp.baseAddress!, lp.baseAddress!, 4, 1, 1, $0.baseAddress!) } } }
            check(nothing == 0 && g4.allSatisfy { $0 == 0 }, "listwise softmax without none: a group with no label teaches nothing")

            // Multi-class softmax: gradient check, and a negative class skips the row.
            let classLoss = Trainer.softmaxClass(width: 4)
            var gc = [Float](repeating: 0, count: 4)
            let target: [Float] = [2]
            _ = z.withUnsafeBufferPointer { zp in target.withUnsafeBufferPointer { tp in gc.withUnsafeMutableBufferPointer { classLoss(zp.baseAddress!, tp.baseAddress!, $0.baseAddress!) } } }
            var worst: Float = 0
            for i in 0..<4 {
                var plus = z, minus = z
                plus[i] += 1e-2; minus[i] -= 1e-2
                var scratch = [Float](repeating: 0, count: 4)
                let lp = plus.withUnsafeBufferPointer { zp in target.withUnsafeBufferPointer { tp in scratch.withUnsafeMutableBufferPointer { classLoss(zp.baseAddress!, tp.baseAddress!, $0.baseAddress!) } } }
                let lm = minus.withUnsafeBufferPointer { zp in target.withUnsafeBufferPointer { tp in scratch.withUnsafeMutableBufferPointer { classLoss(zp.baseAddress!, tp.baseAddress!, $0.baseAddress!) } } }
                worst = max(worst, abs((lp - lm) / 2e-2 - gc[i]))
            }
            var skipped = [Float](repeating: 9, count: 4)
            let skipLoss = z.withUnsafeBufferPointer { zp in [Float(-1)].withUnsafeBufferPointer { tp in skipped.withUnsafeMutableBufferPointer { classLoss(zp.baseAddress!, tp.baseAddress!, $0.baseAddress!) } } }
            check(worst < 2e-3 && skipLoss == 0 && skipped.allSatisfy { $0 == 0 }, "multi-class softmax: gradient matches, class −1 is skipped")

            // Ranking: groups of 3…7 rows; the picked row is the one with the best hidden score
            // x0 + 0.5·x1 (+ noise), and a group whose best score is low has no pick ("none").
            var random = TinyNet.Random(seed: 41)
            var values: [Float] = []
            var rows = 0, group = 0
            while rows < 12_000 {
                let size = 3 + Int(random.nextFloat() * 5)
                var scores: [Float] = []
                var features: [[Float]] = []
                for _ in 0..<size {
                    let x = [random.nextFloat() * 2 - 1, random.nextFloat() * 2 - 1, random.nextFloat() * 2 - 1]
                    features.append(x)
                    scores.append(x[0] + 0.5 * x[1] + 0.05 * (random.nextFloat() - 0.5))
                }
                let best = scores.indices.max { scores[$0] < scores[$1] }!
                let picked = scores[best] > 0.4
                for i in 0..<size {
                    values += features[i]
                    values += [picked && i == best ? 1 : 0, Float(group)]
                }
                rows += size
                group += 1
            }
            let samples = Trainer.Samples(values: values, rows: rows, inputWidth: 3, targetWidth: 2)
            let objective = Trainer.Objective.groups(Trainer.softmaxGroup(label: 0, none: true), column: 1)
            let holdout = Trainer.holdout(of: samples, objective: objective)
            let boundary = values[holdout.lowerBound * 5 + 4] != values[(holdout.lowerBound - 1) * 5 + 4]
            check(boundary, "grouped holdout starts at a group boundary (row \(holdout.lowerBound))")
            if let result = Trainer.train(TinyNet(sizes: [3, 16, 8, 1], seed: 9), on: samples, objective: objective) {
                let outputs = Trainer.outputs(of: result.net, on: samples, rows: result.holdout)
                var right = 0, total = 0
                for unit in Trainer.units(of: samples, rows: result.holdout, objective: objective) {
                    let logits = unit.map { outputs[$0 - result.holdout.lowerBound] }
                    let top = logits.indices.max { logits[$0] < logits[$1] }!
                    let predictsNone = logits[top] < 0
                    let labels = unit.map { values[$0 * 5 + 3] }
                    let truthNone = !labels.contains(1)
                    if truthNone ? predictsNone : (!predictsNone && labels[top] == 1) { right += 1 }
                    total += 1
                }
                let accuracy = Float(right) / Float(max(total, 1))
                check(accuracy > 0.85, "listwise ranking with a none option: holdout accuracy \(fmt(accuracy * 100, 1)) % over \(total) groups")
                check(Trainer.shouldAdopt(result, over: TinyNet(sizes: [3, 16, 8, 1], seed: 9), samples: samples, objective: objective),
                      "grouped never-regress: the trained net beats its start")
            } else {
                check(false, "listwise ranking: training returned nil")
            }

            // Weights: rows of weight 0 carry flipped labels and must be ignored.
            var weighted: [Float] = []
            for i in 0..<8_000 {
                let x = random.nextFloat() * 2 - 1
                let truth: Float = x > 0 ? 1 : 0
                let noise = i % 2 == 0
                weighted += [x, noise ? 1 - truth : truth, noise ? 0 : 1]
            }
            let weightedSamples = Trainer.Samples(values: weighted, rows: 8_000, inputWidth: 1, targetWidth: 2)
            var options = Trainer.Options()
            options.weightColumn = 1
            if let result = Trainer.train(TinyNet(sizes: [1, 8, 1], seed: 3), on: weightedSamples, loss: Trainer.binaryCrossEntropy, options: options) {
                let positive = TinyNet.sigmoid(result.net.predict([0.5])[0]), negative = TinyNet.sigmoid(result.net.predict([-0.5])[0])
                check(positive > 0.8 && negative < 0.2, "weight 0 rows are ignored: P(+0.5) \(fmt(positive, 2)), P(−0.5) \(fmt(negative, 2))")
            } else {
                check(false, "weighted training returned nil")
            }

            // Platt scaling recovers a known miscalibration (truth: σ(2s − 1)).
            var scores: [Float] = [], labels: [Bool] = []
            for _ in 0..<5_000 {
                let s = random.nextFloat() * 6 - 3
                scores.append(s)
                labels.append(random.nextFloat() < TinyNet.sigmoid(2 * s - 1))
            }
            let (a, b) = Trainer.platt(scores: scores, labels: labels)
            let before = Trainer.calibrationError(scores.map(TinyNet.sigmoid), labels: labels)
            let after = Trainer.calibrationError(scores.map { TinyNet.sigmoid(a * $0 + b) }, labels: labels)
            check(abs(a - 2) < 0.3 && abs(b + 1) < 0.3 && after < before && after < 0.03,
                  "Platt scaling: a \(fmt(a, 2)), b \(fmt(b, 2)); calibration error \(fmt(before, 3)) → \(fmt(after, 3))")
            let tiny = Trainer.platt(scores: [2, 2.5], labels: [false, false])
            check(tiny.a > 0.5 && tiny.a.isFinite && tiny.b.isFinite, "Platt scaling on two samples stays near (1, 0): (\(fmt(tiny.a, 2)), \(fmt(tiny.b, 2)))")
        }

        // MARK: Learning

        func feedback() {
            let objective = Trainer.Objective.groups(Trainer.softmaxGroup(label: 0, none: true), column: 1)
            var net = TinyNet(sizes: [1, 1], seed: 1)
            net.withMutableParameters { $0[0] = 1 }
            var values = [Float]()
            for group in 0..<12 {
                for rank in 1...5 {
                    values += [Float(6 - rank), rank == 5 ? 1 : 0, Float(group)]
                }
            }
            let samples = Trainer.Samples(values: values, rows: 60, inputWidth: 1, targetWidth: 2)
            var metrics: [String: Float] = [:]
            let empty = Trainer.Samples(values: [], rows: 0, inputWidth: 1, targetWidth: 2)
            var cold = Trainer.Feedback(empty, newRows: 0, current: nil, extras: [:], objective: objective)
            check(cold.update(net, extras: &metrics) == net && metrics["onlineScored"] == nil, "no real rows during pretraining")
            var update = Trainer.Feedback(samples, newRows: 5, current: net, extras: metrics, objective: objective)
            let live = update.update(net, extras: &metrics)
            let loss = { Trainer.meanLoss(of: $0, on: samples, rows: 55..<60, objective: objective) }
            check(metrics["onlineRank5"] == 1 && metrics["onlineLossSum"] == loss(net), "fresh choice scored once before teaching")
            check(loss(live) < loss(net) && metrics["onlineReplay"] == 8, "one step improves fifth choice with eight replay lists")
            values[59 * 3 + 1] = 0
            let miss = Trainer.Samples(values: values, rows: 60, inputWidth: 1, targetWidth: 2)
            var correction = Trainer.Feedback(miss, newRows: 5, current: live, extras: metrics, objective: objective)
            let corrected = correction.update(live, extras: &metrics)
            check(metrics["onlineNone"] == 1 && corrected.predict([5])[0] < live.predict([5])[0], "none lowers the confident wrong guess")
            check(metrics["onlineScored"] == 2 && metrics["onlineRows"] == 10, "replay never counts as fresh evidence")
            let url = folder.appendingPathComponent("feedback.net")
            try? corrected.write(to: url, schemaVersion: 1, sampleCount: 60, extras: metrics)
            let saved = TinyNet.load(contentsOf: url, schemaVersion: 1, sizes: net.sizes)
            check(saved?.net == corrected && saved?.extras == metrics, "online weights, counters and cursor survive reload")
            let meta = (try? Data(contentsOf: url)).flatMap { ImproveKite.header(of: $0)?.meta }
            let counters = meta?["extras"] as? [String: Double]
            check(counters?["onlineScored"] == 2 && counters?["onlineRank5"] == 1, "daily model metadata contains feedback scores")
            let groups: [[String: Any]] = [["label": -1, "rows": [NSNumber](repeating: 0, count: LinkNetModel.inputWidth)]]
            check(LinkNetModel.rows(of: groups, click: true) != nil, "click outside the link shortlist is training data")
        }

        func netWriter() {
            let interval = NetWriter.interval
            defer { NetWriter.interval = interval }
            let writer = NetWriter()
            var written: [Int] = []
            func write(_ n: Int, now: Bool = false, ok: Bool = true) -> Bool { writer.write(now: now) { written.append(n); return ok } }
            NetWriter.interval = 60
            check(write(1) && written == [1], "net writer: the first write goes to disk at once")
            check(write(2) && write(3) && written == [1], "…the next ones within a minute wait")
            writer.flush()
            writer.flush()
            check(written == [1, 3], "…and a flush writes the newest, once")
            check(write(4) && write(5, now: true) && written == [1, 3, 5], "a full fit is written at once, in place of what waited")
            writer.flush()
            check(written == [1, 3, 5], "…so nothing older follows it")
            NetWriter.interval = 0
            check(!write(6, ok: false) && written.last == 6, "a failed write is reported")
        }

        func learning() {
            // XOR-like quadrants: label = x·y > 0 (points within 0.1 of an axis left out).
            var random = TinyNet.Random(seed: 31)
            var values: [Float] = []
            let rows = 20_000
            for _ in 0..<rows {
                var x: Float = 0, y: Float = 0
                repeat { x = random.nextFloat() * 2 - 1; y = random.nextFloat() * 2 - 1 } while abs(x) < 0.1 || abs(y) < 0.1
                values += [x, y, x * y > 0 ? 1 : 0]
            }
            let xor = Trainer.Samples(values: values, rows: rows, inputWidth: 2, targetWidth: 1)
            if let result = Trainer.train(TinyNet(sizes: [2, 16, 8, 1], seed: 7), on: xor, loss: Trainer.binaryCrossEntropy) {
                let outputs = Trainer.outputs(of: result.net, on: xor, rows: result.holdout)
                var correct = 0
                for (i, row) in result.holdout.enumerated() where (outputs[i] > 0) == (values[row * 3 + 2] == 1) { correct += 1 }
                let accuracy = Float(correct) / Float(result.holdout.count)
                check(accuracy > 0.95, "XOR-like classification with BCE: holdout accuracy \(fmt(accuracy * 100, 1)) % after \(result.epochs) epochs")
            } else {
                check(false, "XOR-like classification: training returned nil")
            }

            // Landing: inputs (x, noisy, tabby); ended on a tab with P 0.9 (tabby) / 0.1;
            // position = 0.2 + 0.6x² + N(0, 0.03 or 0.10 when noisy); garbage position when not ended.
            values = []
            for _ in 0..<rows {
                let x = random.nextFloat()
                let noisy: Float = random.nextFloat() < 0.5 ? 1 : 0
                let tabby: Float = random.nextFloat() < 0.5 ? 1 : 0
                let ended: Float = random.nextFloat() < (tabby == 1 ? 0.9 : 0.1) ? 1 : 0
                let position = ended == 1 ? 0.2 + 0.6 * x * x + gaussian(&random) * (noisy == 1 ? 0.1 : 0.03) : random.nextFloat() * 5 - 2
                values += [x, noisy, tabby, ended, position]
            }
            let landing = Trainer.Samples(values: values, rows: rows, inputWidth: 3, targetWidth: 2)
            guard let result = Trainer.train(TinyNet(sizes: [3, 32, 16, 3], seed: 8), on: landing, loss: Trainer.landingLoss) else {
                check(false, "Gaussian regression: training returned nil")
                return
            }
            let outputs = Trainer.outputs(of: result.net, on: landing, rows: result.holdout)
            var absError: Float = 0, endedRows = 0
            var sigma: [Float] = [0, 0], sigmaRows: [Float] = [0, 0]
            var gate: [Float] = [0, 0], gateRows: [Float] = [0, 0]
            for (i, row) in result.holdout.enumerated() {
                let v = values[(row * 5)..<(row * 5 + 5)].map { $0 }
                let out = outputs[(i * 3)..<(i * 3 + 3)].map { $0 }
                gate[Int(v[2])] += TinyNet.sigmoid(out[2])
                gateRows[Int(v[2])] += 1
                guard v[3] == 1 else { continue }
                absError += abs(out[0] - (0.2 + 0.6 * v[0] * v[0]))
                endedRows += 1
                sigma[Int(v[1])] += exp(out[1])
                sigmaRows[Int(v[1])] += 1
            }
            let mae = absError / Float(endedRows)
            let quiet = sigma[0] / sigmaRows[0], loud = sigma[1] / sigmaRows[1]
            check(mae < 0.03, "Gaussian loss recovers μ = 0.2 + 0.6x² (holdout MAE \(fmt(mae, 4)), \(result.epochs) epochs)")
            check(quiet > 0.015 && quiet < 0.06 && loud > 0.05 && loud < 0.2 && loud / quiet > 2,
                  "σ tracks the injected noise: \(fmt(quiet, 3)) for 0.03, \(fmt(loud, 3)) for 0.10")
            let onTab = gate[1] / gateRows[1], offTab = gate[0] / gateRows[0]
            check(onTab > 0.75 && offTab < 0.25, "gate separates the classes: P(ended) \(fmt(onTab, 2)) vs \(fmt(offTab, 2)) (truth 0.9 / 0.1)")
        }

        // MARK: Habit set, never regress

        /// 24 features shaped like Net A's (fractions, a one-hot kind, time of day), the label
        /// a nonlinear function of a few of them plus noise.
        func habitSamples(rows: Int, seed: UInt64) -> Trainer.Samples {
            var random = TinyNet.Random(seed: seed)
            var values: [Float] = []
            values.reserveCapacity(rows * 25)
            for _ in 0..<rows {
                var f = (0..<24).map { _ in random.nextFloat() }
                let kind = Int(random.next() % 5)
                for k in 0..<5 { f[6 + k] = k == kind ? 1 : 0 }
                let hour = random.nextFloat() * 24
                f[19] = sin(2 * .pi * hour / 24)
                f[20] = cos(2 * .pi * hour / 24)
                f[21] = random.nextFloat() < 2 / 7 ? 1 : 0
                f[22] = random.nextFloat() < 0.3 ? 1 : 0
                let logit = 6 * f[2] * f[15] + 2.5 * f[22] - 4 * f[14] * f[14] + 1.5 * f[9] + 1.5 * f[19] * f[21] - 2
                values += f
                values.append(random.nextFloat() < TinyNet.sigmoid(logit) ? 1 : 0)
            }
            return Trainer.Samples(values: values, rows: rows, inputWidth: 24, targetWidth: 1)
        }

        var habitNet: TinyNet?

        func habit() {
            let samples = habitSamples(rows: 20_000, seed: 41)
            let start = TinyNet(sizes: [24, 32, 16, 1], seed: 42)
            guard let first = Trainer.train(start, on: samples, loss: Trainer.binaryCrossEntropy),
                  let second = Trainer.train(start, on: samples, loss: Trainer.binaryCrossEntropy) else {
                check(false, "habit set: training returned nil")
                return
            }
            habitNet = first.net
            let rate = samples.holdout.reduce(Float(0)) { $0 + samples.values[$1 * 25 + 24] } / Float(samples.holdout.count)
            let constant = -(rate * log(rate) + (1 - rate) * log(1 - rate))
            check(first.holdoutLoss < first.initialHoldoutLoss - 0.05 && first.holdoutLoss < 0.95 * constant,
                  "habit set: holdout loss \(fmt(first.holdoutLoss, 4)) vs untrained \(fmt(first.initialHoldoutLoss, 4)), base rate \(fmt(constant, 4)) (train \(fmt(first.trainLoss, 4)), \(first.epochs) epochs)")
            check(bits(first.net.parameters) == bits(second.net.parameters) && first.holdoutLoss == second.holdoutLoss,
                  "habit set: training is deterministic for a fixed seed")
            var options = Trainer.Options()
            options.seed = 99
            let other = Trainer.train(start, on: samples, loss: Trainer.binaryCrossEntropy, options: options)
            check(other.map { $0.net.parameters != first.net.parameters } ?? false, "habit set: another shuffle seed trains another net")

            // Never regress.
            let worse = Trainer.Result(net: start, trainLoss: first.initialHoldoutLoss, holdoutLoss: first.initialHoldoutLoss,
                                       initialHoldoutLoss: first.initialHoldoutLoss, epochs: 0, holdout: first.holdout)
            check(!Trainer.shouldAdopt(worse, over: first.net, samples: samples, loss: Trainer.binaryCrossEntropy)
                  && !Trainer.isNoWorse(candidateLoss: 0.5001, currentLoss: 0.5),
                  "never regress: a worse net is rejected")
            check(Trainer.shouldAdopt(first, over: first.net, samples: samples, loss: Trainer.binaryCrossEntropy)
                  && Trainer.shouldAdopt(first, over: start, samples: samples, loss: Trainer.binaryCrossEntropy)
                  && Trainer.shouldAdopt(first, over: nil, samples: samples, loss: Trainer.binaryCrossEntropy)
                  && Trainer.isNoWorse(candidateLoss: 0.5, currentLoss: 0.5) && !Trainer.isNoWorse(candidateLoss: .nan, currentLoss: 0.5),
                  "never regress: an equal or better net (or none to compare) is accepted, a non-finite one never")

            // Timing: 8 full epochs (early stopping off).
            options = Trainer.Options()
            options.patience = .max
            let started = DispatchTime.now().uptimeNanoseconds
            let timed = Trainer.train(start, on: samples, loss: Trainer.binaryCrossEntropy, options: options)
            let seconds = Double(DispatchTime.now().uptimeNanoseconds - started) / 1e9
            note("train 20,000 rows × 24 features, 24-32-16-1, \(timed?.epochs ?? 0) epochs: \(fmt(Float(seconds * 1000), 0)) ms")
            check(timed?.epochs == 8 && seconds < 30, "training time measured (8 epochs, under 30 s)")
        }

        // MARK: Files

        func files() {
            let net = habitNet ?? TinyNet(sizes: [24, 32, 16, 1], seed: 1)
            let sizes = net.sizes
            let extras: [String: Float] = ["theta": 0.62, "holdoutTop1": 0.81]
            guard let data = try? net.encoded(schemaVersion: 1, sampleCount: 12_345, extras: extras) else {
                check(false, "encode a net")
                return
            }
            let saved = TinyNet.decode(data, schemaVersion: 1, sizes: sizes)
            check(saved.map { bits($0.net.parameters) == bits(net.parameters) && $0.sampleCount == 12_345 && $0.extras == extras } ?? false,
                  "round trip is bit-exact; sample count and extras survive (\(data.count) bytes)")
            let url = folder.appendingPathComponent("nets/a.net")
            let written = (try? net.write(to: url, schemaVersion: 1, sampleCount: 7, extras: extras)) != nil
            let loaded = TinyNet.load(contentsOf: url, schemaVersion: 1, sizes: sizes)
            check(written && loaded.map { bits($0.net.parameters) == bits(net.parameters) && $0.sampleCount == 7 } ?? false, "write and load a file")
            let netB = TinyNet(sizes: [30, 32, 16, 3], seed: 1)
            note("file sizes: Net A \(data.count) bytes, Net B \((try? netB.encoded(schemaVersion: 1, sampleCount: 0, extras: extras))?.count ?? 0) bytes (2 extras)")

            func reject(_ bytes: Data, _ name: String, schema: UInt32 = 1, sizes expected: [Int]? = nil) {
                check(TinyNet.decode(bytes, schemaVersion: schema, sizes: expected ?? sizes) == nil, "rejected: \(name)")
            }
            func patched(_ offset: Int, _ value: UInt32) -> Data {
                var copy = data
                withUnsafeBytes(of: value.littleEndian) { copy.replaceSubrange(offset..<(offset + 4), with: $0) }
                return resealed(copy)
            }
            reject(patched(0, 0x4E4E_5458), "wrong magic")
            reject(patched(4, 2), "another format version")
            reject(data, "another schema version", schema: 2)
            reject(data, "other sizes", sizes: [24, 32, 16, 2])
            reject(data, "fewer layers", sizes: [24, 32, 1])
            for length in [0, 3, 7, 40, data.count / 2, data.count - 1] { reject(data.prefix(length), "truncated to \(length) bytes") }
            reject(resealed(data.prefix(data.count - 8)), "truncated with a valid checksum")
            reject(data + Data(count: 4), "trailing bytes")
            reject(resealed(data.prefix(data.count - 4) + Data(count: 8)), "trailing bytes with a valid checksum")
            reject(patched(data.count - 8, Float.nan.bitPattern), "a NaN weight")
            reject(patched(data.count - 8, Float.infinity.bitPattern), "an infinite weight")
            var flipped = data
            flipped[data.count - 10] ^= 0x10
            reject(flipped, "a flipped bit (checksum)")
            reject(Data((0..<300).map { UInt8(truncatingIfNeeded: $0 &* 37) }), "garbage")
            check(TinyNet.load(contentsOf: folder.appendingPathComponent("missing.net"), schemaVersion: 1, sizes: sizes) == nil,
                  "rejected: a missing file")
            let big = folder.appendingPathComponent("big.net")
            try? (data + Data(count: 2 << 20)).write(to: big)
            check(TinyNet.load(contentsOf: big, schemaVersion: 1, sizes: sizes) == nil, "rejected: an oversized file")
            check((try? net.encoded(schemaVersion: 1, sampleCount: 0, extras: ["bad": .nan])) == nil,
                  "a non-finite extra is refused when writing")
        }

        func resealed(_ data: Data) -> Data {
            var body = data.prefix(data.count - 4)
            let sum = body.withUnsafeBytes { TinyNet.checksum($0) }
            withUnsafeBytes(of: sum.littleEndian) { body.append(contentsOf: $0) }
            return body
        }

        // MARK: SampleStore

        func sampleStore() {
            let url = folder.appendingPathComponent("samples/test.samples")
            func row(_ n: Int) -> [Float] { [Float(n), Float(n) + 0.5, -Float(n)] }
            func firsts(_ store: SampleStore) -> [Int] {
                let all = store.readAll()
                return (0..<all.rows).map { Int(all.values[$0 * 3]) }
            }
            var store = SampleStore(url: url, width: 3, capacity: 5)
            check(store.count == 0 && store.totalAppended == 0 && store.readAll().rows == 0, "store: new store is empty")
            for n in 1...3 { store.append(row(n)) }
            let all = store.readAll()
            check(all.rows == 3 && all.values == row(1) + row(2) + row(3) && store.totalAppended == 3, "store: rows read back oldest first")
            check(store.append(rows: row(4) + row(5) + row(6) + row(7)) == 4 && store.count == 5 && firsts(store) == [3, 4, 5, 6, 7],
                  "store: wraps at capacity, oldest overwritten")
            check(store.readAll(limit: 3).values == row(5) + row(6) + row(7), "recent replay rows across the ring boundary")
            store = SampleStore(url: url, width: 3, capacity: 5)
            check(firsts(store) == [3, 4, 5, 6, 7] && store.totalAppended == 7, "store: reopened, rows and totalAppended kept")
            check(!store.append([1, .nan, 3]) && !store.append([1, 2]) && store.append(rows: row(8) + [.infinity, 0, 0] + row(9)) == 2
                  && firsts(store) == [5, 6, 7, 8, 9] && store.totalAppended == 9,
                  "store: non-finite and wrong-width rows rejected")

            // Torn last record (its data never fully landed, the header did).
            let path = url.path
            let recordBytes = 4 * 3 + 4
            let lastSlot = (9 - 1) % 5
            if let handle = FileHandle(forUpdatingAtPath: path) {
                try? handle.seek(toOffset: UInt64(SampleStore.headerBytes + lastSlot * recordBytes + 6))
                handle.write(Data([0xFF, 0xFF, 0xFF]))
                try? handle.close()
            }
            store = SampleStore(url: url, width: 3, capacity: 5)
            check(firsts(store) == [5, 6, 7, 8], "store: torn tail record ignored, the rest kept")

            // File cut in the middle of a record.
            let cutURL = folder.appendingPathComponent("samples/cut.samples")
            var cut = SampleStore(url: cutURL, width: 3, capacity: 10)
            cut.append(rows: row(1) + row(2) + row(3))
            truncate(cutURL.path, off_t(SampleStore.headerBytes + 2 * recordBytes + recordBytes / 2))
            cut = SampleStore(url: cutURL, width: 3, capacity: 10)
            let cutBefore = firsts(cut)
            cut.append(row(4))
            check(cutBefore == [1, 2] && firsts(cut) == [1, 2, 4], "store: a half-written tail is ignored, appends go on")

            // A file of another width / capacity, or garbage: replaced by an empty one.
            let wide = SampleStore(url: url, width: 4, capacity: 5)
            check(wide.count == 0 && wide.readAll().rows == 0 && wide.append([1, 2, 3, 4]) && wide.count == 1, "store: wrong width replaced by an empty file")
            check(SampleStore(url: url, width: 4, capacity: 6).count == 0, "store: wrong capacity replaced by an empty file")
            let junkURL = folder.appendingPathComponent("samples/junk.samples")
            try? Data((0..<500).map { UInt8(truncatingIfNeeded: $0 &* 91) }).write(to: junkURL)
            let junk = SampleStore(url: junkURL, width: 3, capacity: 5)
            check(junk.count == 0 && junk.append(row(1)) && firsts(junk) == [1], "store: garbage file replaced by an empty one")

            junk.append(row(2))
            junk.removeAll()
            check(junk.count == 0 && junk.totalAppended == 0 && junk.readAll().rows == 0, "store: removeAll empties it")
            junk.append(row(3))
            try? FileManager.default.removeItem(at: junkURL)
            check(junk.append(row(4)) && firsts(junk) == [4] && junk.totalAppended == 1, "store: a deleted file starts again empty")

            // Timing: single appends and a full Net B ring.
            let timingStore = SampleStore(url: folder.appendingPathComponent("samples/timing.samples"), width: 32, capacity: 24_000)
            let sample = [Float](repeating: 0.25, count: 32)
            var started = DispatchTime.now().uptimeNanoseconds
            for _ in 0..<1_000 { timingStore.append(sample) }
            let appendMicros = Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000 / 1_000
            timingStore.append(rows: [Float](repeating: 0.5, count: 32 * 24_000))
            started = DispatchTime.now().uptimeNanoseconds
            let full = timingStore.readAll()
            let readMillis = Double(DispatchTime.now().uptimeNanoseconds - started) / 1e6
            note("store: append \(fmt(Float(appendMicros), 1)) µs per row; readAll of 24,000 × 32: \(fmt(Float(readMillis), 1)) ms")
            check(full.rows == 24_000 && full.values.count == 24_000 * 32, "store: a full Net B ring (24,000 × 32) reads back")
        }

        // MARK: Inference timing

        func inferenceTiming() {
            for sizes in [[24, 32, 16, 1], [30, 32, 16, 3]] {
                let net = TinyNet(sizes: sizes, seed: 9)
                let ws = TinyNet.Workspace(for: net)
                for i in 0..<sizes[0] { ws.input[i] = Float(i) / Float(sizes[0]) }
                let iterations = 200_000
                var sink: Float = 0
                let started = DispatchTime.now().uptimeNanoseconds
                for i in 0..<iterations {
                    ws.input[0] = Float(i & 7) * 0.1
                    net.predict(ws)
                    sink += ws.output[0]
                }
                let ns = Double(DispatchTime.now().uptimeNanoseconds - started) / Double(iterations)
                note("inference \(sizes.map(String.init).joined(separator: "-")): \(fmt(Float(ns), 0)) ns (hot path)")
                check(sink.isFinite && ns < 50_000, "inference time measured for \(sizes.map(String.init).joined(separator: "-"))")
            }
        }

        // MARK: Helpers

        func bits(_ values: [Float]) -> [UInt32] { values.map(\.bitPattern) }

        func gaussian(_ random: inout TinyNet.Random) -> Float {
            let u = max(random.nextFloat(), 1e-7), v = random.nextFloat()
            return (-2 * log(u)).squareRoot() * cos(2 * .pi * v)
        }

        func fmt(_ value: Float, _ digits: Int) -> String { String(format: "%.\(digits)f", Double(value)) }
    }
}
#endif
