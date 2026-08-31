#!/usr/bin/env bash
# AI Sessions Backup — Claude Code + Codex CLI 的 session 与可恢复环境备份
#
# 设计不变量:
#   1. session 与环境分层存放；环境层只复制明确白名单，不复制缓存或运行时。
#   2. session JSONL 按 append-only 日志处理；源端删除/缩短都不传播到备份。
#   3. 日常 run 不打包、不压缩、不做 checksum 全盘扫描。
#   4. backfill 只用于一次性吸收旧目录和旧版 by-week tar.gz，且逐包留检查点。
set -euo pipefail
umask 077

BACKUP_ROOT="${BACKUP_ROOT:-$HOME/Backups/ai-sessions}"
STORE="${STORE:-$BACKUP_ROOT/session-logs}"
ENVIRONMENT_DIR="${ENVIRONMENT_DIR:-$BACKUP_ROOT/environment}"
STATE_DIR="${STATE_DIR:-$BACKUP_ROOT/state}"
LOG_DIR="${LOG_DIR:-$BACKUP_ROOT/logs}"

CLAUDE_SRC="${CLAUDE_SRC:-$HOME/.claude}"
CODEX_SRC="${CODEX_SRC:-$HOME/.codex}"
AGENTS_SRC="${AGENTS_SRC:-$HOME/.agents}"
CLAUDE_ROOT_JSON="${CLAUDE_ROOT_JSON:-$HOME/.claude.json}"
RESTORE_HOME="${RESTORE_HOME:-$HOME}"
LEGACY_MIRROR="${LEGACY_MIRROR:-$BACKUP_ROOT/mirror}"
LEGACY_BY_WEEK_DIR="${LEGACY_BY_WEEK_DIR:-$BACKUP_ROOT/archives/by-week}"

DATE="$(date +%Y-%m-%d)"
SCRIPT_PATH="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")"
LOG_FILE="$LOG_DIR/backup-$DATE.log"
LABEL="${LABEL:-com.$(id -un).ai-sessions-backup}"
PLIST="${PLIST:-$HOME/Library/LaunchAgents/$LABEL.plist}"

RSYNC_BIN="${RSYNC_BIN:-}"
TAR_BIN="${TAR_BIN:-tar}"
ACTIVE_GRACE_SECONDS="${ACTIVE_GRACE_SECONDS:-300}"
LOCK_DIR="$STATE_DIR/run.lock"
LOCK_HELD=0
ACTIVE_TEMP=""
ENV_PREVIOUS_HOME=""
ENV_RSYNC_FILTER_ARGS=(
  --no-specials
  --no-devices
  --exclude='.git/'
  --exclude='.venv/'
  --exclude='node_modules/'
  --exclude='__pycache__/'
  --exclude='.pytest_cache/'
  --exclude='.mypy_cache/'
  --exclude='.ruff_cache/'
  --exclude='.cache/'
  --exclude='*.pyc'
)

pick_rsync() {
  if [ -n "$RSYNC_BIN" ]; then
    [ -x "$RSYNC_BIN" ] || { echo "不可执行的 RSYNC_BIN: $RSYNC_BIN" >&2; exit 1; }
    return
  fi
  for candidate in /opt/homebrew/bin/rsync /usr/local/bin/rsync /usr/bin/rsync; do
    if [ -x "$candidate" ]; then
      RSYNC_BIN="$candidate"
      return
    fi
  done
  echo "未找到 rsync" >&2
  exit 1
}
pick_rsync

log() {
  mkdir -p "$LOG_DIR"
  printf '[%s] %s\n' "$(date '+%F %T')" "$*" | tee -a "$LOG_FILE" >&2
}

fail() {
  log "错误: $*"
  exit 1
}

ensure_dirs() {
  mkdir -p \
    "$STORE/claude/projects" "$STORE/claude/indexes" \
    "$STORE/codex/sessions" "$STORE/codex/archived_sessions" "$STORE/codex/indexes" \
    "$ENVIRONMENT_DIR/snapshots" "$STATE_DIR/legacy-archives" "$LOG_DIR"
  chmod 700 "$BACKUP_ROOT" "$STORE" "$ENVIRONMENT_DIR" "$STATE_DIR" "$LOG_DIR" 2>/dev/null || true
}

cleanup() {
  if [ -n "$ACTIVE_TEMP" ] && [ -d "$ACTIVE_TEMP" ]; then
    rm -rf -- "$ACTIVE_TEMP"
  fi
  if [ "$LOCK_HELD" = "1" ] && [ -d "$LOCK_DIR" ]; then
    rm -f -- "$LOCK_DIR/pid"
    rmdir "$LOCK_DIR" 2>/dev/null || true
  fi
}

