# HA 自动回家开门（Auto Gate Opener for Home Assistant）

![部署架构图](images/architecture.svg)

回家 WiFi 自动感知 → 网关判定 → webhook 通知 HA → 点动锁开门 → 门没推开每 5 秒重试（最多 5 次）→ 门磁检测到推开立即停止 → 受总开关控制的消息通知。

本项目沉淀了从 0 到稳定运行的**完整踩坑过程**。当前主方案：**检测器跑在网关（OpenWrt），procd 托管 + crontab 兜底；网关自带双频 WiFi 与桥接 AP 同在 `br-lan`，由桥口反查真实 SSID**，适用于「网关 + 桥接 AP」的家庭 / 小厂网络。

> 仓库内所有 IP、MAC、hostname、SSID、设备型号、实体名与通知目标均为**占位符**，真实值请在本地配置填写，不要提交。

---

## 一、架构与完整流程

```text
手机出门（WiFi 断开）
   │  br-lan 的 FDB 条目按老化时间变旧（age 递增，桥表默认 300s）
   ▼
gate_watch.sh（跑在网关，每 5s 轮询 brctl showmacs br-lan）
   │  age >= 45s 且 ping 不通 → 冻结 lastseen，开始累计「离开时长」
   │  状态文件按「人」命名，随机 MAC 变化也不丢离开时长
   ▼
手机回家（WiFi 重连，可能在网关自带 2.4G/5G 或桥接 AP 上）
   │  FDB 条目重新出现，age < 45s
   ▼
离开 ≥ 120s ？ ──否──> 只刷新 lastseen，不动作
   │是
   ▼
wifi_by_port()：FDB 端口 → 桥口本地 MAC → iw dev addr → 真实 SSID
   ▼
POST http://<HA_HOST>:8123/api/webhook/gate_wifi_arrive
   JSON: {"device":"手机2","mac":"AA:BB:CC:DD:EE:02","ssid":"<SSID_5G>"}
   ▼
HA 自动化 gate_wifi_arrive_webhook（local_only: true）
   条件：300s 冷却 + 门磁 off（门关着）+ GPS 链路 60s 去重
   ▼
repeat (until-only):
   ├─ 点动脉冲锁开门（switch.turn_on，脉冲后自动回锁）
   ├─ delay 5s
   └─ until: repeat.index >= 5 or 门磁 on（推开立即停止）
   ▼
delay 8s → 通知总开关 on → 开门通知开关 on → 消息推送
   （动态显示触发手机、真实连接 SSID、大门与电灯状态）
```

另有 **GPS 围栏兜底链路** `gate_geo_wifi_auto_open`：手机进入「家」半径 50m 且 60s 内 webhook 未触发时走同一重试块；两条链路互相 60s 去重，不重复开门。

### 涉及设备 / 组件

| 组件 | 角色 | 说明 |
|---|---|---|
| 网关（OpenWrt） | 检测器宿主 + `br-lan` 网桥 | 自带双频 WiFi 与桥接 AP 均桥入 `br-lan`，客户端 MAC 都在同一张 FDB 里；HA 可以是同机容器，也可以是独立的 NAS / 小主机 |
| 桥接 AP（可多台） | 扩展 WiFi 覆盖 | 只要桥接（非 NAT）到网关，客户端就会被网关 FDB 看见；数量和品牌不限 |
| 点动脉冲锁（开关控制） | 开门执行器 | `switch.turn_on` 释放约 0.4~2 秒脉冲开锁，不推门自动回锁 |
| 门磁传感器 | 门状态唯一真相 | 推开=on，闭合=off（个别设备极性相反，见第五节「门磁极性」） |
| 手机 ×N | 在家感知对象 | 静态 MAC、`DYN_HOSTS` DHCP hostname 自动跟随、`FALLBACK` 兜底三层识别；支持随机 MAC |
| HA webhook | 网关 → HA 指令通道 | `/api/webhook/gate_wifi_arrive`，无需 token，务必 `local_only: true` |

> 适配：只要检测点能拿到二层关联信息（OpenWrt `brctl showmacs` / `iw dev <iface> station dump`，梅林 `wl -i <iface> assoclist`），逻辑可直接移植。

---

## 二、演进史：每一版死在哪

### v0 · AP 旧脚本
- **坑 1**：只监听 5G 单频段，手机连 2.4G 就失明。
- **坑 2**：脚本里手机的 MAC/IP 写错，永远检测不到。
- 教训：**双频都要查；MAC 必须实地核对，不能凭记忆。**

