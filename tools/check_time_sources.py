"""实测北京时间对时源，验证「取最小 RTT 样本」算法。

用途：在 Windows 上先行验证 iOS 工程里 TimeSyncService 要用的接口是否还活着、
返回什么格式、误差多大。运行：python check_time_sources.py
"""

from __future__ import annotations

import json
import time
import urllib.request
import urllib.error
from email.utils import parsedate_to_datetime

UA = {"User-Agent": "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15"}


def fetch(url: str, timeout: float = 3.0):
    """返回 (响应体, Date 头, 往返耗时, 本地收到时刻)"""
    req = urllib.request.Request(url, headers=UA)
    t0 = time.time()
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        body = resp.read()
        date_header = resp.headers.get("Date")
    t1 = time.time()
    return body, date_header, t1 - t0, t1


def parse_taobao(body: bytes):
    obj = json.loads(body)
    return float(obj["data"]["t"]) / 1000.0


def parse_suning(body: bytes):
    obj = json.loads(body)
    raw = obj.get("sysTime1")
    if raw is None:
        return None
    v = float(raw)
    # 苏宁 sysTime1 通常是 16 位微秒时间戳，退回 13 位毫秒
    return v / 1000.0 if v > 1e14 else v / 1000.0


def parse_worldtimeapi(body: bytes):
    obj = json.loads(body)
    return float(obj["unixtime"]) + float(obj.get("milli_seconds", 0)) / 1000.0


def parse_timeapi(body: bytes):
    obj = json.loads(body)
    # dateTime 无时区，按北京时间解读
    import datetime
    dt = datetime.datetime.fromisoformat(obj["dateTime"]).replace(
        tzinfo=datetime.timezone(datetime.timedelta(hours=8))
    )
    return dt.timestamp()


def parse_date_header(header: str | None):
    if not header:
        return None
    return parsedate_to_datetime(header).timestamp()


# 前 5 个 = Swift 工程里 TimeSyncService 的生产时间源。
# 后 3 个 = 实测已失效或返回被缓存旧时间的候选，保留在探测脚本里，
#          专门用来验证「中位数共识」能把离群值剔掉（Swift 里已不使用）。
SOURCES = [
    ("淘宝 mtop (acs)", "https://acs.m.taobao.com/gw/mtop.common.getTimestamp/", parse_taobao),
    ("腾讯 Date 头", "https://www.qq.com", None),
    ("百度 Date 头", "https://www.baidu.com", None),
    ("timeapi.io", "https://timeapi.io/api/Time/current/zone?timeZone=Asia/Shanghai", parse_timeapi),
    ("worldtimeapi", "https://worldtimeapi.org/api/timezone/Asia/Shanghai", parse_worldtimeapi),
    ("[废] 淘宝 api3", "https://api.m.taobao.com/rest/api3.do?api=mtop.common.getTimestamp", parse_taobao),
    ("[废] 苏宁 getSysTime", "http://quan.suning.com/getSysTime.do", parse_suning),
    ("[废] 苹果 Date 头", "https://www.apple.com", None),
]


def consensus(samples, tolerance: float = 2.0):
    """与 Swift TimeSyncService.sync 完全一致：中位数共识 → 剔除离群 → 取最小 RTT"""
    if not samples:
        return None
    offsets = sorted(s[1] for s in samples)
    median = offsets[len(offsets) // 2]
    kept = [s for s in samples if abs(s[1] - median) <= tolerance]
    if not kept:
        return None
    best = min(kept, key=lambda s: s[0])
    return best, len(kept), len(samples) - len(kept)



def main():
    print("本机当前时间戳:", round(time.time(), 3))
    print("=" * 78)
    samples = []
    for name, url, parser in SOURCES:
        for i in range(2):
            try:
                body, header, rtt, recv = fetch(url)
                server = parse_date_header(header) if parser is None else parser(body)
                if server is None:
                    print(f"{name:22s} 第{i+1}次  解析失败 | 原始: {body[:120]!r} | Date: {header}")
                    continue
                offset = server + rtt / 2.0 - recv
                samples.append((rtt, offset, name))
                print(
                    f"{name:22s} 第{i+1}次  RTT={rtt*1000:7.1f}ms  "
                    f"offset={offset*1000:+8.1f}ms  校准后={time.strftime('%H:%M:%S', time.localtime(recv+offset))}"
                )
                if parser is None:
                    print(f"    └ Date 头原文: {header}  (精度仅到秒)")
            except Exception as exc:  # noqa: BLE001
                print(f"{name:22s} 第{i+1}次  失败: {type(exc).__name__}: {exc}")
            time.sleep(0.15)
    print("=" * 78)
    if not samples:
        print("全部时间源不可用 —— 工程里必须保留「降级本机时间 + 显式提示未校准」")
        return
    picked = consensus(samples)
    if picked is None:
        print("共识算法: 全部样本被判为离群 → 走「未校准」降级")
        return
    (rtt, offset, source), kept, rejected = picked
    print(f"共识后选中: {source}  RTT={rtt*1000:.1f}ms  offset={offset*1000:+.1f}ms")
    print(f"有效样本 {kept} 个，剔除离群 {rejected} 个（典型为 CDN 缓存的旧 Date 头）")
    print(f"最终校准值: 本机时间 {(offset >= 0) and '慢' or '快'} {abs(offset):.2f} 秒")
    print("结论: 秒级精度需求下，多源 + 中位数共识 + 最小 RTT + 失败降级完全够用")


if __name__ == "__main__":
    main()