acquire_lock() {
  if mkdir "$LOCK_DIR" 2>/dev/null; then
    printf '%s\n' "$$" > "$LOCK_DIR/pid"
    LOCK_HELD=1
    return
  fi

  local old_pid=""
  [ -f "$LOCK_DIR/pid" ] && old_pid="$(cat "$LOCK_DIR/pid" 2>/dev/null || true)"
  if [ -n "$old_pid" ] && kill -0 "$old_pid" 2>/dev/null; then
    fail "已有备份进程在运行(pid=$old_pid)"
  fi

  log "清理上次异常退出留下的锁: $LOCK_DIR"
  rm -rf -- "$LOCK_DIR"
  mkdir "$LOCK_DIR" || fail "无法创建运行锁: $LOCK_DIR"
  printf '%s\n' "$$" > "$LOCK_DIR/pid"
  LOCK_HELD=1
}

file_size() {
  if stat -f '%z' "$1" >/dev/null 2>&1; then
    stat -f '%z' "$1"
  else
    stat -c '%s' "$1"
  fi
}

file_mtime() {
  if stat -f '%m' "$1" >/dev/null 2>&1; then
    stat -f '%m' "$1"
  else
    stat -c '%Y' "$1"
  fi
}

count_jsonl() {
  local dir="$1"
  if [ -d "$dir" ]; then
    find "$dir" -type f -name '*.jsonl' | wc -l | tr -d ' '
  else
    printf '0\n'
  fi
}

codex_session_count() {
  local live archived
  live="$(count_jsonl "$STORE/codex/sessions")"
  archived="$(count_jsonl "$STORE/codex/archived_sessions")"
  printf '%s\n' "$((live + archived))"
}

human_size() {
  du -sh "$1" 2>/dev/null | awk '{print $1}' || printf '0B\n'
}

# session JSONL 是 append-only 日志。--append 的关键行为:
# - 新文件完整复制；目标较短时只追加尾部；目标更长时不截短。
# - 不使用 --delete，因此源端静默删除不会传播。
sync_session_tree() {
  local src="$1" dst="$2" label="$3"
  if [ ! -d "$src" ]; then
    log "跳过 ${label}（源不存在）: $src"
    return 0
  fi
  mkdir -p "$dst"
  log "同步 $label: $src/ -> $dst/"
  local rc=0
  "$RSYNC_BIN" -a --append --prune-empty-dirs \
    --include='*/' --include='*.jsonl' --exclude='*' \
    "$src/" "$dst/" >> "$LOG_FILE" 2>&1 || rc=$?
  if [ "$rc" -ne 0 ]; then
    log "$label 首次同步失败(rc=$rc)，立即重试一次"
    "$RSYNC_BIN" -a --append --prune-empty-dirs \
      --include='*/' --include='*.jsonl' --exclude='*' \
      "$src/" "$dst/" >> "$LOG_FILE" 2>&1 \
      || fail "${label} 同步失败（详见 $LOG_FILE）"
  fi
}

# 索引只是检索辅助，不是历史真相；保留当前副本即可。
sync_index_file() {
  local src="$1" dst="$2"
  [ -f "$src" ] || return 0
  mkdir -p "$(dirname "$dst")"
  "$RSYNC_BIN" -a "$src" "$dst" >> "$LOG_FILE" 2>&1 \
    || fail "索引同步失败: $src"
}

sync_live() {
  sync_session_tree "$CLAUDE_SRC/projects" "$STORE/claude/projects" "Claude Code sessions"
  sync_session_tree "$CODEX_SRC/sessions" "$STORE/codex/sessions" "Codex sessions"
  sync_session_tree "$CODEX_SRC/archived_sessions" "$STORE/codex/archived_sessions" "Codex archived sessions"

  sync_index_file "$CLAUDE_SRC/history.jsonl" "$STORE/claude/indexes/history.jsonl"
  sync_index_file "$CODEX_SRC/history.jsonl" "$STORE/codex/indexes/history.jsonl"
  sync_index_file "$CODEX_SRC/session_index.jsonl" "$STORE/codex/indexes/session_index.jsonl"
}

sync_environment_item() {
  local src="$1" relative_dst="$2" snapshot_home="$3" dst dst_parent previous
  [ -e "$src" ] || [ -L "$src" ] || return 0
  dst="$snapshot_home/$relative_dst"
  mkdir -p "$(dirname "$dst")"
  if [ -d "$src" ] && [ ! -L "$src" ]; then
    dst_parent="$(dirname "$dst")"
    previous="$ENV_PREVIOUS_HOME/$(dirname "$relative_dst")"
    if [ -n "$ENV_PREVIOUS_HOME" ] && [ -d "$previous" ]; then
      "$RSYNC_BIN" -a "${ENV_RSYNC_FILTER_ARGS[@]}" --link-dest="$previous" \
        "$src" "$dst_parent/" >> "$LOG_FILE" 2>&1 \
        || fail "环境目录同步失败: $src"
    else
      "$RSYNC_BIN" -a "${ENV_RSYNC_FILTER_ARGS[@]}" "$src" "$dst_parent/" >> "$LOG_FILE" 2>&1 \
        || fail "环境目录同步失败: $src"
    fi
  else
    previous="$ENV_PREVIOUS_HOME/$(dirname "$relative_dst")"
    if [ -n "$ENV_PREVIOUS_HOME" ] && [ -d "$previous" ]; then
      "$RSYNC_BIN" -a "${ENV_RSYNC_FILTER_ARGS[@]}" --link-dest="$previous" \
        "$src" "$(dirname "$dst")/" >> "$LOG_FILE" 2>&1 \
        || fail "环境文件同步失败: $src"
    else
      "$RSYNC_BIN" -a "${ENV_RSYNC_FILTER_ARGS[@]}" "$src" "$(dirname "$dst")/" >> "$LOG_FILE" 2>&1 \
        || fail "环境文件同步失败: $src"
    fi
  fi
}

