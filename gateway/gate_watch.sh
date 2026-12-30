#!/bin/sh
# 回家自动开门 · 网关 FDB 检测 v2.4
#
# v2.4 修「随机 MAC 手机失配」：
#   部分手机 WiFi MAC 是随机化的，且会周期性变化。写死在 PHONES 里的 MAC
#   一旦变化，脚本就完全看不见这台手机（日志里连「已连上」都没有）。
#   现在改为「按 DHCP hostname 自动跟随」：租约里该 hostname 用哪个 MAC
#   就认哪个，并把 lastseen 状态文件从「按 MAC」改成「按人（name）」，
#   MAC 换了也不丢离开时长，换 MAC 后第一次回家照样能触发开门。
#   MAC 变更会写日志，方便追溯。
#
# 同时新增：webhook 载荷带 ssid，由 wifi_by_port() 按 FDB 桥口反查无线 SSID。
#   本机自带 WiFi 与桥接 AP 都在同一张 br-lan 里，桥口本地 MAC 与 iw dev
#   的 addr 对齐即可反查 SSID；有线/下级 AP 口统一标为「下级AP/有线」。
#
# 检测原理：网桥 FDB 表（brctl showmacs br-lan）。手机连着就在表里（息屏/doze 也在），
#   断开后条目老化，age 字段 >=45s 视为早断了（脚本每 5s ping 一次保活，在线时 age <10s）。
#
# 单实例保护：pidfile。

PHONES="AA:BB:CC:DD:EE:01|手机1"
# 按 DHCP hostname 自动跟随的手机：hostname|显示名（大小写敏感，取租约第 4 列）
DYN_HOSTS="<DYNAMIC_HOSTNAME>|手机2"
# 兜底 MAC：租约为空（刚清过租约/刚重启）时仍能认出这台手机
FALLBACK="AA:BB:CC:DD:EE:02|手机2"

WEBHOOK="http://<HA_HOST>:8123/api/webhook/gate_wifi_arrive"
STDIR="/mnt/data/gate_state"
LOG="/mnt/data/gate_watch.log"
PIDF="/mnt/data/gate_watch.pid"
THRESH=120      # 离开多少秒后再次出现才算「回家」
LOOP=5          # 轮询间隔（秒）

# ---- 单实例保护 ----
if [ -f "$PIDF" ] && kill -0 "$(cat "$PIDF" 2>/dev/null)" 2>/dev/null; then
  exit 0
fi
echo $$ > "$PIDF"

mkdir -p "$STDIR"
touch "$LOG"

