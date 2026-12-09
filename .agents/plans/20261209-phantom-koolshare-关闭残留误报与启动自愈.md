# Phantom koolshare 关闭后重开失联修复、状态真相与 Rust 1.100.1 升级

## 背景与真机结论

现象：插件关闭后再开启，页面显示“关闭但有残留”，LAN 客户端无法正常访问外网。

只读取证确认：

- 插件目录和脚本哈希一致，当前实例有健康 metrics。
- `ip rule`、mangle、ipset 和 TUN 均实际在位，当前网络并非真实残留。
- 页面“残留”的确定来源之一：`phantom_status.sh` 退出时复用上一轮
  `RULES_STATE=1`，并直接读取死亡进程留在 pidfile 里的 PID。
- 页面提交、cron、watchdog、nat-start 没有互斥；并发 restart 可能互相删除刚安装的
  规则，造成“进程在跑但外网不通”。
- 修改 LAN/TUN/table 后，stop 只按新配置清理，旧配置规则可能残留。
- 启动日志只隐藏 URI 公钥，`psk` 查询参数仍可能进入日志与诊断尾部。

## 实现

### 开关、状态与网络恢复

- 进程身份改为 `/proc/<pid>/cmdline` 的 argv 结构校验；陈旧 pidfile 自动删除，
  包装 shell 即使命令行文本含 `phantom client` 也不会被误杀。
- 状态 JSON 增加 `residual`，分类为 `proc/iprule/iptables/ipset/cron`。
- 状态采样退出前重新检查真实进程与规则，不再复用上一轮缓存。
- 用原子目录锁串行化 `apply/start/stop/restart/cleanup/start_nat`。
- start 前清理无主 phantom 进程、陈旧 pidfile、旧规则与旧 ipset。
- 成功启动写 `/tmp/phantom_active.env`；stop 同时按当前配置和生效快照回滚。
- DoH 拦截插入前使用 `iptables -C` 去重。
- URI 脱敏覆盖公钥及 `psk/password/token/secret/key` 查询参数。
- UI rev 14，显示具体残留类型。

### Rust 与依赖

- Rust 1.99.0 → 1.100.1，新增 `rust-toolchain.toml` 和 workspace MSRV 1.100。
- `Cargo.lock` 不再忽略，提交完整锁定依赖树。
- 容器构建更新为 `rust:1.100.1-alpine3.18`。
- 直接依赖升级到当前稳定版；发生的主要 API 迁移包括：
  - AEAD 0.6 / AES-GCM 0.11 / ChaCha20Poly1305 0.11 / ASCON 0.6；
  - Snow 0.10、x25519-dalek 3、rand/rand_core 0.10；
  - iptrie 0.11、daachorse 5、etherparse 0.21、tun 0.8、Toml 1；
  - MaxMindDB 0.33、Axum 0.8、Tokio 1.54。
- `jni 0.22` 要求重写所有 FFI 入口为 `EnvUnowned/Env` 边界，当前 Android 桥接与
  `#[no_mangle]` 层不兼容；按跨目标回退规则固定在最后兼容的 `jni 0.21.1`。
- 清理 HarmonyOS `build-profile.json5` 中误入库的本机签名绝对路径与口令，
  仓库恢复为 `signingConfigs: []`，真机签名仍由 DevEco 本机生成。

## 验证

- koolshare smoke：222 通过 / 0 失败（含包装 shell 误杀回归）。
- `cargo fmt --check`。
- `cargo clippy --workspace --all-targets --all-features --locked -- -D warnings`。
- workspace 单测与端到端全量通过（含 Noise/TCP/QUIC/DNS/规则引擎/弱网）。
- 交叉目标：
  - `aarch64-unknown-linux-musl`
  - `armv7-unknown-linux-musleabihf`
  - `x86_64-unknown-linux-musl`
  - `aarch64-linux-android`
  - `aarch64-unknown-linux-ohos`
- 真机验收（RT-AX86U Pro）：
  - 连续 5 轮关闭 → 开启，每轮停止后均为
    `proc=0/iprule=0/forward=0/ipset=0/residual=empty`；
  - 每轮开启后 argv 为 `/koolshare/bin/phantom client`，
    `fwmark 0x1/0x1 lookup 200` 恢复，LAN 侧 Google 204 均在 0.22–1.14s 返回；
  - 5 轮结束后仍只有 1 个 phantom、DoH tcp/udp 各 1 条，tunnel bytes 与
    pool reused 增长，`flow_stall_drops=0`；
  - SSH ControlMaster 全程保持，未被生命周期动作误杀。

## 兼容性

- dbus 键、`phantom://` URI、PSK、帧协议、ipset 名、表号和 fwmark 值不变。
- 状态 JSON 只新增字段，旧字段保留。
- 新增文件均为 tmpfs 运行期状态，不含密钥，重启自动清空。
