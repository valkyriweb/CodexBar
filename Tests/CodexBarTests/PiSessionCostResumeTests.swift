import Foundation
import Testing
@testable import CodexBarCore

/// Parsed bytes are kept across scans: growth resumes from `parsedBytes`, and only a changed
/// identity, a shrink or an explicit reparse trigger reads a file again from the start.
///
/// Tests prove a scan read only the new tail by rewriting an already-parsed record in place
/// at the same length. A resumed scan cannot see that rewrite; a full parse would count it.
@Suite(.serialized)
struct PiSessionCostResumeTests {
    @Test
    func `growth during a delta parse stores the parsed prefix and resumes from it`() throws {
        let env = try CostUsageTestEnvironment()
        defer { env.cleanup() }
        let day = try env.makeLocalNoon(year: 2026, month: 4, day: 8)
        let options = try self.options(env)
        let file = try env.writePiSessionFile(
            relativePath: "growing.jsonl",
            contents: env.jsonl([self.row(env, day, input: 11, output: 5)]))
        let first = try self.scan(day, now: day, options: options)
        #expect(first.isComplete)
        #expect(first.report.summary?.totalTokens == 16)

        try self.append(env.jsonl([self.row(env, day, input: 22, output: 10)]), to: file)
        let sizeBeforeRace = try self.fileSize(file)
        let lateRow = try env.jsonl([self.row(env, day, input: 333)])
        let probe = PiParseProbe { parse in
            if parse == 1 { try self.append(lateRow, to: file) }
        }
        let raced = try self.scan(day, now: day.addingTimeInterval(1), options: options, probe: probe)
        #expect(probe.failure == nil)
        #expect(probe.parses == 1)
        #expect(raced.isComplete)
        #expect(raced.lastScanAt == day.addingTimeInterval(1))
        #expect(raced.report.summary?.totalTokens == 48)
        let stored = try self.storedUsage(env)
        #expect(stored.parsedBytes == sizeBeforeRace)
        #expect(stored.size == sizeBeforeRace)
        #expect(try self.fileSize(file) > sizeBeforeRace)

        let finalContents = try Data(contentsOf: file)
        try self.rewriteInPlace(file, replacing: "\"input\":11", with: "\"input\":77")
        let resumeProbe = PiParseProbe()
        let resumed = try self.scan(day, now: day.addingTimeInterval(2), options: options, probe: resumeProbe)
        #expect(resumeProbe.parses == 1)
        #expect(resumed.isComplete)
        #expect(resumed.report.summary?.totalTokens == 381)
        try self.expectSameTotals(resumed, self.cleanScan(day, files: ["growing.jsonl": finalContents]))
    }

    @Test
    func `growth during a first full parse stores the parsed prefix and resumes from it`() throws {
        let env = try CostUsageTestEnvironment()
        defer { env.cleanup() }
        let day = try env.makeLocalNoon(year: 2026, month: 4, day: 8)
        let options = try self.options(env)
        let file = try env.writePiSessionFile(
            relativePath: "growing.jsonl",
            contents: env.jsonl([
                self.row(env, day, input: 11, output: 5),
                self.row(env, day, input: 22, output: 10),
            ]))
        let sizeBeforeRace = try self.fileSize(file)
        let lateRow = try env.jsonl([self.row(env, day, input: 333)])
        let probe = PiParseProbe { parse in
            if parse == 1 { try self.append(lateRow, to: file) }
        }
        let raced = try self.scan(day, now: day, options: options, probe: probe)
        #expect(probe.failure == nil)
        #expect(raced.isComplete)
        #expect(raced.lastScanAt == day)
        #expect(raced.report.summary?.totalTokens == 48)
        let stored = try self.storedUsage(env)
        #expect(stored.parsedBytes == sizeBeforeRace)
        #expect(stored.size == sizeBeforeRace)

        let finalContents = try Data(contentsOf: file)
        try self.rewriteInPlace(file, replacing: "\"input\":11", with: "\"input\":77")
        let resumed = try self.scan(day, now: day.addingTimeInterval(1), options: options)
        #expect(resumed.isComplete)
        #expect(resumed.report.summary?.totalTokens == 381)
        try self.expectSameTotals(resumed, self.cleanScan(day, files: ["growing.jsonl": finalContents]))
    }

