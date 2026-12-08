---
name: claude-project-move
description: 项目文件夹移动、改名或换盘后，把 Claude Code 里记着的旧路径迁到新路径，让会话历史、项目记忆和 Claude 桌面应用侧栏跟着走：改名 ~/.claude/projects 下的会话目录（含 memory），改写 jsonl 的 cwd，改写桌面应用 claude-code-sessions 里 local_*.json 的 cwd/originCwd/gitAnchors（侧栏按它分组），并报告 ~/.claude.json 等处的残留。凡是用户说移动/搬家/重命名了项目文件夹、换了路径或盘符后会话不见了、claude --resume 找不到旧会话、记忆没了、桌面应用侧栏还显示旧文件夹名、会话还挂在旧文件夹下，都应使用本技能——即使用户已经手动移过会话目录、只剩侧栏不对。主要针对 Windows（含商店版 MSIX 的隐藏路径）。
---

# Claude Project Move（项目文件夹搬家后迁移会话）

## 为什么会“丢”或“挂在旧文件夹下”

Claude Code 按项目的**绝对路径**记录会话，路径一变，有四处要跟着改：

| | 位置 | 存什么 | 不改的后果 |
|---|---|---|---|
| A | `~/.claude/projects/<编码后的路径>\` | 对话正文 `<会话id>.jsonl`、子代理记录 `<会话id>\subagents\`、项目记忆 `memory\` | 在新路径下 `claude --resume` 看不到旧会话，记忆没了 |
| B | 上面每个 jsonl 每行的 `"cwd"` 字段 | 会话当时的工作目录 | 恢复会话时可能按旧路径工作（未单独验证影响，统一改掉） |
| C | 桌面应用 `claude-code-sessions\<账号>\<组织>\local_*.json` | 侧栏会话索引：`cwd`、`originCwd`、`gitAnchors[].gitRoot/commonDir` | **桌面应用侧栏仍按旧文件夹名分组**（本技能的起因） |
| D | `~/.claude.json` 的 `projects` 键；桌面应用 `claude_desktop_config.json`（按文件夹的权限模式）、`git-worktrees.json` | 信任状态、allowedTools、项目级 MCP；桌面应用的文件夹设置 | 新路径重新询问信任、权限模式回到默认；不影响会话显示 |

只做 A 不做 C，就会出现“CLI 里会话都在，桌面应用侧栏却还显示旧文件夹”的情况。

**目录名编码**：路径里每个不是 ASCII 字母或数字的字符（`:`、`\`、空格、中文……）都换成 `-`，例如 `D:\Release\QuickSay` → `D--Release-QuickSay`。盘符大小写可能不同（`d--` 和 `D--` 都见过），Windows 不区分大小写，是同一个目录。路径超过约 200 字符时可能被截断加哈希，脚本会提醒手动核对。

**桌面应用数据位置**：

| 平台 | 路径 |
|---|---|
| Windows 商店版（MSIX） | `%LOCALAPPDATA%\Packages\Claude_<发布者后缀>\LocalCache\Roaming\Claude\`（例：`Claude_pzs8sxrjxfjjc`） |
| Windows 安装版 | `%APPDATA%\Claude\` |
| macOS（未验证） | `~/Library/Application Support/Claude/` |

商店版会把应用对 `%APPDATA%` 的写入重定向；从外部 shell 看 `%APPDATA%\Claude` 可能不存在，要去 `Packages` 下找。脚本两处都探测，商店版优先。

## 操作步骤

1. **问清新旧路径。** 项目最好已经移动完成；如果用户只是复制了一份，迁移后旧位置的会话会从侧栏消失，要先确认。
2. **别在会被打断的会话里操作。**
   - 第 5 步要退出桌面应用；如果你正在桌面应用的 Code 标签页里运行，退出会中断本会话。先让用户改用 CLI 或 VS Code 扩展。
   - A 会把旧会话目录改名；如果有 Claude 会话正开在该项目里（不管旧路径还是新路径），先关掉，否则 jsonl 被占用，改名会失败。你自己应在别的目录（例如用户主目录）里运行。
3. **预览**（不改任何东西，应用开着也可以）：
   ```powershell
   powershell -ExecutionPolicy Bypass -File scripts\move-project.ps1 -OldPath "D:\旧\路径" -NewPath "D:\新\路径"
   ```
   输出分 A/B/C/D 四段，分别列出要改名的目录、要改的 jsonl 数、要改的侧栏索引（带会话标题）、只报告的残留。把计划讲给用户听。
4. **取得用户同意**后再执行。
5. **让用户彻底退出桌面应用**：托盘图标右键退出，只关窗口不够。应用运行时会把内存里的旧路径写回 `local_*.json`，覆盖修改。脚本会检查，只认桌面应用的 `Claude.exe`（路径含 `\WindowsApps\Claude_` 或 `\AnthropicClaude\`），VS Code 扩展和 CLI 的 `claude.exe` 不算，也绝不要去结束它们。
6. **执行**：同一条命令加 `-Apply`。脚本依次：检查进程 → 备份 → A 改名或合并 → B 改 cwd → C 改索引 → 校验（剩余旧路径应为 0，侧栏会话的正文应在新目录里）。
7. **让用户打开桌面应用确认**：会话归到新文件夹下，点开有内容。
8. 有问题就回滚（见下）。

## 脚本行为细节

`scripts\move-project.ps1`，兼容 Windows PowerShell 5.1，文件以 UTF-8 BOM 保存（否则 5.1 读乱中文）。

| 参数 | 说明 |
|---|---|
| `-OldPath` / `-NewPath` | 旧、新项目路径。旧路径不要求还存在 |
| `-Apply` | 实际执行；不加只预览 |
| `-BackupDir <路径>` | 自定义备份位置（必须不存在），默认 `$HOME\claude-session-backups\project-move_<时间>` |
| `-Restore <备份路径>` | 还原 |
| `-Force` | 跳过桌面应用进程检查，不推荐 |

- **A**：新目录不存在就整体改名；新旧都存在就把旧目录里的项移过去，**同名项不覆盖**、留在旧目录并列出。`memory\` 两边都有时要手动合并 `MEMORY.md` 和记忆文件。
- **B**：只替换 `"cwd":"<旧路径>"`，对话内容里提到的路径不动。
- **C**：替换 `local_*.json` 里所有旧路径（这些文件只有元数据，没有对话内容）。
- **匹配规则**：按 JSON 转义后的写法（`D:\\a\\b`）匹配，忽略大小写；要求路径后面紧跟 `\\` 或 `"`，所以 `...\Repository2` 不会被当成 `...\Repository`。新路径在旧路径之下时（如 `D:\a` → `D:\a\b`），已迁过的不会再替换成 `D:\a\b\b`，可放心重复执行。
- **D 只报告不修改**：`~/.claude.json` 正被运行中的 CLI 和 VS Code 扩展频繁读写，从外部改容易被覆盖，而且新键可能已存在。需要迁移时，先关掉所有 Claude Code 会话，再把 `projects` 下的旧键改成新路径（它用正斜杠写法，如 `"D:/Release/QuickSay"`；新键已存在就别改，手动合并 `allowedTools` 等）。桌面应用两个配置文件里的旧条目不影响侧栏；新文件夹首次在桌面应用里打开时会写入自己的条目。
- **备份**：A 移动目录时备份整个旧目录（合并时新目录也备份）；否则只备份要改的 jsonl。C 要改的 `local_*.json` 按原相对路径备份。`manifest.tsv` 记录每项的原位置。

