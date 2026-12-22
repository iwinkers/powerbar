#!/bin/bash
# -*- coding: utf-8 -*-
# MacBook 端电量推送脚本：读取本机电池电量，POST 到 mini 上的接收服务。
# 配合 launchd 每 2 分钟运行一次即可。
#
# 可通过环境变量覆盖：
#   MINI_HOST   mini 的局域网地址（默认 192.168.31.36）
#   MINI_PORT   端口（默认 8765）

MINI_HOST="${MINI_HOST:-192.168.31.36}"
MINI_PORT="${MINI_PORT:-8765}"

BATT="$(pmset -g batt 2>/dev/null)"

# 电量百分比
LEVEL="$(printf '%s' "$BATT" | grep -oE '[0-9]+%' | head -1 | tr -d '%')"
if [ -z "$LEVEL" ]; then
  LEVEL="null"
else
  LEVEL="$LEVEL"
fi

# 充电状态：AC Power 直连；charging / charged / finishing 视为接电，但 discharging 不算。
# 注意 "discharging" 里也含 "charging" 子串，必须先排除放电态，否则会误判为充电中。
if printf '%s' "$BATT" | grep -qiE 'AC Power'; then
  CHARGING="true"
elif printf '%s' "$BATT" | grep -qi 'discharging'; then
  CHARGING="false"
elif printf '%s' "$BATT" | grep -qiE 'charging|charged|finishing'; then
  CHARGING="true"
else
  CHARGING="false"
fi

NAME="$(scutil --get ComputerName 2>/dev/null)"
[ -z "$NAME" ] && NAME="MacBook"

# JSON 转义设备名（简单替换双引号与反斜杠）
NAME_ESC="$(printf '%s' "$NAME" | sed 's/\\/\\\\/g; s/"/\\"/g')"

curl -s --max-time 5 -X POST "http://${MINI_HOST}:${MINI_PORT}/battery" \
  -H 'Content-Type: application/json' \
  -d "{\"name\":\"${NAME_ESC}\",\"level\":${LEVEL},\"isCharging\":${CHARGING}}" \
  >/dev/null 2>&1
