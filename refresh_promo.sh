#!/bin/bash
# 价格刷新包装：跑 17号 管线(run_all.py) → 精简 promoData.js → 放 kucun 仓库根 → push
# 错峰：由 launchd 在 10:25/13:25/17:25/21:25 调用，避开库存同步(:02/:17/:32/:47)的 9223 占用
# 仅写数据文件+push，不碰 index.html（页面结构归 18号 在 9017d43 已上线）
set -u
PIPE=/Users/mac/WorkBuddy/2026-09-11-21-21-56/price_promo_pipeline
KUCUN=/Users/mac/WorkBuddy/2026-08-24-14-47-23/kucun
KUCUNOS=/Users/mac/WorkBuddy/2026-08-31-14-14-00/kucunos
export KUCUNOS
PY=/Users/mac/.workbuddy/binaries/python/envs/default/bin/python3
LOCK=/tmp/kucun_promo_refresh.lock
LOG=/Users/mac/WorkBuddy/2026-08-24-14-47-23/kucun/refresh_promo.log
export HOME=/Users/mac
export PATH="/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
export GIT_SSH_COMMAND="ssh -o ServerAliveInterval=15 -o ServerAliveCountMax=3"

# macOS 无 flock，用 mkdir 原子锁（目录存在即视为占用）
if ! mkdir "$LOCK" 2>/dev/null; then
  echo "$(date '+%F %T') SKIP: 上一次仍在跑" >> "$LOG"
  exit 0
fi
trap 'rmdir "$LOCK" 2>/dev/null' EXIT

# 失败告警：桌面通知（最佳努力，不阻塞主流程）；只通知晨哥，店员页面不显示
alert() {
  local msg="$1"
  echo "ALERT $(date '+%F %T'): $msg" >> "$LOG"
  osascript -e "display notification \"$msg\" with title \"价格刷新失败\"" 2>/dev/null || true
}

# 2026-12-28 晨哥拍板：本轮没拿到用友最新数据时，页面隐藏价格/直降/成本、不显示旧值也不显示红字，
# 等下一轮成功自动恢复。后台 DATA_STALE_ALERT + 日志 + 桌面通知照常留痕，红线「绝不拿旧数据冒充」不变。
hold_and_publish() {
  # 后台留痕（已有具体原因则不覆盖），供补跑判据与交付前闸门核对
  local AP="$PIPE/data/DATA_STALE_ALERT.txt"
  if [ ! -s "$AP" ]; then
    printf '本轮价格/促销拉取失败，页面已隐藏价格/直降/成本，等下一轮或补跑恢复（%s）\n' "$(date '+%F %T')" > "$AP"
  fi
  "$PY" - "$KUCUN" "$KUCUNOS" <<'PYEOF' >> "$LOG" 2>&1
import json, os, sys, datetime
kucun, kucunos = sys.argv[1:3]
for d in (kucun, kucunos):
    p = os.path.join(d, 'promoData.js')
    if not os.path.exists(p):
        continue
    s = open(p, encoding='utf-8').read()
    base = s.split(';window.DATA_ALERT=')[0].split(';window.DATA_HOLD=')[0].rstrip(';') + ';'
    base += 'window.DATA_HOLD=1;window.DATA_HOLD_AT=' + json.dumps(
        datetime.datetime.now().strftime('%Y-%m-%d %H:%M:%S')) + ';'
    open(p, 'w', encoding='utf-8').write(base)
    print('[HOLD] 已隐藏价格/直降/成本(不显示旧值、不显示红字):', p)
PYEOF
  for REPO in "$KUCUN" "$KUCUNOS"; do
    cd "$REPO" || continue
    git add promoData.js >> "$LOG" 2>&1
    git commit -m "hold: 本轮拉取失败，隐藏价格层 $(date '+%F %T')" >> "$LOG" 2>&1 || true
    git push origin main >> "$LOG" 2>&1 || true
  done
  local BUILD_OFFLINE="/Users/mac/.workbuddy/skills/kucun-price-promo-pipeline/scripts/build_offline_kucun.py"
  if [ -f "$BUILD_OFFLINE" ]; then
    "$PY" "$BUILD_OFFLINE" >> "$LOG" 2>&1
    if [ $? -ne 0 ]; then echo "$(date '+%F %T') WARN 桌面交付物重出失败(不阻塞价格链路)" >> "$LOG"; fi
  fi
}

