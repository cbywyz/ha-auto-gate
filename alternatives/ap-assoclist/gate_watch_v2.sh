#!/bin/sh
# 回家自动开门检测 · 备选方案：AP 本机 assoclist（延迟最低）
# 仓库: https://github.com/cbywyz/ha-auto-gate
#
# 定位：主方案是 ../../gateway/（网关 FDB + procd），已经实战跑了数月。
#   本方案适合这两种情况：
#     1) AP 支持 `wl -i <iface> assoclist`（梅林/华硕系），想拿到「断开即知、
#        重连即知」的秒级延迟——不受网桥 300s 老化影响，短途出门也能触发；
#     2) 网关的网桥看不到无线客户端（例如 AP 做了 NAT/路由而非桥接）。
#
# 为什么放 AP 本机读 assoclist（演进史，全部实测踩坑）：
#   v0 AP 旧脚本: 只看单频段 + MAC 抄错 → 弃用
#   v1 网关 grep /tmp/dhcp.leases: DHCP 租期 12h，离开租约不消失 → 永判在家
#   v2 网关 arping: AF_PACKET 收不到网桥端口间转发帧，恒 0 回复
#   v2.1 网关 brctl showmacs(FDB): 老化时间 300s，断开后条目滞留 5 分钟，短测误判在家
#   v2.2(本版): AP 本机 `wl -i eth1/eth2 assoclist` —— 驱动级关联列表，
#     断开秒删、重连秒回、无老化延迟、息屏也在。网关纯有线时这是唯一正解。
#
# 用法：改下面的配置 → /jffs/scripts/gate_watch_v2.sh + services-start 自启
#   注意 Windows 传上去要 `tr -d '\r'`，否则 sh 会报错。

# ============ 配置区（改成你自己的） ============
PHONES="AA:BB:CC:DD:EE:01|手机1 AA:BB:CC:DD:EE:02|手机2"
WEBHOOK="http://<IP>:8123/api/webhook/gate_wifi_arrive"
WLIFS="eth1 eth2"     # 梅林: eth1=2.4G eth2=5G；OpenWrt 用 iw dev <iface> station dump 另改
THRESH=120            # 离开多少秒后再次出现才算「回家」
LOOP=5                # 轮询间隔（秒）
# ===============================================

LOG="/tmp/gate_watch.log"
PIDF="/tmp/gate_watch.pid"

# ---- 单实例保护（pidfile，防开机重复拉起）----
if [ -f "$PIDF" ] && kill -0 "$(cat "$PIDF" 2>/dev/null)" 2>/dev/null; then
  exit 0
fi
echo $$ > "$PIDF"
touch "$LOG"

# 日志超 400 行裁到 150 行，防无限增长
trim_log() {
  lines=$(wc -l < "$LOG" 2>/dev/null)
  if [ -n "$lines" ] && [ "$lines" -gt 400 ]; then
    tail -n 150 "$LOG" > "$LOG.tmp" && mv "$LOG.tmp" "$LOG"
  fi
}

# 汇总所有频段的关联列表
dump_assoc() {
  for i in $WLIFS; do
    wl -i "$i" assoclist 2>/dev/null
  done
}

echo "[$(date '+%F %T')] gate_watch v2.2 启动 pid=$$ THRESH=${THRESH}s" >> "$LOG"

while :; do
  now=$(date +%s)
  assoc=$(dump_assoc)
  for line in $PHONES; do
    mac=${line%%|*}
    name=${line#*|}
    state="/tmp/gate_state_$mac"
    last=$(cat "$state" 2>/dev/null)
    if echo "$assoc" | grep -qi "$mac"; then
      if [ -z "$last" ]; then
        # 首次见：只初始化不触发（防脚本重启/开机误开门）
        echo "$now" > "$state"
        echo "[$(date '+%F %T')] $name 首次在线，初始化 lastseen" >> "$LOG"
      else
        gap=$((now - last))
        if [ "$gap" -ge "$THRESH" ]; then
          code=$(curl -s -m5 -o /dev/null -w '%{http_code}' -X POST "$WEBHOOK" \
                 -H 'Content-Type: application/json' \
                 -d "{\"device\":\"$name\",\"mac\":\"$mac\"}")
          echo "[$(date '+%F %T')] $name 离开${gap}s后回家: webhook HTTP:$code" >> "$LOG"
        fi
        echo "$now" > "$state"
      fi
    fi
    # 不在 assoclist = 已断开 WiFi：不刷新 lastseen，累计离开时长
  done
  trim_log
  sleep $LOOP
done
