<#
.SYNOPSIS
  项目文件夹移动/改名后，把 Claude Code 里记录的旧路径迁到新路径：CLI 会话目录、jsonl 里的 cwd、桌面应用侧栏会话索引。

.DESCRIPTION
  会话和项目路径绑定在四处：
    A. ~/.claude/projects/<编码后的路径>\     对话正文 jsonl、子代理记录、memory\（目录名由路径编码而来）
    B. 上面 jsonl 每行的 "cwd" 字段
    C. 桌面应用 claude-code-sessions\<账号>\<组织>\local_*.json 的 cwd / originCwd / gitAnchors（侧栏按它分组）
    D. ~/.claude.json 的 projects 键、桌面应用 claude_desktop_config.json / git-worktrees.json（只报告，不修改）
  本脚本处理 A、B、C。默认只预览；加 -Apply 才写入，写入前自动备份要改的内容。兼容 Windows PowerShell 5.1。

.PARAMETER OldPath
  移动前的项目路径，例如 D:\Release\QuickSay\Repository。不要求仍存在。
.PARAMETER NewPath
  移动后的项目路径，例如 D:\Release\QuickSay。
.PARAMETER Apply
  实际执行（备份 + 迁移 + 校验）。不加则只预览。
.PARAMETER BackupDir
  备份位置，默认 $HOME\claude-session-backups\project-move_<时间>。
.PARAMETER Restore
  从备份还原被修改的文件和目录。
.PARAMETER Force
  跳过“桌面应用是否在运行”的检查（不推荐）。

.EXAMPLE
  .\move-project.ps1 -OldPath D:\Release\QuickSay\Repository -NewPath D:\Release\QuickSay          # 预览
  .\move-project.ps1 -OldPath D:\Release\QuickSay\Repository -NewPath D:\Release\QuickSay -Apply   # 执行
  .\move-project.ps1 -Restore "$HOME\claude-session-backups\project-move_20261012_142414"
#>
[CmdletBinding()]
param(
    [string]$OldPath,
    [string]$NewPath,
    [switch]$Apply,
    [string]$BackupDir,
    [string]$Restore,
    [switch]$Force,
    # 以下为测试用隐藏参数
    [Parameter(DontShow = $true)][string]$SessionsRoot,
    [Parameter(DontShow = $true)][string]$ProjectsDir,
    [Parameter(DontShow = $true)][string]$ClaudeJson
)

$ErrorActionPreference = 'Stop'
try { [Console]::OutputEncoding = [Text.Encoding]::UTF8 } catch {}
$Stamp = Get-Date -Format 'yyyyMMdd_HHmmss'
$Utf8 = New-Object Text.UTF8Encoding($false)

function Write-Step($msg) { Write-Host ""; Write-Host "== $msg" -ForegroundColor Cyan }
function Fail($msg) { Write-Host "错误：$msg" -ForegroundColor Red; exit 1 }
function Read-Text([string]$f) { [IO.File]::ReadAllText($f, [Text.Encoding]::UTF8) }
function Write-Text([string]$f, [string]$t) { [IO.File]::WriteAllText($f, $t, $Utf8) }

# ---------- 定位 sessions 根目录（商店版优先） ----------
function Find-SessionsRoot {
    if ($SessionsRoot) {
        if (-not (Test-Path -LiteralPath $SessionsRoot)) { Fail "-SessionsRoot 不存在：$SessionsRoot" }
        return (Resolve-Path -LiteralPath $SessionsRoot).Path
    }
    $cands = @()
    $pkgs = Join-Path $env:LOCALAPPDATA 'Packages'
    if (Test-Path -LiteralPath $pkgs) {
        Get-ChildItem -LiteralPath $pkgs -Directory -Filter 'Claude_*' -ErrorAction SilentlyContinue | ForEach-Object {
            $cands += (Join-Path $_.FullName 'LocalCache\Roaming\Claude\claude-code-sessions')
        }
    }
    if ($env:APPDATA) { $cands += (Join-Path $env:APPDATA 'Claude\claude-code-sessions') }
    $found = @($cands | Where-Object { Test-Path -LiteralPath $_ })
    if ($found.Count -eq 0) {
        Write-Host ("未找到桌面应用的 claude-code-sessions，跳过 C。已探测：`n  " + ($cands -join "`n  ")) -ForegroundColor Yellow
        return $null
    }
    if ($found.Count -gt 1) {
        Write-Host "发现多个 sessions 目录，使用第一个（商店版优先）：" -ForegroundColor Yellow
        $found | ForEach-Object { Write-Host "  $_" }
    }
    return $found[0]
}