echo "==================================================" >> "$LOG"
echo "价格刷新开始 $(date '+%F %T')" >> "$LOG"

# 保活 9223：复用 Claw 已加固的 ensure_chrome（端口通即复用、不通才拉起，绝不抢端口）
# 实测握手 + 端口通≠可用 兜底，防止 502 僵尸实例
"$PY" - <<'PYEOF' >> "$LOG" 2>&1
import sys, os
sys.path.insert(0, "/Users/mac/WorkBuddy/Claw")
import stock_pull as sp
try:
    ok = sp.ensure_chrome()
    if not ok:
        print("ensure_chrome 失败"); sys.exit(1)
    bws = sp.get_bws()          # 端口通≠可用，实测一次握手兜底
    bws.cmd("Browser.getVersion")
    print("9223 保活 OK")
except Exception as e:
    print("9223 健康检查失败:", e); sys.exit(1)
sys.exit(0)
PYEOF
if [ $? -ne 0 ]; then
  alert "9223 通道不可用，价格未刷新（页面已隐藏价格层，详见 refresh_promo.log）"
  hold_and_publish
  exit 1
fi

cd "$PIPE" || { echo "$(date) cd 失败" >> "$LOG"; alert "价格管线目录缺失"; exit 1; }
"$PY" run_all.py >> "$LOG" 2>&1
RC=$?
if [ "$RC" -ne 0 ]; then
  # 18号 2026-12-28 晨哥拍板：失败不显示旧价、不显示红字，整块隐藏等下一轮成功再显示
  alert "run_all 失败 RC=${RC}，本轮未拿到用友最新数据；页面已隐藏价格/直降/成本"
  hold_and_publish
  exit $RC
fi

# 精简：剥 tiers/real/null → kucun/promoData.js
"$PY" - "$KUCUN" <<'PYEOF' >> "$LOG" 2>&1
import json, sys, os
kucun = sys.argv[1]
src = os.path.join('/Users/mac/WorkBuddy/2026-09-11-21-21-56/price_promo_pipeline/output/promoData.js')
h = open(src, encoding='utf-8').read()
def sliceVar(name):
    s = h.index('window.' + name + '='); eq = h.index('=', s) + 1
    i, d, ins, esc = eq, 0, False, False
    while i < len(h):
        c = h[i]
        if esc: esc = False
        elif c == '\\': esc = True
        elif c == '"': ins = not ins
        elif not ins:
            if c in '{[': d += 1
            elif c in '}]':
                d -= 1
                if d == 0: break
        i += 1
    return h[eq:i + 1]
PD = json.loads(sliceVar('PRICE_DATA')); PM = json.loads(sliceVar('PROMO_DATA'))
slim = {}
for k, v in PD.items():
    r = v.get('retail')
    if r is None: r = v.get('real')
    if r is None: continue
    # 18号 2026-11-14: 忠实显示用友系统价, 39.9 不许变成 40。
    # 旧版 int(round(r)) 把 58 条配件价(9.9/19.9/39.9/49.9)四舍五入成整数, 违反价格铁律。
    try:
        f = float(r)
        val = int(f) if abs(f - round(f)) < 1e-9 else round(f, 2)
    except Exception:
        continue
    slim[k] = {"retail": val}
import datetime as _dt
def _mt(p):
    try: return _dt.datetime.fromtimestamp(os.path.getmtime(p)).strftime('%Y-%m-%d %H:%M:%S')
    except Exception: return None
