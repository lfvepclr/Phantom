use phantom_core::crypto::KeyPair;
use phantom_core::{ClientConfig, PhantomError, Result};
use std::sync::Arc;
use tokio::net::TcpListener;
use tracing;

use crate::failover::FailoverManager;
use crate::hello::verify_server_connection;
use crate::http_proxy::handle_inbound;
use crate::quic_pool::QuicPool;
use crate::tcp_pool::TcpSessionPool;
use crate::tun::TunSettings;
use phantom_core::CipherPreference;

/// Wire the "the active server is down and there is nowhere to fail over to"
/// hook.
///
/// Failover can migrate between servers, but the common personal deployment has
/// exactly one. Without this, a dead path is only noticed by the kernel (or by
/// the app), and everything in between looks like a hang. The hook drops the
/// pooled sessions — they are bound to an address that no longer works — and
/// bumps the network epoch so in-flight flows are reset and the app reconnects
/// immediately.
///
/// Safe to call from any runtime: it stores a closure and does the pool
/// clearing on whatever Tokio handle is current when the outage is detected.
pub fn install_datapath_reset_hook(
    failover: &Arc<FailoverManager>,
    tcp_pool: &Arc<TcpSessionPool>,
    quic_pool: &Arc<QuicPool>,
    stats: &Arc<crate::stats::TrafficStats>,
) {
    let tcp_pool = Arc::clone(tcp_pool);
    let quic_pool = Arc::clone(quic_pool);
    let stats = Arc::clone(stats);
    failover.set_datapath_reset_hook(Arc::new(move || {
        // Invalidating the epoch also clears the "direct does not work here"
        // memory, which is scoped to one network by design.
        crate::tun::bump_network_epoch();
        stats.record_net_epoch_bump();
        let Ok(handle) = tokio::runtime::Handle::try_current() else {
            return;
        };
        let tcp = Arc::clone(&tcp_pool);
        let quic = Arc::clone(&quic_pool);
        handle.spawn(async move {
            tcp.clear().await;
            quic.clear().await;
        });
    }));
}

/// Options for the TUN transparent-proxy runtime (`phantom client --tun`).
///
/// Only used by the CLI: the macOS / Android / HarmonyOS apps build their TUN
/// device through their own platform bridge.
#[derive(Debug, Clone, Default)]
pub struct TunRuntimeOptions {
    /// TUN device settings (name / address / netmask / MTU).
    pub tun: TunSettings,
    /// Config path used by the hot-reload watcher. `None` disables reloading.
    pub config_path: Option<String>,
    /// Linux router gateway plumbing. `None` = TUN device only, no policy
    /// routing (single-host transparent proxy).
    #[cfg(target_os = "linux")]
    pub gateway: Option<crate::gateway::GatewayConfig>,
}

/// Resolve when the process is asked to terminate.
///
/// Without this, SIGTERM/SIGINT kill the process outright and destructors never
/// run — which would leave the Linux gateway's `ip rule` and `iptables` entries
/// behind after `phantom.sh stop`.
///
/// Only used by `run_tun` (CLI / router); mobile bridges manage their own
/// lifecycle via the platform VPN service.
#[cfg(not(any(target_os = "android", target_env = "ohos")))]
async fn shutdown_signal() {
    #[cfg(unix)]
    {
        use tokio::signal::unix::{SignalKind, signal};
        let mut term = match signal(SignalKind::terminate()) {
            Ok(s) => s,
            Err(e) => {
                tracing::warn!("Cannot listen for SIGTERM: {}", e);
                // Fall back to Ctrl-C only.
                let _ = tokio::signal::ctrl_c().await;
                return;
            }
        };
        tokio::select! {
            _ = term.recv() => {}
            _ = tokio::signal::ctrl_c() => {}
        }
    }
    #[cfg(not(unix))]
    {
        let _ = tokio::signal::ctrl_c().await;
    }
}

pub struct PhantomClient {
    config: ClientConfig,
    local_secret: [u8; 32],
    failover: Arc<FailoverManager>,
    /// Multiplexed QUIC connections, one per server address. Harmless for
    /// TCP-only configs: the pool is only touched on the QUIC code path.
    quic_pool: Arc<QuicPool>,
    /// Ready-to-use TCP tunnel sessions. Cold connections pay a connect plus a
    /// Noise handshake before their first byte moves; this pool removes that
    /// from every flow after the first (see `crate::tcp_pool`).
    tcp_pool: Arc<TcpSessionPool>,
    /// Shared traffic counters: SOCKS5 and TUN traffic land in the same
    /// instance, which the metrics endpoint serves.
    stats: Arc<crate::stats::TrafficStats>,
}