### v1 · 网关读 DHCP 租约（`/tmp/dhcp.leases`）
- **死因**：DHCP 租期默认 **12 小时**。手机断开 5 分钟重连，租约纹丝不动 → 永远认为「在家」→ 从不触发。
- 教训：**租约是「发过 IP」的记录，不是「在线」的信号。**

### v2 · 网关 arping 主动探测
- **死因**：`AF_PACKET` 套接字**收不到网桥端口间转发的帧**。手机明明在线（ping 通、`ip neigh` 正常），arping 恒 0 回复。
- 教训：**在网桥设备上做二层探测，包套接字只能看到「发给/发自本机」的帧。**

### v2.1 · 网桥 FDB（`brctl showmacs`，历史脚本见 `history/`）
- **思路成立**：FDB 条目跟关联走，连着就在表（息屏也在），断开后消失。
- 但踩了三个坑：
  1. `bridge fdb show` 在部分 OpenWrt 上返回空（busybox 行为），只能用 `brctl showmacs`；
  2. 网桥老化时间默认 **300 秒**，短途出门（<5 分钟）可能不触发；
  3. 部署新版前必须清旧状态文件：旧检测器失效期间 lastseen 冻结，新脚本上线会把冻结时长误算成「离开」，**上线即误触发真开门**（实测真开过一次门）。

### v2.2 · FDB + MAC 唯一身份 + IP 运行时解析
- **真正打垮 v2.1 的不是 FDB，而是写死的 IP 和 MAC**：
  - 手机换 IP（DHCP 重新分配）后，保活 ping 打空；
  - 手机开了随机 MAC（或换机）后，桥表里根本没有这个 MAC —— **检测静默失效，日志一条不动，面板上还显示「在线、信号满格」**，肉眼完全看不出问题，可能几天都不开门。
- v2.2 修法：
  1. `PHONES` 只写 MAC + 名字，检测只按 MAC grep 桥表；
  2. IP 每轮实时解析（`dhcp.leases` → 退 `ip neigh`），只用于保活 ping，解析不到就跳过；
  3. 启动时把 lastseen 初始化为当前时间，防重启误开门；
  4. 交给 **procd 托管**，进程死了自动拉起（后台裸 `&` 的进程实测会莫名死掉）。

### v2.3 · 用 FDB 的 `age` 字段修「短途出门不开门」
- **现象**：手机出门几分钟就回来，桥表条目还在（老化 300s），脚本每轮都把它当「在线」刷新 lastseen，gap 永远是 0 → **一次都不会触发**。日志里一条不动，看起来像「没检测到」。
- **修法**：`brctl showmacs` 每行最后一列就是 `age`（该 MAC 距上次被桥看到多少秒）。只把 `age < 45s` 当「真在线」，age 超了就冻结 lastseen，让离开时长正常累计。
- **防误判**：age 大了但 `ping` 还通（息屏/省电不发包）时仍算在线，避免手机睡一觉就把门开了。
- **效果**：真实离开约 **2 分 45 秒**（45s 判定 + 120s THRESH）以上再回来即开门；以前要离开 **7 分钟**（300s 老化 + 120s）才可能触发。
- **不用改全局老化时间**：`brctl setageingtime` 影响整张转发表，改脚本里的 age 判断影响面最小。
- 同时新增上线/下线日志（`已连上 WiFi` / `离开 WiFi`），排查能直接看时间轴。

### v2.4 · 随机 MAC 跟随 + 桥口 SSID 反查 + 双链路去重（✅ 当前主方案）
- **随机 MAC 问题**：部分手机 WiFi 使用随机 MAC 且周期性变化，写死在 `PHONES` 里的 MAC 一变，脚本彻底失明（日志里连「已连上」都没有）。
- **三点修法**：
  1. `DYN_HOSTS="hostname|显示名"`：每轮从 `/tmp/dhcp.leases` 第 4 列按 hostname 取当前 MAC，自动跟随；`FALLBACK` 兜底 MAC 应对租约被清空/刚重启；
  2. 状态文件从「按 MAC」改为**按「人」命名**（`gate_state/<显示名>`），并额外记录 `.mac_<显示名>`，MAC 变更写日志「已自动跟随」，离开时长不丢；
  3. 三层来源按「人」去重：`PHONES` → `resolve_dyn` → `FALLBACK`，动态优先于兜底。