preserve_environment_root_mode() {
  local src="$1" dst="$2" mode
  [ -d "$src" ] && [ ! -L "$src" ] || return 0
  mkdir -p "$dst"
  if mode="$(stat -f '%Lp' "$src" 2>/dev/null)"; then
    :
  else
    mode="$(stat -c '%a' "$src")"
  fi
  chmod "$mode" "$dst" || fail "无法保留环境根目录权限: $src"
}

sync_environment_automations() {
  local src="$CODEX_SRC/automations" dst="$1/home/.codex/automations" previous
  [ -d "$src" ] || return 0
  mkdir -p "$dst"
  previous="$ENV_PREVIOUS_HOME/.codex/automations"
  if [ -n "$ENV_PREVIOUS_HOME" ] && [ -d "$previous" ]; then
    "$RSYNC_BIN" -a "${ENV_RSYNC_FILTER_ARGS[@]}" --link-dest="$previous" --prune-empty-dirs \
      --include='*/' --include='automation.toml' --exclude='*' \
      "$src/" "$dst/" >> "$LOG_FILE" 2>&1 \
      || fail "Codex automation 定义同步失败: $src"
  else
    "$RSYNC_BIN" -a "${ENV_RSYNC_FILTER_ARGS[@]}" --prune-empty-dirs \
      --include='*/' --include='automation.toml' --exclude='*' \
      "$src/" "$dst/" >> "$LOG_FILE" 2>&1 \
      || fail "Codex automation 定义同步失败: $src"
  fi
}

populate_environment_snapshot() {
  local candidate="$1" name path

  preserve_environment_root_mode "$CLAUDE_SRC" "$candidate/home/.claude"
  preserve_environment_root_mode "$CODEX_SRC" "$candidate/home/.codex"
  preserve_environment_root_mode "$AGENTS_SRC" "$candidate/home/.agents"
  preserve_environment_root_mode "$CLAUDE_SRC/plugins" "$candidate/home/.claude/plugins"
  preserve_environment_root_mode "$CODEX_SRC/automations" "$candidate/home/.codex/automations"

  sync_environment_item "$CLAUDE_ROOT_JSON" ".claude.json" "$candidate/home"
  for name in \
    .mcp.json .superclaude-metadata.json CLAUDE.md settings.json settings.local.json settings-c.json \
    settings-lanes.json settings.json.glm settings.json.minimax repo-map.config.json \
    statusline-command.sh ccline-with-model.sh claude-with-notify.sh; do
    sync_environment_item "$CLAUDE_SRC/$name" ".claude/$name" "$candidate/home"
  done
  for path in "$CLAUDE_SRC"/MODE_*.md "$CLAUDE_SRC"/MCP_*.md; do
    [ -e "$path" ] || [ -L "$path" ] || continue
    sync_environment_item "$path" ".claude/$(basename "$path")" "$candidate/home"
  done
  for name in \
    agents commands hooks output-styles rules-zh scripts skills \
    .omx .spec-workflow ccline memory; do
    sync_environment_item "$CLAUDE_SRC/$name" ".claude/$name" "$candidate/home"
  done
  for name in blocklist.json config.json installed_plugins.json known_marketplaces.json; do
    sync_environment_item "$CLAUDE_SRC/plugins/$name" ".claude/plugins/$name" "$candidate/home"
  done
  sync_environment_item "$CLAUDE_SRC/plugins/data" ".claude/plugins/data" "$candidate/home"

  for name in \
    config.toml AGENTS.md auth.json hooks.json ois_asset_upload.yaml version.json \
    gsd-file-manifest.json; do
    sync_environment_item "$CODEX_SRC/$name" ".codex/$name" "$candidate/home"
  done
  for name in \
    agents commands hooks prompts rules skills skills.disabled \
    .omx get-shit-done memories; do
    sync_environment_item "$CODEX_SRC/$name" ".codex/$name" "$candidate/home"
  done
  sync_environment_automations "$candidate"

  sync_environment_item "$AGENTS_SRC/.skill-lock.json" ".agents/.skill-lock.json" "$candidate/home"
  sync_environment_item "$AGENTS_SRC/skills" ".agents/skills" "$candidate/home"
  sync_environment_item "$AGENTS_SRC/plugins" ".agents/plugins" "$candidate/home"
}

write_environment_checksums() {
  local home_dir="$1" output="$2"
  (
    cd "$home_dir"
    find . -type f -exec shasum -a 256 {} + | LC_ALL=C sort
  ) > "$output"
}

write_environment_symlinks() {
  local home_dir="$1" output="$2"
  (
    cd "$home_dir"
    while IFS= read -r -d '' link; do
      printf '%s\t%s\n' "$link" "$(readlink "$link")"
    done < <(find . -type l -print0)
  ) | LC_ALL=C sort > "$output"
}