# 每块数据的真实采集时刻(用友源数据文件落盘时刻, 非页面生成时间), 便于追溯
_meta = {
  'priceFetchedAt': _mt('/Users/mac/WorkBuddy/2026-09-11-21-21-56/price_promo_pipeline/data/price_all.json'),
  'promoListFetchedAt': _mt('/Users/mac/WorkBuddy/2026-09-11-21-21-56/price_promo_pipeline/data/promo_all.json'),
  'promoDetailFetchedAt': _mt('/Users/mac/WorkBuddy/2026-09-11-21-21-56/price_promo_pipeline/data/promo_details_raw.json'),
  'note': '以上为用友源数据文件落盘时刻(采集即落盘), 非页面构建时间'
}
# 抓取失败兜底: 由 pull_promo.py 写告警文件; 页面隐藏价格/直降/成本, 不显示旧值/不显示红字
_alert_path = '/Users/mac/WorkBuddy/2026-09-11-21-21-56/price_promo_pipeline/data/DATA_STALE_ALERT.txt'
_alert = None
if os.path.exists(_alert_path):
    try: _alert = open(_alert_path, encoding='utf-8').read().strip()
    except Exception: _alert = '部分促销明细抓取失败, 本轮不显示价格层'
out = ('window.PRICE_DATA=' + json.dumps(slim, ensure_ascii=False, separators=(',', ':')) +
       ';window.PROMO_DATA=' + json.dumps(PM, ensure_ascii=False, separators=(',', ':')) +
       ';window.PRICE_META=' + json.dumps(_meta, ensure_ascii=False) +
       (';window.DATA_HOLD=1' if _alert else '') + ';')
open(os.path.join(kucun, 'promoData.js'), 'w', encoding='utf-8').write(out)
print('slim meta:', _meta, '| DATA_HOLD:', bool(_alert))
# kucunos 同源共用同一份(同款 SKU 编码)，两份各自独立存，避免跨仓库联网依赖
# 注意：kucunos 写入失败不得阻塞 kucun 主链路（历史故障：兜底路径算错导致连续 4 次刷新全挂）
kucunos = os.environ.get('KUCUNOS') or '/Users/mac/WorkBuddy/2026-08-31-14-14-00/kucunos'
try:
    open(os.path.join(kucunos, 'promoData.js'), 'w', encoding='utf-8').write(out)
except Exception as e:
    print('WARN kucunos 写入失败(不阻塞 kucun):', e)
print('slim OK: PRICE_DATA', len(slim), 'PROMO_DATA', len(PM))
PYEOF
RC2=$?
if [ "$RC2" -ne 0 ]; then echo "$(date) 精简失败 RC=$RC2" >> "$LOG"; exit $RC2; fi

# ---------- 发布前强制闸门（2026-12-26 晨哥定：直降漏一条就影响销售） ----------
# 精简产物 → assert_cut_max.py 双向全量对账(用友原始明细含产品级码展开 ↔ 页面)，
# 0 漏收 0 多收 0 过期 0 陈旧才准 push；FAIL 立即回滚本地文件、写后台 DATA_STALE_ALERT +
# 页面 DATA_HOLD 隐藏价格层(不显示旧值/不显示红字)，绝不把残缺/漏收的一轮当最新上线。
# PASS 则写跨轮 diff 留痕。
GATE="/Users/mac/.workbuddy/skills/kucun-price-promo-pipeline/scripts/publish_gate.py"
GATE_RUN="$PIPE/data/gate_run.log"
cp "$KUCUN/promoData.js" /tmp/ljc_promo_gate_kucun.js
cp "$KUCUNOS/promoData.js" /tmp/ljc_promo_gate_kucunos.js
"$PY" "$GATE" "$KUCUN" "$KUCUNOS" "$PIPE" /tmp/ljc_promo_gate_kucun.js /tmp/ljc_promo_gate_kucunos.js > "$GATE_RUN" 2>&1
GATE_RC=$?
cat "$GATE_RUN" >> "$LOG"
if [ "$GATE_RC" -ne 0 ]; then
  alert "发布前对账闸门未通过，本轮未上线；页面已隐藏价格/直降/成本"
  hold_and_publish
  exit 1
