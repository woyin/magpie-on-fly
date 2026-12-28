#!/bin/sh
# 启动顺序：tailscaled(root, TUN 模式) -> tailscale up -> 降权执行 magpie(nonroot 65532)
set -eu

STATE_DIR="${TS_STATE_DIR:-/config/tailscale}"
STATE_FILE="$STATE_DIR/tailscaled.state"
SOCK="${TS_SOCKET:-/run/tailscale/tailscaled.sock}"
APP_UID=65532
APP_GID=65532

mkdir -p "$STATE_DIR" "$(dirname "$SOCK")"

# TUN 模式只新增 tailscale0 和 100.64.0.0/10 路由；默认路由仍走 eth0。
# 显式关闭 DNS 接管和路由接受，确保公网出站与 Fly DNS 不受影响。
tailscaled \
  --state="$STATE_FILE" \
  --socket="$SOCK" \
  --tun=tailscale0 \
  2>&1 | sed -u 's/^/[tailscale] /' &

# 等待 socket 就绪（最多 10 秒）
i=0
while [ ! -S "$SOCK" ] && [ "$i" -lt 40 ]; do
  i=$((i+1))
  sleep 0.25
done

ts() { tailscale --socket="$SOCK" "$@"; }

# 业务所需的固定参数：不接管 DNS、不接受子网/出口路由、屏蔽 tailnet 入站
UP_FLAGS="--hostname=${TS_HOSTNAME:-magpie-example} --accept-dns=false --accept-routes=false --shields-up=true"

started=0
if [ -f "$STATE_FILE" ]; then
  # 已加入过 tailnet：节点身份在持久卷的 state 文件里，auth key 不再需要
  # shellcheck disable=SC2086
  ts up $UP_FLAGS >/dev/null 2>&1 &
  started=1
elif [ -n "${TS_AUTHKEY:-}" ]; then
  # 只有首次加入（无 state）才使用 TS_AUTHKEY
  # shellcheck disable=SC2086
  ts up --auth-key="$TS_AUTHKEY" $UP_FLAGS >/dev/null 2>&1 &
  started=1
fi

if [ "$started" = 1 ]; then
  # 最多等 15 秒拿到 100.x 地址；失败不阻塞 magpie 启动，保证公网访问不受影响
  i=0
  tsip=""
  while [ "$i" -lt 60 ]; do
    tsip=$(ts ip -4 2>/dev/null | head -n 1 || true)
    [ -n "$tsip" ] && break
    i=$((i+1))
    sleep 0.25
  done
  if [ -n "$tsip" ]; then
    echo "[tailscale] ready ip=$tsip" >&2
  else
    echo "[tailscale] WARN not ready after 15s; starting magpie anyway" >&2
  fi
else
  echo "[tailscale] WARN no TS_AUTHKEY and no saved state; skipping tailscale up" >&2
fi

# 降权到 nonroot(65532)，保持 /config 文件属主与非 root 运行方式不变
exec setpriv --reuid="$APP_UID" --regid="$APP_GID" --clear-groups /magpie "$@"