tool_version() {
  local tool="$1" first_line
  if ! command -v "$tool" >/dev/null 2>&1; then
    printf 'unavailable\n'
    return
  fi
  first_line="$("$tool" --version 2>&1 | head -n 1 || true)"
  [ -n "$first_line" ] || first_line="unknown"
  printf '%s\n' "$first_line" | tr '\t\r\n' '   '
}

write_environment_metadata() {
  local snapshot_dir="$1" snapshot_id="$2"
  write_environment_checksums "$snapshot_dir/home" "$snapshot_dir/checksums.sha256"
  write_environment_symlinks "$snapshot_dir/home" "$snapshot_dir/symlinks.tsv"
  {
    printf 'format=1\n'
    printf 'snapshot=%s\n' "$snapshot_id"
    printf 'created_at=%s\n' "$(date '+%Y-%m-%dT%H:%M:%S%z')"
    printf 'external_symlinks=preserved_not_followed\n'
    printf 'claude_version=%s\n' "$(tool_version claude)"
    printf 'codex_version=%s\n' "$(tool_version codex)"
  } > "$snapshot_dir/manifest.txt"
}

create_environment_snapshot() {
  local snapshot_id snapshot_dir latest_tmp changes
  snapshot_id="$(date '+%Y%m%dT%H%M%S')-$$"
  snapshot_dir="$ENVIRONMENT_DIR/snapshots/$snapshot_id"
  ACTIVE_TEMP="$ENVIRONMENT_DIR/snapshots/.pending-$snapshot_id"
  ENV_PREVIOUS_HOME=""
  if [ -d "$ENVIRONMENT_DIR/latest/home" ]; then
    ENV_PREVIOUS_HOME="$ENVIRONMENT_DIR/latest/home"
  fi
  mkdir -p "$ACTIVE_TEMP/home"

  populate_environment_snapshot "$ACTIVE_TEMP"

  if [ -n "$ENV_PREVIOUS_HOME" ]; then
    changes="$("$RSYNC_BIN" -ani --omit-dir-times --delete \
      "$ACTIVE_TEMP/home/" "$ENV_PREVIOUS_HOME/" 2>> "$LOG_FILE")" \
      || fail "环境快照差异检查失败"
    if [ -z "$changes" ]; then
      rm -rf -- "$ACTIVE_TEMP"
      ACTIVE_TEMP=""
      log "环境未变化，沿用现有快照"
      return 0
    fi
    log "检测到环境变化: $(printf '%s\n' "$changes" | head -n 5 | tr '\n' ';')"
  fi

  write_environment_metadata "$ACTIVE_TEMP" "$snapshot_id"
  mv "$ACTIVE_TEMP" "$snapshot_dir"
  ACTIVE_TEMP=""
  latest_tmp="$ENVIRONMENT_DIR/.latest.$$"
  ln -s "snapshots/$snapshot_id" "$latest_tmp"
  mv -fh "$latest_tmp" "$ENVIRONMENT_DIR/latest"
  chmod 700 "$snapshot_dir" 2>/dev/null || true
  log "环境快照已创建: $snapshot_id ($(human_size "$snapshot_dir"))"
}

cmd_backup_environment() {
  ensure_dirs
  acquire_lock
  trap cleanup EXIT
  trap 'exit 130' INT
  trap 'exit 143' HUP TERM

  log "环境附加层备份开始"
  create_environment_snapshot
  log "环境附加层备份完成"
}

verify_environment_snapshot() {
  local snapshot_dir="${1:-$ENVIRONMENT_DIR/latest}" current_checksums current_symlinks rc=0
  [ -d "$snapshot_dir/home" ] || {
    echo "环境快照验证失败: latest 不存在" >&2
    return 1
  }
  [ -f "$snapshot_dir/checksums.sha256" ] || {
    echo "环境快照验证失败: 缺少 checksums.sha256" >&2
    return 1
  }
  [ -f "$snapshot_dir/symlinks.tsv" ] || {
    echo "环境快照验证失败: 缺少 symlinks.tsv" >&2
    return 1
  }
  [ -f "$snapshot_dir/manifest.txt" ] || {
    echo "环境快照验证失败: 缺少 manifest.txt" >&2
    return 1
  }

  current_checksums="$(mktemp "$STATE_DIR/environment-checksums.XXXXXX")"
  current_symlinks="$(mktemp "$STATE_DIR/environment-symlinks.XXXXXX")"
  write_environment_checksums "$snapshot_dir/home" "$current_checksums"
  write_environment_symlinks "$snapshot_dir/home" "$current_symlinks"
  cmp -s "$snapshot_dir/checksums.sha256" "$current_checksums" || rc=1
  cmp -s "$snapshot_dir/symlinks.tsv" "$current_symlinks" || rc=1
  rm -f -- "$current_checksums" "$current_symlinks"

  if [ "$rc" -ne 0 ]; then
    echo "环境快照验证失败: 文件内容、文件集合或软链目标与清单不一致" >&2
    return 1
  fi
  echo "环境快照验证通过: $(readlink "$ENVIRONMENT_DIR/latest" 2>/dev/null || printf 'latest')"
}

