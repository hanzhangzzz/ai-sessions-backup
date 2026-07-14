#!/usr/bin/env bash
# =============================================================================
# AI Sessions Backup — Claude Code + Codex CLI
#
# 两层数据:
#   mirror/        增量镜像,永远是最新全量(恢复"整体最新态"用)
#   archives/by-week/  按文件 mtime 的 ISO 周切分的归档,append-only 永久保留
#
# 归档能力(用户要求:全量扫描 + 增量更新 + 按周 + 历史不丢):
#   backfill   全量扫描 mirror,按 mtime 周生成/合并归档(首次冷启动用)
#   run        同步 mirror(claude/codex/agents)后全量重扫 by-week
#   append-only  归档只增不删:源/Claude 清理后,旧归档解压+叠加当前重打包,被删文件永久保留
#   幂等       每个周归档旁存 .meta(该周文件集 mtime+路径 的 md5),未变化则跳过
#
# 自适应 rsync:
#   - 优先 /opt/homebrew/bin/rsync(GNU)→ 启用 --link-dest 硬链接日快照
#   - 回退系统 openrsync(--link-dest 有 bug)→ 跳过日快照,靠 by-week 归档兜历史
#
# 用法:
#   backup-ai-sessions.sh backfill   # 首次:全量按周回填所有历史归档
#   backup-ai-sessions.sh run        # 日常:同步镜像 + 重建当周归档(默认)
#   backup-ai-sessions.sh dry-run
#   backup-ai-sessions.sh status
#   backup-ai-sessions.sh install-launchd | kick | uninstall-launchd
#   backup-ai-sessions.sh cleanup-legacy  # 删除旧的全量快照(迁移后用)
#
# 含 auth.json(登录态),目录与归档均收紧权限,请妥善保管备份盘
# =============================================================================
set -euo pipefail

# ----------------------------- 配置区 -----------------------------------------
BACKUP_ROOT="${BACKUP_ROOT:-$HOME/Backups/ai-sessions}"
MIRROR="$BACKUP_ROOT/mirror"
ARCHIVES="$BACKUP_ROOT/archives"
BY_WEEK_DIR="$ARCHIVES/by-week"
SNAPSHOTS="$BACKUP_ROOT/snapshots"
LOG_DIR="$BACKUP_ROOT/logs"

RETAIN_SNAPSHOT_DAYS="${RETAIN_SNAPSHOT_DAYS:-30}"
ENABLE_SNAPSHOT="${ENABLE_SNAPSHOT:-1}"   # 设 0 可强制关闭日快照

DATE="$(date +%Y-%m-%d)"
ISO_WEEK="$(date +%G-W%V)"               # macOS date 支持 ISO 周
SCRIPT_PATH="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")"
LOG_FILE="$LOG_DIR/backup-$DATE.log"

# launchd(推荐,优于 cron):唤醒后会补跑错过的任务
LABEL="${LABEL:-com.$(id -un).ai-sessions-backup}"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"

# 源
CLAUDE_SRC="$HOME/.claude"
CODEX_SRC="$HOME/.codex"
AGENTS_SRC="$HOME/.agents"            # skills symlink 目标(.claude/skills/* 多指向此);换机恢复不断裂
CLAUDE_ROOT_JSON="$HOME/.claude.json"    # Claude Code 主配置(位于 home 根)

