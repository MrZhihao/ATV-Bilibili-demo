//
//  CDNDiagnostics.swift
//  BilibiliLive
//

import Alamofire
import Foundation

enum CDNDiagnostics {
    struct ProbeResult {
        let url: String
        let bytes: Int
        let transferTime: TimeInterval
        let setupTime: TimeInterval
        let totalBytes: Int64?
        let error: String?

        var host: String { URLComponents(string: url)?.host ?? "unknown" }
        var isPCDN: Bool { BVideoUrlUtils.isPCDN(url) }

        var mbps: Double? {
            guard error == nil, transferTime > 0, bytes > 0 else { return nil }
            return Double(bytes) * 8 / transferTime / 1_000_000
        }

        var deliveryMbps: Double? {
            guard error == nil, transferTime + setupTime > 0, bytes > 0 else { return nil }
            return Double(bytes) * 8 / (transferTime + setupTime) / 1_000_000
        }
    }

    struct RankedHost: Sendable {
        let host: String
        let deliveryMbps: Double
        let headSetup: TimeInterval
        let isPCDN: Bool
    }

    private actor Rankings {
        private struct Entry {
            let hosts: [RankedHost]
            let expires: TimeInterval
        }

        private var entries: [String: Entry] = [:]
        private var inFlight: (key: String, task: Task<[RankedHost], Never>)?
        private var lastAttempt: TimeInterval?
        private let ttl: TimeInterval = 120

        func get(urls: [String], recovery: Bool) async -> [RankedHost] {
            let key = urls.compactMap(URLComponents.init(string:)).map {
                "\($0.scheme ?? "")://\($0.host ?? ""):\($0.port.map(String.init) ?? "")\($0.percentEncodedPath)"
            }.sorted().joined(separator: "\n")
            let now = ProcessInfo.processInfo.systemUptime
            entries = entries.filter { $0.value.expires > now }
            if let cached = entries[key] { return cached.hosts }
            if let inFlight {
                guard inFlight.key == key else { return [] }
                return await inFlight.task.value
            }
            // One active sweep for the app. Avoid spending bandwidth on
            // multiple background preloads or repeated failed sweeps.
            if let lastAttempt, now - lastAttempt < 8 { return [] }
            lastAttempt = now
            let task = Task { await CDNDiagnostics.measure(urls: urls, recovery: recovery) }
            inFlight = (key, task)
            let hosts = await task.value
            if hosts.count >= 2 {
                if entries.count >= 16, let earliest = entries.min(by: { $0.value.expires < $1.value.expires }) {
                    entries.removeValue(forKey: earliest.key)
                }
                entries[key] = Entry(hosts: hosts, expires: ProcessInfo.processInfo.systemUptime + ttl)
            }
            inFlight = nil
            return hosts
        }
    }

    private static let cache = Rankings()
    private static let headBytes = 256 * 1024
    private static let bodyBytes = 1024 * 1024

    private static let session: Session = makeSession(timeout: 5)
    private static let quickSession: Session = makeSession(timeout: 1.4)

    private static func makeSession(timeout: TimeInterval) -> Session {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout
        config.headers = HTTPHeaders(["User-Agent": Keys.userAgent])
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return Session(configuration: config, redirectHandler: Redirector(behavior: .doNotFollow))
    }

    private static func uniqueHTTPSURLs(_ urls: [String]) -> [String] {
        var seen = Set<String>()
        return urls.filter {
            guard let parts = URLComponents(string: $0), parts.scheme == "https", let host = parts.host,
                  parts.user == nil, parts.password == nil else { return false }
            return seen.insert(host).inserted
        }
    }

    static func rankedHosts(urls: [String], recovery: Bool = false) async -> [RankedHost] {
        let candidates = Array(uniqueHTTPSURLs(urls).prefix(3))
        guard candidates.count > 1, !Task.isCancelled else { return [] }
        return await cache.get(urls: candidates, recovery: recovery)
    }

    static func run(urls: [String], currentHost: String?) async -> String {
        let results = await rankedHosts(urls: urls, recovery: true)
        guard !results.isEmpty else { return "暂无通过双区间实测的 CDN 候选" }
        var lines = ["CDN 实测（两个非零区间，按较慢一段排序）"]
        for (index, result) in results.enumerated() {
            let mbps = String(format: "%.1f Mbps", result.deliveryMbps)
            let setup = String(format: "%.0fms", result.headSetup * 1000)
            let suffix = result.host == currentHost ? " <- 正在使用" : ""
            lines.append("\(index + 1). \(mbps)  setup \(setup)  \(result.host)\(suffix)")
        }
        let summary = lines.joined(separator: "\n")
        Logger.info("\(summary)")
        return summary
    }

