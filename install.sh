#!/usr/bin/env bash
# =============================================================================
# AI Sessions Backup — 一键安装
#
# 用法:
#   方式 A(推荐,clone 后):  ./install.sh
#   方式 B(一键 curl|bash):  curl -fsSL <REPO_RAW>/install.sh | bash
#
# 选项:
#   -y                  免交互(默认即全自动,兼容用)
#   --no-run            跳过首次备份/回填(只装脚本 + 定时任务)
#   --no-launchd        不安装 launchd 定时任务
#   --target <DIR>      代码安装位置(默认 ~/ai-sessions-backup)
#   -h, --help          帮助
#
# 环境变量:
#   BACKUP_ROOT         透传给主脚本,自定义备份盘位置(默认 ~/Backups/ai-sessions)
#   REPO_RAW            curl|bash 模式下下载主脚本的基址
# =============================================================================
set -euo pipefail

REPO_RAW="${REPO_RAW:-https://raw.githubusercontent.com/hanzhangzzz/ai-sessions-backup/main}"
INSTALL_DIR="${INSTALL_DIR:-$HOME/ai-sessions-backup}"
DO_RUN=1
DO_LAUNCHD=1

while [ $# -gt 0 ]; do
  case "$1" in
    -y|--yes) : ;;
    --no-run) DO_RUN=0 ;;
    --no-launchd) DO_LAUNCHD=0 ;;
    --target) [ "${2:-}" ] || { echo "--target 需要参数" >&2; exit 1; }; INSTALL_DIR="$2"; shift ;;
    -h|--help) sed -n '2,20p' "$0" 2>/dev/null || true; exit 0 ;;
    *) echo "未知参数: $1(用 -h 查看帮助)" >&2; exit 1 ;;
  esac
  shift
done

say()  { printf '\033[1;32m✓\033[0m %s\n' "$*"; }
info() { printf '\033[1;34m→\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m⚠\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m✗\033[0m %s\n' "$*" >&2; exit 1; }

# —— 1. 环境检查 ——
[ "$(uname -s)" = "Darwin" ] || die "目前仅支持 macOS(Linux 适配见 README)"
command -v rsync >/dev/null 2>&1 || die "缺少 rsync(macOS 自带,若被删请先恢复)"
command -v shasum >/dev/null 2>&1 || die "缺少 shasum(macOS 自带,用于校验环境快照)"
[ "${BASH_VERSINFO[0]:-0}" -ge 3 ] || die "bash 版本过低(需 3.2+)"
info "环境检查通过:macOS + rsync + shasum + bash ${BASH_VERSINFO[0]}.${BASH_VERSINFO[1]}"

# —— 2. 安装主脚本(本地仓库优先,否则从 REPO_RAW 下载)——
mkdir -p "$INSTALL_DIR/bin"
SCRIPT="$INSTALL_DIR/bin/backup-ai-sessions.sh"
LOCAL_SRC=""
[ -f "bin/backup-ai-sessions.sh" ] && LOCAL_SRC="$(cd bin && pwd)/backup-ai-sessions.sh"

if [ -n "$LOCAL_SRC" ] && [ "$LOCAL_SRC" = "$SCRIPT" ]; then
  info "就地使用仓库脚本: $SCRIPT"
elif [ -n "$LOCAL_SRC" ]; then
  info "安装脚本 → $INSTALL_DIR/bin/"
  cp "$LOCAL_SRC" "$SCRIPT"
else
  info "未发现本地脚本,从 $REPO_RAW 下载..."
  curl -fsSL "$REPO_RAW/bin/backup-ai-sessions.sh" -o "$SCRIPT" \
    || die "下载失败:检查 REPO_RAW,或改用 clone 方式(git clone 后 ./install.sh)"
fi
chmod +x "$SCRIPT"
say "主脚本就位: $SCRIPT"

# —— 3. 首次备份(session 历史 + 配置/skills 环境快照)——
if [ "$DO_RUN" = 1 ]; then
  info "首次备份:Claude Code + Codex session JSONL 与配置/skills"
  info "  若存在旧版 tar.gz,仅本次 backfill 会逐包读取并记录检查点"
  if "$SCRIPT" backfill && "$SCRIPT" verify; then
    say "首次备份与核验完成"
  else
    warn "首次 backfill 未成功完成(详见 ${BACKUP_ROOT:-$HOME/Backups/ai-sessions}/logs/)"
    warn "可稍后重复执行；已完成的旧归档会由检查点跳过"
  fi
fi

# —— 4. 安装 launchd 定时任务(每天 03:17,睡眠补跑)——
if [ "$DO_LAUNCHD" = 1 ]; then
  info "安装 launchd 定时任务(每天 03:17,睡眠唤醒补跑)"
  "$SCRIPT" install-launchd || warn "launchd 安装失败,可稍后手动: $SCRIPT install-launchd"
fi

# —— 5. 验证 ——
"$SCRIPT" status || true

echo
say "安装完成。"
echo "  备份位置:  ${BACKUP_ROOT:-$HOME/Backups/ai-sessions}"
echo "  脚本位置:  $SCRIPT"
echo "  定时任务:  每天 03:17(launchd)"
echo
echo "  常用命令:"
echo "    $SCRIPT status              # 查看状态"
echo "    $SCRIPT dry-run             # 预览"
echo "    $SCRIPT verify              # 核对 session 与环境快照"
echo "    $SCRIPT search <关键词>     # 搜索所有历史 session"
echo "    $SCRIPT backup-environment  # 单独生成环境快照"
echo "    $SCRIPT restore-environment # 预览环境恢复"
echo "    $SCRIPT backfill            # 继续一次性历史回填"
echo "    $SCRIPT kick                # 手动触发一次"
echo "    $SCRIPT uninstall-launchd   # 卸载定时任务"
