#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="$ROOT_DIR/bin/backup-ai-sessions.sh"
TEST_ROOT="$(mktemp -d)"
CLAUDE_TEST_SRC="$TEST_ROOT/claude"
CODEX_TEST_SRC="$TEST_ROOT/codex"
AGENTS_TEST_SRC="$TEST_ROOT/agents"
CLAUDE_ROOT_TEST_JSON="$TEST_ROOT/.claude.json"
RESTORE_TEST_HOME="$TEST_ROOT/restore-home"
BACKUP_TEST_ROOT="$TEST_ROOT/backup"
LEGACY_TEST_MIRROR="$TEST_ROOT/legacy-mirror"
LEGACY_TEST_ARCHIVES="$TEST_ROOT/legacy-archives"
ARCHIVE_SOURCE="$TEST_ROOT/archive-source"

cleanup_test() {
  rm -rf -- "$TEST_ROOT"
}
trap cleanup_test EXIT

fail_test() {
  echo "FAIL: $*" >&2
  exit 1
}

assert_file() {
  [ -f "$1" ] || fail_test "文件不存在: $1"
}

assert_not_file() {
  [ ! -f "$1" ] || fail_test "不应复制此文件: $1"
}

assert_same() {
  cmp -s "$1" "$2" || fail_test "文件内容不同: $1 <> $2"
}

assert_symlink() {
  [ -L "$1" ] || fail_test "应为软链: $1"
}

file_inode() {
  if stat -f '%i' "$1" >/dev/null 2>&1; then
    stat -f '%i' "$1"
  else
    stat -c '%i' "$1"
  fi
}

file_mode() {
  if stat -f '%Lp' "$1" >/dev/null 2>&1; then
    stat -f '%Lp' "$1"
  else
    stat -c '%a' "$1"
  fi
}

run_backup() {
  BACKUP_ROOT="$BACKUP_TEST_ROOT" \
  CLAUDE_SRC="$CLAUDE_TEST_SRC" \
  CODEX_SRC="$CODEX_TEST_SRC" \
  AGENTS_SRC="$AGENTS_TEST_SRC" \
  CLAUDE_ROOT_JSON="$CLAUDE_ROOT_TEST_JSON" \
  RESTORE_HOME="$RESTORE_TEST_HOME" \
  LEGACY_MIRROR="$LEGACY_TEST_MIRROR" \
  LEGACY_BY_WEEK_DIR="$LEGACY_TEST_ARCHIVES" \
  TAR_BIN="${TAR_BIN:-tar}" \
    "$SCRIPT" "$@"
}

mkdir -p \
  "$CLAUDE_TEST_SRC/projects/-work" \
  "$CLAUDE_TEST_SRC/agents" \
  "$CLAUDE_TEST_SRC/hooks" \
  "$CLAUDE_TEST_SRC/rules" \
  "$CLAUDE_TEST_SRC/skills/local-skill" \
  "$CLAUDE_TEST_SRC/skills/local-skill/.git" \
  "$CLAUDE_TEST_SRC/skills/local-skill/__pycache__" \
  "$CLAUDE_TEST_SRC/.third-party-tool" \
  "$CLAUDE_TEST_SRC/plugins/data/plugin-state" \
  "$CLAUDE_TEST_SRC/plugins/cache/large-plugin" \
  "$CODEX_TEST_SRC/sessions/2026/08/31" \
  "$CODEX_TEST_SRC/archived_sessions" \
  "$CODEX_TEST_SRC/agents" \
  "$CODEX_TEST_SRC/hooks" \
  "$CODEX_TEST_SRC/rules" \
  "$CODEX_TEST_SRC/skills/codex-skill" \
  "$CODEX_TEST_SRC/third-party-runtime" \
  "$CODEX_TEST_SRC/automations/daily/.venv" \
  "$CODEX_TEST_SRC/memories" \
  "$CODEX_TEST_SRC/vendor_imports/skills/.git" \
  "$CODEX_TEST_SRC/plugins/cache/large-plugin" \
  "$AGENTS_TEST_SRC/skills/shared-skill" \
  "$AGENTS_TEST_SRC/plugins/shared-plugin" \
  "$LEGACY_TEST_ARCHIVES"