# 排除清单:可重建 / 巨体积 / 运行态缓存
CLAUDE_EXCLUDES=(
  "plugins/" "cache/" "paste-cache/"
  "idle_state/" "session-env/"
  "backups/" "telemetry/" "debug/"      # 注:backup/(单数)= Claude 历史安全网,已纳入不排除
  ".DS_Store" "*/.DS_Store"
  "node_modules" "*/node_modules"
  "shell-snapshots/"              # 运行态 shell 快照,可重建;且扫到一半消失会触发 rsync 竞态
  ".git/" "*/.git/" "*.sock" "*.ipc" "*.pid"
)
CODEX_EXCLUDES=(
  "logs_2.sqlite" "logs_2.sqlite-wal" "logs_2.sqlite-shm"
  "worktrees/" "computer-use/" "generated_images/"
  "cache/" "browser/" "node_repl/" "pets/" "process_manager/"
  "tmp/" ".tmp/" "models_cache.json"
  "shell_snapshots/"              # 运行态 shell 快照,可重建;且扫到一半消失会触发 rsync 竞态
  ".DS_Store" "*/.DS_Store"
  ".git/" "*/.git/" "*.sock" "*.ipc" "*.pid"
)
AGENTS_EXCLUDES=(
  ".DS_Store" "*/.DS_Store"
  "node_modules" "*/node_modules"
  ".git/" "*/.git/" "*.sock" "*.ipc" "*.pid"
)

# ----------------------------- rsync 探测 -------------------------------------
pick_rsync() {
  for c in /opt/homebrew/bin/rsync /usr/local/bin/rsync; do
    if [ -x "$c" ]; then RSYNC_BIN="$c"; return; fi
  done
  RSYNC_BIN="$(command -v rsync)"
}
RSYNC_BIN=""; pick_rsync
is_gnu_rsync() {
  local v; v="$("$RSYNC_BIN" --version 2>/dev/null | head -1 || true)"
  echo "$v" | grep -qi "^rsync " && ! echo "$v" | grep -qi "openrsync"
}
snapshot_enabled() { [ "$ENABLE_SNAPSHOT" = "1" ] && is_gnu_rsync; }

# ----------------------------- 工具函数 ---------------------------------------
log()  { echo "[$(date '+%F %T')] $*" | tee -a "$LOG_FILE" >&2 || true; }
fail() { log "❌ 错误: $*"; exit 1; }

ensure_dirs() {
  for d in "$MIRROR" "$SNAPSHOTS/claude-code" "$SNAPSHOTS/codex-cli" \
           "$ARCHIVES" "$BY_WEEK_DIR" "$LOG_DIR"; do
    mkdir -p "$d"
  done
  chmod 700 "$BACKUP_ROOT" "$MIRROR" "$SNAPSHOTS" "$ARCHIVES" "$BY_WEEK_DIR" 2>/dev/null || true
}
write_excludes() {
  local out="$1"; shift; : > "$out"
  local p; for p in "$@"; do printf '%s\n' "$p" >> "$out"; done
}

sync_one() {
  local src="$1" target="$2" snap="$3" excl="$4"
  log "→ 镜像同步: $src/  ⟶  $target/"
  local rc=0
  "$RSYNC_BIN" -aH --delete --delete-excluded --exclude-from="$excl" \
        "$src/" "$target/" >> "$LOG_FILE" 2>&1 || rc=$?
  if [ "$rc" -ne 0 ]; then
    log "   rsync 首次失败(rc=$rc),1 秒后重试(可能是运行时文件瞬时消失)..."
    sleep 1
    "$RSYNC_BIN" -aH --delete --delete-excluded --exclude-from="$excl" \
          "$src/" "$target/" >> "$LOG_FILE" 2>&1 \
      || fail "rsync 重试仍失败: $src (详见 $LOG_FILE)"
  fi
  if snapshot_enabled; then
    if [ -d "$snap" ] && [ -n "$(ls -A "$snap" 2>/dev/null || true)" ]; then
      log "   今日快照已存在,跳过: $snap"
    else
      mkdir -p "$snap"
      if ! "$RSYNC_BIN" -aH --link-dest="$target" "$target/" "$snap/" >> "$LOG_FILE" 2>&1; then
        fail "快照失败: $snap (详见 $LOG_FILE)"
      fi
      log "   硬链接快照已生成: $snap"
    fi
  else
    log "   [info] $(is_gnu_rsync && echo GNU || echo openrsync) rsync,跳过日快照(by-week 归档兜历史)"
  fi
}