fi
if grep -q "\[DIFF WARN\]" "$GATE_RUN"; then
  alert "直降编码数较上轮骤降，请确认是否为用友活动正常下架（详见 refresh_promo.log）"
fi

# kucun 推送
cd "$KUCUN" || exit 1
if git diff --quiet -- promoData.js 2>/dev/null; then
  echo "$(date) kucun promoData.js 无变化，跳过 push" >> "$LOG"
else
  git add promoData.js
  git commit -m "auto(kucun): 价格刷新 $(date '+%F %T')" >> "$LOG" 2>&1
  git push origin main >> "$LOG" 2>&1
  echo "$(date) kucun push 完成" >> "$LOG"
fi

# kucunos 推送（价格层由 18号 已在正本上线；这里只更新数据文件）
cd "$KUCUNOS" || exit 1
if git diff --quiet -- promoData.js 2>/dev/null; then
  echo "$(date) kucunos promoData.js 无变化，跳过 push" >> "$LOG"
else
  git add promoData.js
  git commit -m "auto(kucunos): 价格刷新 $(date '+%F %T')" >> "$LOG" 2>&1
  git push origin main >> "$LOG" 2>&1
  echo "$(date) kucunos push 完成" >> "$LOG"
fi
# 【18号 2026-11-26 根治】桌面唯一交付物随价格刷新自动重出
# 事故背景：GT7 活动在用友停用后线上当天就对了，但桌面 index.html 停在旧时刻仍显示直降200，
# 晨哥据此误判"算法又错了"。根因是桌面文件不在自动链路里，只有手动重出才更新。
# 现在每次价格刷新成功都重出桌面，线上/桌面同一时刻新鲜；失败只记日志，绝不阻塞价格主链路。
BUILD_OFFLINE="/Users/mac/.workbuddy/skills/kucun-price-promo-pipeline/scripts/build_offline_kucun.py"
if [ -f "$BUILD_OFFLINE" ]; then
  "$PY" "$BUILD_OFFLINE" >> "$LOG" 2>&1
  RC3=$?
  if [ "$RC3" -ne 0 ]; then
    echo "$(date '+%F %T') WARN 桌面交付物重出失败(不阻塞价格链路) RC=${RC3}，桌面仍是上一轮数据" >> "$LOG"
  else
    echo "$(date '+%F %T') 桌面交付物已随本轮价格刷新重出" >> "$LOG"
  fi
else
  echo "$(date '+%F %T') WARN 找不到 build_offline_kucun.py，桌面未重出" >> "$LOG"
fi
# 【18号 2026-12-30 新增】直降价格预警（晨哥定）：直降>1000 或 到手价跌破成本 → 推企微群
# 只读本轮刚刷新的数据；PRICE_META 过旧或 DATA_HOLD 时自动跳过不推；失败只记日志，绝不阻塞价格主链路。
PRICE_ALERT="$PIPE/price_alert.py"
if [ -f "$PRICE_ALERT" ]; then
  "$PY" "$PRICE_ALERT" >> "$LOG" 2>&1
  RC4=$?
  if [ "$RC4" -ne 0 ]; then
    echo "$(date '+%F %T') WARN 价格预警检测/推送失败(不阻塞价格链路) RC=$RC4" >> "$LOG"
  fi
else
  echo "$(date '+%F %T') WARN 找不到 price_alert.py，本轮价格预警未跑" >> "$LOG"
fi
echo "价格刷新结束 $(date '+%F %T')" >> "$LOG"