    @Test(arguments: [false, true])
    func `a replaced or truncated file is reparsed from the start`(truncateInPlace: Bool) throws {
        let env = try CostUsageTestEnvironment()
        defer { env.cleanup() }
        let day = try env.makeLocalNoon(year: 2026, month: 4, day: 8)
        let options = try self.options(env)
        let file = try env.writePiSessionFile(
            relativePath: "replaced.jsonl",
            contents: env.jsonl([
                self.row(env, day, input: 11, output: 5),
                self.row(env, day, input: 22, output: 10),
            ]))
        let original = try self.scan(day, now: day, options: options)
        #expect(original.report.summary?.totalTokens == 48)
        let originalIdentity = try self.storedUsage(env).fileIdentity

        let replacement: String
        if truncateInPlace {
            // Same identity, but shorter than the parsed prefix: resuming would skip the new bytes.
            replacement = try env.jsonl([self.row(env, day, input: 77, output: 5)])
            let handle = try FileHandle(forUpdating: file)
            try handle.truncate(atOffset: 0)
            try handle.write(contentsOf: Data(replacement.utf8))
            try handle.close()
        } else {
            // Larger than before, so only the identity change rules out resuming.
            replacement = try env.jsonl([
                self.row(env, day, input: 77, output: 5),
                self.row(env, day, input: 22, output: 10),
                self.row(env, day, input: 333),
            ])
            try replacement.write(to: file, atomically: true, encoding: .utf8)
        }
        let currentIdentity = try self.fileIdentity(file)
        #expect((currentIdentity == originalIdentity) == truncateInPlace)

        let reparsed = try self.scan(day, now: day.addingTimeInterval(1), options: options)
        #expect(reparsed.isComplete)
        #expect(reparsed.report.summary?.totalTokens == (truncateInPlace ? 82 : 447))
        let stored = try self.storedUsage(env)
        #expect(stored.fileIdentity == currentIdentity)
        #expect(stored.parsedBytes == Int64(replacement.utf8.count))
        try self.expectSameTotals(reparsed, self.cleanScan(day, files: ["replaced.jsonl": Data(replacement.utf8)]))
    }

    @Test
    func `a partial trailing line is neither counted nor skipped`() throws {
        let env = try CostUsageTestEnvironment()
        defer { env.cleanup() }
        let day = try env.makeLocalNoon(year: 2026, month: 4, day: 8)
        let options = try self.options(env)
        let firstLine = try env.jsonl([self.row(env, day, input: 11, output: 5)])
        let secondLine = try env.jsonl([self.row(env, day, input: 22, output: 10)])
        let split = secondLine.index(secondLine.startIndex, offsetBy: secondLine.count / 2)
        let file = try env.writePiSessionFile(
            relativePath: "partial.jsonl",
            contents: firstLine + secondLine[..<split])

        let partial = try self.scan(day, now: day, options: options)
        #expect(partial.isComplete)
        #expect(partial.report.summary?.totalTokens == 16)
        let stored = try self.storedUsage(env)
        #expect(stored.parsedBytes == Int64(firstLine.utf8.count))
        #expect(try stored.size == self.fileSize(file))

        let idleProbe = PiParseProbe()
        let idle = try self.scan(day, now: day.addingTimeInterval(1), options: options, probe: idleProbe)
        #expect(idleProbe.parses == 0)
        #expect(idle.isComplete)
        #expect(idle.lastScanAt == day.addingTimeInterval(1))
        #expect(idle.report.summary?.totalTokens == 16)

        try self.append(String(secondLine[split...]), to: file)
        let finishedProbe = PiParseProbe()
        let finished = try self.scan(day, now: day.addingTimeInterval(2), options: options, probe: finishedProbe)
        #expect(finishedProbe.parses == 1)
        #expect(finished.isComplete)
        #expect(finished.report.summary?.totalTokens == 48)
        #expect(try self.storedUsage(env).parsedBytes == self.fileSize(file))
        try self.expectSameTotals(
            finished,
            self.cleanScan(day, files: ["partial.jsonl": Data((firstLine + secondLine).utf8)]))
    }

