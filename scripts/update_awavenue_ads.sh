#!/bin/sh

SCRIPT_PATH="/root/update_awavenue_ads.sh"
INIT_SCRIPT_PATH="/etc/init.d/awavenue-ads"

info() { echo "  ✓ $*"; }
warn() { echo "  ⚠ $*"; }
fail() { echo "  ✗ $*"; exit 1; }
section() { echo ""; echo "▶ $*"; }

echo "┌─────────────────────────────────────────┐"
echo "│   秋风广告规则定时更新脚本 — 部署向导    │"
echo "└─────────────────────────────────────────┘"

section "生成更新脚本..."

cat <<'EOF' >"$SCRIPT_PATH"
#!/bin/sh

LOG_OUT() {
  local msg="$1"
  echo "$(date '+%Y-%m-%d %H:%M:%S') [信息] $msg" >>/tmp/openclash.log
  logger -t "AWAvenue-Ads" "$msg"
}

GetDnsmasqConfDir() {
  local cfg_id dir
  cfg_id=$(uci -q show "dhcp.@dnsmasq[0]" 2>/dev/null | awk 'NR==1 {split($0, a, /[.=]/); print a[2]}')
  if [ -n "$cfg_id" ] && [ -f "/var/etc/dnsmasq.conf.$cfg_id" ]; then
    dir=$(awk -F'=' '/^conf-dir=/{print $2; exit}' "/var/etc/dnsmasq.conf.$cfg_id")
  fi
  if [ -z "$dir" ]; then
    dir=$(awk -F'=' '/^conf-dir=/{print $2; exit}' /var/etc/dnsmasq.conf.* 2>/dev/null)
  fi
  if [ -z "$dir" ]; then
    dir=$(uci -q get dhcp.@dnsmasq[0].confdir 2>/dev/null)
  fi
  if [ -z "$dir" ]; then
    dir=$(find /tmp -maxdepth 1 -type d -name "dnsmasq.*.d" 2>/dev/null | head -n 1)
  fi
  dir="${dir%%,*}"
  dir="${dir%/}"
  [ -z "$dir" ] && dir="/tmp/dnsmasq.d"
  echo "$dir"
}

WriteCustomBlockRules() {
  local TARGET_DIR="$1"

  cat >"$TARGET_DIR/trellix-block.conf" <<'INNER_EOF'
# Trellix / McAfee Agent 回传域名拦截
address=/mcafee.com/0.0.0.0
address=/trellix.com/0.0.0.0
address=/nai.com/0.0.0.0
address=/mcafee-cloud.com/0.0.0.0
address=/trellix-cloud.com/0.0.0.0
INNER_EOF
  chmod 644 "$TARGET_DIR/trellix-block.conf"

  cat >"$TARGET_DIR/icloud-private-relay-block.conf" <<'INNER_EOF'
# 按 Apple 官方规范返回 NXDOMAIN，避免 iPhone/iPad Safari 走 iCloud Private Relay 绕过本地 DNS 去广告
address=/mask.icloud.com/
address=/mask-h2.icloud.com/
INNER_EOF
  chmod 644 "$TARGET_DIR/icloud-private-relay-block.conf"

  LOG_OUT "自定义拦截规则已写入: trellix-block.conf + icloud-private-relay-block.conf → $TARGET_DIR"
}

NormalizeRulesFile() {
  local SRC="$1"
  local DST="$2"
  # 将 address=/domain/# 转为 address=/domain/ (NXDOMAIN)，彻底截断 A/AAAA/HTTPS(TYPE65)，避免 dnsmasq 2.9x 透传 TYPE65 泄漏 CNAME
  tr -d '\r' <"$SRC" | sed -e 's|/#$|/|' -e 's|/0\.0\.0\.0$|/|' >"$DST"
  chmod 644 "$DST"
}

RestartDnsmasq() {
  LOG_OUT "正在重启 Dnsmasq 以加载新规则..."
  /etc/init.d/dnsmasq restart >/dev/null 2>&1
  LOG_OUT "Dnsmasq 重启完成，规则已生效"
}