- **网关自带 WiFi 纳入链路**：`wifi_by_port()` 从 FDB 端口取桥口本地 MAC（`age=yes` 行），与 `iw dev` 的 `addr` 对齐反查 SSID；本机双频与桥接 AP 都在 `br-lan`，无需额外探针。有线/下级 AP 口标为「下级AP/有线」。webhook 载荷带 `ssid`，HA 通知动态显示真实连接 WiFi。
- **HA 侧同步大修**：
  - 通知前检查的两个 `input_boolean` 必须用**注册表真实实体 ID**——中文名称会被 HA 拼音化为中文实体 ID，按英文猜测名会永远不满足条件（本次修了 35 处旧引用并打开总开关）；
  - GPS 兜底自动化清理两条**必假条件**（空 `value_template`、失效的手机端 `sensor.*_wi_fi_bssid`），WiFi 判定彻底交给网关；
  - 两条自动化互加 60s 去重，GPS 通知文案不再引用不存在的 WiFi 连接传感器；
  - procd `START=95`、`respawn 3600 5 0` + crontab `*/5` 兜底拉起 + pidfile 单实例保护。

### 备选 · AP 本机 assoclist（`alternatives/ap-assoclist/`）
- `wl -i <iface> assoclist` 是驱动级关联列表：**断开秒删、重连秒回、无老化、息屏也在**。
- 适用：想要短途秒级检测，或网关的网桥看不到无线客户端（AP 做了 NAT）。
- 代价：只覆盖这一台 AP；多 AP 时要每台都跑，或改用网桥 FDB 方案。

---

## 三、关键设计

1. **身份三层兜底，地址只是临时坐标** —— 静态 MAC + DHCP hostname 动态跟随 + FALLBACK，代码里不允许出现写死的 IP。
2. **状态按「人」不按 MAC** —— 随机 MAC 变化时离开时长不丢，MAC 变更写日志可追溯。
3. **启动初始化防误开门** —— 每次启动把每台手机 lastseen 刷成 now，宁可不触发也不能误开。
4. **单实例保护** —— pidfile + `kill -0`，重复拉起直接退出，procd 与 crontab 可共存。
5. **双保险托管** —— procd `START=95` + `respawn 3600 5 0`，外加 crontab `*/5` 兜底。
6. **失败可观测** —— 每条触发都写日志（含 HTTP 码、MAC 变更、上下线），排查只看日志即可。
7. **双链路去重** —— webhook 主链路与 GPS 兜底互相 60s 去重，门磁是唯一真相。

---

## 四、部署（网关版）

### 1. 上传脚本
```sh
# 持久分区（按你的机器改，例如 /mnt/data 或 /overlay）
scp gateway/gate_watch.sh <USER>@<GATEWAY_HOST>:/mnt/data/gate_watch.sh
ssh <USER>@<GATEWAY_HOST> 'chmod 755 /mnt/data/gate_watch.sh'
```

> Windows 传输注意 CRLF：`tr -d '\r' < gate_watch.sh > /tmp/gw.sh && mv /tmp/gw.sh /mnt/data/gate_watch.sh`
> 或用 `sftp.put()`（二进制安全）；**不要**用 `echo '<base64>' | base64 -d`（busybox 下 stdin 可能丢，解码出 0 字节）。

### 2. 改配置
```sh
PHONES="AA:BB:CC:DD:EE:01|手机1"
DYN_HOSTS="<DYNAMIC_HOSTNAME>|手机2"   # 从 /tmp/dhcp.leases 第 4 列核对 hostname
FALLBACK="AA:BB:CC:DD:EE:02|手机2"
WEBHOOK="http://<HA_HOST>:8123/api/webhook/gate_wifi_arrive"
THRESH=120      # 离开多少秒后再次出现才算「回家」
LOOP=5          # 轮询间隔（秒）
```

### 3. 安装 procd 服务 + crontab 兜底
```sh
cp gateway/gate_watch.init /etc/init.d/gate_watch
chmod +x /etc/init.d/gate_watch
/etc/init.d/gate_watch enable      # 生成 /etc/rc.d/S95gate_watch
/etc/init.d/gate_watch start
/etc/init.d/gate_watch status      # 应输出 running

# crontab -e 追加（兜底拉起，pidfile 会挡住重复实例）
*/5 * * * * /mnt/data/gate_watch.sh >/dev/null 2>&1 &
```

