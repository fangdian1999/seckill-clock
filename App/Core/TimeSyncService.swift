import Foundation

struct TimeSyncResult {
    let offset: TimeInterval      // 标准时间 - 设备本地时间
    let rtt: TimeInterval         // 选中样本的往返耗时
    let source: String            // 命中哪个时间源
    let sampleCount: Int          // 有效样本数
    let rejectedCount: Int        // 被判为离群而丢弃的样本数
}

enum TimeSyncError: LocalizedError {
    case allSourcesFailed
    var errorDescription: String? { "所有时间源均不可用，请检查网络后重试" }
}

/// 打开 App 时做一次网络对时。
///
/// 时间源经过 2026-11-06 实测（见 tools/check_time_sources.py）：
///   - 淘宝 acs.m.taobao.com mtop.common.getTimestamp：可用，毫秒精度，主源
///   - 腾讯 / 百度 HTTPS 响应的 Date 头：可用，秒精度，兜底
///   - timeapi.io：可用但 RTT 高，兜底
///   - 苏宁 getSysTime：已 403 废弃；worldtimeapi：国内握手失败；淘宝 api3：代理 502
///
/// 关键：CDN 可能返回被缓存的旧 Date 头（实测苹果官网慢了 10 分钟），
/// 因此不能只取最小 RTT 样本，必须先做中位数共识、剔除离群值。
final class TimeSyncService: @unchecked Sendable {
    static let shared = TimeSyncService()

    private enum Parser: Sendable {
        case taobaoJSON       // {"data":{"t":"<毫秒时间戳>"}}
        case httpDateHeader   // HTTP Date 响应头，RFC1123 GMT
        case timeAPIIO        // {"dateTime":"<北京时间，无时区>"}
        case worldTimeAPI     // {"unixtime": <秒>}
    }

    private struct Endpoint: Sendable {
        let name: String
        let url: URL
        let parser: Parser
    }

    private struct Sample: Sendable {
        let offset: TimeInterval
        let rtt: TimeInterval
        let source: String
    }

    private let endpoints: [Endpoint] = [
        Endpoint(name: "淘宝",
                 url: URL(string: "https://acs.m.taobao.com/gw/mtop.common.getTimestamp/")!,
                 parser: .taobaoJSON),
        Endpoint(name: "腾讯 Date 头",
                 url: URL(string: "https://www.qq.com")!,
                 parser: .httpDateHeader),
        Endpoint(name: "百度 Date 头",
                 url: URL(string: "https://www.baidu.com")!,
                 parser: .httpDateHeader),
        Endpoint(name: "timeapi.io",
                 url: URL(string: "https://timeapi.io/api/Time/current/zone?timeZone=Asia/Shanghai")!,
                 parser: .timeAPIIO),
        Endpoint(name: "worldtimeapi",
                 url: URL(string: "https://worldtimeapi.org/api/timezone/Asia/Shanghai")!,
                 parser: .worldTimeAPI)
    ]

    /// 每个时间源采样 rounds 次，并发执行，总耗时≈最慢的一次请求
    func sync(rounds: Int = 2) async -> Result<TimeSyncResult, TimeSyncError> {
        let samples = await withTaskGroup(of: Sample?.self) { group -> [Sample] in
            for _ in 0..<rounds {
                for endpoint in endpoints {
                    group.addTask { await self.sample(endpoint) }
                }
            }
            var collected: [Sample] = []
            for await item in group {
                if let item { collected.append(item) }
            }
            return collected
        }

        guard !samples.isEmpty else { return .failure(.allSourcesFailed) }

        // 1) 中位数共识：CDN 缓存的旧 Date 头会明显偏离，直接剔除
        let sortedOffsets = samples.map(\.offset).sorted()
        let median = sortedOffsets[sortedOffsets.count / 2]
        let consensus = samples.filter { abs($0.offset - median) <= 2.0 }

        // 2) 在共识样本里挑往返延迟最小的（网络误差最小）
        guard let chosen = consensus.min(by: { $0.rtt < $1.rtt }) else {
            return .failure(.allSourcesFailed)
        }

        return .success(TimeSyncResult(
            offset: chosen.offset,
            rtt: chosen.rtt,
            source: chosen.source,
            sampleCount: consensus.count,
            rejectedCount: samples.count - consensus.count
        ))
    }

    private func sample(_ endpoint: Endpoint) async -> Sample? {
        var request = URLRequest(
            url: endpoint.url,
            cachePolicy: .reloadIgnoringLocalAndRemoteCacheData,
            timeoutInterval: 3.0
        )
        request.httpMethod = "GET"
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        request.setValue(
            "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15",
            forHTTPHeaderField: "User-Agent"
        )

        let start = Date()
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            let received = Date()
            let rtt = received.timeIntervalSince(start)

            guard let http = response as? HTTPURLResponse,
                  (200...299).contains(http.statusCode) else { return nil }
            guard let serverTime = parse(
                data: data,
                dateHeader: http.value(forHTTPHeaderField: "Date"),
                parser: endpoint.parser
            ) else { return nil }

            // 假设上下行对称，服务器时间戳落在请求中点：server + RTT/2
            let offset = serverTime + rtt / 2 - received.timeIntervalSince1970
            // 明显不合理的响应（例如接口返回了错误格式）直接丢弃
            guard abs(offset) < 24 * 3600 else { return nil }
            return Sample(offset: offset, rtt: rtt, source: endpoint.name)
        } catch {
            return nil
        }
    }

    private func parse(data: Data, dateHeader: String?, parser: Parser) -> TimeInterval? {
        switch parser {
        case .taobaoJSON:
            guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let payload = json["data"] as? [String: Any] else { return nil }
            let raw = payload["t"]
            let millis = (raw as? String).flatMap(Double.init)
                ?? (raw as? NSNumber)?.doubleValue
            return millis.map { $0 / 1000.0 }

        case .httpDateHeader:
            guard let header = dateHeader else { return nil }
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
            return formatter.date(from: header)?.timeIntervalSince1970

        case .timeAPIIO:
            guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let text = json["dateTime"] as? String else { return nil }
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(identifier: "Asia/Shanghai")
            for pattern in ["yyyy-MM-dd'T'HH:mm:ss.SSSSSS", "yyyy-MM-dd'T'HH:mm:ss"] {
                formatter.dateFormat = pattern
                if let date = formatter.date(from: text) { return date.timeIntervalSince1970 }
            }
            return nil

        case .worldTimeAPI:
            guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let seconds = (json["unixtime"] as? NSNumber)?.doubleValue else { return nil }
            return seconds
        }
    }
}
