# Server Relay 生命周期与吞吐报告

- 测试日期：2026-12-13
- 环境：Alpine Linux 3.18、x86_64、1 vCPU、约 1 GB RAM、3 Mbps 上行 / 5 Mbps 下行
- 范围：`phantom-server` TCP/UDP relay 生命周期、真实服务器部署、路由器控制面清理、TCP/QUIC 吞吐

## 结论

- 修复后的 TCP 隧道 3 轮中位数 **359.7 KB/s（约 2.88 Mbps）**，达到 3 Mbps 服务端上行上限约 96%。
- 修复后的 QUIC 3 轮中位数 **308.2 KB/s（约 2.47 Mbps）**；TTFB 明显高于 TCP，因此移动端默认继续使用 TCP。
- 真实 Linux 内核测试中，100 个静默 UDP 流全部回收，目标端 socket 残留不超过容差。
- 部署后 `CLOSE_WAIT` 从 **3,828** 降至 **0**，UDP socket 从 **4,438** 降至空闲基线 **1–6**。
- 两个 server 进程 RSS 合计从约 **322 MB** 降至 **15 MB 左右**，fd 从 9,250 降至 10–23（按进程）。
- 路由器插件 `stop → start_force` 后，进程、pidfile、`ip rule`、ipset、mangle/DoH 与 NAT DNS 规则全部按预期清理并在 8 秒内恢复。
- 未发现新的 OOM；历史 OOM 计数保持 2，部署后无 ERROR/panic。

## 部署前基线

| 指标 | 数值 |
|---|---:|
| TCP 进程 RSS | 318,696 KB |
| QUIC 进程 RSS | 3,588 KB |
| TCP/QUIC fd | 9,250 / 10 |
| TCP socket | 4,053 |
| `CLOSE_WAIT` | 3,828 |
| UDP socket | 4,438 |
| 旧日志 | 71,555,635 bytes |
| 历史 OOM | 2 |

基线说明：大量 `CLOSE_WAIT` 与 UDP socket 来自 relay task/socket 未及时回收；进程已接近 1 GB 机器的内存风险区。

## 自动化验证

| 套件 | 结果 |
|---|---|
| `phantom-server` 单元测试（macOS） | 29 passed / 0 failed |
| 同一测试二进制在真实 Alpine Linux 上运行 | 29 passed / 0 failed |
| 100 个静默 UDP 流清理 | passed |
| TCP 目标先 FIN 后 15 秒有界回收 | passed |
| 完整 `phantom-e2e --release` | 83 passed / 0 failed / 23 ignored |
| `cargo clippy --workspace --all-targets --all-features --locked -D warnings` | passed |

## 真实吞吐

测试使用服务器本地固定 10 MB origin，避免第三方 CDN 抖动；客户端直接连接服务器。

| 协议 | 第 1 轮 | 第 2 轮 | 第 3 轮 | 中位数 | TTFB 中位数 |
|---|---:|---:|---:|---:|---:|
| TCP | 394.2 KB/s | 356.9 KB/s | 359.7 KB/s | **359.7 KB/s** | ≈0.09 s |
| QUIC | 325.4 KB/s | 308.2 KB/s | 300.6 KB/s | **308.2 KB/s** | ≈0.54 s |

对照数据：

- 同一机器国内镜像直连 5 MB：**7.99 MB/s**，排除 LAN/Wi-Fi 为代理瓶颈。
- 服务器直接下载同一 Google 5 MB 范围：**595 KB/s**。
- LAN 经路由器访问 Google 同一 5 MB 范围：**197 KB/s**；该路径慢于固定 origin，是第三方 Google 边缘路径差异，不是 Phantom relay 泄漏或 CPU 饱和。

## 部署后资源

| 检查点 | TCP socket | `CLOSE_WAIT` | UDP socket | RSS 合计 | ERROR/panic |
|---|---:|---:|---:|---:|---:|
| 双协议启动后 | 4 | 0 | 1 | 约 11 MB | 0 |
| TCP/QUIC 并发测试中 | 25 | 0 | 4 | 约 12 MB | 0 |
| TCP/QUIC 测试完成后 | 13 | 0 | 2 | 约 15 MB | 0 |
| 约 12 分钟长稳点 | 9 | 0 | 6 | 约 15 MB | 0 |

部署后 24 小时长稳仍需继续观察；当前没有 socket 随时间单调增长的证据。

## 路由器控制面

| 阶段 | 进程/pidfile | `fwmark 0x1/0x1` | ipset | DoH/mangle | NAT DNS |
|---|---|---|---|---|---|
| stop 前 | 运行 | 1 | 1 | 4 | 2 |
| stop 后 | 0 / 0 | 0 | 0 | 0 | 0 |
| start_force 后 | 运行 | 1 | 139 entries | 4 | 2 |

恢复后从 LAN 客户端实测：

- Google `generate_204` → HTTP 204，TTFB 0.55 s。
- YouTube 首页 → HTTP 200，TTFB 0.31 s。

## 非代理流量审计

在日志游标之后重新访问 Google、YouTube 和 Google 下载路径，仅统计新增目标：

| 指标 | 结果 |
|---|---:|
| 新增唯一代理目标 | 3 |
| 公网目标 IP | 3 |
| ipset 命中 | 3 |
| ipset 未命中 | 0 |
| 非预期私网目标 | 0 |

固定 10 MB origin 测试产生的 `127.0.0.1` 仅在 Proxy 模式下作为受控注入目标，已从生产命中率审计中排除。

## 日志与安全

- 服务端非交互输出不再打印含 PSK 的完整 URI 或二维码，只提示从 `server.toml` 读取。
- 部署后 `/var/log/phantom.log` 的 `psk=` 命中为 0。
- 修复额外消除了 QUIC 自举端口探测的 Quinn socket 自占用竞态，TCP 443 与 UDP 443 可同时监听。

## 未完成项

- 当前没有 `hdc` 真机连接，鸿蒙 H2（TCP/QUIC A/B）和 H3（Direct CPU/吞吐）无法执行；`scripts/harmony-bench.sh` 已补齐所需采集项，并在无设备时 8 秒内明确退出。
- 24 小时长稳和过夜流量采样未在本轮等待窗口内结束。