### 4. 注释 rc.local / 旧启动行（二选一，别同时开两套机制）
```sh
sed -i 's|^/mnt/data/gate_watch.sh|#&|' /etc/rc.local
```

### 5. 验证
```sh
ps w | grep '[g]ate_watch'                 # 单实例在跑（括号写法，原因见第六节）
cat /mnt/data/gate_watch.pid
tail -5 /mnt/data/gate_watch.log           # 应有「gate_watch v2.4 启动」
ls -la /mnt/data/gate_state/               # 每个「人」一个 lastseen 文件，在线时持续刷新
# 桥口 SSID 反查自检
brctl showmacs br-lan | head -8
iw dev
```

---

## 五、HA 侧自动化

`home-assistant/automation-retry-block.yaml`（webhook 主链路）与 `home-assistant/automation-gps-fallback.yaml`（GPS 兜底）是脱敏后的完整样板。

### 三个必踩的坑
1. **`repeat` 的 `count` / `while` / `until` 互斥**：同写报 `two or more values in the same group of exclusion 'repeat'`，整条自动化变 unavailable。「最多 N 次 + 提前退出」= **只写 `until`，用 `repeat.index` 限次**。
2. **`automation/reload` 返回 200 不代表生效**：行为不变就 `docker restart homeassistant`；热重载务必走 REST `POST /api/services/automation/reload`（WebSocket `automation/reload` 会报 `unknown_command`）。
3. **改了自动化 `id` 后实体名不跟着改**：判断新配置是否加载，看实体的 `attributes.id`（真 id），别看 entity_id。

### 另两个隐蔽坑（v2.4 实测）
4. **中文名称的 `input_boolean` 实体 ID 会被拼音化**：`.storage/input_boolean` 里的 `id` 是英文，但 `core.entity_registry` 里可能注册成中文拼音实体 ID。按英文猜测名写条件 → 条件永远不满足、通知永远不发。**以 `/api/states` 实际存在的实体 ID 为准**。
5. **必假条件不会报错，只让自动化静默失效**：空的 `value_template: ''`、换了网关后不再更新的 `sensor.*_wi_fi_bssid` 条件都会让整条自动化永远不动作。逐条检查 `condition`，把 WiFi 判定统一交给网关。

### 门磁极性
不同厂商/集成极性可能相反（有的 `on=门开`，有的 `contact:true=门关` → HA 显示 `off`）。上线前手动开关门看 HA 状态，再决定条件写 `on` 还是 `off`。

### webhook 只允许内网（强烈建议）
HA 2024+ 的 webhook 触发器支持 `local_only: true`，可挡掉公网直连（Cloudflare 隧道等）。样板默认开启；若来源经反代必须放开，请配 IP 白名单。

---

## 六、安全部署与排障手册（血泪版）

### 部署铁律
1. **先备份**：`cp gate_watch.sh gate_watch.sh.bak-$(date +%m%d)`；同时备份 HA `automations.yaml`。
2. **先写临时文件，校验后再 `mv`**：md5 必须和本地一致。直接 `> 目标文件` 在传输失败时会把线上脚本**清成 0 字节**（真的发生过）。
3. **传输用 SFTP**，不要 `echo|base64`（paramiko/busybox 组合下 stdin 会丢，解码出 0 字节）。
4. **上线前跑 `sh -n`** 语法检查；HA YAML 改完先 `yaml.safe_load` 校验，并注意保留原文件换行风格（CRLF 文件别写成 LF 混合）。

### Paramiko / SSH 连路由器的坑
- **连接后第一条命令的输出会丢**：先发 `echo READY` 预热再执行真正的命令。
- **绝对不要写** `for p in /proc/*; do grep 'xxx.sh' $p/cmdline && kill ...; done`：
  SSH 命令行自身就含有该字符串，**循环会把自己的 shell 杀掉**，后面的 rm/start 根本不执行（发生过，表现为「命令静默无输出」）。用 `ps w | grep '[g]ate_watch'` 括号写法。

### `ps` 里出现两个同名进程别慌
脚本主循环里的 `echo "$PHONES" | while ...` 会每轮产生**瞬时子 shell**（argv 继承父进程），`ps` 快照看着像双实例，秒级自消。判断真假双实例看 **pidfile / 日志启动条数 / 状态文件刷新**。