impl PhantomClient {
    pub fn new(config: ClientConfig) -> Result<Self> {
        let key_pair = KeyPair::generate()?;
        let failover = Arc::new(FailoverManager::new(&config)?);
        let stats = crate::stats::TrafficStats::new();
        let quic_pool = Arc::new(QuicPool::new());
        let tcp_pool = Arc::new(TcpSessionPool::new());
        install_datapath_reset_hook(&failover, &tcp_pool, &quic_pool, &stats);
        Ok(Self {
            config,
            local_secret: key_pair.secret,
            failover,
            quic_pool,
            tcp_pool,
            stats,
        })
    }

    /// Run in SOCKS5-only mode.
    pub async fn run(&self) -> Result<()> {
        self.verify().await?;
        self.prewarm_tcp_pool();
        self.tcp_pool.spawn_sweeper();
        self.spawn_pool_metrics();
        let listener = self.bind_socks5().await?;
        self.spawn_health_check();
        self.spawn_metrics();
        self.accept_socks5(listener).await
    }

    /// Run in TUN transparent-proxy mode: a local SOCKS5 listener plus a TUN
    /// device whose traffic is routed through it.
    ///
    /// On Linux this is the router entry point; `options.gateway` additionally
    /// installs the policy routing that pulls forwarded LAN traffic in.
    ///
    /// Not compiled on Android/HarmonyOS: there the OS owns the VPN interface
    /// and hands us a ready-made fd (see `TunDevice::from_fd`), so a
    /// self-created TUN device is never possible.
    #[cfg(not(any(target_os = "android", target_env = "ohos")))]
    pub async fn run_tun(&self, options: TunRuntimeOptions) -> Result<()> {
        self.verify().await?;
        self.prewarm_tcp_pool();
        self.tcp_pool.spawn_sweeper();
        self.spawn_pool_metrics();

        // Bind SOCKS5 before touching the network configuration: a port clash
        // should fail cleanly rather than half-install a gateway.
        let listener = self.bind_socks5().await?;

        let device = crate::tun::TunDevice::create_with(&options.tun).map_err(|e| {
            PhantomError::Config(format!(
                "Failed to create TUN device '{}': {} (TUN mode requires root)",
                options.tun.name, e
            ))
        })?;
        tracing::info!(
            "TUN device up: {} addr={} mtu={}",
            options.tun.name,
            options.tun.address,
            options.tun.mtu
        );

        // Held for the lifetime of the tunnel; Drop reverts the routing changes.
        #[cfg(target_os = "linux")]
        let gateway = match options.gateway {
            Some(config) => Some(crate::gateway::Gateway::install(config)?),
            None => None,
        };

        // Kernel-split gateway: the kernel only hands the TUN the destinations
        // in this ipset, so whitelisted DNS answers have to be published into
        // it. Relay mode (and platforms without ipset) needs none of this.
        #[cfg(target_os = "linux")]
        let ipset = gateway.as_ref().and_then(|gw| {
            if let Some(reason) = gw.fallback_reason() {
                tracing::warn!(
                    "gateway requested kernel-split but fell back to user-space relay: {}",
                    reason
                );
            }
            self.stats.set_gateway_kernel_split(
                gw.effective_mode() == crate::gateway::GatewayMode::KernelSplit,
            );
            // 0 = 逐包标记（老固件无 conntrack/CONNMARK）：会话中途学到的地址
            // 会打断在途连接。排查"看着看着断一下"时先看这个。
            self.stats.set_gateway_connmark(gw.connmark_active());
            gw.ipset_name().map(|name| {
                tracing::info!(
                    "kernel-split gateway active: ipset={} ttl={}s",
                    name,
                    crate::gateway::IPSET_ENTRY_TTL_SECS
                );
                crate::ipset::IpsetPublisher::spawn(
                    name.to_string(),
                    crate::gateway::IPSET_ENTRY_TTL_SECS,
                    gw.ipset_seed_entries(),
                )
            })
        });
        #[cfg(not(target_os = "linux"))]
        let ipset: Option<std::sync::Arc<crate::ipset::IpsetPublisher>> = None;

        let socks5_addr =
            self.config.client.listen.parse().map_err(|e| {
                PhantomError::Config(format!("Invalid SOCKS5 listen address: {}", e))
            })?;

        let mut proxy = crate::tun::TunProxy::new(device, socks5_addr)
            .with_mode(self.config.client.mode)
            .with_failover(Arc::clone(&self.failover))
            .with_stats(Arc::clone(&self.stats))
            .with_whitelist(crate::whitelist::shared(&self.config).whitelist());

        if let Some(ipset) = &ipset {
            proxy = proxy.with_ipset(std::sync::Arc::clone(ipset));
            // Publish the set size for the UI/perf sampler, plus the worst
            // synchronous publish wait (a whitelisted DNS answer is held until
            // the kernel set is armed, so that wait is user-visible latency).
            let stats = Arc::clone(&self.stats);
            let handle = std::sync::Arc::clone(ipset);
            tokio::spawn(async move {
                let mut ticker = tokio::time::interval(std::time::Duration::from_secs(5));
                loop {
                    ticker.tick().await;
                    stats.set_whitelist_ipset_entries(handle.entries());
                    stats.record_ipset_publish_wait(handle.publish_wait_max_ms());
                }
            });
        }

        if let Some(server) = self.config.servers.first() {
            proxy = proxy.with_server(server.clone(), self.local_secret);
        }
        if let Some(path) = options.config_path {
            proxy = proxy.with_config_path(path);
        }
        match crate::rules::RuleEngine::from_config(&self.config.rules) {
            Ok(engine) => {
                proxy = proxy.with_rules(engine);
                tracing::info!(
                    "Smart routing enabled with {} rule(s)",
                    self.config.rules.rules.len()
                );
            }
            Err(e) => tracing::warn!("Rule engine init failed: {}", e),
        }
        let tunnel_dns = crate::dns::parse_dns_addr(&self.config.client.dns);
        // `dns_direct` is a preference-ordered pool: one domestic resolver is a
        // single point of failure, and when it is unreachable every ordinary
        // name stops resolving.
        let direct_dns = crate::dns::parse_dns_addrs(&self.config.client.dns_direct);
        if let Some(tunnel_dns) = tunnel_dns {
            match crate::dns::DnsProxy::new(tunnel_dns, direct_dns).await {
                Ok(dns) => {
                    // See `ClientSettings::dns_ipv6_via_tunnel`: the tunnel exit
                    // is one server, so by default an AAAA for a tunnelled name
                    // is an address the app cannot use.
                    dns.set_suppress_tunnel_aaaa(!self.config.client.dns_ipv6_via_tunnel);
                    dns.set_stats(Arc::clone(&self.stats));
                    let dns = std::sync::Arc::new(dns);
                    // Rotate off a resolver that stops answering before the app
                    // ever sees a timeout.
                    dns.spawn_direct_failover();
                    proxy = proxy.with_dns(std::sync::Arc::clone(&dns));
                    tracing::info!(
                        "DNS hijack enabled, tunnel resolver = {}, direct resolvers = [{}], tunnel AAAA = {}",
                        tunnel_dns,
                        dns.direct_upstreams()
                            .iter()
                            .map(|a| a.to_string())
                            .collect::<Vec<_>>()
                            .join(", "),
                        if self.config.client.dns_ipv6_via_tunnel {
                            "forwarded"
                        } else {
                            "suppressed"
                        }
                    );
                }
                Err(e) => tracing::warn!("DNS proxy init failed: {}", e),
            }
        } else {
            tracing::warn!(
                "Invalid DNS config (client.dns = '{}', client.dns_direct = '{}'), DNS hijack disabled",
                self.config.client.dns,
                self.config.client.dns_direct
            );
        }

        self.spawn_health_check();
        self.spawn_metrics();

        let socks5 = self.accept_socks5(listener);
        let tun = proxy.run();
        // Returning normally (rather than dying on the signal's default
        // disposition) is what lets the gateway's Drop revert the routing and
        // firewall changes: a process killed by SIGTERM never unwinds.
        tokio::select! {
            result = socks5 => result,
            result = tun => result,
            () = shutdown_signal() => {
                tracing::info!("Shutdown signal received, tearing down");
                Ok(())
            }
        }
    }