    @Test
    func `files that require a full reparse on change are not resumed`() throws {
        let env = try CostUsageTestEnvironment()
        defer { env.cleanup() }
        let day = try env.makeLocalNoon(year: 2026, month: 4, day: 8)
        let options = try self.options(env)
        let file = try env.writePiSessionFile(
            relativePath: "mixed.jsonl",
            contents: env.jsonl([
                self.row(env, day, input: 99, output: 1, provider: "openrouter"),
                self.row(env, day, input: 11, output: 5),
            ]))
        let original = try self.scan(day, now: day, options: options, provider: .codex)
        #expect(original.isComplete)
        #expect(original.report.summary?.totalTokens == 16)
        #expect(try self.storedUsage(env).requiresFullReparseOnChange)

        try self.rewriteInPlace(file, replacing: "\"input\":11", with: "\"input\":77")
        try self.append(env.jsonl([self.row(env, day, input: 22, output: 10)]), to: file)
        let reparsed = try self.scan(day, now: day.addingTimeInterval(1), options: options, provider: .codex)
        #expect(reparsed.isComplete)
        #expect(reparsed.report.summary?.totalTokens == 114)
    }

    enum ReparseTrigger: CaseIterable {
        case forceRescan
        case windowExpansion
        case pricingChange
    }