CLAUDE_LOG="$CLAUDE_TEST_SRC/projects/-work/11111111-1111-1111-1111-111111111111.jsonl"
CODEX_LOG="$CODEX_TEST_SRC/sessions/2026/08/31/rollout-2026-08-31T10-00-00-test.jsonl"
ARCHIVED_LOG="$CODEX_TEST_SRC/archived_sessions/rollout-2026-08-01T10-00-00-archived.jsonl"

printf '%s\n' '{"message":"dormant-start"}' > "$CLAUDE_LOG"
printf '%s\n' '{"message":"codex-live"}' > "$CODEX_LOG"
printf '%s\n' '{"message":"codex-archived"}' > "$ARCHIVED_LOG"
printf '%s\n' 'large tool output must not be copied' > "$CLAUDE_TEST_SRC/projects/-work/tool-result.txt"
printf '%s\n' '{"display":"claude index"}' > "$CLAUDE_TEST_SRC/history.jsonl"
printf '%s\n' '{"display":"codex history"}' > "$CODEX_TEST_SRC/history.jsonl"
printf '%s\n' '{"id":"codex index"}' > "$CODEX_TEST_SRC/session_index.jsonl"
printf '%s\n' '{"theme":"dark"}' > "$CLAUDE_ROOT_TEST_JSON"
printf '%s\n' '{"enabledPlugins":{}}' > "$CLAUDE_TEST_SRC/settings.json"
printf '%s\n' '{"permissions":{}}' > "$CLAUDE_TEST_SRC/settings.local.json"
printf '%s\n' '{"mcpServers":{}}' > "$CLAUDE_TEST_SRC/.mcp.json"
printf '%s\n' '# Global instructions' > "$CLAUDE_TEST_SRC/CLAUDE.md"
printf '%s\n' 'claude agent' > "$CLAUDE_TEST_SRC/agents/reviewer.md"
printf '%s\n' '#!/bin/sh' > "$CLAUDE_TEST_SRC/hooks/guard.sh"
printf '%s\n' 'generic rule' > "$CLAUDE_TEST_SRC/rules/general.md"
printf '%s\n' '{"private":true}' > "$CLAUDE_TEST_SRC/private-tool.json"
printf '%s\n' 'private state' > "$CLAUDE_TEST_SRC/.third-party-tool/state"
printf '%s\n' 'claude skill' > "$CLAUDE_TEST_SRC/skills/local-skill/SKILL.md"
printf '%s\n' 'git metadata must not be copied' > "$CLAUDE_TEST_SRC/skills/local-skill/.git/config"
printf '%s\n' 'bytecode must not be copied' > "$CLAUDE_TEST_SRC/skills/local-skill/__pycache__/helper.pyc"
mkfifo "$CLAUDE_TEST_SRC/skills/local-skill/runtime.pipe"
printf '%s\n' '{"plugins":{}}' > "$CLAUDE_TEST_SRC/plugins/installed_plugins.json"
printf '%s\n' 'plugin state' > "$CLAUDE_TEST_SRC/plugins/data/plugin-state/state.txt"
printf '%s\n' 'codex skill' > "$CODEX_TEST_SRC/skills/codex-skill/SKILL.md"
printf '%s\n' 'model = "test"' > "$CODEX_TEST_SRC/config.toml"
printf '%s\n' '# Codex instructions' > "$CODEX_TEST_SRC/AGENTS.md"
printf '%s\n' '{"tokens":"sensitive"}' > "$CODEX_TEST_SRC/auth.json"
printf '%s\n' '{"version":"test"}' > "$CODEX_TEST_SRC/version.json"
printf '%s\n' 'codex agent' > "$CODEX_TEST_SRC/agents/reviewer.md"
printf '%s\n' '#!/bin/sh' > "$CODEX_TEST_SRC/hooks/guard.sh"
printf '%s\n' 'generic rule' > "$CODEX_TEST_SRC/rules/general.md"
printf '%s\n' 'private config' > "$CODEX_TEST_SRC/private-service.yaml"
printf '%s\n' 'private runtime' > "$CODEX_TEST_SRC/third-party-runtime/state"
printf '%s\n' 'name = "daily"' > "$CODEX_TEST_SRC/automations/daily/automation.toml"
printf '%s\n' 'venv must not be copied' > "$CODEX_TEST_SRC/automations/daily/.venv/cache.bin"
printf '%s\n' 'memory note' > "$CODEX_TEST_SRC/memories/note.md"
printf '%s\n' 'upstream checkout must not be copied' > "$CODEX_TEST_SRC/vendor_imports/skills/.git/config"
printf '%s\n' 'codex plugin cache must not be copied' > "$CODEX_TEST_SRC/plugins/cache/large-plugin/cache.bin"
printf '%s\n' 'shared skill' > "$AGENTS_TEST_SRC/skills/shared-skill/SKILL.md"
printf '%s\n' '{"version":1}' > "$AGENTS_TEST_SRC/.skill-lock.json"
printf '%s\n' 'shared plugin' > "$AGENTS_TEST_SRC/plugins/shared-plugin/plugin.txt"
printf '%s\n' 'must not be copied' > "$CLAUDE_TEST_SRC/plugins/cache/large-plugin/cache.bin"
EXTERNAL_SKILL="$TEST_ROOT/external-skill"
mkdir -p "$EXTERNAL_SKILL"
printf '%s\n' 'external payload' > "$EXTERNAL_SKILL/SKILL.md"
ln -s "$EXTERNAL_SKILL" "$CLAUDE_TEST_SRC/skills/external-skill"
touch -t 202001010000 "$CLAUDE_LOG"

