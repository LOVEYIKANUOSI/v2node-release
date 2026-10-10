# v2node-release

v2node 公开发布资产仓：仅存放安装脚本与 release 二进制资产，供节点自动更新与安装使用（无需认证）。

- 代码仓库：LOVEYIKANUOSI/v2node（私有）
- 面板对接文档：见私有仓 README

## 安装

bash <(curl -Ls https://raw.githubusercontent.com/LOVEYIKANUOSI/v2node-release/main/install.sh)

## netguard：网络失效自动关机哨兵

云厂商（Lightsail 等）在流量耗尽或被上游限制后，可能只保留 SSH、把业务端口的入站
流量整段摘掉。此时实例仍然是 `running` 并计费，但已经无法对外提供服务，等于空跑。
netguard 每分钟探测一次，命中任一判据即执行动作（默认：关机）。

- **判据 A 出站断连** —— 本机彻底出不了网（连续 15 次探测全失败）
- **判据 B 入站业务塌零** —— 出站正常、SSH 也通，但入站字节速率塌到接近 0，
  说明外面一个客户都连不进来（连续 15 次低于 1 MiB/分钟）

### 安装

```bash
bash <(curl -Ls https://raw.githubusercontent.com/LOVEYIKANUOSI/v2node-release/main/install-netguard.sh)
```

常用参数：

| 参数 | 默认 | 说明 |
|---|---|---|
| `--outbound-threshold N` | 15 | 判据 A 连续失败多少次触发 |
| `--inbound-threshold N` | 15 | 判据 B 连续失败多少次触发 |
| `--rx-min-bytes-per-min N` | 1048576 | 判据 B 阈值（字节/分钟） |
| `--action MODE` | poweroff | `poweroff` / `stop-service` / `none` |
| `--purge-v2node yes\|no` | yes | 动作前删除 v2node 数据（不可逆） |
| `--purge-paths "P1 P2"` | /etc/v2node | 要删除的路径 |
| `--dry-run` | — | 演习模式：只记日志不真关机 |
| `--force-config` | — | 用默认配置覆盖已有配置 |
| `--uninstall` | — | 卸载（保留配置与日志） |

```bash
# 演习模式：先确认日志正常，再关掉 dry-run
bash <(curl -Ls .../install-netguard.sh) --dry-run

# 入站静默 30 分钟才动手，且不删数据
bash <(curl -Ls .../install-netguard.sh) --inbound-threshold 30 --purge-v2node no
```

安装后：`netguard.sh status | test | reset | purge`，日志 `/var/log/netguard.log`，
完整说明见 [script/netguard/README.md](script/netguard/README.md)
（安装时同时放到 `/root/netguard-README.md`）。

> 关机后实例变为 `stopped`，需要到控制台或服务商处手动开机；
> 未绑定静态 IP 时公网 IP 可能变化。