cmd_verify_environment() {
  ensure_dirs
  verify_environment_snapshot
}

cmd_restore_environment() {
  local mode="${1:-preview}" snapshot_dir="$ENVIRONMENT_DIR/latest"
  local restore_id pre_restore_dir item
  case "$mode" in
    preview) ;;
    --apply) ;;
    *)
      echo "用法: $0 restore-environment [--apply]" >&2
      return 1
      ;;
  esac

  ensure_dirs
  acquire_lock
  trap cleanup EXIT
  trap 'exit 130' INT
  trap 'exit 143' HUP TERM
  verify_environment_snapshot "$snapshot_dir" >/dev/null \
    || fail "拒绝恢复：latest 环境快照未通过完整性校验"
  mkdir -p "$RESTORE_HOME"

  if [ "$mode" = "preview" ]; then
    echo "================ 环境恢复预览 ================"
    while IFS= read -r -d '' item; do
      "$RSYNC_BIN" -ani --omit-dir-times "$item" "$RESTORE_HOME/" \
        || fail "环境恢复预览失败: $item"
    done < <(find "$snapshot_dir/home" -mindepth 1 -maxdepth 1 -print0)
    echo "仅预览，未写入。确认后执行: $0 restore-environment --apply"
    return 0
  fi

  restore_id="$(date '+%Y%m%dT%H%M%S')-$$"
  pre_restore_dir="$ENVIRONMENT_DIR/pre-restore/$restore_id"
  mkdir -p "$pre_restore_dir"
  while IFS= read -r -d '' item; do
    "$RSYNC_BIN" -a --omit-dir-times --backup --backup-dir="$pre_restore_dir" \
      "$item" "$RESTORE_HOME/" >> "$LOG_FILE" 2>&1 \
      || fail "环境恢复失败: $item（详见 $LOG_FILE）"
  done < <(find "$snapshot_dir/home" -mindepth 1 -maxdepth 1 -print0)
  echo "环境恢复完成: $RESTORE_HOME"
  echo "被覆盖的原文件已保存到: $pre_restore_dir"
  echo "CLI 二进制与插件缓存未包含在快照中；必要时重新安装或登录。"
}

write_last_success() {
  local tmp="$STATE_DIR/last-success.tmp.$$"
  date '+%Y-%m-%dT%H:%M:%S%z' > "$tmp"
  mv "$tmp" "$STATE_DIR/last-success"
}

print_result() {
  log "结果: Claude=$(count_jsonl "$STORE/claude/projects") 个 JSONL, Codex=$(codex_session_count) 个 JSONL, session=$(human_size "$STORE"), 环境层=$(human_size "$ENVIRONMENT_DIR")"
}

cmd_run() {
  ensure_dirs
  acquire_lock
  trap cleanup EXIT
  trap 'exit 130' INT
  trap 'exit 143' HUP TERM

  log "session + 环境附加层增量备份开始"
  sync_live
  create_environment_snapshot
  write_last_success
  print_result
  log "备份完成"
}

# backfill 合并规则：同一路径保留字节数更大的 JSONL。
# 对 append-only 日志，较大文件代表观察到的更完整前缀；不做 checksum 全量读取。
IMPORT_ADDED=0
IMPORT_GROWN=0
IMPORT_SKIPPED=0

copy_if_larger() {
  local src="$1" dst="$2" src_size dst_size tmp
  src_size="$(file_size "$src")"
  if [ -f "$dst" ]; then
    dst_size="$(file_size "$dst")"
    if [ "$src_size" -le "$dst_size" ]; then
      IMPORT_SKIPPED=$((IMPORT_SKIPPED + 1))
      return 0
    fi
  else
    dst_size=-1
  fi

  mkdir -p "$(dirname "$dst")"
  tmp="$dst.import.$$"
  cp -p "$src" "$tmp" || return 1
  mv "$tmp" "$dst" || return 1
  chmod 600 "$dst" 2>/dev/null || true
  if [ "$dst_size" -lt 0 ]; then
    IMPORT_ADDED=$((IMPORT_ADDED + 1))
  else
    IMPORT_GROWN=$((IMPORT_GROWN + 1))
  fi
}

import_jsonl_tree() {
  local src="$1" dst="$2" file rel
  [ -d "$src" ] || return 0
  while IFS= read -r -d '' file; do
    rel="${file#"$src/"}"
    copy_if_larger "$file" "$dst/$rel" || return 1
  done < <(find "$src" -type f -name '*.jsonl' -print0)
}

import_named_dirs() {
  local search_root="$1" dirname_to_find="$2" dst="$3" found
  [ -d "$search_root" ] || return 0
  while IFS= read -r -d '' found; do
    import_jsonl_tree "$found" "$dst" || return 1
  done < <(find "$search_root" -type d -name "$dirname_to_find" -print0)
}