    /// Prove the full path (client → server → internet) before opening any
    /// local entry point, so "running" never means "listening but unusable".
    async fn verify(&self) -> Result<()> {
        match verify_server_connection(&self.config).await {
            Ok(result) if result.success => {
                tracing::info!(
                    "Hello verification passed: {} ({} ms)",
                    result.message,
                    result.latency_ms
                );
                Ok(())
            }
            Ok(result) => {
                let msg = format!("Hello verification failed: {}", result.message);
                tracing::error!("{}", msg);
                Err(PhantomError::HelloVerification(msg))
            }
            Err(e) => {
                tracing::error!("Hello verification error: {}", e);
                Err(e)
            }
        }
    }

    async fn bind_socks5(&self) -> Result<TcpListener> {
        let listener = TcpListener::bind(&self.config.client.listen).await?;
        tracing::info!("SOCKS5 proxy listening on {}", self.config.client.listen);
        Ok(listener)
    }

    fn spawn_health_check(&self) {
        let failover = Arc::clone(&self.failover);
        tokio::spawn(async move {
            failover.run_health_check_loop().await;
        });
    }

    /// Serve the Prometheus endpoint on `client.metrics_listen`.
    fn spawn_metrics(&self) {
        let addr: std::net::SocketAddr = match self.config.client.metrics_listen.parse() {
            Ok(a) => a,
            Err(e) => {
                tracing::warn!(
                    "Invalid client.metrics_listen '{}': {}; metrics disabled",
                    self.config.client.metrics_listen,
                    e
                );
                return;
            }
        };
        let stats = Arc::clone(&self.stats);
        tokio::spawn(async move {
            crate::stats::serve_metrics(stats, addr).await;
        });
    }

