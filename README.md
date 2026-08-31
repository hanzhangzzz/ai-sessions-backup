# AI Sessions Backup

Claude Code 与 Codex CLI 的本地分层备份：大体积 session 日志使用低成本增量副本，小体积配置与 skills 使用可校验、可回滚的版本快照。

目标是同时解决两个问题：CLI 静默删除历史 session 后仍能搜索取回；本机配置目录被清空后，能从独立路径恢复工作环境。

## 为什么分成两层

直接镜像整个 `~/.claude`、`~/.codex` 再按周压缩，会混入插件缓存、浏览器数据、临时文件和运行时，日常任务需要反复扫描、解压和压缩数十 GB。数据性质也不同：session JSONL 通常只追加，配置与 skills 会修改和删除，不能使用同一种保留策略。

| 层 | 数据 | 策略 |
|---|---|---|
| session 日志 | Claude `projects/**/*.jsonl`；Codex `sessions/**/*.jsonl`、`archived_sessions/**/*.jsonl`；少量索引 | `rsync --append`，源端删除或缩短不传播 |
| 环境附加层 | Claude、Codex、共享 Agents 的配置、agents、commands、hooks、rules、skills、插件注册信息等白名单 | 仅内容变化时创建完整版本；未变化普通文件通过硬链接复用 |

明确不备份 CLI 二进制、插件 cache、Codex `vendor_imports` 上游工作副本、`.git`、虚拟环境、依赖/字节码缓存、socket/FIFO/设备文件、浏览器数据、临时目录、session 数据库和其它可重新生成的运行态内容。外部软链只保留软链本身，不读取也不备份链外目标。

## 核心保证

日常备份使用 `rsync -a --append`，且明确不使用 `--delete`：

```text
源 session 新建        -> 完整复制
源 session 继续追加    -> 只补目标缺少的尾部
源 session 长期不变化  -> 不传输文件内容
源 session 被删除      -> 目标副本保留
源 session 异常变短    -> 目标较长副本不被截短
```

这正好覆盖“一个 session 很久没有更新，某天恢复对话后继续写入同一个 JSONL”的情况。

日常 `run` 不执行以下操作：

- 不创建 tar/zip
- 不压缩或解压历史
- 不对 10GB 级 session 全量做 checksum
- 不维护重复的 mirror、周归档或日快照
- 不把源端删除传播到备份

环境附加层使用独立的不可变快照：

- 白名单内容没有变化时，不创建新版本。
- 内容修改或删除时，创建新版本并保留旧版本。
- 未变化的普通文件使用硬链接复用，避免每个版本重复占用空间。
- 每个版本包含文件 SHA-256、软链目标清单、创建时间和 Claude/Codex 版本信息。
- `latest` 校验失败时拒绝恢复；恢复默认只预览，不会直接改写 HOME。
- `--apply` 不删除目标中的额外文件、不修改 HOME 根目录权限，并把将被覆盖的原文件保存到 `pre-restore/`。

## 环境附加层白名单

环境快照不是对三个工具目录的整目录镜像，而是以下恢复白名单：

| 来源 | 纳入内容 |
|---|---|
| `~/.claude.json` | Claude Code 全局配置与当前状态 |
| `~/.claude/` | `.mcp.json`、`.superclaude-metadata.json`、`CLAUDE.md`、各类 `settings*.json`、`MODE_*.md`、`MCP_*.md`、repo-map/statusline/wrapper 配置 |
| `~/.claude/` 目录 | `agents`、`commands`、`hooks`、`output-styles`、`rules-zh`、`scripts`、`skills`、`.omx`、`.spec-workflow`、`ccline`、`memory` |
| Claude plugins | blocklist/config/installed/`known_marketplaces.json` 注册信息与 `plugins/data`；不含 cache 和 marketplace 工作副本 |
| `~/.codex/` | `config.toml`、`AGENTS.md`、`auth.json`、`hooks.json`、OIS/version/GSD 配置 |
| `~/.codex/` 目录 | `agents`、`commands`、`hooks`、`prompts`、`rules`、`skills`、`skills.disabled`、`.omx`、`get-shit-done`、`memories` |
| Codex automations | 仅各 automation 的 `automation.toml`，不含 `.venv` |
| `~/.agents/` | `.skill-lock.json`、`skills`、`plugins` |

目录内统一排除 `.git`、`.venv`、`node_modules`、Python/测试缓存和特殊文件。普通软链保留链接文本但不跟随目标，因此指向白名单外部的软链恢复后可能失效。