backfill_loose_sources() {
  log "回填本机及旧 mirror 中仍可见的历史 session"

  import_jsonl_tree "$CLAUDE_SRC/projects.old" "$STORE/claude/projects"
  import_named_dirs "$CLAUDE_SRC/backup" "projects" "$STORE/claude/projects"
  import_named_dirs "$CLAUDE_SRC/backup.old" "projects" "$STORE/claude/projects"
  import_jsonl_tree "$LEGACY_MIRROR/claude-code/projects" "$STORE/claude/projects"
  import_jsonl_tree "$LEGACY_MIRROR/claude-code/projects.old" "$STORE/claude/projects"
  import_named_dirs "$LEGACY_MIRROR/claude-code/backup" "projects" "$STORE/claude/projects"
  import_named_dirs "$LEGACY_MIRROR/claude-code/backup.old" "projects" "$STORE/claude/projects"

  import_jsonl_tree "$CODEX_SRC/sessions.old" "$STORE/codex/sessions"
  import_jsonl_tree "$CODEX_SRC/archived_sessions.old" "$STORE/codex/archived_sessions"
  import_named_dirs "$CODEX_SRC/backup" "sessions" "$STORE/codex/sessions"
  import_named_dirs "$CODEX_SRC/backup.old" "sessions" "$STORE/codex/sessions"
  import_jsonl_tree "$LEGACY_MIRROR/codex-cli/sessions" "$STORE/codex/sessions"
  import_jsonl_tree "$LEGACY_MIRROR/codex-cli/sessions.old" "$STORE/codex/sessions"
  import_jsonl_tree "$LEGACY_MIRROR/codex-cli/archived_sessions" "$STORE/codex/archived_sessions"
  import_jsonl_tree "$LEGACY_MIRROR/codex-cli/archived_sessions.old" "$STORE/codex/archived_sessions"
  import_named_dirs "$LEGACY_MIRROR/codex-cli/backup" "sessions" "$STORE/codex/sessions"
  import_named_dirs "$LEGACY_MIRROR/codex-cli/backup.old" "sessions" "$STORE/codex/sessions"
}

import_extracted_archive() {
  local root="$1"

  import_jsonl_tree "$root/claude-code/projects" "$STORE/claude/projects"
  import_jsonl_tree "$root/claude-code/projects.old" "$STORE/claude/projects"
  import_named_dirs "$root/claude-code/backup" "projects" "$STORE/claude/projects"
  import_named_dirs "$root/claude-code/backup.old" "projects" "$STORE/claude/projects"

  import_jsonl_tree "$root/codex-cli/sessions" "$STORE/codex/sessions"
  import_jsonl_tree "$root/codex-cli/sessions.old" "$STORE/codex/sessions"
  import_jsonl_tree "$root/codex-cli/archived_sessions" "$STORE/codex/archived_sessions"
  import_jsonl_tree "$root/codex-cli/archived_sessions.old" "$STORE/codex/archived_sessions"
  import_named_dirs "$root/codex-cli/backup" "sessions" "$STORE/codex/sessions"
  import_named_dirs "$root/codex-cli/backup.old" "sessions" "$STORE/codex/sessions"
}

backfill_one_archive() {
  local archive="$1" base marker size marker_size marker_tmp tar_error rc=0
  base="$(basename "$archive")"
  marker="$STATE_DIR/legacy-archives/$base.done"
  size="$(file_size "$archive")"
  marker_size=""
  [ -f "$marker" ] && marker_size="$(cat "$marker" 2>/dev/null || true)"
  if [ "$marker_size" = "$size" ]; then
    log "旧归档已回填，跳过: $base"
    return 0
  fi

  ACTIVE_TEMP="$(mktemp -d "$STATE_DIR/archive-import.XXXXXX")"
  log "一次性读取旧归档: $base ($(human_size "$archive"))"
  tar_error="$ACTIVE_TEMP/tar-error.log"
  "$TAR_BIN" -xzf "$archive" -C "$ACTIVE_TEMP" \
    --include='*.jsonl' >> "$LOG_FILE" 2> "$tar_error" || rc=$?
  if [ "$rc" -ne 0 ]; then
    # bsdtar 在归档没有任何 JSONL 时返回 1；这不是损坏。其它错误仍 fail-fast。
    if grep -Ev '(^[^:]+: .*: Not found in archive$|^[^:]+: Error exit delayed from previous errors\.$|^[[:space:]]*$)' \
      "$tar_error" | grep -q .; then
      cat "$tar_error" >> "$LOG_FILE"
      fail "旧归档读取失败: $archive"
    fi
  fi
  cat "$tar_error" >> "$LOG_FILE"

  import_extracted_archive "$ACTIVE_TEMP" || fail "旧归档合并失败: $archive"
  rm -rf -- "$ACTIVE_TEMP"
  ACTIVE_TEMP=""

  marker_tmp="$marker.tmp.$$"
  printf '%s\n' "$size" > "$marker_tmp"
  mv "$marker_tmp" "$marker"
  log "旧归档回填完成: $base"
}

