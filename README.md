# magpie on Fly.io + Tailscale：让云上的 magpie 访问内网服务

## 这个仓库解决什么问题

把 [yetone/magpie](https://github.com/yetone/magpie) 部署在 Fly.io 上之后，magpie 跑在云里；
但你真正想让它调用的模型/服务可能在家里或公司内网——**没有公网 IP、也没有端口映射**，
Fly 机器天然访问不到。

本仓库的做法：**在同一个 Fly 容器里加一个 Tailscale 侧车（sidecar）**，
让容器本身成为你 tailnet 的一个节点，直接用 Tailscale 分配的 `100.x` 地址访问目标服务。

| 方案 | 问题 |
| --- | --- |
| 路由器端口映射 / 公网暴露 | 把内网服务暴露到公网，不安全 |
| frp / cloudflared 等隧道 | 需要额外维护一套隧道，且通常要暴露域名 |
| Tailscale subnet router + `--accept-routes` | 能通，但会把整个内网网段路由引入容器 |
| **本仓库：容器内 Tailscale 侧车（TUN 模式）** | 只增加 `100.64.0.0/10` 路由，按 `100.x` 地址点对点访问，Fly 公网入口完全不动 |

适合谁：magpie 部署在 Fly.io，且需要访问 tailnet 内设备（`100.x`）上服务的人。
不需要的人（目标服务本身在公网、没有 tailnet）可以不用这套。

## 架构

```
浏览器/agent ──443/8443──> Fly.io 公网入口（改动前后完全一致）
                                │
                         ┌──────┴────────────────────────────────┐
                         │ 同一个 Fly 容器（linux/amd64）          │
                         │  /fly/init                           │
                         │   └─ entrypoint.sh (root)            │
                         │       ├─ tailscaled --tun=tailscale0 │
                         │       │    └─ 100.64.x.x:8080 ──────┼──> 内网服务（tailnet 设备）
                         │       └─ setpriv 65532 -> /magpie    │
                         └──────────────────────────────────────┘
```

### 为什么公网访问不受影响

| 机制 | 效果 |
| --- | --- |
| 默认路由 `0.0.0.0/0` 仍走 `eth0` | 公网入站/出站不变 |
| `--accept-routes=false`，不用 exit node | 不接受任何子网/出口路由，不会被接管默认路由 |
| `--accept-dns=false` | 不改 `/etc/resolv.conf`（Fly 的 DNS 仍可用）；内网目标用 `100.x` IP 访问 |
| `--shields-up=true` | 反过来屏蔽 tailnet 到本容器的入站，攻击面不增加 |
| 最多等 15 秒 | tailscale 未就绪也照常启动 magpie，最坏只是内网访问失败 |
| Fly 端口/健康检查未改 | 443 → 3430（UI）、8443 → 3425（网关）、健康检查仍探 3425 |

## 仓库文件

| 文件 | 作用 |
| --- | --- |
| `Dockerfile` | `FROM ghcr.io/yetone/magpie:stable` + iptables + Tailscale 1.106.6 静态二进制 + entrypoint；`USER root` |
| `entrypoint.sh` | root 起 `tailscaled --tun=tailscale0`（state 存 `/config/tailscale`）→ `tailscale up`（仅首次用 `TS_AUTHKEY`）→ `setpriv` 降权 65532 执行 `/magpie "$@"` |
| `fly.toml` | 示例配置；相对官方镜像部署只改了 `[build]` → `dockerfile = "Dockerfile"` |
| `.dockerignore` | 排除密钥和本地文件，避免进入构建上下文 |
| `.gitignore` | 排除 `.magpie-web-key`、`.pi/`、本地笔记 |

示例里 app 名用 `magpie-example`，换成你自己的即可。

## 前置条件

1. 已有一个 Fly.io 账号，并安装 `flyctl`。
2. 一台**已经加入你 tailnet** 的内网机器，并在上面能拿到它的 `100.x` 地址：
   `tailscale ip -4`。不需要装 subnet router，也不需要 `--accept-routes`。
3. 一把 Tailscale auth key（Settings → Keys → Generate auth key；一次性或 reusable、非 ephemeral 都可以）。

## 首次部署

```sh
# 1. 建应用和卷（卷挂 /config，存放 magpie 数据 + Tailscale 节点身份）
fly apps create magpie-example --org personal
fly volumes create data --region nrt --size 1 -a magpie-example

# 2. 网页登录密钥 + 公开地址 + 免费 IP
fly secrets set MAGPIE_WEB_KEY=$(openssl rand -hex 16) -a magpie-example
fly secrets set MAGPIE_PUBLIC_URL=https://magpie-example.fly.dev:8443 -a magpie-example
fly ips allocate-v4 --shared -a magpie-example
fly ips allocate-v6 -a magpie-example

# 3. Tailscale auth key：--stage 避免部署前先重启一次机器
fly secrets set TS_AUTHKEY=tskey-auth-xxxxxxxx --stage -a magpie-example

# 4. 部署（会按 fly.toml 用 Dockerfile 构建 linux/amd64 派生镜像）
fly deploy -a magpie-example --now
```

部署后打开：

```
https://magpie-example.fly.dev/?k=<MAGPIE_WEB_KEY>
```

网关地址：

| 兼容 | Base URL |
| --- | --- |
| OpenAI | `https://magpie-example.fly.dev:8443/v1` |
| Anthropic | `https://magpie-example.fly.dev:8443` |

## 让 magpie 用上内网服务

在 magpie 的网页 UI 里添加 provider / 上游地址时，直接填 target 在 tailnet 的地址，例如
`http://100.64.0.10:8080`（如果对端是另一台 magpie，还需要它的网关密钥）。
magpie 发起的请求会经本地路由走 `tailscale0` 出去。

## 验证清单

```sh
# 1. 容器里的 tailscale 已上线并拿到 100.x 地址
fly ssh console -a magpie-example -C "tailscale --socket=/run/tailscale/tailscaled.sock ip -4"

# 2. 容器内能访问内网目标（401 说明对端到达了，只是要密钥）
fly ssh console -a magpie-example -C "curl -sS -m 10 -o /dev/null -w '%{http_code}\n' http://100.64.0.10:8080/"

# 3. 公网入口行为与部署前一致（未带密钥应为 401）
curl -s -o /dev/null -w '%{http_code}\n' https://magpie-example.fly.dev/
curl -s -o /dev/null -w '%{http_code}\n' https://magpie-example.fly.dev:8443/v1/models

# 4. 机器与健康检查
fly machine list -a magpie-example
```

## 注意事项与已知告警

| 项 | 说明 |
| --- | --- |
| auth key 生命周期 | 只有 state 文件不存在时才使用 `TS_AUTHKEY`；首次加入后节点身份存在 `/config/tailscale/tailscaled.state`，重启/部署靠 state 恢复。用完可以 `fly secrets unset TS_AUTHKEY -a magpie-example` |
| 什么时候需要新 key | 卷被销毁重建、在 Tailscale 后台删除了该节点、或 state 被删 |
| 内存 | Tailscale 常驻约 40–80MB。magpie 启动约 120 秒后有 +60MB 尖峰，256MB 机型会周期 OOM，建议 768MB–1024MB |
| DNS | 用 `100.x` IP 访问，不依赖内网域名；不要打开 `--accept-dns` 除非你确认 Fly DNS 仍可用 |
| exit node | 禁止使用，否则默认路由被接管，公网访问会绕道 |
| 已知无害告警 | 日志出现 `health(warnable=router): enabling connmark rules ... iptables` 失败，是 Fly 内核缺 `xt_connmark`；没有用 subnet router/exit node，不影响出站访问 |
| 镜像版本 | `Dockerfile` 用 `:stable`（跟随上游确认的稳定版）；需要完全可复现可在 `FROM` 后固定 digest |
| 首次部署耗时 | 启动约需 1–2 分钟；`fly deploy` 会重建机器（卷保留），公网访问短暂中断 |

## 常用运维

```sh
fly logs -a magpie-example                                    # 日志（tailscale 日志带 [tailscale] 前缀）
fly ssh console -a magpie-example -u nonroot                  # 进容器（ordinary 操作）
fly ssh console -a magpie-example -C "/magpie gateway-key add laptop"   # 建网关密钥（必须 -u nonroot）
fly deploy -a magpie-example                                  # 升级 magpie（自动跟 stable）
fly apps destroy magpie-example                               # 彻底删除
```


## 定时自动升级（可选）

仓库自带 `.github/workflows/weekly-upgrade.yml`：

- 触发：`cron: '0 20 * * 0'`（UTC 周日 20:00 = **UTC+8 周一 04:00**），也支持 Actions 页面 `Run workflow` 手动触发。
- 步骤：checkout → 安装 `flyctl` → `flyctl deploy -a "$FLY_APP" --now -y`。每次都会拉取 `ghcr.io/yetone/magpie:stable` 最新构建并滚动更新（卷保留，Tailscale state 不变）。
- 需要在 GitHub 仓库 Settings → Secrets and variables → Actions 添加：

| Secret | 值 |
| --- | --- |
| `FLY_API_TOKEN` | `fly tokens create deploy -a <app> -x 8760h -n github-actions-weekly`（app 级 deploy token） |
| `FLY_APP` | 你的 Fly app 名（用 secret 保存，避免出现在公开 workflow 与日志里） |

安全设计：

- Action 依赖用完整 commit SHA 固定；`persist-credentials: false`；`permissions: contents: read`；`concurrency` 防并发。
- `flyctl deploy` 输出写入 runner 临时文件：成功只打印 `deploy ok`，失败只打印 `deploy failed; details suppressed`，
  公开日志不出现 app 名、machine/volume ID、镜像 tag/digest 等 Fly 平台信息。
- 仅 `schedule` + `workflow_dispatch` 触发，fork 的 PR 拿不到 secrets。

注意：

- 公开仓库若 60 天没有任何提交活动，GitHub 会自动暂停 schedule；到 Actions 页面重新启用或提交一次即可。
- 每次执行会重建镜像并滚动重启机器，约 2 分钟服务不可用（随后恢复）。
- 不想用 GitHub Actions 时，也可以在本机/常开服务器用 cron 执行同一命令：
  `cd <repo> && fly deploy -a <app> --now -y`。

## 参考

- 上游：https://github.com/yetone/magpie
- Tailscale 静态二进制下载：https://pkgs.tailscale.com/stable/
