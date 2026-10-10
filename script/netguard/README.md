# netguard —— 网络失效自动关机哨兵

## 它解决什么问题

这台机器被云厂商（AWS Lightsail）掐掉网络后，仍然处于 `running` 状态并计费，
但你完全用不上它。共两种情况：

1. **出站被切断** —— 机器彻底失联，什么都出不去。
2. **只切业务入站** —— 出站完全正常、SSH(22) 也通，但业务端口（UDP 30000）
   的入站被整段摘掉，外部一个客户都连不进来。**2026-10-10 这台机器遇到的
   就是第 2 种**，所以只测「本机能否出网」是判不出来的。

## 判定逻辑

`netguard.timer` 每 **1 分钟**触发一次，两条判据**任意一条满足即执行动作**。

### 判据 A：出站断连（整机失联）

探测三类目标，**任一成功即算在线**：

1. HTTP 204：`cp.cloudflare.com` / `connectivitycheck.gstatic.com`
2. ICMP：`1.1.1.1` / `8.8.8.8` / `223.5.5.5` / `9.9.9.9`（+ IPv6 `2606:4700:4700::1111`）
3. TCP 握手：`1.1.1.1:443` / `8.8.8.8:53`

连续 **60 次**（约 60 分钟）全部失败 → 关机前等 5 秒做二次确认。

### 判据 B：入站业务流量塌零（外部连不进来）

每分钟读取网卡累计入站字节，与上次采样相除得到「入站速率」：

- 速率 **< 1 MiB/分钟**（`1048576` 字节）视为「没有业务入站流量」
- 连续 **60 次**（约 60 分钟）低于阈值 → 关机
- 速率一旦回到阈值以上 → 计数立刻清零

正常跑业务时入站是几十 MB/分钟，被封锁后只剩 DNS 应答和 DHCPv6 的
几 KB/分钟，差三个数量级，所以 1 MiB/分钟 这条线很安全。

### 保护机制

- 开机后 **5 分钟**（`GRACE_SECONDS`）内不做任何判定
- 首次采样没有基线时只记录、不判定
- 网卡计数变小（重启过）时本次跳过，不做错误比较
- 关机前二次确认（判据 A）；判据 B 需要连续 60 分钟才触发

## 文件清单

| 路径 | 作用 |
|---|---|
| `/usr/local/sbin/netguard.sh` | 主脚本（v2） |
| `/etc/default/netguard` | 配置（改完立即生效，无需 restart） |
| `/etc/systemd/system/netguard.service` | 单次探测 |
| `/etc/systemd/system/netguard.timer` | 每分钟触发 |
| `/var/log/netguard.log` | 事件日志（超过 1MB 自动截半轮转） |
| `/run/netguard/fails` | 判据 A 连续失败计数（重启清零） |
| `/run/netguard/biz_fails` | 判据 B 连续失败计数（重启清零） |
| `/run/netguard/last_check` | 最后一次检查的时间与结果（心跳） |
| `/var/lib/netguard/rx_state` | 入站字节采样基线（持久，跨重启保留） |

## 常用命令

```bash
netguard.sh status      # 配置、两条判据的计数、心跳、timer 状态
netguard.sh test        # 逐项探测 + 真实入站流量采样（10 秒）
netguard.sh reset       # 两条判据的计数全部清零（重新开始计时）
netguard.sh purge       # 手动执行清理（删 v2node 数据，不关机）
systemctl list-timers netguard.timer
journalctl -u netguard.service -n 30 --no-pager
tail -n 50 /var/log/netguard.log
```

## 配置项（/etc/default/netguard）

| 项 | 默认 | 说明 |
|---|---|---|
| `ENABLED` | `yes` | `no` = 暂停全部检测 |
| `FAIL_THRESHOLD` | `60` | 判据 A：出站连续失败多少次触发 |
| `BIZ_WATCH` | `yes` | `no` = 关闭判据 B |
| `BIZ_FAIL_THRESHOLD` | `60` | 判据 B：无入站业务连续多少次触发 |
| `BIZ_RX_MIN_BYTES_PER_MIN` | `1048576` | 判据 B 阈值（字节/分钟） |
| `GRACE_SECONDS` | `300` | 开机宽限期 |
| `PURGE_V2NODE` | `yes` | 执行动作前删除 v2node 数据（不可逆） |
| `PURGE_PATHS` | `/etc/v2node` | 要删除的路径（空格分隔；脚本拒绝危险的根路径） |
| `PURGE_SERVICE` | `v2node` | 清理前先停止并禁用的服务 |
| `ACTION` | `poweroff` | `poweroff` / `stop-service` / `none` |
| `STOP_SERVICE` | `v2node` | `ACTION=stop-service` 时停的服务 |
| `DRY_RUN` | `no` | `yes` = 只记日志不真关机（演习用） |
| `PROBE_IPV6` | `yes` | `no` = 忽略 IPv6，只看 IPv4 |

> 配置文件的赋值**优先于**环境变量。需要临时覆盖时用
> `NETGUARD_CONF=/dev/null VAR=... netguard.sh run`。

## 2026-10-10 本次故障实录

外部完全连不上，但脚本（v1）判定"在线"没关机。实测结论：

| 检查项 | 结果 |
|---|---|
| 服务器出站（HTTP/ICMP/TCP） | 全部正常 |
| 从外部 TCP 22 | OPEN 0.08s |
| 从外部 TCP 30000 / 443 | TIMEOUT（无响应，不是 RST） |
| 从外部 UDP 30000 / 443 | 全部无响应 |
| 服务端 60 秒抓包 | 我的探测包**一个都没到**，52 个包全是出站流量 |
| 入站 UDP 增量 | **0**（`Udp InDatagrams` 前后一致） |
| 网卡入站速率 | 7.6~28 KB/分钟（正常应为几十 MB/分钟） |

→ 结论：**入站只剩 22 端口，业务端口在云防火墙层被摘掉**。据此新增判据 B。

## 注意事项

1. **关机后不会自动开机**：需要到 Lightsail 控制台、或联系卖你机器的第三方手动启动。
2. **公网 IP 可能变化**：实例停止后未绑定静态 IP 的话重启会拿到新 IP。
   这个节点有 1603 个用户（面板节点 229 / 30000 端口），IP 变了要同步改配置。
   想避免就先绑定静态 IP。
3. **判据 B 的语义是「没有业务入站流量就关机」**：对 1600+ 用户的节点，
   持续 60 分钟零入站流量意味着业务已经死了，但理论上也包含「真的完全没人在用」
   这种情形。如果不希望这种可能，把 `BIZ_WATCH` 设为 `no`。
4. **只有 `systemctl poweroff` 这一行没有实机验证过**（执行了机器就关了，
   且没有 API 权限把它开回来），其余逻辑路径均已实测。

## 临时停用 / 彻底卸载

```bash
# 只关判据 B（保留出站断连保护）
sed -i 's/^BIZ_WATCH=.*/BIZ_WATCH=no/' /etc/default/netguard

# 全部暂停
sed -i 's/^ENABLED=.*/ENABLED=no/' /etc/default/netguard

# 彻底卸载
systemctl disable --now netguard.timer
rm -f /etc/systemd/system/netguard.service /etc/systemd/system/netguard.timer
rm -f /usr/local/sbin/netguard.sh /etc/default/netguard
rm -rf /run/netguard /var/lib/netguard
systemctl daemon-reload
```