    @Test(arguments: ReparseTrigger.allCases)
    func `explicit reparse triggers read unchanged files from the start`(trigger: ReparseTrigger) throws {
        let env = try CostUsageTestEnvironment()
        defer { env.cleanup() }
        // After the 2026-08-21 Sol repricing, so catalog rates apply instead of historical bundled rates.
        let day = try env.makeLocalNoon(year: 2026, month: 9, day: 10)
        let options = try self.options(env)
        #expect(try ModelsDevCache.save(
            catalog: Self.catalog(inputCostPerMillion: 4), fetchedAt: day, cacheRoot: env.cacheRoot))
        let file = try env.writePiSessionFile(
            relativePath: "steady.jsonl",
            contents: env.jsonl([self.row(env, day, input: 11, output: 5, model: "gpt-5.6-sol")]))
        let original = try self.scan(day, now: day, options: options)
        #expect(original.report.summary?.totalTokens == 16)

        // Same identity, size and mtime: only an explicit trigger can notice this rewrite.
        let modifiedAt = try #require(
            FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date)
        try self.rewriteInPlace(file, replacing: "\"input\":11", with: "\"input\":77")
        try FileManager.default.setAttributes([.modificationDate: modifiedAt], ofItemAtPath: file.path)
        let unchanged = try self.scan(day, now: day.addingTimeInterval(1), options: options)
        #expect(unchanged.report.summary?.totalTokens == 16)

        var since = day
        var triggerOptions = options
        switch trigger {
        case .forceRescan:
            triggerOptions.forceRescan = true
        case .windowExpansion:
            since = day.addingTimeInterval(-10 * 86400)
        case .pricingChange:
            #expect(try ModelsDevCache.save(
                catalog: Self.catalog(inputCostPerMillion: 8),
                fetchedAt: day.addingTimeInterval(2),
                cacheRoot: env.cacheRoot))
        }
        let probe = PiParseProbe()
        let reparsed = try self.scan(
            since: since, until: day, now: day.addingTimeInterval(3), options: triggerOptions, probe: probe)
        #expect(probe.parses == 1)
        #expect(reparsed.isComplete)
        #expect(reparsed.report.summary?.totalTokens == 82)
    }

    @Test
    func `appends to many files during a scan still complete it`() throws {
        let env = try CostUsageTestEnvironment()
        defer { env.cleanup() }
        let day = try env.makeLocalNoon(year: 2026, month: 4, day: 8)
        let options = try self.options(env)
        let fileCount = 12
        let seed = try env.jsonl([self.row(env, day, input: 11, output: 5)])
        let files = try (0..<fileCount).map { index in
            try env.writePiSessionFile(relativePath: "burst-\(index).jsonl", contents: seed)
        }
        let appended = try env.jsonl([self.row(env, day, input: 1)])
        // Every parse appends to every file, including files whose metadata is already snapshotted.
        let probe = PiParseProbe { _ in
            for file in files {
                try self.append(appended, to: file)
            }
        }
        let burst = try self.scan(day, now: day, options: options, probe: probe)
        #expect(probe.failure == nil)
        #expect(probe.parses == fileCount)
        #expect(burst.isComplete)
        #expect(burst.lastScanAt == day)

        let settledProbe = PiParseProbe()
        let settled = try self.scan(day, now: day.addingTimeInterval(1), options: options, probe: settledProbe)
        #expect(settledProbe.parses == fileCount)
        #expect(settled.isComplete)
        #expect(settled.report.summary?.totalTokens == fileCount * 16 + fileCount * fileCount)

        let idleProbe = PiParseProbe()
        let idle = try self.scan(day, now: day.addingTimeInterval(2), options: options, probe: idleProbe)
        #expect(idleProbe.parses == 0)
        #expect(idle.isComplete)
        #expect(idle.report.summary == settled.report.summary)
    }

    @Test(arguments: [false, true])
    func `an incomplete scan keeps the progress of the files it finished`(afterCompleteScan: Bool) throws {
        let env = try CostUsageTestEnvironment()
        defer { env.cleanup() }
        let day = try env.makeLocalNoon(year: 2026, month: 4, day: 8)
        let options = try self.options(env)
        let good = try env.writePiSessionFile(
            relativePath: "a-good.jsonl",
            contents: env.jsonl([self.row(env, day, input: 11, output: 5)]))
        let badContents = try env.jsonl([self.row(env, day, input: 22, output: 10)])
        let bad = try env.writePiSessionFile(relativePath: "b-bad.jsonl", contents: badContents)
        var completedAt: Date?
        if afterCompleteScan {
            let original = try self.scan(day, now: day, options: options)
            #expect(original.isComplete)
            #expect(original.report.summary?.totalTokens == 48)
            completedAt = original.lastScanAt
        }

        try self.append(env.jsonl([self.row(env, day, input: 333)]), to: good)
        try self.append("{broken}\n", to: bad)
        let failedProbe = PiParseProbe()
        let failed = try self.scan(day, now: day.addingTimeInterval(1), options: options, probe: failedProbe)
        #expect(failedProbe.parses == 2)
        #expect(!failed.isComplete)
        #expect(failed.lastScanAt == completedAt)

        let retryProbe = PiParseProbe()
        let retried = try self.scan(day, now: day.addingTimeInterval(2), options: options, probe: retryProbe)
        #expect(retryProbe.parses == 1)
        #expect(!retried.isComplete)
        #expect(retried.lastScanAt == completedAt)

        // Within the refresh interval the stored report is served without parsing; it must stay incomplete.
        var cachedOptions = options
        cachedOptions.refreshMinIntervalSeconds = 3600
        let cachedProbe = PiParseProbe()
        let cached = try self.scan(day, now: day.addingTimeInterval(3), options: cachedOptions, probe: cachedProbe)
        #expect(cachedProbe.parses == (afterCompleteScan ? 0 : 1))
        #expect(!cached.isComplete)

        try badContents.write(to: bad, atomically: true, encoding: .utf8)
        let recoveredProbe = PiParseProbe()
        let recovered = try self.scan(day, now: day.addingTimeInterval(4), options: options, probe: recoveredProbe)
        #expect(recoveredProbe.parses == 1)
        #expect(recovered.isComplete)
        #expect(recovered.lastScanAt == day.addingTimeInterval(4))
        #expect(recovered.report.summary?.totalTokens == 381)
    }

    // MARK: - Helpers

    private func options(_ env: CostUsageTestEnvironment) throws -> PiSessionCostScanner.Options {
        let omp = env.root.appendingPathComponent("empty-omp", isDirectory: true)
        try FileManager.default.createDirectory(at: omp, withIntermediateDirectories: true)
        return .init(
            piSessionsRoot: env.piSessionsRoot,
            ompSessionsRoot: omp,
            cacheRoot: env.cacheRoot,
            refreshMinIntervalSeconds: 0,
            environment: ["HOME": env.root.path])
    }

    private func scan(
        _ day: Date,
        now: Date,
        options: PiSessionCostScanner.Options,
        provider: UsageProvider = .pi,
        probe: PiParseProbe? = nil) throws -> PiSessionCostScanner.DailyReportResult
    {
        try self.scan(since: day, until: day, now: now, options: options, provider: provider, probe: probe)
    }

    private func scan(
        since: Date,
        until: Date,
        now: Date,
        options: PiSessionCostScanner.Options,
        provider: UsageProvider = .pi,
        probe: PiParseProbe? = nil) throws -> PiSessionCostScanner.DailyReportResult
    {
        let observer: (@Sendable () -> Void)? = probe.map { probe in { probe.observe() } }
        return try PiSessionCostScanner.$sessionParseObserverForTesting.withValue(observer) {
            try PiSessionCostScanner.loadDailyReportResultCancellable(
                provider: provider, since: since, until: until, now: now, options: options, checkCancellation: nil)
        }
    }

    /// Parses the given contents with an empty cache, as the reference for resumed totals.
    private func cleanScan(_ day: Date, files: [String: Data]) throws -> PiSessionCostScanner.DailyReportResult {
        let env = try CostUsageTestEnvironment()
        defer { env.cleanup() }
        for (path, contents) in files {
            try contents.write(to: env.piSessionsRoot.appendingPathComponent(path, isDirectory: false))
        }
        let clean = try self.scan(day, now: day, options: self.options(env))
        #expect(clean.isComplete)
        return clean
    }

    private func expectSameTotals(
        _ actual: PiSessionCostScanner.DailyReportResult,
        _ expected: PiSessionCostScanner.DailyReportResult) throws
    {
        #expect(actual.report.data.map(\.date) == expected.report.data.map(\.date))
        #expect(actual.report.data.map(\.totalTokens) == expected.report.data.map(\.totalTokens))
        let actualSummary = try #require(actual.report.summary)
        let expectedSummary = try #require(expected.report.summary)
        #expect(actualSummary.totalTokens == expectedSummary.totalTokens)
        #expect(abs((actualSummary.totalCostUSD ?? 0) - (expectedSummary.totalCostUSD ?? 0)) < 0.000001)
    }

    private func storedUsage(_ env: CostUsageTestEnvironment) throws -> PiSessionFileUsage {
        let files = PiSessionCostCacheIO.load(cacheRoot: env.cacheRoot).files
        #expect(files.count == 1)
        return try #require(files.values.first)
    }

    private func row(
        _ env: CostUsageTestEnvironment,
        _ day: Date,
        input: Int,
        output: Int = 0,
        model: String = "gpt-5.4",
        provider: String = "openai-codex") -> [String: Any]
    {
        [
            "type": "message",
            "timestamp": env.isoString(for: day),
            "message": [
                "role": "assistant", "provider": provider, "model": model,
                "usage": ["input": input, "output": output, "totalTokens": input + output],
            ],
        ]
    }

    private func append(_ contents: String, to url: URL) throws {
        let writer = try FileHandle(forWritingTo: url)
        defer { try? writer.close() }
        try writer.seekToEnd()
        try writer.write(contentsOf: Data(contents.utf8))
    }

    /// Overwrites one unique, same-length span without replacing the file, so identity and size are kept.
    private func rewriteInPlace(_ url: URL, replacing original: String, with replacement: String) throws {
        let needle = Data(original.utf8)
        let contents = try Data(contentsOf: url)
        #expect(needle.count == replacement.utf8.count)
        let match = try #require(contents.range(of: needle))
        #expect(contents.range(of: needle, in: match.upperBound..<contents.endIndex) == nil)
        let handle = try FileHandle(forUpdating: url)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(match.lowerBound))
        try handle.write(contentsOf: Data(replacement.utf8))
    }

    private func fileSize(_ url: URL) throws -> Int64 {
        try #require(FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber).int64Value
    }

    private func fileIdentity(_ url: URL) throws -> String {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        let device = try #require(attributes[.systemNumber] as? NSNumber).uint64Value
        let inode = try #require(attributes[.systemFileNumber] as? NSNumber).uint64Value
        return "\(device):\(inode)"
    }

    private static func catalog(inputCostPerMillion: Double) throws -> ModelsDevCatalog {
        let json = """
        {"openai":{"id":"openai","models":{"gpt-5.6-sol":{
          "id":"gpt-5.6-sol",
          "cost":{"input":\(inputCostPerMillion),"output":30,"cache_read":0.5,"cache_write":6.25}
        }}}}
        """
        return try JSONDecoder().decode(ModelsDevCatalog.self, from: Data(json.utf8))
    }
}

private final class PiParseProbe: @unchecked Sendable {
    private let lock = NSLock()
    private let onParse: (Int) throws -> Void
    private var count = 0
    private var firstFailure: Error?

    init(onParse: @escaping (Int) throws -> Void = { _ in }) {
        self.onParse = onParse
    }

    var parses: Int {
        self.lock.withLock { self.count }
    }

    var failure: Error? {
        self.lock.withLock { self.firstFailure }
    }

    func observe() {
        let parse = self.lock.withLock {
            self.count += 1
            return self.count
        }
        do {
            try self.onParse(parse)
        } catch {
            self.lock.withLock { self.firstFailure = self.firstFailure ?? error }
        }
    }
}