run_backup run

CLAUDE_BACKUP="$BACKUP_TEST_ROOT/session-logs/claude/projects/-work/$(basename "$CLAUDE_LOG")"
CODEX_BACKUP="$BACKUP_TEST_ROOT/session-logs/codex/sessions/2026/08/31/$(basename "$CODEX_LOG")"
ARCHIVED_BACKUP="$BACKUP_TEST_ROOT/session-logs/codex/archived_sessions/$(basename "$ARCHIVED_LOG")"

assert_same "$CLAUDE_LOG" "$CLAUDE_BACKUP"
assert_same "$CODEX_LOG" "$CODEX_BACKUP"
assert_same "$ARCHIVED_LOG" "$ARCHIVED_BACKUP"
assert_not_file "$BACKUP_TEST_ROOT/session-logs/claude/projects/-work/tool-result.txt"
assert_same "$CLAUDE_TEST_SRC/history.jsonl" "$BACKUP_TEST_ROOT/session-logs/claude/indexes/history.jsonl"

# 环境附加层：只收配置与 skills；插件缓存/session 不混入，外部软链不解引用。
assert_symlink "$BACKUP_TEST_ROOT/environment/latest"
ENV_LATEST="$BACKUP_TEST_ROOT/environment/latest/home"
assert_same "$CLAUDE_ROOT_TEST_JSON" "$ENV_LATEST/.claude.json"
assert_same "$CLAUDE_TEST_SRC/settings.json" "$ENV_LATEST/.claude/settings.json"
assert_same "$AGENTS_TEST_SRC/skills/shared-skill/SKILL.md" "$ENV_LATEST/.agents/skills/shared-skill/SKILL.md"
[ "$(file_mode "$ENV_LATEST/.claude")" = "$(file_mode "$CLAUDE_TEST_SRC")" ] \
  || fail_test "环境快照未保留 .claude 根目录权限"
[ "$(file_mode "$ENV_LATEST/.claude/skills")" = "$(file_mode "$CLAUDE_TEST_SRC/skills")" ] \
  || fail_test "环境快照未保留白名单目录权限"
[ "$(file_mode "$ENV_LATEST/.claude/plugins")" = "$(file_mode "$CLAUDE_TEST_SRC/plugins")" ] \
  || fail_test "环境快照未保留 Claude plugins 容器目录权限"