backfill_archives() {
  local archive found=0
  [ -d "$LEGACY_BY_WEEK_DIR" ] || {
    log "没有旧版 by-week 归档，跳过: $LEGACY_BY_WEEK_DIR"
    return 0
  }
  for archive in "$LEGACY_BY_WEEK_DIR"/*.tar.gz; do
    [ -f "$archive" ] || continue
    found=1
    backfill_one_archive "$archive"
  done
  [ "$found" = "1" ] || log "没有旧版 by-week 归档，跳过"
}

cmd_backfill() {
  ensure_dirs
  acquire_lock
  trap cleanup EXIT
  trap 'exit 130' INT
  trap 'exit 143' HUP TERM

  log "session 历史回填开始；此命令仅迁移期需要，日常 run 不再读取 tar.gz"
  sync_live
  backfill_loose_sources
  backfill_archives
  sync_live
  create_environment_snapshot
  write_last_success
  log "回填统计: 新增=$IMPORT_ADDED, 扩展=$IMPORT_GROWN, 已有较完整副本=$IMPORT_SKIPPED"
  print_result
  log "历史回填完成"
}

VERIFY_CHECKED=0
VERIFY_FAILED=0
VERIFY_PENDING=0

verify_tree() {
  local src="$1" dst="$2" changes line code rel file backup_file
  local src_size dst_size mtime age now
  [ -d "$src" ] || return 0
  VERIFY_CHECKED=$((VERIFY_CHECKED + $(count_jsonl "$src")))
  changes="$(mktemp "$STATE_DIR/verify.XXXXXX")"
  "$RSYNC_BIN" -an --append --prune-empty-dirs --itemize-changes \
    --include='*/' --include='*.jsonl' --exclude='*' \
    "$src/" "$dst/" > "$changes" 2>> "$LOG_FILE" \
    || { rm -f "$changes"; fail "verify 的 rsync dry-run 失败: $src"; }

  now="$(date +%s)"
  while IFS= read -r line; do
    code="${line%% *}"
    case "$code" in
      *f*) ;;
      *) continue ;;
    esac
    rel="${line#* }"
    file="$src/$rel"
    backup_file="$dst/$rel"
    [ -f "$file" ] || continue
    src_size="$(file_size "$file")"
    if [ -f "$backup_file" ]; then
      dst_size="$(file_size "$backup_file")"
    else
      dst_size=-1
    fi
    [ "$dst_size" -ge "$src_size" ] && continue

    mtime="$(file_mtime "$file")"
    age=$((now - mtime))
    if [ "$age" -ge 0 ] && [ "$age" -le "$ACTIVE_GRACE_SECONDS" ]; then
      printf '活跃待补齐: %s (source=%s backup=%s, age=%ss)\n' \
        "$backup_file" "$src_size" "$dst_size" "$age" >&2
      VERIFY_PENDING=$((VERIFY_PENDING + 1))
    else
      printf '缺失或较短: %s (source=%s backup=%s, age=%ss)\n' \
        "$backup_file" "$src_size" "$dst_size" "$age" >&2
      VERIFY_FAILED=$((VERIFY_FAILED + 1))
    fi
  done < "$changes"
  rm -f "$changes"
}

cmd_verify() {
  ensure_dirs
  verify_tree "$CLAUDE_SRC/projects" "$STORE/claude/projects"
  verify_tree "$CODEX_SRC/sessions" "$STORE/codex/sessions"
  verify_tree "$CODEX_SRC/archived_sessions" "$STORE/codex/archived_sessions"
  if [ "$VERIFY_FAILED" -ne 0 ]; then
    echo "验证失败: 检查 $VERIFY_CHECKED 个当前可见 session，$VERIFY_FAILED 个陈旧文件缺失或较短，$VERIFY_PENDING 个活跃文件待补齐" >&2
    return 1
  fi
  echo "验证通过: 检查 $VERIFY_CHECKED 个当前可见 session；$VERIFY_PENDING 个最近写入文件将在下次 run 继续补齐"
  verify_environment_snapshot
}