    /// Expose the shared counters (used by platform bridges and tests).
    pub fn stats(&self) -> Arc<crate::stats::TrafficStats> {
        Arc::clone(&self.stats)
    }

    /// Expose the TCP session pool (used by platform bridges and tests).
    pub fn tcp_pool(&self) -> Arc<TcpSessionPool> {
        Arc::clone(&self.tcp_pool)
    }

    /// Mirror the TCP session pool's counters into the metrics every 5 seconds.
    ///
    /// "Did the pool actually save anyone a handshake?" was unanswerable on a
    /// real router before this: the numbers existed in-process and nowhere else,
    /// so the first-connection cost (measured at 635 ms cold vs 223 ms warm)
    /// could only be guessed at. `pool_reused` is the verdict.
    fn spawn_pool_metrics(&self) {
        let pool = Arc::clone(&self.tcp_pool);
        let stats = Arc::clone(&self.stats);
        tokio::spawn(async move {
            let mut ticker = tokio::time::interval(std::time::Duration::from_secs(5));
            loop {
                ticker.tick().await;
                let counters = pool.stats();
                let idle = pool.idle_count().await as u64;
                stats.set_pool_stats(counters.created, counters.reused, idle);
            }
        });
    }

    /// Handshake one tunnel session before the first flow asks for it.
    ///
    /// The first page load after "connect" is exactly when a saved round trip is
    /// most visible, and the pool has nothing to reuse until something warms it.
    /// A failure here is harmless: the pool refills on the first flow instead.
    fn prewarm_tcp_pool(&self) {
        let Ok((server, _)) = self.failover.select_server_with_migration() else {
            return;
        };
        if server.protocol != phantom_core::TransportProtocol::Tcp {
            return;
        }
        let cipher = CipherPreference::effective_for(server.cipher, self.config.client.cipher);
        self.tcp_pool
            .spawn_refill(server, self.local_secret, cipher);
    }

    async fn accept_socks5(&self, listener: TcpListener) -> Result<()> {
        loop {
            let (stream, peer) = listener.accept().await.map_err(PhantomError::Io)?;
            tracing::debug!("SOCKS5 connection from {}", peer);
            // The ingress writes the app's payload back verbatim, so it must not
            // add Nagle delay of its own on top of the proxy hop.
            crate::net_tune::tune(&stream);

            let config = self.config.clone();
            let failover = Arc::clone(&self.failover);
            let local_secret = self.local_secret;
            let quic_pool = Arc::clone(&self.quic_pool);
            let tcp_pool = Arc::clone(&self.tcp_pool);
            let stats = Arc::clone(&self.stats);
            tokio::spawn(async move {
                if let Err(e) = handle_inbound(
                    stream,
                    &config,
                    &failover,
                    &quic_pool,
                    &tcp_pool,
                    local_secret,
                    &stats,
                )
                .await
                {
                    tracing::debug!("Connection error from {}: {}", peer, e);
                }
            });
        }
    }
}