### 免真开门的 dry-run 验证法
把脚本复制一份，改掉四处再跑：
```sh
mkdir -p /tmp/gw_dry/state
sed -e 's|/mnt/data/gate_state|/tmp/gw_dry/state|' \
    -e 's|/mnt/data/gate_watch.log|/tmp/gw_dry/dry.log|' \
    -e 's|/mnt/data/gate_watch.pid|/tmp/gw_dry/dry.pid|' \
    -e 's|http://<HA_HOST>:8123/api/webhook/gate_wifi_arrive|http://127.0.0.1:9/no_op|' \
    /mnt/data/gate_watch.sh > /tmp/gw_dry/dry.sh
sh /tmp/gw_dry/dry.sh &     # 先启动（初始化块会把 lastseen 刷成 now）
sleep 2
echo $(( $(date +%s) - 300 )) > '/tmp/gw_dry/state/手机1'   # 再回填「离开300秒」
sleep 8
grep '离开' /tmp/gw_dry/dry.log   # 期望：离开305s后回家: webhook HTTP:000
```
`127.0.0.1:9` 是丢弃端口 → `HTTP:000` 说明调用路径走到了、但不会真开门。**顺序必须「先启动再回填」**，否则初始化块会覆盖。

### 核对真实 MAC / hostname / IP（三源对照）
```sh
grep -i 'AA:BB' /tmp/dhcp.leases          # 租约：MAC → IP → 主机名
brctl showmacs br-lan | grep -i 'AA:BB'   # 桥表：当前确实在线 + age
```
三方一致才算数。只信一个都可能被缓存骗（DHCP 租约 12h、桥表有老化）。随机 MAC 手机以 hostname 为准，实地确认租约第 4 列。

---

## 七、验证清单

- [ ] `/etc/init.d/gate_watch status` = running
- [ ] `ps w | grep '[g]ate_watch'` 只有一个真实实例
- [ ] 日志有 `gate_watch v2.4 启动`
- [ ] `gate_state` 下每个「人」的 lastseen 在线时持续递增
- [ ] `brctl showmacs br-lan` 能 grep 到每个静态 MAC；`resolve_dyn` 能取到动态 hostname 的当前 MAC
- [ ] `wifi_by_port` 对网关自带 2.4G / 5G 端口返回正确 SSID
- [ ] dry-run：`离开≥120s后回家: webhook HTTP:000`
- [ ] HA 两条自动化 `state=on`，通知总开关 `on`，模板渲染含真实 SSID
- [ ] 真人测试：关 WiFi ≥2 分钟 → 重连 → 门开；重试中推门 → 停止
- [ ] 重启网关后服务自动起来（`init.d status` + 日志新启动条 + crontab 兜底）

---

## 八、参数调优

| 参数 | 默认 | 说明 |
|---|---|---|
| `THRESH` | 120 | 离开多少秒后重新出现才算「回家」。太短易误触发（倒垃圾），太长回家等得久 |
| `LOOP` | 5 | 轮询间隔（秒），`brctl showmacs` 开销极小 |
| FDB `age` 阈值 | 45 | 脚本内硬编码；`age < 45` 才算真在线，配合 ping 保活防息屏误判 |
| HA 冷却 | 300 | 防重复开门间隔；两条链路互去重 60s |
| 重试次数 / 间隔 | 5 次 / 5s | `repeat until-only` + `repeat.index >= 5` |
| 网桥老化 | 300 | 一般无需改；`brctl setageingtime br-lan 30` 可缩短短途检测（改小留意误判） |

---

## 九、安全注意事项

- **HA webhook 无鉴权**：脚本走内网地址。若 HA 暴露公网，务必 `local_only: true` 或用反代挡掉 `/api/webhook/gate_wifi_arrive`。
- **不要把真实 IP / MAC / hostname / SSID / 通知群 ID 提交到公开仓库**；本仓库全部为占位符。
- 上线前务必 dry-run；旧状态文件在检测器长时间停机后要清理或确认初始化逻辑，防上线即误开门。

---

## 十、变更记录