# ---------- 桌面应用进程检测（不认 VS Code 扩展和 CLI 的 claude.exe） ----------
function Get-DesktopClaudeProcs {
    $procs = @()
    try {
        $procs = @(Get-CimInstance Win32_Process -Filter "Name='claude.exe'" -ErrorAction Stop |
            ForEach-Object { [pscustomobject]@{ Id = $_.ProcessId; Path = $_.ExecutablePath } })
    } catch {
        $procs = @(Get-Process -Name claude -ErrorAction SilentlyContinue |
            ForEach-Object { [pscustomobject]@{ Id = $_.Id; Path = $_.Path } })
    }
    return @($procs | Where-Object {
        $_.Path -and
        ($_.Path -match '\\WindowsApps\\Claude_' -or $_.Path -match '\\AnthropicClaude\\') -and
        ($_.Path -notmatch '\\\.vscode[^\\]*\\extensions\\')
    })
}

function Assert-AppClosed {
    if ($Force) { Write-Host "已指定 -Force，跳过进程检查。" -ForegroundColor Yellow; return }
    $p = Get-DesktopClaudeProcs
    if ($p.Count -gt 0) {
        Write-Host "Claude 桌面应用仍在运行（应用运行时会把内存里的旧路径写回 sessions 目录）：" -ForegroundColor Red
        $p | Sort-Object Id | ForEach-Object { Write-Host ("  PID {0}  {1}" -f $_.Id, $_.Path) }
        Fail "请从托盘图标彻底退出桌面应用（确认上面的进程全部消失）后重试。"
    }
}