2026-08-31 的实机验收基线：最新快照包含 2,108 个普通文件，逻辑大小约 63 MiB；5 个历史版本经硬链接复用后总占用约 68 MiB。无变化扫描约 3 秒，完整 SHA-256 校验约 0.5 秒。这个数据只用于说明量级，实际耗时随文件数量和磁盘状态变化。

## 目录结构

```text
~/Backups/ai-sessions/
├── session-logs/
│   ├── claude/
│   │   ├── projects/          # 主 session 与 subagent JSONL，保留原相对路径
│   │   └── indexes/
│   └── codex/
│       ├── sessions/
│       ├── archived_sessions/
│       └── indexes/
├── environment/
│   ├── latest -> snapshots/<版本>/
│   ├── snapshots/<版本>/
│   │   ├── home/              # 可直接恢复到 HOME 的目录结构
│   │   ├── checksums.sha256
│   │   ├── symlinks.tsv
│   │   └── manifest.txt       # CLI 版本与快照元数据
│   └── pre-restore/           # 恢复覆盖前的原文件
├── state/
│   ├── last-success
│   └── legacy-archives/       # 一次性回填检查点
└── logs/
```

备份根目录权限为 `700`。session 可能包含源码和命令输出；环境快照可能包含 `~/.claude.json`、MCP 配置和 `~/.codex/auth.json` 等凭证。它们以原始文件形式保存在本地，因此应启用 FileVault，并确保备份路径只对当前用户可读。

## 安装

```bash
# clone 后安装
git clone https://github.com/hanzhangzzz/ai-sessions-backup.git
cd ai-sessions-backup
./install.sh

# 或一键安装
curl -fsSL https://raw.githubusercontent.com/hanzhangzzz/ai-sessions-backup/main/install.sh | bash
```

安装流程会：安装脚本、执行首次 session 历史回填、创建并校验环境快照、注册每天 03:17 的 launchd 任务。

常用选项：

| 选项 | 作用 |
|---|---|
| `--no-run` | 跳过首次 session 回填和环境快照，只安装脚本和定时任务 |
| `--no-launchd` | 不注册定时任务 |
| `--target <DIR>` | 指定脚本安装目录，默认 `~/ai-sessions-backup` |
| `BACKUP_ROOT=/path ./install.sh` | 指定备份根目录 |

依赖 macOS、Bash 3.2+、系统自带 `rsync`、`bsdtar` 与 `shasum`。

如果希望恢复脚本与备份数据位于同一保留路径，可显式安装到备份根目录：

```bash
BACKUP_ROOT="$HOME/Backups/ai-sessions" \
  ./install.sh --target "$HOME/Backups/ai-sessions"
```

这样在 `~/.claude`、`~/.codex` 或原仓库被误删后，仍可直接使用 `~/Backups/ai-sessions/bin/backup-ai-sessions.sh`。这不会改变“同盘副本无法抵御整盘损坏”的边界。

## 命令

```bash
./bin/backup-ai-sessions.sh run
./bin/backup-ai-sessions.sh status
./bin/backup-ai-sessions.sh verify
./bin/backup-ai-sessions.sh backup-environment
./bin/backup-ai-sessions.sh verify-environment
./bin/backup-ai-sessions.sh restore-environment
./bin/backup-ai-sessions.sh search "关键词"
./bin/backup-ai-sessions.sh backfill
./bin/backup-ai-sessions.sh install-launchd
./bin/backup-ai-sessions.sh kick
```

| 命令 | 作用 |
|---|---|
| `run` | 日常增量同步 session，并在环境变化时创建新快照；默认命令 |
| `status` | 查看 session 数量、两层占用、环境版本和旧归档回填进度 |
| `verify` | 核对陈旧 session 均有不短于源文件的备份，并完整校验最新环境快照 |
| `backup-environment` | 单独扫描配置与 skills；无变化时不创建版本 |
| `verify-environment` | 用 SHA-256 和软链清单校验最新环境快照 |
| `restore-environment` | 默认预览恢复差异；加 `--apply` 才写入 |
| `search <关键词>` | 用 `rg`（无 `rg` 时用 `grep`）搜索全部 JSONL |
| `backfill` | 一次性吸收 `*.old`、CLI 内置 backup、旧 mirror 与旧版周归档 |
| `dry-run` | 查看数据范围和数量，不写入 |
| `install-launchd` / `uninstall-launchd` | 安装或卸载每日任务 |
| `kick` | 异步触发已安装的 launchd 任务 |

## 从旧版迁移