[ "$(file_mode "$ENV_LATEST/.codex/automations")" = "$(file_mode "$CODEX_TEST_SRC/automations")" ] \
  || fail_test "环境快照未保留 Codex automations 容器目录权限"
assert_symlink "$ENV_LATEST/.claude/skills/external-skill"
[ "$(readlink "$ENV_LATEST/.claude/skills/external-skill")" = "$EXTERNAL_SKILL" ] \
  || fail_test "外部软链目标被改写"
assert_not_file "$ENV_LATEST/.claude/plugins/cache/large-plugin/cache.bin"
assert_not_file "$ENV_LATEST/.claude/projects/-work/$(basename "$CLAUDE_LOG")"

# 白名单覆盖恢复工作环境所需的附加层，同时排除可重装/运行态目录。
assert_same "$CLAUDE_TEST_SRC/.mcp.json" "$ENV_LATEST/.claude/.mcp.json"
assert_same "$CLAUDE_TEST_SRC/CLAUDE.md" "$ENV_LATEST/.claude/CLAUDE.md"
assert_same "$CLAUDE_TEST_SRC/settings.local.json" "$ENV_LATEST/.claude/settings.local.json"
assert_same "$CLAUDE_TEST_SRC/agents/reviewer.md" "$ENV_LATEST/.claude/agents/reviewer.md"
assert_same "$CLAUDE_TEST_SRC/hooks/guard.sh" "$ENV_LATEST/.claude/hooks/guard.sh"
assert_same "$CLAUDE_TEST_SRC/rules/general.md" "$ENV_LATEST/.claude/rules/general.md"
assert_not_file "$ENV_LATEST/.claude/private-tool.json"
assert_not_file "$ENV_LATEST/.claude/.third-party-tool/state"
assert_not_file "$ENV_LATEST/.claude/skills/local-skill/.git/config"
assert_not_file "$ENV_LATEST/.claude/skills/local-skill/__pycache__/helper.pyc"
[ ! -p "$ENV_LATEST/.claude/skills/local-skill/runtime.pipe" ] \
  || fail_test "环境快照不应包含 FIFO 等特殊文件"
assert_same "$CLAUDE_TEST_SRC/plugins/installed_plugins.json" "$ENV_LATEST/.claude/plugins/installed_plugins.json"
assert_same "$CLAUDE_TEST_SRC/plugins/data/plugin-state/state.txt" "$ENV_LATEST/.claude/plugins/data/plugin-state/state.txt"
assert_same "$CODEX_TEST_SRC/config.toml" "$ENV_LATEST/.codex/config.toml"
assert_same "$CODEX_TEST_SRC/AGENTS.md" "$ENV_LATEST/.codex/AGENTS.md"
assert_same "$CODEX_TEST_SRC/auth.json" "$ENV_LATEST/.codex/auth.json"
assert_same "$CODEX_TEST_SRC/version.json" "$ENV_LATEST/.codex/version.json"
assert_same "$CODEX_TEST_SRC/agents/reviewer.md" "$ENV_LATEST/.codex/agents/reviewer.md"
assert_same "$CODEX_TEST_SRC/rules/general.md" "$ENV_LATEST/.codex/rules/general.md"
assert_same "$CODEX_TEST_SRC/automations/daily/automation.toml" "$ENV_LATEST/.codex/automations/daily/automation.toml"
assert_same "$CODEX_TEST_SRC/memories/note.md" "$ENV_LATEST/.codex/memories/note.md"
assert_not_file "$ENV_LATEST/.codex/private-service.yaml"
assert_not_file "$ENV_LATEST/.codex/third-party-runtime/state"
assert_same "$AGENTS_TEST_SRC/.skill-lock.json" "$ENV_LATEST/.agents/.skill-lock.json"
assert_same "$AGENTS_TEST_SRC/plugins/shared-plugin/plugin.txt" "$ENV_LATEST/.agents/plugins/shared-plugin/plugin.txt"
assert_not_file "$ENV_LATEST/.codex/automations/daily/.venv/cache.bin"
assert_not_file "$ENV_LATEST/.codex/vendor_imports/skills/.git/config"
assert_not_file "$ENV_LATEST/.codex/plugins/cache/large-plugin/cache.bin"
assert_not_file "$ENV_LATEST/.codex/sessions/2026/08/31/$(basename "$CODEX_LOG")"