- **2026-12-30**：v2.4 公开版重建 —— 补充 `DYN_HOSTS` 随机 MAC 自动跟随 + `FALLBACK` 兜底、状态按「人」命名与 MAC 变更日志、`wifi_by_port()` 桥口反查 SSID 且 webhook 带 `ssid`、procd `START=95` + `respawn 3600 5 0` + crontab 兜底；HA 侧 35 处通知总开关实体引用修复、GPS 必假条件清理、双链路 60s 去重、通知动态显示真实 SSID；新增部署架构图与教程互推；全仓脱敏重建。
- **2026-10-27**：v2.3 —— 用 FDB `age` 字段修「短途出门不开门」（300s 老化把 3 分钟离开吞掉）；新增上下线日志。
- **2026-10-21**：主方案切换为「网关 FDB + procd 托管」v2.2（MAC 唯一身份、IP 运行时解析、真实路径）；AP assoclist 版降为 `alternatives/`；新增部署/排障/验证手册；目录重排。
- **2026-10-01**：首版（AP assoclist v2.2），含完整演进史与 HA 三个坑。
- **验证 2026-10-20**：dry-run 两机均正确触发（`离开305s后回家 HTTP:000`，丢弃端口）；线上 v2.2 稳定运行，单实例 + procd 托管；真人开门链路持续可用（webhook HTTP 200）。
- **验证 2026-10-01**：模拟 + 真人实测通过（webhook 1 秒触发，重试约 18 秒，推门即停）。

---

## 目录结构

```text
ha-auto-gate/
├── README.md                                  # 本文件（方案 + 演进史 + 部署排障）
├── images/
│   └── architecture.svg                       # 部署架构图
├── gateway/
│   ├── gate_watch.sh                          # 主方案：FDB v2.4（随机 MAC 跟随 + SSID 反查）
│   └── gate_watch.init                        # procd 托管（S95 + respawn）
├── home-assistant/
│   ├── automation-retry-block.yaml            # webhook 主链路（门磁 + 冷却 + 重试块 + 通知）
│   └── automation-gps-fallback.yaml           # GPS 围栏兜底（已清理必假条件）
├── alternatives/ap-assoclist/
│   └── gate_watch_v2.sh                       # 备选：AP 本机 assoclist（秒级，无老化）
└── history/
    └── v2.1-fdb-static-mac.sh                 # 历史 v2.1（IP/MAC 写死，勿直接用）
```

## 相关教程 · 互推

- [ipzan-ha-checkin](https://github.com/cbywyz/ipzan-ha-checkin) — 品赞每周金币签到 + 出口 IP 白名单自动同步 · Home Assistant 完整部署教程（含面板配图、架构图与操作记录）
- [ha-qqmusic-checkin](https://github.com/cbywyz/ha-qqmusic-checkin) — QQ 音乐超级会员福利站每日签到 · Home Assistant 完整部署教程
- [ha-midea-hualing-ac](https://github.com/cbywyz/ha-midea-hualing-ac) — Home Assistant 接入美的 / 华凌空调完整教程
- [ha-hualing-fan-broadlink](https://github.com/cbywyz/ha-hualing-fan-broadlink) — Home Assistant 接入华凌风扇：红外学码 + 遥控面板 + 编码库
- [gree-yapqf-broadlink-smartir](https://github.com/cbywyz/gree-yapqf-broadlink-smartir) — 格力空调 + 博联 RM Mini 3 + Home Assistant SmartIR 完整部署教程
- [ha-tv-kids-lock](https://github.com/cbywyz/ha-tv-kids-lock) — 电视家长管控：音量上限锁、信号源锁、儿童观看定时与配额
- [phicomm-aircat-m1](https://github.com/cbywyz/phicomm-aircat-m1) — 斐讯悟空 M1 空气检测器 Home Assistant 本地复活集成
- [phicomm-t1-android-tv](https://github.com/cbywyz/phicomm-t1-android-tv) — 斐讯 T1 盒子接入 Home Assistant：ADB 遥控与中文输入
- [hisense-vidaa-tv-optimize](https://github.com/cbywyz/hisense-vidaa-tv-optimize) — 海信 VIDAA 电视优化实录：开启 ADB、去广告、桌面与性能调优
- [jdcloud-re-sp-01b-flash](https://github.com/cbywyz/jdcloud-re-sp-01b-flash) — 京东云无线宝一代刷官方 OpenWrt 并设为 AP 中继模式教程
- [jdcloud-nezha-ax3000-rescue](https://github.com/cbywyz/jdcloud-nezha-ax3000-rescue) — 京东云 AX3000 刷机变砖与救砖完整实录
- [tmall-genie-cc7-flash](https://github.com/cbywyz/tmall-genie-cc7-flash) — 天猫精灵 CC7 刷机全流程：BROM、解锁、分区备份与精简