旧版 `mirror/` 和 `archives/by-week/*.tar.gz` 里可能有源目录已经删除的 session，因此不能直接删。

```bash
./bin/backup-ai-sessions.sh backfill
./bin/backup-ai-sessions.sh verify
./bin/backup-ai-sessions.sh status
```

`backfill` 会逐个读取旧 tar.gz，只提取 JSONL，并在 `state/legacy-archives/` 写入按归档大小识别的检查点。中断后可重复执行；已完成且未变化的归档会跳过。这个过程可能短时消耗 CPU 和临时磁盘，但只发生一次，日常 `run` 永远不会再读取旧 tar。

确认全部旧归档回填完成、关键历史可搜索、日常任务真实运行成功后，再人工删除旧 `mirror/`、`archives/` 和顶层 `snapshots/`。这里的顶层旧目录不包括新的 `environment/snapshots/`。脚本不提供自动清理命令，避免在迁移尚未验证时误删唯一历史副本。

## 搜索与恢复

### Session 搜索与单文件恢复

搜索：

```bash
./bin/backup-ai-sessions.sh search "记得的关键词"
```

也可以直接搜索：

```bash
rg -n "关键词" ~/Backups/ai-sessions/session-logs
```

恢复单个 session 时，把对应 JSONL 复制回原工具的相对路径。恢复前先退出对应 CLI，并保留当前文件副本；脚本不会自动批量覆盖仍在写入的 session。

### 配置与 skills 恢复

先退出 Claude Code 和 Codex，再执行：

```bash
# 先校验备份并只读预览差异
./bin/backup-ai-sessions.sh verify-environment
./bin/backup-ai-sessions.sh restore-environment

# 确认预览后一次恢复 latest
./bin/backup-ai-sessions.sh restore-environment --apply
```

恢复不会删除 HOME 中快照没有的文件。被覆盖的当前文件会自动保存到 `environment/pre-restore/<恢复时间>/`。CLI 二进制和插件缓存不在备份内；`environment/latest/manifest.txt` 记录备份时可检测到的版本，必要时据此重新安装。登录凭证即使恢复，也可能因过期或服务端撤销而需要重新登录。外部软链目标未备份，恢复后允许保持失效。

### 工具目录被清空后的恢复清单

假设备份根目录仍然存在：

1. 从 `environment/latest/manifest.txt` 查看备份时的 Claude/Codex 版本，必要时重新安装 CLI；本工具不备份二进制。
2. 使用备份根目录内的脚本，或重新 clone 本仓库取得脚本。
3. 运行 `verify-environment`，校验失败时停止，不执行恢复。
4. 运行 `restore-environment` 查看只读差异。
5. 退出两个 CLI 后运行 `restore-environment --apply`。
6. 重新启动 CLI，检查 MCP、hooks、agents、skills 和 automations；失效凭证重新登录，外部软链按需重建。

按上面的同路径安装方式，完整命令是：

```bash
RECOVERY_SCRIPT="$HOME/Backups/ai-sessions/bin/backup-ai-sessions.sh"
"$RECOVERY_SCRIPT" verify-environment
"$RECOVERY_SCRIPT" restore-environment
"$RECOVERY_SCRIPT" restore-environment --apply
```

## 边界

- 每天执行一次意味着最长约 24 小时的观察窗口；尚未跑过备份就被创建并删除的 session 无法恢复。
- `--append` 基于 session JSONL 的追加写语义。如果未来 CLI 改为原地重写同一 session 文件，应先调整策略。
- session 校验比较路径与字节数，不读取全部 10GB 级内容做 checksum，因此不会证明每个 session 字节都相同；小体积环境层则做完整 SHA-256 校验。
- 源文件正在写入时，当前运行可能只复制到某个完整前缀；下一次运行会继续补齐。
- 同一物理磁盘的不同路径能防 CLI 误删和源目录损坏，不能防整盘损坏、整机丢失或磁盘被整体抹除；需要覆盖这些风险时仍应增加异盘或异机副本。

## 测试

```bash
bash -n bin/backup-ai-sessions.sh install.sh tests/test_backup.sh
tests/test_backup.sh
```

测试覆盖：休眠 session 恢复追加、源端删除与缩短保留、环境白名单与缓存/特殊文件排除、外部软链不解引用、无变化不建版本、硬链接复用、配置修改/删除的历史版本、目录权限保真、完整性损坏拦截、恢复预览、临时 HOME 真实恢复、覆盖前留档、旧 tar 回填检查点和搜索。

## 许可证

[MIT](./LICENSE)