# 环境没有变化时不制造重复快照。
SNAPSHOT_COUNT_BEFORE="$(find "$BACKUP_TEST_ROOT/environment/snapshots" -mindepth 1 -maxdepth 1 -type d | wc -l | tr -d ' ')"
UNCHANGED_OUTPUT="$(run_backup backup-environment 2>&1)"
printf '%s\n' "$UNCHANGED_OUTPUT" | grep -F '环境未变化，沿用现有快照' >/dev/null \
  || fail_test "环境未变化时仍创建了新快照: $UNCHANGED_OUTPUT"
SNAPSHOT_COUNT_AFTER="$(find "$BACKUP_TEST_ROOT/environment/snapshots" -mindepth 1 -maxdepth 1 -type d | wc -l | tr -d ' ')"
[ "$SNAPSHOT_COUNT_AFTER" = "$SNAPSHOT_COUNT_BEFORE" ] \
  || fail_test "环境未变化时快照数量变化: $SNAPSHOT_COUNT_BEFORE -> $SNAPSHOT_COUNT_AFTER"

# 配置变化/删除时生成新快照；旧版本保留，未变化的大文件以硬链接复用。
OLD_ENV_TARGET="$(readlink "$BACKUP_TEST_ROOT/environment/latest")"
OLD_ENV_HOME="$BACKUP_TEST_ROOT/environment/$OLD_ENV_TARGET/home"
OLD_SHARED_SKILL_INODE="$(file_inode "$OLD_ENV_HOME/.agents/skills/shared-skill/SKILL.md")"
printf '%s\n' '{"enabledPlugins":{"new-plugin":true}}' > "$CLAUDE_TEST_SRC/settings.json"
rm -f -- "$CLAUDE_TEST_SRC/plugins/data/plugin-state/state.txt"
run_backup backup-environment
NEW_ENV_TARGET="$(readlink "$BACKUP_TEST_ROOT/environment/latest")"
NEW_ENV_HOME="$BACKUP_TEST_ROOT/environment/$NEW_ENV_TARGET/home"
[ "$NEW_ENV_TARGET" != "$OLD_ENV_TARGET" ] || fail_test "配置变化后 latest 未切换到新快照"
grep -F 'new-plugin' "$NEW_ENV_HOME/.claude/settings.json" >/dev/null \
  || fail_test "latest 未包含更新后的配置"
grep -F '"enabledPlugins":{}' "$OLD_ENV_HOME/.claude/settings.json" >/dev/null \
  || fail_test "旧环境快照被改写"
assert_not_file "$NEW_ENV_HOME/.claude/plugins/data/plugin-state/state.txt"
assert_file "$OLD_ENV_HOME/.claude/plugins/data/plugin-state/state.txt"
[ "$(file_inode "$NEW_ENV_HOME/.agents/skills/shared-skill/SKILL.md")" = "$OLD_SHARED_SKILL_INODE" ] \
  || fail_test "未变化的 skill 没有通过硬链接复用"
assert_file "$BACKUP_TEST_ROOT/environment/$NEW_ENV_TARGET/checksums.sha256"
assert_file "$BACKUP_TEST_ROOT/environment/$NEW_ENV_TARGET/symlinks.tsv"
assert_file "$BACKUP_TEST_ROOT/environment/$NEW_ENV_TARGET/manifest.txt"
run_backup verify-environment | grep -F '环境快照验证通过' >/dev/null \
  || fail_test "完整环境快照未通过校验"

# 恢复默认只预览；--apply 才写入，覆盖前自动保存目标原文件。
mkdir -p "$RESTORE_TEST_HOME/.claude"
RESTORE_HOME_MODE_BEFORE="$(file_mode "$RESTORE_TEST_HOME")"
printf '%s\n' 'current machine config' > "$RESTORE_TEST_HOME/.claude/settings.json"
run_backup restore-environment | grep -F '仅预览，未写入' >/dev/null \
  || fail_test "restore-environment 默认模式不是只读预览"
