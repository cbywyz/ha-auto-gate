#!/bin/sh
# [留档参考，勿直接用] 回家开门检测 v2.1 —— 网关(OpenWrt/OpenWrt) 网桥 FDB 版
#
# ⚠️ 已知致命缺陷：网桥老化时间默认 300 秒（brctl showstp br-lan 可查），
#    手机断开后 FDB 条目要滞留满 300s 才消失。「断开 5 分钟重连」正好卡在边界，
#    全程误判在家。只能当粗信号，不能当离开检测。
#    （当前主方案 ../../gateway/gate_watch.sh 仍然用 FDB，但已解决「IP/MAC
#     写死」问题，并把老化限制写进了文档；短途场景请用 AP 本机 assoclist 方案。）
#
# 保留本版的原因：如果你的检测点能直接看到「端口级」关联事件（如 AP 本机），
# 或把网桥老化时间调小（brctl setageingtime br-lan 30），此思路仍可用。
#
# v1 的教训也在注释里：grep /tmp/dhcp.leases 判在线是错的——DHCP 租期 12h，
# 手机离开后租约不消失，永判在家。

PHONES="AA:BB:CC:DD:EE:01|手机1
AA:BB:CC:DD:EE:02|手机2"
WEBHOOK="http://<IP>:8123/api/webhook/gate_wifi_arrive"
STDIR="/mnt/data/gate_state"     # 按你的网关存储路径改
LOG="/mnt/data/gate_watch.log"
PIDF="/mnt/data/gate_watch.pid"
THRESH=120
LOOP=5

# ---- 单实例保护（pidfile。别用 pgrep -f + kill，会把含脚本路径的远程命令外壳一起杀）----
if [ -f "$PIDF" ] && kill -0 "$(cat "$PIDF" 2>/dev/null)" 2>/dev/null; then
  exit 0
fi
echo $$ > "$PIDF"

mkdir -p "$STDIR"
touch "$LOG"

trim_log() {
  lines=$(wc -l < "$LOG" 2>/dev/null)
  if [ -n "$lines" ] && [ "$lines" -gt 400 ]; then
    tail -n 150 "$LOG" > "$LOG.tmp" && mv "$LOG.tmp" "$LOG"
  fi
}

echo "[$(date '+%F %T')] gate_watch v2.1(FDB) 启动 pid=$$ THRESH=${THRESH}s" >> "$LOG"

while :; do
  now=$(date +%s)
  fdb=$(brctl showmacs br-lan 2>/dev/null)   # busybox 的 bridge fdb show 在部分系统返回空
  echo "$PHONES" | while IFS='|' read -r mac ip name; do
    [ -z "$mac" ] && continue
    state="$STDIR/$mac"
    last=$(cat "$state" 2>/dev/null)
    if echo "$fdb" | grep -qi "$mac"; then
      # 在家：ping 刷 FDB/ARP，防息屏老化（失败不影响判定）
      ping -c 1 -W 1 "$ip" >/dev/null 2>&1
      if [ -z "$last" ]; then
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
  done
  trim_log
  sleep $LOOP
done