    private static func measure(urls: [String], recovery: Bool) async -> [RankedHost] {
        let deadline = ProcessInfo.processInfo.systemUptime + (recovery ? 10 : 2.8)
        let session = recovery ? Self.session : quickSession
        var hosts: [RankedHost] = []
        for url in urls {
            guard !Task.isCancelled, ProcessInfo.processInfo.systemUptime < deadline else { break }
            let head = await probe(url: url, start: 0, length: headBytes, session: session)
            guard let length = head.totalBytes, head.mbps != nil, length >= Int64(headBytes * 2),
                  !Task.isCancelled, ProcessInfo.processInfo.systemUptime < deadline else { continue }
            // Small file headers may be cached even when later ranges
            // are slow. Rank by the lower of two distinct body samples.
            let firstStart = min(Int64(4 * 1024 * 1024), max(Int64(headBytes), length / 5))
            let secondStart = min(Int64(16 * 1024 * 1024), length / 2 + length / 20)
            guard secondStart > firstStart else { continue }
            let first = await probe(url: url, start: firstStart, length: min(bodyBytes, Int(secondStart - firstStart)), session: session)
            guard let firstSpeed = first.deliveryMbps, first.totalBytes == length,
                  !Task.isCancelled, ProcessInfo.processInfo.systemUptime < deadline else { continue }
            let second = await probe(url: url, start: secondStart, length: bodyBytes, session: session)
            guard let secondSpeed = second.deliveryMbps, second.totalBytes == length else { continue }
            hosts.append(RankedHost(
                host: head.host, deliveryMbps: min(firstSpeed, secondSpeed), headSetup: head.setupTime, isPCDN: head.isPCDN
            ))
        }
        let ranked = hosts.sorted { lhs, rhs in
            if lhs.isPCDN != rhs.isPCDN { return !lhs.isPCDN }
            if lhs.deliveryMbps != rhs.deliveryMbps { return lhs.deliveryMbps > rhs.deliveryMbps }
            if lhs.headSetup != rhs.headSetup { return lhs.headSetup < rhs.headSetup }
            return lhs.host < rhs.host
        }
        let summary = ranked.map { "\($0.host)=\(String(format: "%.1f", $0.deliveryMbps))Mbps" }.joined(separator: ", ")
        Logger.info("[cdn] Range 双区间测速 (\(ranked.count)/\(urls.count)): \(summary)")
        return ranked
    }

    private static func probe(url: String, start: Int64, length: Int, session: Session) async -> ProbeResult {
        let end = start + Int64(length) - 1
        let headers: HTTPHeaders = ["Range": "bytes=\(start)-\(end)", "Referer": Keys.referer, "Accept-Encoding": "identity"]
        let request = session.request(url, headers: headers).onHTTPResponse(on: .global(qos: .utility)) { response, completion in
            // Reject a CDN ignoring Range before reading the entire object.
            completion(validRange(response, start: start, end: end) == nil ? .cancel : .allow)
        }
        let response = await request.serializingData(automaticallyCancelling: true).response
        let metrics = response.metrics?.transactionMetrics.last
        let setup: TimeInterval
        if let fetchStart = metrics?.fetchStartDate, let arrival = metrics?.responseStartDate {
            setup = max(0, arrival.timeIntervalSince(fetchStart))
        } else {
            setup = 0
        }
        let transfer: TimeInterval
        if let arrival = metrics?.responseStartDate, let finish = metrics?.responseEndDate {
            transfer = finish.timeIntervalSince(arrival)
        } else {
            transfer = response.metrics?.taskInterval.duration ?? 0
        }
        guard let reply = response.response, let range = validRange(reply, start: start, end: end),
              let data = try? response.result.get(), Int64(data.count) == range.range.length,
              transfer > 0 else {
            return ProbeResult(url: url, bytes: 0, transferTime: transfer, setupTime: setup,
                               totalBytes: nil, error: "Range 请求失败 (HTTP \(response.response?.statusCode ?? 0))")
        }
        return ProbeResult(url: url, bytes: data.count, transferTime: transfer, setupTime: setup,
                           totalBytes: range.total, error: nil)
    }

    private static func validRange(_ response: HTTPURLResponse, start: Int64, end: Int64) -> (range: MediaByteRange, total: Int64)? {
        guard response.statusCode == 206,
              let header = response.value(forHTTPHeaderField: "Content-Range"),
              let parsed = MediaRangeParsing.parseContentRange(header),
              let total = parsed.total, total > start,
              parsed.range.start == start, parsed.range.end == min(end, total - 1) else { return nil }
        return (parsed.range, total)
    }
}