grep -F 'current machine config' "$RESTORE_TEST_HOME/.claude/settings.json" >/dev/null \
  || fail_test "恢复预览意外修改了目标 HOME"
# 恢复与备份共用互斥锁，避免校验后 latest 在写入过程中切换。
mkdir -p "$BACKUP_TEST_ROOT/state/run.lock"
printf '%s\n' "$$" > "$BACKUP_TEST_ROOT/state/run.lock/pid"
if run_backup restore-environment >/dev/null 2>&1; then
  fail_test "已有备份进程时 restore-environment 未拒绝执行"
fi
rm -f -- "$BACKUP_TEST_ROOT/state/run.lock/pid"
rmdir "$BACKUP_TEST_ROOT/state/run.lock"
run_backup restore-environment --apply
[ "$(file_mode "$RESTORE_TEST_HOME")" = "$RESTORE_HOME_MODE_BEFORE" ] \
  || fail_test "恢复过程修改了 HOME 根目录权限"
assert_same "$NEW_ENV_HOME/.claude/settings.json" "$RESTORE_TEST_HOME/.claude/settings.json"
PRE_RESTORE_SETTINGS="$(find "$BACKUP_TEST_ROOT/environment/pre-restore" -type f -path '*/.claude/settings.json' | head -n 1)"
[ -n "$PRE_RESTORE_SETTINGS" ] || fail_test "恢复覆盖前没有保存原配置"
grep -F 'current machine config' "$PRE_RESTORE_SETTINGS" >/dev/null \
  || fail_test "pre-restore 中不是被覆盖前的原配置"
assert_symlink "$RESTORE_TEST_HOME/.claude/skills/external-skill"
run_backup verify | grep -F '环境快照验证通过' >/dev/null \
  || fail_test "统一 verify 没有校验环境快照"
run_backup status | grep -F '环境 latest:' >/dev/null \
  || fail_test "status 未显示环境快照状态"
run_backup dry-run | grep -F '配置/skills:' >/dev/null \
  || fail_test "dry-run 未展示环境附加层"

# 对抗场景 1：长期不更新的同一 session 恢复对话，只追加新尾部。
printf '%s\n' '{"message":"conversation-resumed"}' >> "$CLAUDE_LOG"
run_backup run
assert_same "$CLAUDE_LOG" "$CLAUDE_BACKUP"

# 对抗场景 2：CLI 删除源文件，备份不跟着删除。
rm -f -- "$ARCHIVED_LOG"
run_backup run
assert_file "$ARCHIVED_BACKUP"

# 对抗场景 3：源日志异常变短，备份不能被截短。
BACKUP_SIZE_BEFORE="$(wc -c < "$CODEX_BACKUP" | tr -d ' ')"
printf '%s\n' '{}' > "$CODEX_LOG"
run_backup run
BACKUP_SIZE_AFTER="$(wc -c < "$CODEX_BACKUP" | tr -d ' ')"
[ "$BACKUP_SIZE_AFTER" = "$BACKUP_SIZE_BEFORE" ] \
  || fail_test "源日志变短后，备份长度发生变化: $BACKUP_SIZE_BEFORE -> $BACKUP_SIZE_AFTER"

# 一次性 loose backfill：*.old、内置 backup、旧 mirror。
mkdir -p \
  "$CLAUDE_TEST_SRC/projects.old/-old-project" \
  "$CODEX_TEST_SRC/sessions.old/2025/01/02" \
  "$LEGACY_TEST_MIRROR/claude-code/projects/-mirror-project"
printf '%s\n' '{"message":"claude-old"}' \
  > "$CLAUDE_TEST_SRC/projects.old/-old-project/22222222-2222-2222-2222-222222222222.jsonl"
printf '%s\n' '{"message":"codex-old"}' \
  > "$CODEX_TEST_SRC/sessions.old/2025/01/02/rollout-2025-01-02T10-00-00-old.jsonl"