cmd_status() {
  echo "================ AI session + 环境备份状态 ================"
  printf '%-18s %s\n' "备份目录:" "$STORE"
  printf '%-18s %s\n' "总占用:" "$(human_size "$STORE")"
  printf '%-18s %s\n' "Claude JSONL:" "$(count_jsonl "$STORE/claude/projects")"
  printf '%-18s %s\n' "Codex JSONL:" "$(codex_session_count)"
  printf '%-18s %s\n' "上次成功:" "$([ -f "$STATE_DIR/last-success" ] && cat "$STATE_DIR/last-success" || echo 从未)"
  local done_count=0 total_count=0 environment_count=0 environment_latest="从未"
  if [ -d "$ENVIRONMENT_DIR/snapshots" ]; then
    environment_count="$(find "$ENVIRONMENT_DIR/snapshots" -mindepth 1 -maxdepth 1 -type d ! -name '.pending-*' | wc -l | tr -d ' ')"
  fi
  [ -L "$ENVIRONMENT_DIR/latest" ] && environment_latest="$(readlink "$ENVIRONMENT_DIR/latest")"
  printf '%-18s %s\n' "环境目录:" "$ENVIRONMENT_DIR"
  printf '%-18s %s\n' "环境占用:" "$(human_size "$ENVIRONMENT_DIR")"
  printf '%-18s %s\n' "环境 latest:" "$environment_latest"
  printf '%-18s %s\n' "环境版本:" "$environment_count"
  [ -d "$STATE_DIR/legacy-archives" ] && done_count="$(find "$STATE_DIR/legacy-archives" -type f -name '*.done' | wc -l | tr -d ' ')"
  [ -d "$LEGACY_BY_WEEK_DIR" ] && total_count="$(find "$LEGACY_BY_WEEK_DIR" -maxdepth 1 -type f -name '*.tar.gz' | wc -l | tr -d ' ')"
  printf '%-18s %s/%s\n' "旧归档回填:" "$done_count" "$total_count"
  if [ -d "$BACKUP_ROOT/mirror" ] || [ -d "$BACKUP_ROOT/archives/by-week" ]; then
    printf '%-18s %s\n' "旧 mirror:" "$(human_size "$BACKUP_ROOT/mirror")"
    printf '%-18s %s\n' "旧归档:" "$(human_size "$BACKUP_ROOT/archives")"
    printf '%-18s %s\n' "备份根总占用:" "$(human_size "$BACKUP_ROOT")（确认新备份后再单独清理）"
  fi
}

cmd_dry_run() {
  echo "================ session + 环境附加层备份预览 ================"
  printf '%-18s %s\n' "目标:" "$STORE"
  printf '%-18s %s (%s JSONL)\n' "Claude:" "$CLAUDE_SRC/projects" "$(count_jsonl "$CLAUDE_SRC/projects")"
  printf '%-18s %s (%s JSONL)\n' "Codex sessions:" "$CODEX_SRC/sessions" "$(count_jsonl "$CODEX_SRC/sessions")"
  printf '%-18s %s (%s JSONL)\n' "Codex archived:" "$CODEX_SRC/archived_sessions" "$(count_jsonl "$CODEX_SRC/archived_sessions")"
  printf '%-18s %s\n' "配置/skills:" "$ENVIRONMENT_DIR/latest"
  echo "session 策略: rsync --append，不使用 --delete；源端删除/缩短不传播"
  echo "环境策略: 配置/skills 白名单的版本化硬链接快照；外部软链不解引用"
  echo "明确排除: session、插件缓存、CLI 二进制、浏览器数据、临时目录和 automation 虚拟环境"
}

cmd_search() {
  [ "$#" -gt 0 ] || fail "search 需要关键词"
  local query="$*"
  if command -v rg >/dev/null 2>&1; then
    rg -n -F --glob '*.jsonl' -- "$query" "$STORE"
  else
    grep -RFn --include='*.jsonl' -- "$query" "$STORE"
  fi
}

cmd_install_launchd() {
  ensure_dirs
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
        <key>PATH</key><string>$HOME/.local/bin:$HOME/.npm-global/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin</string>
        <key>HOME</key><string>$HOME</string>
        <key>BACKUP_ROOT</key><string>$BACKUP_ROOT</string>
    </dict>
</dict>
</plist>
PLIST_EOF
  launchctl unload "$PLIST" 2>/dev/null || true
  launchctl load "$PLIST" 2>&1 || fail "launchctl load 失败: $PLIST"
  echo "已安装 launchd: ${LABEL}（每天 03:17）"
}

cmd_uninstall_launchd() {
  launchctl unload "$PLIST" 2>/dev/null || true
  rm -f "$PLIST"
  echo "已卸载 launchd: $LABEL"
}

cmd_kick() {
  launchctl start "$LABEL" 2>/dev/null || fail "启动失败，任务可能未加载: $LABEL"
  echo "已异步触发 ${LABEL}；用 '$SCRIPT_PATH status' 查看结果"
}

usage() {
  cat <<EOF
用法: $0 {run|backup-environment|verify-environment|restore-environment [--apply]|backfill|verify|status|dry-run|search <关键词>|install-launchd|uninstall-launchd|kick}

  run       日常增量备份 session，并扫描小体积配置/skills 附加层
  backup-environment  备份 Claude Code / Codex 的配置与 skills 白名单
  verify-environment  校验 latest 环境快照的内容与软链清单
  restore-environment 默认预览；--apply 恢复 latest，覆盖前保留原文件
  backfill  一次性吸收 *.old、内置 backup 和旧版 by-week tar.gz
  verify    核对 session 副本长度，并完整校验 latest 环境快照
EOF
}

case "${1:-run}" in
  run) cmd_run ;;
  backup-environment) cmd_backup_environment ;;
  verify-environment) cmd_verify_environment ;;
  restore-environment) shift; cmd_restore_environment "$@" ;;
  backfill) cmd_backfill ;;
  verify) cmd_verify ;;
  status) cmd_status ;;
  dry-run|dry) cmd_dry_run ;;
  search) shift; cmd_search "$@" ;;
  install-launchd) cmd_install_launchd ;;
  uninstall-launchd) cmd_uninstall_launchd ;;
  kick) cmd_kick ;;
  -h|--help|help) usage ;;
  *) usage >&2; exit 1 ;;
esac