# ----------------------------- 按周归档核心 -----------------------------------
# 扫描 mirror,按文件 mtime 的 ISO 周分组,生成/更新 by-week 归档(幂等)
# 参数: filter_week — 空=所有周(backfill); 非空=只处理该周(run 当周)
build_by_week_archives() {
  local filter_week="${1:-}"
  mkdir -p "$BY_WEEK_DIR"

  # 扫描:输出 "ISO周<TAB>mtime<TAB>相对路径"(含 symlink,让 skills 链接进入归档)
  local scan; scan="$(mktemp)"
  ( cd "$MIRROR" && find . \( -type f -o -type l \) -not -path '*/.git/*' -print0 ) | \
    while IFS= read -r -d '' f; do
      local mt; mt=$(stat -f '%m' "$MIRROR/${f#./}" 2>/dev/null || echo 0)
      [ "$mt" = "0" ] && continue
      local yw; yw=$(date -r "$mt" +%G-W%V 2>/dev/null) || continue
      printf '%s\t%s\t%s\n' "$yw" "$mt" "$f"
    done > "$scan"

  local weeks
  if [ -n "$filter_week" ]; then weeks="$filter_week"
  else weeks=$(awk -F'\t' '{print $1}' "$scan" | sort -u); fi

  local built=0 skipped=0 merged=0
  local w
  for w in $weeks; do
    local arc="$BY_WEEK_DIR/$w.tar.gz" meta="$BY_WEEK_DIR/$w.meta" wl
    wl="$(mktemp)"
    awk -F'\t' -v w="$w" '$1==w {print $3}' "$scan" > "$wl"
    local cnt fp
    cnt=$(awk 'END{print NR}' "$wl")
    if [ "${cnt:-0}" = "0" ]; then rm -f "$wl"; continue; fi
    # 指纹 = 该周文件 (mtime,路径) 集合排序后的 md5,用于幂等判断
    fp=$(awk -F'\t' -v w="$w" '$1==w {print $2"\t"$3}' "$scan" | sort | md5 -q)
    # 幂等:指纹一致则跳过(当前 mirror 该周文件集未变)
    if [ -f "$meta" ] && [ "$(cat "$meta" 2>/dev/null)" = "$fp" ]; then
      skipped=$((skipped+1)); rm -f "$wl"; continue
    fi
    if [ ! -f "$arc" ]; then
      # 首次创建:直接用当前 mirror 该周文件
      if tar czf "$arc" -C "$MIRROR" -T "$wl" 2>>"$LOG_FILE"; then
        chmod 600 "$arc"; printf '%s\n' "$fp" > "$meta"; chmod 600 "$meta"
        built=$((built+1))
        log "  周 $w → 新建 ($cnt 文件, $(du -h "$arc" | awk '{print $1}'))"
      else
        log "  周 $w 首次打包失败(跳过)"
      fi
    else
      # append-only 合并重建:解压旧归档 + 叠加当前 mirror(只增不删,保留被清理的历史)
      local tmpd; tmpd="$(mktemp -d)"
      if ! tar xzf "$arc" -C "$tmpd" 2>>"$LOG_FILE"; then
        log "  周 $w 旧归档解压失败,保留原归档(跳过)"; rm -rf "$tmpd" "$wl"; continue
      fi
      local f
      while IFS= read -r f; do
        mkdir -p "$tmpd/$(dirname "${f#./}")"
        # cp -a(=-pPR):保留 symlink 本身不跟随。skills 多为指向目录的 symlink,
        # cp -p 会跟随到目录而无 -R 失败;cp -a 把链接原样复制进 tmpd → 归档保留链接关系。
        # 单文件失败(竞态等)不中断整周重建;但记入日志可追溯,不静默吞错。
        cp -a "$MIRROR/${f#./}" "$tmpd/${f#./}" 2>>"$LOG_FILE" || \
          log "    ⚠ 合并:复制失败(可能竞态): ${f#./}"
      done < "$wl"
      local newarc="$arc.merge.$$"
      if tar czf "$newarc" -C "$tmpd" . 2>>"$LOG_FILE"; then
        local kept; kept=$(find "$tmpd" \( -type f -o -type l \) | wc -l | tr -d ' ')
        mv "$newarc" "$arc"; chmod 600 "$arc"; printf '%s\n' "$fp" > "$meta"; chmod 600 "$meta"
        merged=$((merged+1))
        log "  周 $w → append-only 合并 (当前 $cnt, 合并后 $kept, $(du -h "$arc" | awk '{print $1}'))"
      else
        log "  周 $w 合并重打包失败(保留原归档)"; rm -f "$newarc"
      fi
      rm -rf "$tmpd"
    fi
    rm -f "$wl"
  done
  rm -f "$scan"
  log "by-week 归档: 新建 $built / 合并 $merged / 跳过(未变) $skipped → $BY_WEEK_DIR"
}

prune() {
  # 注意:by-week 归档是各周数据唯一副本,永久保留,不滚动删除
  log "→ 清理超过 ${RETAIN_SNAPSHOT_DAYS} 天的(硬链接)快照"
  find "$SNAPSHOTS" -mindepth 2 -maxdepth 2 -type d \
       -mtime +"$RETAIN_SNAPSHOT_DAYS" -print -exec rm -rf {} + 2>/dev/null >> "$LOG_FILE" || true
}

# ----------------------------- 命令实现 ---------------------------------------
cmd_run() {
  ensure_dirs
  log "================ 备份开始 (week=$ISO_WEEK) ================"
  log "rsync: $RSYNC_BIN | 日快照: $(snapshot_enabled && echo 启用 || echo 跳过)"
  local excl; excl="$(mktemp)"; trap 'rm -f "$excl"' EXIT

  write_excludes "$excl" "${CLAUDE_EXCLUDES[@]}"
  sync_one "$CLAUDE_SRC" "$MIRROR/claude-code" "$SNAPSHOTS/claude-code/$DATE" "$excl"
  write_excludes "$excl" "${CODEX_EXCLUDES[@]}"
  sync_one "$CODEX_SRC" "$MIRROR/codex-cli" "$SNAPSHOTS/codex-cli/$DATE" "$excl"
  if [ -d "$AGENTS_SRC" ]; then
    write_excludes "$excl" "${AGENTS_EXCLUDES[@]}"
    sync_one "$AGENTS_SRC" "$MIRROR/agents" "$SNAPSHOTS/agents/$DATE" "$excl"
  else
    log "→ 跳过 agents(源不存在): $AGENTS_SRC"
  fi
  rm -f "$excl"; trap - EXIT

  if [ -f "$CLAUDE_ROOT_JSON" ]; then
    cp -p "$CLAUDE_ROOT_JSON" "$MIRROR/claude-code/_root_dot_claude.json"
    chmod 600 "$MIRROR/claude-code/_root_dot_claude.json"   # 含 MCP 配置等,收紧权限
  fi

  build_by_week_archives ""            # 全量重扫:当周 + 跨周迁移的源周都自愈(幂等只重建变化周)
  prune
  log "---- 结果 ----"
  log "镜像: $(du -sh "$MIRROR" | awk '{print $1}') | by-week 归档: $(du -sh "$BY_WEEK_DIR" | awk '{print $1}')"
  log "================ 备份完成 ================"
}

cmd_backfill() {
  ensure_dirs
  log "================ 全量按周回填开始 ================"
  log "扫描 mirror 全部文件,按 mtime 的 ISO 周切分..."
  build_by_week_archives ""   # 空=所有历史周
  local n; n=$(find "$BY_WEEK_DIR" -maxdepth 1 -name '*.tar.gz' 2>/dev/null | wc -l | tr -d ' ')
  log "回填完成:共 $n 个周归档,总占用 $(du -sh "$BY_WEEK_DIR" | awk '{print $1}')"
  log "================ 全量回填完成 ================"
}

cmd_cleanup_legacy() {
  log "删除旧的全量快照归档(已被 by-week 替代)..."
  find "$ARCHIVES" -maxdepth 1 -name "ai-sessions-*.tar.gz" -print \
       -delete 2>/dev/null >> "$LOG_FILE" || true
  log "完成。剩余: $(find "$ARCHIVES" -maxdepth 1 -name '*.tar.gz' 2>/dev/null | wc -l | tr -d ' ') 个旧归档"
}

cmd_dry_run() {
  echo "============== DRY RUN (不写盘) =============="
  echo "备份根目录:   $BACKUP_ROOT"
  echo "rsync:        $RSYNC_BIN ($(is_gnu_rsync && echo GNU || echo openrsync))"
  echo "归档策略:     by-week 按 mtime 周切分(永久保留),路径 $BY_WEEK_DIR"
  echo "保留策略:     快照 ${RETAIN_SNAPSHOT_DAYS} 天 / by-week 归档永久保留"
  echo ""
  echo "---- 源总体积 ----"
  du -sh "$CLAUDE_SRC" "$CODEX_SRC" 2>/dev/null
  echo ""
  echo "---- 将按 ISO 周切分(基于 mirror 现有文件 mtime)----"
  if [ -d "$MIRROR" ]; then
    ( cd "$MIRROR" && find . -type f -not -path '*/.git/*' -print0 ) | \
      while IFS= read -r -d '' f; do
        local mt; mt=$(stat -f '%m' "$MIRROR/${f#./}" 2>/dev/null || echo 0)
        [ "$mt" = "0" ] && continue
        date -r "$mt" +%G-W%V 2>/dev/null || continue
      done | sort | uniq -c | awk '{printf "  周 %-10s %s 文件\n",$2,$1}'
  else
    echo "  (mirror 尚未生成,先 run)"
  fi
  echo ""
  echo "[dry-run] 确认后执行: $0 backfill  (首次) / $0 run (日常)"
}

cmd_status() {
  echo "================ AI Sessions 备份状态 ================"
  if [ ! -d "$BACKUP_ROOT" ]; then
    echo "备份目录尚不存在: $BACKUP_ROOT"
    echo "首次使用请先执行: $SCRIPT_PATH backfill"
    return 0
  fi
  printf '%-20s %s\n' "备份根目录:" "$BACKUP_ROOT"
  printf '%-20s %s\n' "rsync:" "$RSYNC_BIN ($(is_gnu_rsync && echo GNU || echo openrsync))"
  printf '%-20s %s\n' "日快照:" "$(snapshot_enabled && echo 启用 || echo 跳过)"
  echo ""
  printf '%-20s %s\n' "镜像总占用:" "$(du -sh "$MIRROR" 2>/dev/null | awk '{print $1}')"
  printf '%-20s claude=%s codex=%s agents=%s\n' "  明细:" \
    "$(du -sh "$MIRROR/claude-code" 2>/dev/null | awk '{print $1}')" \
    "$(du -sh "$MIRROR/codex-cli" 2>/dev/null | awk '{print $1}')" \
    "$(du -sh "$MIRROR/agents" 2>/dev/null | awk '{print $1}')"
  echo ""
  local n; n=$(find "$BY_WEEK_DIR" -maxdepth 1 -name '*.tar.gz' 2>/dev/null | wc -l | tr -d ' ')
  printf '%-20s %s 个周归档, %s\n' "by-week 归档:" "$n" \
    "$(du -sh "$BY_WEEK_DIR" 2>/dev/null | awk '{print $1}')"
  echo "  时间跨度:"
  find "$BY_WEEK_DIR" -maxdepth 1 -name '*.tar.gz' 2>/dev/null | sed 's#.*/##;s/\.tar\.gz//' | sort \
    | head -1 | awk '{printf "    最早: %s\n",$1}'
  find "$BY_WEEK_DIR" -maxdepth 1 -name '*.tar.gz' 2>/dev/null | sed 's#.*/##;s/\.tar\.gz//' | sort \
    | tail -1 | awk '{printf "    最新: %s\n",$1}'
  echo ""
  local leg; leg=$(find "$ARCHIVES" -maxdepth 1 -name 'ai-sessions-*.tar.gz' 2>/dev/null | wc -l | tr -d ' ')
  [ "$leg" -gt 0 ] && printf '%-20s %s 个(可 cleanup-legacy 清理)\n' "旧全量快照:" "$leg"
  printf '%-20s %s\n' "备份根总占用:" "$(du -sh "$BACKUP_ROOT" 2>/dev/null | awk '{print $1}')"
}

cmd_install_cron() {
  local line="17 3 * * * $SCRIPT_PATH run >> $LOG_DIR/cron.log 2>&1"
  local cur; cur="$(crontab -l 2>/dev/null || true)"
  local filt; filt="$(printf '%s\n' "$cur" | grep -v "backup-ai-sessions" | sed '/^[[:space:]]*$/d' || true)"
  printf '%s\n%s\n' "$filt" "$line" | crontab -
  echo "已安装 cron(不推荐,建议用 launchd): $line"
}
cmd_uninstall_cron() {
  local cur; cur="$(crontab -l 2>/dev/null || true)"
  printf '%s\n' "$cur" | grep -v "backup-ai-sessions" | crontab -
  echo "已移除 backup-ai-sessions 的 cron 任务。"
}
cmd_install_launchd() {
  mkdir -p "$(dirname "$PLIST")"
  cat > "$PLIST" <<PLIST_EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key><string>$LABEL</string>
    <key>ProgramArguments</key><array>
        <string>$SCRIPT_PATH</string><string>run</string>
    </array>
    <key>StartCalendarInterval</key><dict>
        <key>Hour</key><integer>3</integer>
        <key>Minute</key><integer>17</integer>
    </dict>
    <key>StandardOutPath</key><string>$LOG_DIR/launchd.out.log</string>
    <key>StandardErrorPath</key><string>$LOG_DIR/launchd.err.log</string>
    <key>EnvironmentVariables</key><dict>
        <key>PATH</key><string>/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin</string>
        <key>HOME</key><string>$HOME</string>
    </dict>
</dict>
</plist>
PLIST_EOF
  launchctl unload "$PLIST" 2>/dev/null || true
  launchctl load "$PLIST" 2>&1 || fail "launchctl load 失败: $PLIST"
  echo "已安装 launchd: $LABEL (每天 03:17,唤醒补跑)"
  echo "  手动触发验证: $0 kick"
}
cmd_uninstall_launchd() {
  launchctl unload "$PLIST" 2>/dev/null || true
  rm -f "$PLIST"
  echo "已卸载 launchd 任务并删除 plist: $PLIST"
}
cmd_kick() {
  launchctl start "$LABEL" 2>/dev/null || fail "启动失败,任务可能未加载: $LABEL"
  echo "已触发 $LABEL(异步),等待 6 秒后读日志..."
  sleep 6
  echo "--- launchd.err.log 末尾 ---"
  tail -8 "$LOG_DIR/launchd.err.log" 2>/dev/null || echo "(无)"
  [ -s "$LOG_DIR/launchd.err.log" ] || true
}

# ----------------------------- 入口 -------------------------------------------
case "${1:-run}" in
  run)              cmd_run ;;
  backfill)         cmd_backfill ;;
  cleanup-legacy)   cmd_cleanup_legacy ;;
  dry-run|dry)      cmd_dry_run ;;
  status)           cmd_status ;;
  install-cron)     cmd_install_cron ;;
  uninstall-cron)   cmd_uninstall_cron ;;
  install-launchd)  cmd_install_launchd ;;
  uninstall-launchd) cmd_uninstall_launchd ;;
  kick)             cmd_kick ;;
  *) echo "用法: $0 {backfill|run|dry-run|status|install-launchd|kick|uninstall-launchd|cleanup-legacy}"; exit 1 ;;
esac