# ---------- 路径与匹配 ----------
function Normalize-Path([string]$p) {
    $p = $p.Trim().Trim('"').Replace('/', '\')
    return [IO.Path]::GetFullPath($p).TrimEnd('\')
}
# Claude Code 的项目目录名：路径里每个非字母数字字符换成 '-'（中文也算），如 D:\Release\QuickSay -> D--Release-QuickSay
function Encode-ProjectName([string]$p) { return ($p -replace '[^A-Za-z0-9]', '-') }

function Build-Regex([string]$old, [string]$new, [string]$prefix) {
    # JSON 里反斜杠是 \\；匹配后面紧跟 \\ 或 " 的完整路径，避免把 ...\Repository2 当成 ...\Repository
    $jOld = $old.Replace('\', '\\')
    $pat = '(?i)' + $prefix + [regex]::Escape($jOld) + '(?=\\\\|")'
    if ($new.StartsWith($old + '\', [StringComparison]::OrdinalIgnoreCase)) {
        # 新路径在旧路径之下：已迁过的不要再替换一次
        $jRest = $new.Substring($old.Length).Replace('\', '\\')
        $pat = '(?i)' + $prefix + [regex]::Escape($jOld) + '(?!' + [regex]::Escape($jRest) + '(?:\\\\|"))(?=\\\\|")'
    }
    return $pat
}

$Repl = $null   # 替换文本，在主流程里赋值

function Get-MatchingFiles($files, [string]$pattern) {
    $out = @()
    foreach ($f in $files) {
        $t = Read-Text $f.FullName
        $n = [regex]::Matches($t, $pattern).Count
        if ($n -gt 0) { $out += [pscustomobject]@{ File = $f.FullName; Count = $n } }
    }
    return $out
}

function Get-JsonField([string]$text, [string]$name) {
    $m = [regex]::Match($text, '"' + [regex]::Escape($name) + '"\s*:\s*"((?:[^"\\]|\\.)*)"')
    if ($m.Success) { try { return [regex]::Unescape($m.Groups[1].Value) } catch { return $m.Groups[1].Value } }
    return $null
}

function Find-TextRefs([string]$file, [string]$old) {
    # 只报告：反斜杠和正斜杠两种写法，忽略大小写
    if (-not (Test-Path -LiteralPath $file)) { return @() }
    $t = Read-Text $file
    $forms = @($old.Replace('\', '\\'), $old.Replace('\', '/'))
    $hits = @()
    foreach ($fm in $forms) {
        foreach ($m in [regex]::Matches($t, '"(?i:' + [regex]::Escape($fm) + ')(?:(?:\\\\|/|:)[^"]*)?"')) { $hits += $m.Value }
    }
    return @($hits | Select-Object -Unique)
}

function Count-Files([string]$p) { @(Get-ChildItem -LiteralPath $p -Recurse -File -Force).Count }

# ================= 还原 =================
if ($Restore) {
    Write-Step "从备份还原"
    $manifest = Join-Path $Restore 'manifest.tsv'
    if (-not (Test-Path -LiteralPath $manifest)) { Fail "备份里没有 manifest.tsv，不是本脚本生成的备份：$Restore" }
    Assert-AppClosed
    $created = @()
    foreach ($line in [IO.File]::ReadAllLines($manifest, [Text.Encoding]::UTF8)) {
        if (-not $line.Trim()) { continue }
        $kind, $orig, $rel = $line.Split("`t")
        $bak = if ($rel) { Join-Path $Restore $rel } else { $null }
        switch ($kind) {
            'file' {
                Copy-Item -LiteralPath $bak -Destination $orig -Force
            }
            'dir' {
                if (Test-Path -LiteralPath $orig) {
                    $replaced = "${orig}_replaced_$Stamp"
                    Move-Item -LiteralPath $orig -Destination $replaced
                    Write-Host "现有目录已改名为：$replaced（未删除）"
                }
                Copy-Item -LiteralPath $bak -Destination $orig -Recurse
                if ((Count-Files $bak) -ne (Count-Files $orig)) { Fail "还原后文件数不一致：$orig" }
            }
            'created' { if (Test-Path -LiteralPath $orig) { $created += $orig } }
        }
    }
    Write-Host "已还原。" -ForegroundColor Green
    if ($created.Count) {
        Write-Host "以下目录是迁移时新建的，还原后已不需要；确认无误后移到 _待删除/ 手动删除：" -ForegroundColor Yellow
        $created | ForEach-Object { Write-Host "  $_" }
    }
    exit 0
}

# ================= 参数检查 =================
if (-not $OldPath -or -not $NewPath) { Fail "需要 -OldPath 和 -NewPath（或 -Restore）。" }
$Old = Normalize-Path $OldPath
$New = Normalize-Path $NewPath
if ($Old -ieq $New) { Fail "新旧路径相同。" }
if (-not (Test-Path -LiteralPath $New)) { Write-Host "警告：新路径不存在：$New（请确认项目已经移动完成）" -ForegroundColor Yellow }
if (Test-Path -LiteralPath $Old) { Write-Host "提示：旧路径仍存在：$Old（如果是复制而不是移动，迁移后旧位置的会话会从侧栏消失）" -ForegroundColor Yellow }
$Repl = $New.Replace('\', '\\').Replace('$', '$$')

$projRoot = if ($ProjectsDir) { $ProjectsDir } else { Join-Path $HOME '.claude\projects' }
$oldEnc = Encode-ProjectName $Old
$newEnc = Encode-ProjectName $New
$oldProj = Join-Path $projRoot $oldEnc
$newProj = Join-Path $projRoot $newEnc
if ($New.Length -gt 200 -or $Old.Length -gt 200) {
    Write-Host "警告：路径超过 200 字符，Claude Code 可能对目录名做了截断加哈希，按名称推算的目录可能不对，请手动核对。" -ForegroundColor Yellow
}

Write-Host "旧路径：$Old"
Write-Host "新路径：$New"

# ---------- A. 会话目录 ----------
Write-Step "A. 会话目录 ~/.claude/projects"
$oldExists = Test-Path -LiteralPath $oldProj
$newExists = Test-Path -LiteralPath $newProj
# Windows 不分大小写：d--x 和 D--x 是同一个目录
$sameDir = $oldExists -and $newExists -and ((Resolve-Path -LiteralPath $oldProj).Path -ieq (Resolve-Path -LiteralPath $newProj).Path)
$moveMode = 'none'
$conflicts = @()
if (-not $oldExists) {
    Write-Host "旧目录不存在：$oldEnc（可能已手动移动，跳过）"
} elseif (-not $newExists) {
    $moveMode = 'rename'
    Write-Host "将改名：$oldEnc -> $newEnc （含 jsonl、子代理记录、memory\）"
} elseif ($sameDir) {
    Write-Host "新旧目录名相同，无需移动。"
} else {
    $children = @(Get-ChildItem -LiteralPath $oldProj -Force)
    foreach ($c in $children) {
        if (Test-Path -LiteralPath (Join-Path $newProj $c.Name)) { $conflicts += $c.Name }
    }
    if ($children.Count -gt $conflicts.Count) {
        $moveMode = 'merge'
        Write-Host "新旧目录都存在，将把旧目录内容合并进新目录；同名项不覆盖，留在旧目录：$($conflicts.Count) 个"
    } else {
        Write-Host "旧目录里只剩与新目录同名的项（$($conflicts.Count) 个），不移动，需手动处理："
    }
    $conflicts | Select-Object -First 10 | ForEach-Object { Write-Host "  冲突：$_" -ForegroundColor Yellow }
    if ($conflicts -contains 'memory') { Write-Host "  memory\ 两边都有，需手动合并 MEMORY.md 和记忆文件。" -ForegroundColor Yellow }
}

# ---------- B. jsonl 的 cwd ----------
Write-Step "B. jsonl 里的 cwd 字段"
$cwdPat = Build-Regex $Old $New '(?<="cwd"\s*:\s*")'
$jsonlDirs = @($oldProj, $newProj) | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -Unique
$jsonlFiles = @()
foreach ($d in $jsonlDirs) { $jsonlFiles += @(Get-ChildItem -LiteralPath $d -Recurse -File -Filter '*.jsonl') }
$jsonlHits = @(Get-MatchingFiles $jsonlFiles $cwdPat)
Write-Host ("{0} 个 jsonl 共 {1} 处 cwd 指向旧路径（只改 cwd 字段，不动对话内容）。" -f $jsonlHits.Count, (($jsonlHits | Measure-Object Count -Sum).Sum + 0))

# ---------- C. 桌面应用侧栏索引 ----------
Write-Step "C. 桌面应用侧栏会话索引 local_*.json"
$sroot = Find-SessionsRoot
$deskPat = Build-Regex $Old $New ''
$deskHits = @()
if ($sroot) {
    Write-Host "sessions 根目录：$sroot"
    $deskHits = @(Get-MatchingFiles @(Get-ChildItem -LiteralPath $sroot -Recurse -File -Filter 'local_*.json') $deskPat)
    Write-Host ("{0} 个会话索引引用旧路径（cwd / originCwd / gitAnchors）。" -f $deskHits.Count)
    $deskHits | Select-Object -First 10 | ForEach-Object {
        Write-Host ("  {0}  {1}" -f [IO.Path]::GetFileName($_.File), (Get-JsonField (Read-Text $_.File) 'title')) -ForegroundColor DarkGray
    }
}

# ---------- D. 只报告 ----------
Write-Step "D. 其它引用（只报告，不修改）"
$cj = if ($ClaudeJson) { $ClaudeJson } else { Join-Path $HOME '.claude.json' }
$reportFiles = @($cj)
if ($sroot) {
    $droot = Split-Path -Parent $sroot
    $reportFiles += (Join-Path $droot 'claude_desktop_config.json'), (Join-Path $droot 'git-worktrees.json')
}
foreach ($rf in $reportFiles) {
    $refs = @(Find-TextRefs $rf $Old)
    if ($refs.Count) {
        Write-Host "$rf"
        $refs | ForEach-Object { Write-Host "  $_" -ForegroundColor DarkGray }
    }
}
Write-Host "~/.claude.json 的 projects 键存信任状态、allowedTools、项目级 MCP 等；不迁也能用，只是新路径会重新询问信任。" -ForegroundColor DarkGray
Write-Host "桌面应用两个配置文件里的旧条目不影响侧栏，可以不管。" -ForegroundColor DarkGray

$total = $jsonlHits.Count + $deskHits.Count + [int]($moveMode -ne 'none')
if (-not $Apply) {
    Write-Host ""
    $p = Get-DesktopClaudeProcs
    if ($p.Count) { Write-Host ("提示：桌面应用正在运行（{0} 个进程），执行 -Apply 前需彻底退出。" -f $p.Count) -ForegroundColor Yellow }
    if ($total -eq 0) { Write-Host "没有需要迁移的内容。" -ForegroundColor Green; exit 0 }
    Write-Host "这是预览，未做任何修改。确认后加 -Apply 执行。" -ForegroundColor Green
    exit 0
}
if ($total -eq 0) { Write-Host "没有需要迁移的内容。" -ForegroundColor Green; exit 0 }

# ================= 执行 =================
Assert-AppClosed

Write-Step "备份"
if (-not $BackupDir) { $BackupDir = Join-Path $HOME "claude-session-backups\project-move_$Stamp" }
if (Test-Path -LiteralPath $BackupDir) { Fail "备份路径已存在：$BackupDir" }
New-Item -ItemType Directory -Path $BackupDir -Force | Out-Null
$manifest = New-Object System.Collections.Generic.List[string]
if ($moveMode -ne 'none') {
    $rel = "projects\$oldEnc"
    Copy-Item -LiteralPath $oldProj -Destination (Join-Path $BackupDir $rel) -Recurse
    $manifest.Add("dir`t$oldProj`t$rel")
    if ($moveMode -eq 'merge') {
        $rel2 = "projects\$newEnc"
        Copy-Item -LiteralPath $newProj -Destination (Join-Path $BackupDir $rel2) -Recurse
        $manifest.Add("dir`t$newProj`t$rel2")
    } else {
        $manifest.Add("created`t$newProj`t")
    }
} else {
    # 目录不动时只备份要改的 jsonl；加序号避免子代理记录重名
    if ($jsonlHits.Count) { New-Item -ItemType Directory -Path (Join-Path $BackupDir 'jsonl') -Force | Out-Null }
    $i = 0
    foreach ($h in $jsonlHits) {
        $rel = "jsonl\{0:D4}_{1}" -f $i++, [IO.Path]::GetFileName($h.File)
        Copy-Item -LiteralPath $h.File -Destination (Join-Path $BackupDir $rel)
        $manifest.Add("file`t$($h.File)`t$rel")
    }
}
if ($deskHits.Count) {
    foreach ($h in $deskHits) {
        $rel = 'desktop\' + $h.File.Substring($sroot.Length).TrimStart('\')
        $dst = Join-Path $BackupDir $rel
        New-Item -ItemType Directory -Path (Split-Path -Parent $dst) -Force | Out-Null
        Copy-Item -LiteralPath $h.File -Destination $dst
        $manifest.Add("file`t$($h.File)`t$rel")
    }
}
[IO.File]::WriteAllLines((Join-Path $BackupDir 'manifest.tsv'), $manifest, $Utf8)
Write-Host "已备份到：$BackupDir" -ForegroundColor Green

Write-Step "A. 移动会话目录"
if ($moveMode -eq 'rename') {
    Move-Item -LiteralPath $oldProj -Destination $newProj
    Write-Host "已改名为 $newEnc" -ForegroundColor Green
} elseif ($moveMode -eq 'merge') {
    $moved = 0
    foreach ($c in Get-ChildItem -LiteralPath $oldProj -Force) {
        if ($conflicts -contains $c.Name) { continue }
        Move-Item -LiteralPath $c.FullName -Destination (Join-Path $newProj $c.Name)
        $moved++
    }
    Write-Host "已合并 $moved 项；$($conflicts.Count) 个同名项留在 $oldProj，需手动处理。" -ForegroundColor Green
} else { Write-Host "无需移动。" }

Write-Step "B. 改写 jsonl 的 cwd"
$jsonlFiles = @()
if (Test-Path -LiteralPath $newProj) { $jsonlFiles += @(Get-ChildItem -LiteralPath $newProj -Recurse -File -Filter '*.jsonl') }
if ($moveMode -eq 'merge' -and (Test-Path -LiteralPath $oldProj)) { $jsonlFiles += @(Get-ChildItem -LiteralPath $oldProj -Recurse -File -Filter '*.jsonl') }
if ($moveMode -eq 'none' -and $oldExists -and -not $sameDir) { $jsonlFiles += @(Get-ChildItem -LiteralPath $oldProj -Recurse -File -Filter '*.jsonl') }
$nB = 0
foreach ($h in @(Get-MatchingFiles $jsonlFiles $cwdPat)) {
    Write-Text $h.File ([regex]::Replace((Read-Text $h.File), $cwdPat, $Repl)); $nB++
}
Write-Host "已改写 $nB 个 jsonl。" -ForegroundColor Green

Write-Step "C. 改写桌面应用会话索引"
$nC = 0
foreach ($h in $deskHits) {
    Write-Text $h.File ([regex]::Replace((Read-Text $h.File), $deskPat, $Repl)); $nC++
}
Write-Host "已改写 $nC 个 local_*.json。" -ForegroundColor Green

Write-Step "校验"
$leftB = @(Get-MatchingFiles $jsonlFiles $cwdPat).Count
$leftC = if ($sroot) { @(Get-MatchingFiles @(Get-ChildItem -LiteralPath $sroot -Recurse -File -Filter 'local_*.json') $deskPat).Count } else { 0 }
Write-Host "仍指向旧路径：jsonl $leftB 个，local_*.json $leftC 个。"
$missing = @()
foreach ($h in $deskHits) {
    $id = Get-JsonField (Read-Text $h.File) 'cliSessionId'
    if ($id -and -not (Test-Path -LiteralPath (Join-Path $newProj "$id.jsonl"))) { $missing += "$id  " + (Get-JsonField (Read-Text $h.File) 'title') }
}
if ($missing.Count) {
    Write-Host "以下侧栏会话在 $newEnc 里找不到正文（可能已被 cleanupPeriodDays 清理，或在别的目录）：" -ForegroundColor Yellow
    $missing | ForEach-Object { Write-Host "  $_" }
} elseif ($deskHits.Count) { Write-Host "迁移的侧栏会话正文都在新目录里。" -ForegroundColor Green }

Write-Host ""
Write-Host "完成。打开桌面应用，侧栏的会话应归到新文件夹下。若有问题，退出应用后运行：" -ForegroundColor Green
Write-Host "  .\move-project.ps1 -Restore `"$BackupDir`""
