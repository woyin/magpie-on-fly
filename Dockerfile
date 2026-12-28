# magpie + Tailscale 侧车（出站访问 tailnet 内服务）
# 基于官方镜像，只增加 tailscaled/tailscale 静态二进制和启动脚本。
# 不改动公网入口：443/8443 端口与健康检查保持原样。
FROM ghcr.io/yetone/magpie:stable

# 官方镜像默认 USER nonroot，构建期需要 root 才能写入 /usr/local/bin
USER root

# tailscale 官方静态构建版本（pkgs.tailscale.com）
ARG TS_VERSION=1.106.6
# BuildKit 自动注入 TARGETARCH；非 BuildKit 环境回退 amd64
ARG TARGETARCH

RUN set -eu; \
    apt-get update; \
    apt-get install -y --no-install-recommends iptables; \
    rm -rf /var/lib/apt/lists/*; \
    arch="${TARGETARCH:-amd64}"; \
    curl -fsSL "https://pkgs.tailscale.com/stable/tailscale_${TS_VERSION}_${arch}.tgz" -o /tmp/ts.tgz; \
    mkdir -p /tmp/ts; \
    tar -xzf /tmp/ts.tgz -C /tmp/ts --strip-components=1; \
    install -m 0755 /tmp/ts/tailscale /usr/local/bin/tailscale; \
    install -m 0755 /tmp/ts/tailscaled /usr/local/bin/tailscaled; \
    rm -rf /tmp/ts /tmp/ts.tgz; \
    tailscale --version

COPY entrypoint.sh /usr/local/bin/entrypoint.sh
RUN chmod 0755 /usr/local/bin/entrypoint.sh

# tailscaled 需要 root 才能使用 /dev/net/tun；magpie 仍由 entrypoint 降权到 nonroot(65532)
USER root
ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
CMD ["serve"]