## 回滚

先彻底退出桌面应用，然后：
```powershell
.\move-project.ps1 -Restore "$HOME\claude-session-backups\project-move_<时间>"
```
被改过的文件逐个复制回去；被移动的会话目录：当前同名目录先改名为 `<原名>_replaced_<时间>`（不删除），再从备份复制回去。迁移时新建的目录会列出来。按用户约定，不要真删任何文件；不要的目录移到 `_待删除/` 让用户手动删。

## 注意事项

- **先预览，后执行**；执行前必须得到用户同意，且桌面应用已退出。
- **PowerShell 5.1 解析坑**：`local_*.json` 含大量 MCP 配置和中文，`ConvertFrom-Json` 常报错。脚本全程用 `[IO.File]::ReadAllText(path, UTF8)` 加正则处理，写回用无 BOM 的 UTF-8。
- **用 shell 造测试数据时小心反斜杠**：Git Bash 下 heredoc 写出的 `\\` 可能变成 `\`，导致 JSON 里路径转义不对、正则匹配不上。改用 Python `json.dumps` 生成。
- **相关技能**：换 claude.ai 账号后侧栏会话消失，是另一个问题（索引在另一个账号目录下），用 `claude-session-migrate`。两者都改 `claude-code-sessions`，都要先退出桌面应用。
- **兜底**：A 做完后，即使侧栏没好，也能到新路径下运行 `claude --resume` 选择旧会话。