# 启动时把每台手机 lastseen 初始化为当前时间，避免旧状态/路由重启误判而误开门
_init_now=$(date +%s)
for _ent in $PHONES $FALLBACK; do
  _n=${_ent#*|}
  [ -f "$STDIR/$_n" ] || echo "$_init_now" > "$STDIR/$_n"
done
for _ent in $DYN_HOSTS; do
  _n=${_ent#*|}
  [ -f "$STDIR/$_n" ] || echo "$_init_now" > "$STDIR/$_n"
done

# 日志超 400 行裁到 150 行，防无限增长
trim_log() {
  lines=$(wc -l < "$LOG" 2>/dev/null)
  if [ -n "$lines" ] && [ "$lines" -gt 400 ]; then
    tail -n 150 "$LOG" > "$LOG.tmp" && mv "$LOG.tmp" "$LOG"
  fi
}

# 按 MAC 实时解析 IP（仅保活 ping 用；解析不到返回空，不影响开门判定）
resolve_ip() {
  _m="$1"
  _ip=$(grep -i " $_m " /tmp/dhcp.leases 2>/dev/null | awk '{print $3}' | tail -1)
  if [ -z "$_ip" ]; then
    _ip=$(ip neigh 2>/dev/null | grep -i "$_m" | awk '{print $1}' | head -1)
  fi
  echo "$_ip"
}

# 按 hostname 从 DHCP 租约里取当前 MAC（随机 MAC 自动跟随）
resolve_dyn() {
  for _ent in $DYN_HOSTS; do
    _h=${_ent%%|*}
    _n=${_ent#*|}
    _m=$(awk -v h="$_h" '$4==h {print $2}' /tmp/dhcp.leases 2>/dev/null | tail -1)
    [ -n "$_m" ] && echo "$_m|$_n"
  done
}

# 按 FDB 端口号反查无线 SSID（桥口本地 MAC 与 iw dev 的 addr 对齐；有线口标为下级AP/有线）
wifi_by_port() {
  _p="$1"
  _bmac=$(brctl showmacs br-lan 2>/dev/null | awk -v p="$_p" '$1==p && $3=="yes" {print $2; exit}')
  if [ -z "$_bmac" ]; then echo "下级AP/有线"; return; fi
  _ssid=$(iw dev 2>/dev/null | awk -v m="$_bmac" '
    /Interface/ {iface=$2}
    /addr/ {addr=$2}
    /ssid/ {if (addr==m) print $2}
  ' | head -n1)
  [ -n "$_ssid" ] && echo "$_ssid" || echo "下级AP/有线"
}

echo "[$(date '+%F %T')] gate_watch v2.4 启动 pid=$$ THRESH=${THRESH}s" >> "$LOG"

while :; do
  now=$(date +%s)
  fdb=$(brctl showmacs br-lan 2>/dev/null)
  # 静态 MAC + 动态 hostname 跟随 + 兜底，按「人」去重（先出现的优先，动态优先于兜底）
  devs=$({ echo "$PHONES"; resolve_dyn; echo "$FALLBACK"; } | awk -F'|' 'NF==2 && !seen[$2]++')
  echo "$devs" | while IFS='|' read -r mac name; do
    [ -z "$mac" ] && continue
    state="$STDIR/$name"
    last=$(cat "$state" 2>/dev/null)
    pres="$STDIR/.pres_$name"
    macf="$STDIR/.mac_$name"

    # MAC 变化追踪（随机 MAC 换了就记一笔，别再无感失配）
    oldmac=$(cat "$macf" 2>/dev/null)
    if [ "$oldmac" != "$mac" ]; then
      echo "$mac" > "$macf"
      if [ -n "$oldmac" ]; then
        echo "[$(date '+%F %T')] $name MAC 变更 $oldmac -> $mac（已自动跟随）" >> "$LOG"
      fi
    fi

    line=$(echo "$fdb" | grep -i "$mac" | head -n1)
    if [ -n "$line" ]; then
      # age = 该 MAC 最后一次被桥看到距今多少秒（桥表老化 300s）
      age=$(echo "$line" | awk '{print $NF}')
      ip=$(resolve_ip "$mac")
      fresh=$(awk -v a="$age" 'BEGIN{ if (a+0 < 45) print 1; else print 0 }')
      if [ "$fresh" = "0" ] && [ -n "$ip" ] && ping -c 1 -W 1 "$ip" >/dev/null 2>&1; then
        # 桥表条目老了但 ping 还通：只是息屏/省电不发包，不算离开
        fresh=1
      fi
      if [ "$fresh" = "1" ]; then
        # 在线：顺手 ping 一下刷新 FDB/ARP，防息屏老化（失败不影响判定）
        [ -n "$ip" ] && ping -c 1 -W 1 "$ip" >/dev/null 2>&1
        [ -f "$pres" ] || { touch "$pres"; echo "[$(date '+%F %T')] $name 已连上 WiFi（MAC $mac）" >> "$LOG"; }
        if [ -z "$last" ]; then
          # 首次见：只初始化不触发（防脚本重启误开门）
          echo "$now" > "$state"
          echo "[$(date '+%F %T')] $name 首次在线，初始化 lastseen" >> "$LOG"
        else
          gap=$((now - last))
          if [ "$gap" -ge "$THRESH" ]; then
            ssid=$(wifi_by_port "$(echo "$line" | awk '{print $1}')")
            code=$(curl -s -m5 -o /dev/null -w '%{http_code}' -X POST "$WEBHOOK" \
                   -H 'Content-Type: application/json' \
                   -d "{\"device\":\"$name\",\"mac\":\"$mac\",\"ssid\":\"$ssid\"}")
            echo "[$(date '+%F %T')] $name 离开${gap}s后回家: webhook HTTP:$code" >> "$LOG"
          fi
          echo "$now" > "$state"
        fi
      else
        # 条目还在但 age 已很长：手机其实早断了，冻结 lastseen 累计离开时长
        [ -f "$pres" ] && { rm -f "$pres"; echo "[$(date '+%F %T')] $name 离开 WiFi（桥表条目 age=${age}s）" >> "$LOG"; }
      fi
    else
      [ -f "$pres" ] && { rm -f "$pres"; echo "[$(date '+%F %T')] $name 离开 WiFi" >> "$LOG"; }
    fi
    # 不在 FDB 表 / 条目已老化 = 已断开 WiFi：不刷新 lastseen，累计离开时长
  done
  trim_log
  sleep $LOOP
done
