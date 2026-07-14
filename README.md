# AI Sessions Backup

> Claude Code · Codex CLI · Codex agents 的会话与配置每日自动备份 —— mirror 最新全量 + append-only 按周归档,**历史永不丢失**。

![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)
![Platform: macOS](https://img.shields.io/badge/Platform-macOS-lightgrey.svg)
![Shell: Bash](https://img.shields.io/badge/Shell-Bash-4EAA25.svg)

## 为什么需要它

AI 编程工具(Claude Code、Codex CLI)把你的会话历史存在本地 `~/.claude`、`~/.codex`。但这些目录会被工具**自身的清理机制回收**(如只保留最近若干 session),也可能因重装、换机、误删而丢失。本工具给你一张安全网:**只要备份盘还在,所有历史都能拿回来。**

核心设计取舍:mirror 负责"恢复最新全量",by-week 归档负责"历史不丢"。归档是 **append-only** 的 —— 工具清理掉的东西,只要它曾经在某次备份时存在过,就永久留在归档里。

## 特性

- **两层数据**:`mirror/`(rsync 增量镜像,永远是最新全量)+ `archives/by-week/`(按文件 mtime 的 ISO 周切分,append-only 永久保留)
- **append-only 归档**:源被工具清理后,旧归档解压 + 叠加当前镜像重打包,**被删文件永久不丢**
- **三源覆盖**:Claude Code(`~/.claude`)+ Codex CLI(`~/.codex`)+ agents(`~/.agents`)+ `~/.claude.json` 主配置
- **launchd 调度**:每天 03:17 自动执行,睡眠唤醒后补跑(优于 cron —— cron 睡眠不执行也不补)
- **幂等**:每周归档旁存指纹(`.meta`),未变化则跳过,重复运行零代价
- **自适应 rsync**:有 GNU rsync 时启用 `--link-dest` 硬链接日快照;只有系统 openrsync 时跳过日快照,靠 by-week 归档兜历史切点
- **symlink 友好**:用 `cp -a` 保留 symlink 本身(skills 多为指向目录的链接),换机恢复不断裂
- **权限收紧**:备份目录与归档均 `700`/`600`

## 工作原理

```
~/.claude  ~/.codex  ~/.agents  ~/.claude.json
            │  rsync --delete(增量同步,最新全量)
            ▼
        mirror/  ─────────────►  恢复"最新态"用
            │  按 mtime 的 ISO 周切分
            ▼
   archives/by-week/<YEAR>-W<WW>.tar.gz   ──►  历史,append-only 永久保留
```

**append-only 合并重建**(某周归档已存在时):

1. 解压该周旧归档到临时目录
2. 叠加当前 mirror 里属于该周的文件(`cp -a`,保留 symlink)
3. 重新打包覆盖原归档

→ 曾经备份过、后被工具清理的文件,**永久保留**在归档里。归档是各周数据的唯一副本,绝不滚动删除。

## 快速开始

### 一键安装(推荐)

```bash
# 方式 A:一键 curl|bash
curl -fsSL https://raw.githubusercontent.com/hanzhangzzz/ai-sessions-backup/main/install.sh | bash

# 方式 B:clone 后安装
git clone https://github.com/hanzhangzzz/ai-sessions-backup.git
cd ai-sessions-backup
./install.sh
```

`install.sh` 自动完成:**环境检查 → 安装脚本 → 首次全量备份 → 安装 launchd 定时任务 → 打印状态**。一条命令装完即用。

**选项**:

| 选项 | 作用 |
|---|---|
| `--no-run` | 跳过首次备份(只装脚本 + 定时任务) |
| `--no-launchd` | 不安装定时任务 |
| `--target <DIR>` | 指定代码安装位置(默认 `~/ai-sessions-backup`) |
| `BACKUP_ROOT=/path ./install.sh` | 自定义备份盘位置(环境变量透传) |

> 首次备份体积取决于 `~/.claude` 大小,可能需几分钟到几十分钟;期间可 Ctrl-C,launchd 会在次日 03:17 补跑。

### 依赖

- **macOS**(用了 BSD 版 `stat -f`、`date -r`、`md5`,以及 launchd)
- **rsync**:系统自带 openrsync 即可;装 GNU rsync(`brew install rsync`)可额外启用硬链接日快照
- **bash 3.2+**(macOS 自带即可)

### 手动方式(不想用一键安装时)

```bash
git clone https://github.com/hanzhangzzz/ai-sessions-backup.git ~/ai-sessions-backup
cd ~/ai-sessions-backup
./bin/backup-ai-sessions.sh dry-run             # 预览
./bin/backup-ai-sessions.sh run                 # 首次/日常:同步镜像 + 全量按周归档
./bin/backup-ai-sessions.sh install-launchd     # 装定时任务(每天 03:17)
./bin/backup-ai-sessions.sh kick                # 手动触发验证
./bin/backup-ai-sessions.sh status              # 查看状态
```

## 配置

通过环境变量覆盖默认值(在调用前 `export`,或写进 launchd plist):

| 变量 | 默认值 | 说明 |
|---|---|---|
| `BACKUP_ROOT` | `$HOME/Backups/ai-sessions` | 备份根目录(所有数据落在这) |
| `RETAIN_SNAPSHOT_DAYS` | `30` | 硬链接日快照保留天数 |
| `ENABLE_SNAPSHOT` | `1` | `1`=启用日快照(需 GNU rsync),`0`=强制关闭 |
| `LABEL` | `com.<用户名>.ai-sessions-backup` | launchd 任务标识 |

源目录固定为标准的 `~/.claude` / `~/.codex` / `~/.agents`(可按需在脚本顶部 `*_SRC` 调整)。

## 命令一览

| 命令 | 作用 |
|---|---|
| `run` | 日常:同步镜像 + 全量重扫 by-week(默认) |
| `backfill` | 首次:全量按周回填所有历史归档 |
| `dry-run` | 预览将备份的内容与周切分(不写盘) |
| `status` | 查看镜像/归档占用、时间跨度、rsync 模式 |
| `install-launchd` / `uninstall-launchd` | 安装/卸载 launchd 定时任务 |
| `kick` | 手动触发 launchd 任务并打印日志尾部 |
| `install-cron` / `uninstall-cron` | cron 备选(不推荐,睡眠不补跑) |
| `cleanup-legacy` | 清理旧的全量快照归档(从老版本迁移后用) |

## 恢复

- **最新全量**:直接从 `mirror/` 复制回(`mirror/claude-code` → `~/.claude`,`mirror/codex-cli` → `~/.codex`,`mirror/agents` → `~/.agents`)
- **某周的历史**:解压 `archives/by-week/<YEAR>-W<WW>.tar.gz`
- **某个已被工具清理的会话**:它一定还在某个 by-week 归档里(append-only 保留)—— 解压对应周即可找回

## 默认排除

可重建 / 巨体积 / 运行态缓存会被排除:`plugins/`、`cache/`、`telemetry/`、`shell-snapshots/`、`node_modules`、`.git/`、`*.sock` 等。完整清单见脚本顶部 `CLAUDE_EXCLUDES` / `CODEX_EXCLUDES` / `AGENTS_EXCLUDES`。

> ⚠️ **纳入了 `auth.json`(登录态)与 Claude 的 `backup/` 历史安全网**。目录与归档权限已收紧到 `700`/`600`,请务必妥善保管备份盘。

## 平台支持

- **macOS**:完整支持(launchd + BSD 工具链)
- **Linux / WSL**:核心(rsync + tar + find)可工作,但需适配:
  - `launchd` → `cron` 或 `systemd timer`(脚本已内置 `install-cron`)
  - BSD 标志需替换:`stat -f '%m'` → `stat -c '%Y'`、`date -r <ts>` → `date -d @<ts>`、`md5 -q` → `md5sum`
  - 欢迎提 PR 做跨平台抽象。

## 已知特性与限制

- **run 墙钟可达 1–4 小时**:根因是**凌晨电脑睡眠挂起 launchd 进程**(非脚本性能问题)。实测扫描万级文件 < 1 分钟,睡眠恢复后会完整跑完,数据零影响。勿误判为性能问题。
- **≤24h 滞后**:定时每日一次,当天新建的会话次日才进归档。
- **openrsync 限制**:系统自带 openrsync 的 `--link-dest` 有 bug,此时跳过日快照,由 by-week 归档提供历史切点。
- **按 mtime 周切分**:归档按文件**最后修改时间**(非创建/开始时间)的 ISO 周组织;跨周更新的会话整文件归入最后修改那周。

## 安全须知

- 备份**含 `auth.json` 等登录凭证 + 全部会话内容**,等同你的登录态副本
- 备份盘务必妥善保管(磁盘加密 / 物理安全);弃用前物理销毁或安全擦除
- **切勿把 `mirror/`、`archives/`、`logs/` 提交进 git**(见 `.gitignore`)

## 贡献

欢迎 Issue / PR。值得做的方向:Linux 跨平台适配、更多 AI 工具源、一键恢复脚本、归档完整性自检。

## 许可证

[MIT](./LICENSE)