printf '%s\n' '{"message":"mirror-only"}' \
  > "$LEGACY_TEST_MIRROR/claude-code/projects/-mirror-project/33333333-3333-3333-3333-333333333333.jsonl"

# 一次性 tar backfill：只抽取 session JSONL，忽略其它历史大文件。
mkdir -p \
  "$ARCHIVE_SOURCE/claude-code/projects/-archive-project" \
  "$ARCHIVE_SOURCE/codex-cli/sessions/2024/12/31" \
  "$ARCHIVE_SOURCE/codex-cli/cache"
printf '%s\n' '{"message":"archive-only-needle"}' \
  > "$ARCHIVE_SOURCE/claude-code/projects/-archive-project/44444444-4444-4444-4444-444444444444.jsonl"
printf '%s\n' '{"message":"codex-archive-only"}' \
  > "$ARCHIVE_SOURCE/codex-cli/sessions/2024/12/31/rollout-2024-12-31T10-00-00-old.jsonl"
printf '%s\n' 'cache must not be imported' > "$ARCHIVE_SOURCE/codex-cli/cache/cache.txt"
"${TAR_BIN:-tar}" -czf "$LEGACY_TEST_ARCHIVES/2024-W01.tar.gz" -C "$ARCHIVE_SOURCE" .

run_backup backfill

assert_file "$BACKUP_TEST_ROOT/session-logs/claude/projects/-old-project/22222222-2222-2222-2222-222222222222.jsonl"
assert_file "$BACKUP_TEST_ROOT/session-logs/codex/sessions/2025/01/02/rollout-2025-01-02T10-00-00-old.jsonl"
assert_file "$BACKUP_TEST_ROOT/session-logs/claude/projects/-mirror-project/33333333-3333-3333-3333-333333333333.jsonl"
assert_file "$BACKUP_TEST_ROOT/session-logs/claude/projects/-archive-project/44444444-4444-4444-4444-444444444444.jsonl"
assert_file "$BACKUP_TEST_ROOT/session-logs/codex/sessions/2024/12/31/rollout-2024-12-31T10-00-00-old.jsonl"
assert_not_file "$BACKUP_TEST_ROOT/session-logs/codex/cache/cache.txt"
assert_file "$BACKUP_TEST_ROOT/state/legacy-archives/2024-W01.tar.gz.done"

run_backup backfill 2>&1 | grep -F '旧归档已回填，跳过: 2024-W01.tar.gz' >/dev/null \
  || fail_test "第二次 backfill 未使用旧归档检查点"

run_backup verify

# 陈旧的新文件没有备份时必须严格失败，不能被“活跃文件”宽限掩盖。
STALE_MISSING="$CLAUDE_TEST_SRC/projects/-work/55555555-5555-5555-5555-555555555555.jsonl"
printf '%s\n' '{"message":"stale-and-missing"}' > "$STALE_MISSING"
touch -t 202001010000 "$STALE_MISSING"
if ACTIVE_GRACE_SECONDS=300 run_backup verify >/dev/null 2>&1; then
  fail_test "verify 未发现陈旧的缺失 session"
fi
run_backup run >/dev/null
run_backup verify

run_backup search archive-only-needle | grep -q '44444444-4444-4444-4444-444444444444.jsonl' \
  || fail_test "search 未找到历史 session"

# 对抗场景 4：备份快照自身损坏时，完整性校验必须失败。
printf '%s\n' 'corrupted backup' > "$NEW_ENV_HOME/.codex/config.toml"
if run_backup verify-environment >/dev/null 2>&1; then
  fail_test "verify-environment 未发现快照内容被篡改"
fi

[ ! -d "$BACKUP_TEST_ROOT/snapshots" ] || fail_test "新方案不应生成 snapshots"
[ ! -d "$BACKUP_TEST_ROOT/mirror" ] || fail_test "新方案不应生成 mirror"

echo "PASS: session retention / environment allowlist + runtime exclusion / deduplicated versions / integrity / preview + restore / legacy backfill / search"