UpdateAdsRule() {
  local MODE="${1:-update}"
  local JSDELIVR_HOST="testingcf.jsdelivr.net"
  local BACKUP_FILE="/root/awavenue-ads.conf"

  local TARGET_DIR
  TARGET_DIR=$(GetDnsmasqConfDir)
  [ ! -d "$TARGET_DIR" ] && mkdir -p "$TARGET_DIR"

  if [ "$MODE" = "--restore" ]; then
    if [ -s "$BACKUP_FILE" ] && grep -q '^address=/' "$BACKUP_FILE"; then
      NormalizeRulesFile "$BACKUP_FILE" "$TARGET_DIR/awavenue-ads.conf"
      WriteCustomBlockRules "$TARGET_DIR"
      LOG_OUT "开机恢复成功: 共 $(wc -l <"$TARGET_DIR/awavenue-ads.conf") 行 → $TARGET_DIR/awavenue-ads.conf"
      RestartDnsmasq
      return 0
    fi
    LOG_OUT "开机恢复未找到有效本地备份，转为后台在线拉取..."
  fi

  LOG_OUT "拉取秋风广告规则..."

  local RETRY=0
  until ping -c 1 -W 2 "$JSDELIVR_HOST" >/dev/null 2>&1; do
    RETRY=$((RETRY + 1))
    [ "$RETRY" -ge 20 ] && LOG_OUT "网络等待超时，尝试继续..." && break
    sleep 3
  done

  local MAX_RETRY=3
  local SLEEP_SECONDS=5
  local TMP_FILE
  TMP_FILE=$(mktemp)

  RETRY=0
  until curl -sf --max-time 30 \
    "https://$JSDELIVR_HOST/gh/TG-Twilight/AWAvenue-Ads-Rule@main/Filters/AWAvenue-Ads-Rule-Dnsmasq.conf" \
    -o "$TMP_FILE" && [ -s "$TMP_FILE" ] && grep -q '^address=/' "$TMP_FILE"; do
    RETRY=$((RETRY + 1))
    [ "$RETRY" -ge "$MAX_RETRY" ] && break
    LOG_OUT "下载失败，${SLEEP_SECONDS}秒后重试($RETRY/$MAX_RETRY)..."
    sleep "$SLEEP_SECONDS"
  done

  if [ -s "$TMP_FILE" ] && grep -q '^address=/' "$TMP_FILE"; then
    NormalizeRulesFile "$TMP_FILE" "$TARGET_DIR/awavenue-ads.conf"
    rm -f "$TMP_FILE"
    cp "$TARGET_DIR/awavenue-ads.conf" "$BACKUP_FILE"
    chmod 644 "$BACKUP_FILE"
    LOG_OUT "规则下载成功: 共 $(wc -l <"$TARGET_DIR/awavenue-ads.conf") 行 → $TARGET_DIR/awavenue-ads.conf"
  else
    rm -f "$TMP_FILE"
    if [ -s "$BACKUP_FILE" ] && grep -q '^address=/' "$BACKUP_FILE"; then
      NormalizeRulesFile "$BACKUP_FILE" "$TARGET_DIR/awavenue-ads.conf"
      LOG_OUT "下载失败，已从备份还原旧规则 → $TARGET_DIR/awavenue-ads.conf"
    else
      LOG_OUT "下载失败，且无有效备份可用，广告屏蔽规则未加载"
      return 1
    fi
  fi

  WriteCustomBlockRules "$TARGET_DIR"
  RestartDnsmasq
}

UpdateAdsRule "$1"
exit 0
EOF

[ $? -eq 0 ] && info "脚本已生成: $SCRIPT_PATH" || fail "脚本生成失败"

section "配置执行权限..."
chmod +x "$SCRIPT_PATH" && info "已赋予可执行权限" || fail "chmod 失败"

section "注册开机自启恢复服务..."
cat <<'EOF' >"$INIT_SCRIPT_PATH"
#!/bin/sh /etc/rc.common

START=98

start() {
  [ -x /root/update_awavenue_ads.sh ] || return 0
  if [ -s /root/awavenue-ads.conf ] && grep -q '^address=/' /root/awavenue-ads.conf; then
    /root/update_awavenue_ads.sh --restore
  else
    /root/update_awavenue_ads.sh --restore >/dev/null 2>&1 &
  fi
}
EOF

if chmod +x "$INIT_SCRIPT_PATH" && "$INIT_SCRIPT_PATH" enable; then
  info "开机自启已启用: $INIT_SCRIPT_PATH (重启后自动从备份秒级恢复规则)"
else
  warn "开机自启注册失败，请检查 $INIT_SCRIPT_PATH"
fi

section "注册定时任务..."
NEW_CRON="30 4 * * * $SCRIPT_PATH >/dev/null 2>&1"

if crontab -l 2>/dev/null | grep -qF "$SCRIPT_PATH"; then
  info "定时任务已存在，跳过"
else
  (crontab -l 2>/dev/null; echo "$NEW_CRON") | crontab -
  /etc/init.d/cron restart >/dev/null 2>&1
  info "定时任务已写入 (每日 04:30)"
fi
crontab -l

section "首次执行脚本以验证..."
if sh "$SCRIPT_PATH"; then
  info "脚本执行成功"
else
  warn "脚本执行失败，请检查日志: logread | grep -i AWAvenue-Ads"
fi

echo ""
echo "┌─────────────────────────────────────────┐"
echo "│            🎉 部署完成                   │"
echo "├─────────────────────────────────────────┤"
echo "│  脚本路径  $SCRIPT_PATH"
echo "│  开机恢复  $INIT_SCRIPT_PATH (已启用)"
echo "│  执行计划  每日 04:30 自动更新"
echo "│  日志查看  logread | grep -i AWAvenue-Ads"
echo "└─────────────────────────────────────────┘"
echo ""
echo "  验证广告屏蔽是否生效:"
echo "    nslookup ad.cctv.com 127.0.0.1"
echo "  返回 NXDOMAIN (can't find) 即表示成功 ✓"
