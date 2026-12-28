#!/bin/bash
# 价格刷新失败后自动补跑（2026-12-28 晨哥拍板：把空窗压到半小时以内）
# 由 launchd 每小时 :55 调用，只在「处于 DATA_HOLD 失败态」且满足下面条件时才补跑一次：
#   1. 距失败时刻 >=20 分钟（:25 档失败 → :55 补跑，约 30 分钟空窗）
#   2. 同一个失败时刻没补过（retry_done.log 去重，避免反复空转）
#   3. 当天最多补跑 2 次（用友接口持续抽风时不无限折腾 9223，留给下一正式档）
#   4. refresh_promo.sh 自带 mkdir 原子锁，撞锁自动 SKIP，不会双跑
set -u
export HOME=/Users/mac
export PATH="/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
PY=/Users/mac/.workbuddy/binaries/python/envs/default/bin/python3
PIPE=/Users/mac/WorkBuddy/2026-09-11-21-21-56/price_promo_pipeline
KUCUN=/Users/mac/WorkBuddy/2026-08-24-14-47-23/kucun
LOG="$KUCUN/refresh_promo.log"
DONE="$PIPE/data/retry_done.log"
LOCK=/tmp/kucun_promo_refresh.lock

HOLD_AT=$("$PY" - "$KUCUN/promoData.js" <<'PYEOF'
import re, sys
try:
    s = open(sys.argv[1], encoding='utf-8').read()
    m = re.search(r'window\.DATA_HOLD_AT\s*=\s*"([^"]+)"', s)
    print(m.group(1) if m else '')
except Exception:
    print('')
PYEOF
)
if [ -z "$HOLD_AT" ]; then exit 0; fi

NOW=$(date '+%Y-%m-%d %H:%M:%S')
NOW_S=$(date +%s)
HOLD_S=$(date -j -f "%Y-%m-%d %H:%M:%S" "$HOLD_AT" +%s 2>/dev/null || echo 0)
AGE=$((NOW_S - HOLD_S))
if [ "$HOLD_S" -eq 0 ] || [ "$AGE" -lt 1200 ]; then
  echo "$NOW RETRY SKIP: 失败态刚出现($HOLD_AT, ${AGE}s<20min)" >> "$LOG"
  exit 0
fi
TODAY=$(date '+%Y-%m-%d')
CNT=0
if [ -f "$DONE" ]; then CNT=$(grep -cF "$TODAY|" "$DONE" || true); fi
if [ "$CNT" -ge 2 ]; then
  echo "$NOW RETRY SKIP: 今日已补跑 $CNT 次，留给下一正式档" >> "$LOG"
  exit 0
fi
if grep -qF "|$HOLD_AT|" "$DONE" 2>/dev/null; then
  echo "$NOW RETRY SKIP: 失败 $HOLD_AT 已补跑过" >> "$LOG"
  exit 0
fi
if [ -d "$LOCK" ]; then
  echo "$NOW RETRY SKIP: 刷新锁占用" >> "$LOG"
  exit 0
fi

echo "$NOW RETRY TRIGGER: 失败 $HOLD_AT 已 ${AGE}s，自动补跑" >> "$LOG"
printf '%s|%s|%s|TRIGGER\n' "$TODAY" "$NOW" "$HOLD_AT" >> "$DONE"
bash "$KUCUN/refresh_promo.sh"
RC=$?
echo "$NOW RETRY DONE RC=$RC" >> "$LOG"
exit 0
