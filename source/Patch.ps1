[CmdletBinding()]
param(
    [ValidateSet('Install','Uninstall','Status')][string]$Action = 'Install',
    [string]$GameRoot,
    [string]$OriginalBackup,
    [switch]$AllowTestPackage
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$maximumAssetBytes = 536870912
$Game = @{Title='Chained Beasts'; Process='ChainedBeasts'; AppId='3569420'; Build='27464573'; AnyLocation=$false}
# Shared installer steps. The game part sets $Game (Title, Process, AppId, Build, AnyLocation), $GameRoot and $maximumAssetBytes.
function Assert-Hash($Value) {
    if ($Value -isnot [string] -or $Value -cnotmatch '^[0-9a-f]{64}$') { throw 'Invalid SHA-256 format.' }
}
function Assert-PositiveInteger($Value, [long]$Maximum) {
    if (($Value -isnot [int] -and $Value -isnot [long]) -or $Value -le 0 -or $Value -gt $Maximum) {
        throw 'Manifest resource bound/type violation.'
    }
}
function Assert-TrueBoolean($Value) {
    if ($Value -isnot [bool] -or $Value -cne $true) { throw 'Runtime attestation requires exact true booleans.' }
}
function Assert-Keys($Object, [string[]]$Keys) {
    if ($null -eq $Object -or $Object -isnot [pscustomobject]) { throw 'Invalid object type.' }
    $actual = @($Object.PSObject.Properties.Name)
    if ($actual.Count -ne $Keys.Count) { throw 'Unsupported object properties.' }
    foreach ($key in $Keys) { if ($actual -cnotcontains $key) { throw "Missing exact property: $key" } }
}
function Read-Json([string]$Path) {
    if ((Get-Item -LiteralPath $Path).Length -gt 1048576) { throw 'JSON resource bound exceeded.' }
    $raw = [IO.File]::ReadAllText($Path)
    # ConvertFrom-Json silently keeps the last of duplicate property names, so they are refused first.
    $sets = New-Object 'Collections.Generic.Stack[object]'
    foreach ($token in [regex]::Matches($raw, '"(?:[^"\\]|\\.)*"|[{}]')) {
        if ($token.Value -eq '{') { $sets.Push((New-Object 'Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase))) }
        elseif ($token.Value -eq '}') { if ($sets.Count -eq 0) { throw 'Invalid JSON nesting.' }; $null = $sets.Pop() }
        elseif ($raw.Substring($token.Index + $token.Length).TrimStart().StartsWith(':')) {
            $name = $token.Value | ConvertFrom-Json
            if ($sets.Count -eq 0 -or !$sets.Peek().Add([string]$name)) { throw 'Duplicate JSON property.' }
        }
    }
    return ($raw | ConvertFrom-Json)
}
function Assert-Identity($Identity) {
    Assert-Keys $Identity @('sha256','size')
    Assert-Hash $Identity.sha256
    Assert-PositiveInteger $Identity.size $maximumAssetBytes
}
function Read-PinnedList([string]$Json) {
    # Assign before @(): PowerShell 5.1 emits a parsed JSON array as one object, so @(ConvertFrom-Json '[]') has one element.
    $list = ConvertFrom-Json $Json
    return ,@($list)
}
function ConvertTo-Map($Object) {
    $map = @{}
    foreach ($property in $Object.PSObject.Properties) { $map[$property.Name] = $property.Value }
    return $map
}
# A new release always installs over an earlier one of the same mod, and its Uninstall removes any of them (user 2026-10-29).
# A package names the earlier releases it knows (ui/shipped_releases.json at build time). What is installed counts as ours
# only when its own evidence matches the current release or exactly one of those; anything else is refused unchanged.
function Find-OwnRelease($Releases, [string]$Key, [string]$Value) {
    $found = @(@($Releases) | Where-Object { $_.$Key -ceq $Value })
    if ($found.Count -eq 1) { return $found[0] }
    return $null
}
function Assert-OwnedFolder([string]$Directory, [hashtable]$Members, [string[]]$Extra = @(), [bool]$Partial = $false) {
    # The folder holds exactly a release's files (name to SHA-256) plus the files its installer writes itself; Partial allows
    # missing ones (an interrupted copy or removal).
    Assert-SafePath $Directory
    $items = @(Get-ChildItem -Force -LiteralPath $Directory)
    foreach ($item in $items) {
        Assert-SafePath $item.FullName
        if ($item.PSIsContainer -or (!$Members.ContainsKey($item.Name) -and @($Extra) -cnotcontains $item.Name)) { throw "Owned folder holds a file this mod did not write: $($item.FullName). Nothing was changed." }
        if ($Members.ContainsKey($item.Name) -and (Get-Sha $item.FullName) -cne $Members[$item.Name]) { throw "Changed file refused: $($item.Name) differs from the release that installed it. Nothing was changed." }
    }
    if (!$Partial -and $items.Count -ne $Members.Count + @($Extra).Count) { throw "Owned folder $Directory has missing files; it is left unchanged." }
}
function Assert-Previous($Previous, [string]$PinnedJson) {
    $pinned = Read-PinnedList $PinnedJson
    $Previous = @($Previous)
    if ($Previous.Count -ne $pinned.Count) { throw 'Unsupported previous output identity.' }
    for ($i = 0; $i -lt $pinned.Count; $i++) {
        if ($Previous[$i].sha256 -cne $pinned[$i].sha256 -or $Previous[$i].size -ne $pinned[$i].size) { throw 'Unsupported previous output identity.' }
    }
}
function Assert-SafePath([string]$Path) {
    $itemPath = [IO.Path]::GetFullPath($Path)
    while ($itemPath) {
        $pathItem = Get-Item -Force -LiteralPath $itemPath -ErrorAction SilentlyContinue
        if ($pathItem -and ($pathItem.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            throw "Reparse point refused: $itemPath"
        }
        $parent = [IO.Path]::GetDirectoryName($itemPath)
        if ($parent -eq $itemPath) { break }
        $itemPath = $parent
    }
}
function Assert-Contained([string]$Root, [string]$Path) {
    $full = [IO.Path]::GetFullPath($Path)
    if (!$full.StartsWith($Root + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)) { throw 'Path escape refused.' }
    Assert-SafePath $full
    return $full
}
function Get-Sha([string]$Path) {
    $stream = [IO.File]::OpenRead($Path)
    $hasher = [Security.Cryptography.SHA256]::Create()
    try { return [BitConverter]::ToString($hasher.ComputeHash($stream)).Replace('-','').ToLowerInvariant() }
    finally { $hasher.Dispose(); $stream.Dispose() }
}
function Get-BytesSha([byte[]]$Bytes) {
    $hasher = [Security.Cryptography.SHA256]::Create()
    try { return [BitConverter]::ToString($hasher.ComputeHash($Bytes)).Replace('-','').ToLowerInvariant() }
    finally { $hasher.Dispose() }
}
function Assert-File([string]$Path, $Identity) {
    Assert-SafePath $Path
    if (!(Test-Path -LiteralPath $Path -PathType Leaf) -or (Get-Item -LiteralPath $Path).Length -ne $Identity.size -or (Get-Sha $Path) -cne $Identity.sha256) {
        throw "File missing or corrupt: $Path"
    }
}
function Assert-GameStopped {
    foreach ($gameProcess in @(Get-Process -Name $Game.Process -ErrorAction SilentlyContinue)) {
        # Elevated processes hide their path, so an unknown path counts as this game.
        if ($Game.AnyLocation -or !$gameProcess.Path -or [IO.Path]::GetDirectoryName($gameProcess.Path) -eq $GameRoot) {
            throw "Close $($Game.Title) before changing files."
        }
    }
}
function Find-SteamGame {
    $roots = @()
    foreach ($key in @('HKCU:\Software\Valve\Steam','HKLM:\SOFTWARE\WOW6432Node\Valve\Steam')) {
        $entry = Get-ItemProperty -LiteralPath $key -ErrorAction SilentlyContinue
        if ($entry) { foreach ($property in @('SteamPath','InstallPath')) { if ($entry.PSObject.Properties.Name -contains $property) { $roots += $entry.$property } } }
    }
    $libraries = @($roots)
    foreach ($root in $roots) {
        $file = Join-Path $root 'steamapps\libraryfolders.vdf'
        if (Test-Path -LiteralPath $file) { foreach ($match in [regex]::Matches([IO.File]::ReadAllText($file), '"path"\s+"([^"]+)"')) { $libraries += $match.Groups[1].Value.Replace('\\','\') } }
    }
    $games = @()
    foreach ($library in @($libraries | Select-Object -Unique)) {
        $file = Join-Path $library ('steamapps\appmanifest_' + $Game.AppId + '.acf')
        if (Test-Path -LiteralPath $file) {
            $match = [regex]::Match([IO.File]::ReadAllText($file), '"installdir"\s+"([^"]+)"')
            if ($match.Success) { $games += Join-Path (Join-Path $library 'steamapps\common') $match.Groups[1].Value }
        }
    }
    if ($games.Count -eq 1) { return $games[0] }
    # Install.cmd and Uninstall.cmd set THAI_MOD_PICK, so a player picks the folder instead of typing a PowerShell command;
    # a direct or scripted run keeps the error and never waits on a dialog.
    if ($env:THAI_MOD_PICK -eq '1') {
        $picked = Resolve-PickedPath (Select-GameFolder @(Get-GameGuesses $libraries $games))
        if ($picked) { return $picked }
    }
    throw "Cannot identify one Steam installation. Pass -GameRoot with the $($Game.Title) folder (Steam > Manage > Browse local files)."
}
function Get-GameGuesses([string[]]$Libraries, [string[]]$Found) {
    # Steam's own answers first, then any steamapps\common folder holding the game's exe (a missing or stale appmanifest).
    $guesses = @($Found)
    foreach ($library in @($Libraries)) {
        $common = Join-Path $library 'steamapps\common'
        foreach ($folder in @(Get-ChildItem -LiteralPath $common -Directory -ErrorAction SilentlyContinue)) {
            if (Test-Path -LiteralPath (Join-Path $folder.FullName ($Game.Process + '.exe'))) { $guesses += $folder.FullName }
        }
    }
    return @($guesses | Where-Object { $_ } | Select-Object -Unique)
}
function Resolve-PickedPath([string]$Text) {
    # A pasted path may carry quotes or name the exe itself.
    if (!$Text) { return $null }
    $path = $Text.Trim().Trim('"').Trim()
    if (!$path) { return $null }
    if (Test-Path -LiteralPath $path -PathType Leaf) { $path = [IO.Path]::GetDirectoryName($path) }
    if ($path.Length -gt 3) { $path = $path.TrimEnd('\') }
    return $path
}
function Select-GameFolder([string[]]$Guesses) {
    # User 2026-10-28: the folder tree alone was hard to use; a box to paste a path, prefilled with the best guess.
    Add-Type -AssemblyName System.Windows.Forms
    Add-Type -AssemblyName System.Drawing
    $form = New-Object System.Windows.Forms.Form
    $form.Text = "$($Game.Title) Thai mod: game folder"
    $form.ClientSize = New-Object System.Drawing.Size(600, 170)
    $form.FormBorderStyle = 'FixedDialog'; $form.MaximizeBox = $false; $form.MinimizeBox = $false
    $form.StartPosition = 'CenterScreen'; $form.TopMost = $true
    $help = New-Object System.Windows.Forms.Label
    $help.Text = "Paste or type the $($Game.Title) folder, or click Browse.`nIn Steam: right-click the game > Manage > Browse local files, then copy the address bar."
    $help.SetBounds(12, 10, 576, 36)
    $box = New-Object System.Windows.Forms.ComboBox
    $box.DropDownStyle = 'DropDown'; $box.SetBounds(12, 52, 480, 24)
    foreach ($guess in @($Guesses)) { [void]$box.Items.Add($guess) }
    if (@($Guesses).Count -gt 0) { $box.Text = @($Guesses)[0] }
    $browse = New-Object System.Windows.Forms.Button
    $browse.Text = 'Browse...'; $browse.SetBounds(500, 51, 88, 26)
    $status = New-Object System.Windows.Forms.Label
    $status.SetBounds(12, 84, 576, 20)
    $update = {
        $path = Resolve-PickedPath $box.Text
        if ($path -and (Test-Path -LiteralPath (Join-Path $path ($Game.Process + '.exe')))) { $status.ForeColor = 'DarkGreen'; $status.Text = "Found $($Game.Process).exe in this folder." }
        else { $status.ForeColor = 'DarkRed'; $status.Text = "$($Game.Process).exe is not in this folder." }
    }
    $box.add_TextChanged($update); $box.add_SelectedIndexChanged($update)
    $browse.add_Click({
        $dialog = New-Object System.Windows.Forms.FolderBrowserDialog
        $dialog.Description = "Select the $($Game.Title) game folder."
        $dialog.ShowNewFolderButton = $false
        $start = Resolve-PickedPath $box.Text
        if ($start -and (Test-Path -LiteralPath $start -PathType Container)) { $dialog.SelectedPath = $start }
        try { if ($dialog.ShowDialog($form) -eq [System.Windows.Forms.DialogResult]::OK) { $box.Text = $dialog.SelectedPath } } finally { $dialog.Dispose() }
    })
    $ok = New-Object System.Windows.Forms.Button
    $ok.Text = 'OK'; $ok.SetBounds(412, 128, 84, 28); $ok.DialogResult = [System.Windows.Forms.DialogResult]::OK
    $cancel = New-Object System.Windows.Forms.Button
    $cancel.Text = 'Cancel'; $cancel.SetBounds(504, 128, 84, 28); $cancel.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
    $form.AcceptButton = $ok; $form.CancelButton = $cancel
    $form.Controls.AddRange(@($help, $box, $browse, $status, $ok, $cancel))
    & $update
    try { if ($form.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) { return $box.Text } } finally { $form.Dispose() }
    return $null
}
function Read-SteamBuild {
    # User decision 2026-10-26: the Steam build label only warns. File hashes decide what may be patched.
    $library = [IO.Path]::GetDirectoryName([IO.Path]::GetDirectoryName($GameRoot))
    $label = $null
    if ($library) {
        $acf = Join-Path $library ('appmanifest_' + $Game.AppId + '.acf')
        Assert-SafePath $acf
        if (Test-Path -LiteralPath $acf -PathType Leaf) {
            if ((Get-Item -LiteralPath $acf).Length -gt 1048576) { throw 'Steam app manifest bound exceeded.' }
            $text = [IO.File]::ReadAllText($acf)
            $apps = [regex]::Matches($text, '"appid"\s+"([^"\r\n]+)"')
            if ($apps.Count -ne 1 -or $apps[0].Groups[1].Value -cne $Game.AppId) { throw 'Steam app mismatch.' }
            $builds = [regex]::Matches($text, '"buildid"\s+"([^"\r\n]+)"')
            if ($builds.Count -eq 1) { $label = $builds[0].Groups[1].Value }
        }
    }
    if ($label -cne $Game.Build) {
        $seen = if ($label) { "Steam reports build $label" } else { 'Steam build is unknown' }
        Write-Warning "$seen, not the tested build $($Game.Build). Continuing with file hash checks."
    }
    return [pscustomobject]@{Label = $label; Changed = ($null -ne $label -and $label -cne $Game.Build)}
}
# One Unity data file patched by a CBDLT001 delta from its verified original backup. Needs installer_core.ps1 and $Action.
$copyBuffer = New-Object byte[] 1048576
function Copy-Count($Source, $Destination, [long]$Count) {
    while ($Count -gt 0) {
        $take = [int][Math]::Min($copyBuffer.Length, $Count)
        $got = $Source.Read($copyBuffer, 0, $take)
        if ($got -eq 0) { throw 'Truncated delta/source.' }
        $Destination.Write($copyBuffer, 0, $got)
        $Count -= $got
    }
}
function Expand-Delta([string]$SourcePath, [string]$StagePath, $member, [string]$patchPath) {
    $sourceStream = $null; $patchStream = $null; $writer = $null; $reader = $null
    try {
        $sourceStream = [IO.File]::Open($SourcePath, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
        $patchStream = [IO.File]::Open($patchPath, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
        $reader = New-Object IO.BinaryReader($patchStream)
        if ([Text.Encoding]::ASCII.GetString($reader.ReadBytes(8)) -ne 'CBDLT001') { throw 'Unsupported delta magic.' }
        $count = $reader.ReadUInt32()
        if ($count -ne $member.patch.operations -or $count -gt 1000000 -or
            $count -gt [Math]::Floor(($patchStream.Length - 12) / 17)) { throw 'Invalid operation count.' }
        $writer = [IO.File]::Open($StagePath, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
        for ($i = 0; $i -lt $count; $i++) {
            $kind = $reader.ReadByte(); $offset = $reader.ReadUInt64(); $length = $reader.ReadUInt64()
            if ($length -gt $member.output.size -or $writer.Position -gt $member.output.size - $length) { throw 'Delta output bounds exceeded.' }
            if ($kind -eq 0) {
                if ($offset -gt $sourceStream.Length -or $length -gt $sourceStream.Length - $offset) { throw 'Delta COPY bounds exceeded.' }
                $sourceStream.Position = [long]$offset
                Copy-Count $sourceStream $writer ([long]$length)
            } elseif ($kind -eq 1 -and $offset -eq 0) {
                Copy-Count $patchStream $writer ([long]$length)
            } else { throw 'Unsupported delta instruction.' }
        }
        if ($patchStream.Position -ne $patchStream.Length -or $writer.Length -ne $member.output.size) { throw 'Delta length mismatch.' }
        $writer.Flush($true)
    } finally {
        if ($writer) { $writer.Dispose() }
        if ($reader) { $reader.Dispose() }
        if ($patchStream) { $patchStream.Dispose() }
        if ($sourceStream) { $sourceStream.Dispose() }
    }
}
function Open-Shared([string]$Path) {
    return [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
}
function Assert-Known([string]$Path, [string]$Sha, $Identity) {
    if (!(Test-Path -LiteralPath $Path -PathType Leaf) -or (Get-Item -LiteralPath $Path).Length -ne $Identity.size -or $Sha -cne $Identity.sha256) {
        throw "File missing or corrupt: $Path"
    }
}
function Get-SeenSha([string]$Path, [hashtable]$Hashes) {
    if (!$Hashes.ContainsKey($Path)) { $Hashes[$Path] = Get-Sha $Path }
    return $Hashes[$Path]
}
function Get-DeltaRefusal([string]$Action, [string]$State, [bool]$BackupExists, [bool]$SteamChanged, $Plan) {
    $name = [IO.Path]::GetFileName($Plan.Target)
    if ($State -eq 'updated' -and !$SteamChanged) { return "$name is unknown or modified, and Steam does not report a newer build. The Thai backup is kept. Run Steam > Verify integrity of game files, then try again." }
    if ($State -eq 'updated' -and $Action -eq 'Install') { return "$name changed in a Steam update; this release cannot patch it. Wait for an updated Thai release." }
    # User 2026-10-28 met this after a test install made outside the installer; say how to recover.
    if ($State -in 'patched','previous' -and !$BackupExists -and !$Plan.OriginalBackup) { return 'The game file is already modified and this mod has no backup of the original. In Steam: right-click the game > Properties > Installed Files > Verify integrity of game files, then run Install.cmd again.' }
}
# A build that writes several files gives one plan per file. Every file is checked in Status first, so a missing or unknown
# file refuses before any file changes; then each is installed or restored in turn, and a rerun finishes an interrupted one.
function Invoke-DeltaInstallSet($Plans) {
    $hashes = @{}
    $states = @(foreach ($plan in @($Plans)) { Invoke-DeltaInstall $plan 'Status' $hashes })
    if ($Action -eq 'Status') { return ($states -join [Environment]::NewLine) }
    for ($i = 0; $i -lt $states.Count; $i++) {
        $seen = [regex]::Match($states[$i], '^State=(\w+); backup=(\w+); steam_changed=(\w+);').Groups
        $refusal = Get-DeltaRefusal $Action $seen[1].Value ($seen[2].Value -eq 'True') ($seen[3].Value -eq 'True') @($Plans)[$i]
        if ($refusal) { throw "$refusal Nothing was changed." }
    }
    return (@(foreach ($plan in @($Plans)) { Invoke-DeltaInstall $plan $Action $hashes }) -join [Environment]::NewLine)
}
# $Plan: Target, Backup, Stage, BackupStage, Lock (full paths), Member (original/output/patch), Previous (every earlier release's output),
# PatchPath, Support (@{path; identity} the mod reads but never writes), OriginalBackup (optional), Suffix (Status/result tag).
# $Hashes: path -> sha256 the Status pass of this run read, so the second pass classifies without reading again; before any
# change it re-reads the target under the operation lock and the backup once it holds it open.
function Invoke-DeltaInstall($Plan, [string]$Mode = $Action, [hashtable]$Hashes = @{}) {
    $target = $Plan.Target; $backup = $Plan.Backup; $stage = $Plan.Stage; $backupStage = $Plan.BackupStage; $member = $Plan.Member
    foreach ($path in @($target,$backup,$stage,$backupStage,$Plan.Lock)) { Assert-SafePath $path }
    if (!(Test-Path -LiteralPath $target -PathType Leaf)) { throw 'Game target file missing.' }
    $name = [IO.Path]::GetFileName($target)
    $lock = $null; $held = @(); $ownStage = $false; $ownBackupStage = $false
    try {
        $held += Open-Shared $Plan.PatchPath
        $steam = Read-SteamBuild
        Assert-GameStopped
        $support = @()
        foreach ($file in @($Plan.Support)) {
            $path = Assert-Contained $GameRoot (Join-Path $GameRoot $file.path)
            $seen = $null
            if (Test-Path -LiteralPath $path -PathType Leaf) { $held += Open-Shared $path; $seen = Get-Sha $path }
            $support += [pscustomobject]@{path=$file.path; full=$path; seen=$seen; tested=($seen -ceq $file.identity.sha256 -and (Get-Item -LiteralPath $path).Length -eq $file.identity.size)}
        }
        $changed = @($support | Where-Object { !$_.tested } | ForEach-Object { $_.path })
        if ($changed.Count -and $Mode -eq 'Install') { Write-Warning (($changed -join ', ') + ' differs from the tested build. Thai text may misbehave; run Uninstall if it does.') }
        $targetSha = Get-SeenSha $target $Hashes
        $backupExists = Test-Path -LiteralPath $backup
        if ($backupExists) { Assert-Known $backup (Get-SeenSha $backup $Hashes) $member.original }
        if ($targetSha -ceq $member.original.sha256) { Assert-Known $target $targetSha $member.original; $state = 'original' }
        elseif ($targetSha -ceq $member.output.sha256) { Assert-Known $target $targetSha $member.output; $state = 'patched' }
        elseif ($prior = Find-OwnRelease $Plan.Previous 'sha256' $targetSha) {
            # An earlier release's output is replaced only from the verified original backup, on any Steam build label.
            Assert-Known $target $targetSha $prior; $state = 'previous'
        }
        # Only this mod writes this backup, so beside it an unknown file on the same Steam build is an older release's
        # output; it is rebuilt from the backup (user 2026-10-28: 1.0.5 refused a machine that had an older version).
        elseif ($backupExists -and !$steam.Changed) { $state = 'previous' }
        else { $state = 'updated' }
        if ($Mode -eq 'Status') { return "State=$state; backup=$backupExists; steam_changed=$([bool]$steam.Changed); tested_support=$($changed.Count -eq 0); build=$($Game.Build)$($Plan.Suffix)" }
        $refusal = Get-DeltaRefusal $Mode $state $backupExists $steam.Changed $Plan
        if ($refusal) { throw $refusal }
        $lock = [IO.File]::Open($Plan.Lock, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
        if ($lock.Length -ne 0) { throw 'Unknown lock content; refusing ownership.' }
        if ((Get-Sha $target) -cne $targetSha) { throw 'Target changed before operation lock.' }
        if ($state -eq 'updated') {
            # Steam replaced the patched file in a new build; only the verified backup is ours to remove.
            if (!$backupExists) { return 'Steam already replaced the patched file. Nothing to remove.' }
            Assert-File $backup $member.original; [IO.File]::Delete($backup)
            return 'Steam already replaced the patched file. Removed the Thai backup; game files are untouched.'
        }
        # An interrupted stage is ours only when its complete bytes match a pinned identity.
        foreach ($temporary in @($stage,$backupStage)) {
            if (Test-Path -LiteralPath $temporary) {
                $temporarySha = Get-Sha $temporary
                if ($temporarySha -cne $member.original.sha256 -and ($temporary -cne $stage -or $temporarySha -cne $member.output.sha256)) { throw 'Unknown/partial recovery stage; preserve for manual inspection.' }
                [IO.File]::Delete($temporary)
            }
        }
        if ($state -ne 'original' -and !$backupExists) { Assert-File $Plan.OriginalBackup $member.original }
        if ($Mode -eq 'Uninstall' -and $state -eq 'original') { return 'Already original.' }
        if (!$backupExists) {
            $source = if ($state -eq 'original') { $target } else { $Plan.OriginalBackup }
            $ownBackupStage = $true
            [IO.File]::Copy($source, $backupStage, $false)
            Assert-File $backupStage $member.original
            [IO.File]::Move($backupStage, $backup)
            $ownBackupStage = $false
        }
        $held += Open-Shared $backup
        Assert-File $backup $member.original
        if ($Mode -eq 'Install' -and $state -eq 'patched') { return 'Already installed.' }
        $ownStage = $true
        if ($Mode -eq 'Install') { Expand-Delta $backup $stage $member $Plan.PatchPath; $expected = $member.output }
        else { [IO.File]::Copy($backup, $stage, $false); $expected = $member.original }
        Assert-File $stage $expected
        Assert-GameStopped
        if ((Get-Sha $target) -cne $targetSha) { throw 'Target changed during operation.' }
        foreach ($file in $support) {
            if ($file.seen -and (Get-Sha $file.full) -cne $file.seen) { throw "Game file changed during operation: $($file.path)" }
        }
        [IO.File]::Replace($stage, $target, [NullString]::Value)
        $ownStage = $false
        Assert-File $target $expected
        return "$Mode complete. SHA256=$($expected.sha256)$($Plan.Suffix)"
    } finally {
        if ($ownStage -and [IO.File]::Exists($stage)) { [IO.File]::Delete($stage) }
        if ($ownBackupStage -and [IO.File]::Exists($backupStage)) { [IO.File]::Delete($backupStage) }
        foreach ($handle in $held) { $handle.Dispose() }
        if ($lock) { $lock.Dispose() }
    }
}
# Writes a Thai release into a Unity data file whose build the release was not made for: Windows PowerShell 5.1 alone, no
# compiler. The text table and the fonts are found by content; a cell is written only where the English still has the hash the
# data file (ui/adapters/any_build.py) names. Anything this does not know throws, and Write-UnityPatch reads its own output
# back from disk before it returns. The whole file is held in memory. Needs installer_core.ps1.
$strictUtf8 = New-Object Text.UTF8Encoding($false, $true)
function ConvertTo-Hex([byte[]]$Bytes) { return [BitConverter]::ToString($Bytes).Replace('-', '').ToLowerInvariant() }
# The CNG hasher: about four times faster on a whole game file than [SHA256]::Create() on .NET Framework.
function New-FastSha { return New-Object Security.Cryptography.SHA256CryptoServiceProvider }
function Get-SpanSha([byte[]]$Bytes, [long]$At, [long]$Count) { return ConvertTo-Hex ((New-FastSha).ComputeHash($Bytes, [int]$At, [int]$Count)) }
function Get-StreamSha($Stream, [long]$At, [long]$Count) {
    $sha = New-FastSha; $buffer = New-Object byte[] 4194304; $Stream.Position = $At
    while ($Count -gt 0) {
        $got = $Stream.Read($buffer, 0, [int][Math]::Min($buffer.Length, $Count))
        if (!$got) { throw 'the written file ends early' }
        $null = $sha.TransformBlock($buffer, 0, $got, $null, 0); $Count -= $got
    }
    $null = $sha.TransformFinalBlock($buffer, 0, 0)
    return ConvertTo-Hex $sha.Hash
}
function Read-Exact($Stream, [long]$At, [long]$Count) {
    $bytes = New-Object byte[] $Count; $Stream.Position = $At; $have = 0
    while ($have -lt $Count) {
        $got = $Stream.Read($bytes, $have, [int]($Count - $have))
        if (!$got) { throw 'the written file ends early' }
        $have += $got
    }
    return , $bytes
}

# --- Reading values. A source is @{B = bytes; P = position}.
function Read-Int($Source) { $value = [BitConverter]::ToInt32($Source.B, $Source.P); $Source.P += 4; return $value }
function Read-Text($Source) { $size = Read-Int $Source; $value = $strictUtf8.GetString($Source.B, $Source.P, $size); $Source.P += $size; return $value }
function Read-Block($Source, [int]$Size) {
    if ($Size -lt 0 -or $Source.P + $Size -gt $Source.B.Length) { throw 'truncated data' }
    $value = New-Object byte[] $Size; [Buffer]::BlockCopy($Source.B, $Source.P, $value, 0, $Size); $Source.P += $Size
    return , $value
}
function Skip-Padding($Source) {
    while ($Source.P -band 3) { if ($Source.B[$Source.P] -ne 0) { throw "non-zero padding at $($Source.P)" }; $Source.P++ }
}
$scalarSizes = New-Object 'Collections.Generic.Dictionary[string,int]' ([StringComparer]::Ordinal)
foreach ($pair in @(@('i', 4), @('I', 4), @('q', 8), @('Q', 8), @('f', 4), @('B', 1), @('H', 2))) { $scalarSizes[$pair[0]] = $pair[1] }
# A layout node: Kind S scalar, A array, R record; Fixed = its size when it holds no string, array or padding, else 0.
function Read-Layout($Source) {
    $kind = [char]$Source.B[$Source.P]; $Source.P++
    if ($kind -ceq 'S') {
        $code = Read-Text $Source; $fixed = 0
        if ($scalarSizes.ContainsKey($code)) { $fixed = $scalarSizes[$code] }
        return @{Kind = 'S'; Code = $code; Fixed = $fixed}
    }
    if ($kind -ceq 'A') { return @{Kind = 'A'; Item = (Read-Layout $Source); Fixed = 0} }
    if ($kind -cne 'R') { throw 'bad layout in the data file' }
    $names = New-Object Collections.ArrayList; $fields = New-Object Collections.ArrayList; $total = 0; $open = $false
    for ($left = Read-Int $Source; $left -gt 0; $left--) {
        $null = $names.Add((Read-Text $Source)); $field = Read-Layout $Source; $null = $fields.Add($field)
        $total += $field.Fixed; if (!$field.Fixed) { $open = $true }
    }
    if ($open) { $total = 0 }
    return @{Kind = 'R'; Names = $names; Fields = $fields; Fixed = $total}
}
# An array of fixed-size items stays one block of bytes, @{N; Raw}, so the glyph tables never go through the interpreter.
function Read-Value($Layout, $Source) {
    if ($Layout.Kind -ceq 'S') {
        $bytes = $Source.B; $at = $Source.P
        switch -CaseSensitive ($Layout.Code) {
            'align' { Skip-Padding $Source; return $null }
            'str' { $value = Read-Text $Source; Skip-Padding $Source; return $value }
            'bytes' { $size = Read-Int $Source; $value = Read-Block $Source $size; Skip-Padding $Source; return , $value }
            'i' { $value = [BitConverter]::ToInt32($bytes, $at) }
            'I' { $value = [BitConverter]::ToUInt32($bytes, $at) }
            'q' { $value = [BitConverter]::ToInt64($bytes, $at) }
            'Q' { $value = [BitConverter]::ToUInt64($bytes, $at) }
            'f' { $value = [BitConverter]::ToSingle($bytes, $at) }
            'B' { $value = $bytes[$at] }
            'H' { $value = [BitConverter]::ToUInt16($bytes, $at) }
            default { throw "unknown layout code $($Layout.Code)" }
        }
        $Source.P += $Layout.Fixed; return $value
    }
    if ($Layout.Kind -ceq 'A') {
        $count = Read-Int $Source
        if ($count -lt 0 -or $count -gt $Source.B.Length) { throw 'implausible count' }
        if ($Layout.Item.Fixed) { $raw = Read-Block $Source ($count * $Layout.Item.Fixed); Skip-Padding $Source; return @{N = $count; Raw = $raw} }
        $items = New-Object Collections.ArrayList
        for ($i = 0; $i -lt $count; $i++) { $null = $items.Add((Read-Value $Layout.Item $Source)) }
        Skip-Padding $Source; return @{N = $count; Items = $items}
    }
    $record = New-Object Collections.Hashtable ([StringComparer]::Ordinal)
    for ($i = 0; $i -lt $Layout.Names.Count; $i++) {
        $value = Read-Value $Layout.Fields[$i] $Source
        if ($Layout.Names[$i]) { $record[$Layout.Names[$i]] = $value }
    }
    return $record
}
function Write-Padding($Out) { while ($Out.Length -band 3) { $Out.WriteByte(0) } }
function Write-Block($Out, [byte[]]$Bytes) { $Out.Write([BitConverter]::GetBytes([int]$Bytes.Length), 0, 4); $Out.Write($Bytes, 0, $Bytes.Length); Write-Padding $Out }
function Write-Value($Layout, $Value, $Out) {
    if ($Layout.Kind -ceq 'S') {
        switch -CaseSensitive ($Layout.Code) {
            'align' { Write-Padding $Out; return }
            'str' { Write-Block $Out $strictUtf8.GetBytes([string]$Value); return }
            'bytes' { Write-Block $Out $Value; return }
            'B' { $Out.WriteByte([byte]$Value); return }
            'i' { $bytes = [BitConverter]::GetBytes([int]$Value) }
            'I' { $bytes = [BitConverter]::GetBytes([uint32]$Value) }
            'q' { $bytes = [BitConverter]::GetBytes([long]$Value) }
            'Q' { $bytes = [BitConverter]::GetBytes([uint64]$Value) }
            'f' { $bytes = [BitConverter]::GetBytes([single]$Value) }
            'H' { $bytes = [BitConverter]::GetBytes([uint16]$Value) }
        }
        $Out.Write($bytes, 0, $bytes.Length); return
    }
    if ($Layout.Kind -ceq 'A') {
        $Out.Write([BitConverter]::GetBytes([int]$Value.N), 0, 4)
        if ($Layout.Item.Fixed) { $Out.Write($Value.Raw, 0, $Value.Raw.Length) } else { foreach ($item in $Value.Items) { Write-Value $Layout.Item $item $Out } }
        Write-Padding $Out; return
    }
    for ($i = 0; $i -lt $Layout.Names.Count; $i++) {
        $field = $null; if ($Layout.Names[$i]) { $field = $Value[$Layout.Names[$i]] }
        Write-Value $Layout.Fields[$i] $field $Out
    }
}
function ConvertTo-Object($Layout, $Value) { $out = New-Object IO.MemoryStream; Write-Value $Layout $Value $out; return , $out.ToArray() }
# An object is used only when its layout writes back exactly the bytes it was read from. Here and below a catch lets
# OutOfMemoryException through: it says nothing about the file, so it must not count as one we cannot read.
function Read-Object($Layout, [byte[]]$Raw, [string]$What) {
    $source = @{B = $Raw; P = 0}
    try { $value = Read-Value $Layout $source } catch [OutOfMemoryException] { throw } catch { throw "$What does not fit its layout: $($_.Exception.Message)" }
    $again = ConvertTo-Object $Layout $value
    if ($source.P -ne $Raw.Length -or $again.Length -ne $Raw.Length -or (Get-SpanSha $again 0 $again.Length) -cne (Get-SpanSha $Raw 0 $Raw.Length)) { throw "$What does not round-trip with its layout" }
    return $value
}

# --- The data file (any_build.py encode).
function Read-AnyBuildData([string]$Path) {
    $source = @{B = [IO.File]::ReadAllBytes($Path); P = 8}
    if ([Text.Encoding]::ASCII.GetString($source.B, 0, 8) -cne 'THAIANY1') { throw 'Unsupported any-build data file.' }
    $pack = @{Column = (Read-Text $source); First = (Read-Int $source); Last = (Read-Int $source); Share = (Read-Int $source)}
    $pack.Rows = New-Object 'Collections.Generic.Dictionary[string,object]' ([StringComparer]::Ordinal)
    for ($left = Read-Int $source; $left -gt 0; $left--) {
        $key = Read-Text $source; $english = ConvertTo-Hex (Read-Block $source 32); $size = Read-Int $source
        $pack.Rows.Add($key, @{English = $english; Thai = (Read-Block $source $size)})
    }
    $pack.Left = New-Object 'Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)
    for ($left = Read-Int $source; $left -gt 0; $left--) { $null = $pack.Left.Add((Read-Text $source)) }
    $pack.Template = Read-Text $source; $pack.Point = [BitConverter]::ToSingle($source.B, $source.P); $source.P += 4; $pack.Padding = Read-Int $source
    $pack.Fonts = New-Object Collections.ArrayList
    for ($left = Read-Int $source; $left -gt 0; $left--) {
        $font = @{Stem = (Read-Text $source); Asset = (Read-Text $source)}; $size = Read-Int $source; $font.Ttf = Read-Block $source $size
        $font.Family = Read-Text $source; $font.Style = Read-Text $source; $font.Ids = $null; $font.Box = $null
        foreach ($name in 'Em', 'Ascender', 'Descender', 'LineGap', 'CapHeight', 'XHeight', 'UnderlineAt', 'UnderlineSize', 'SpaceAdvance', 'AtlasSide') { $font[$name] = Read-Int $source }
        $null = $pack.Fonts.Add($font)
    }
    $pack.Links = New-Object Collections.ArrayList
    for ($left = Read-Int $source; $left -gt 0; $left--) { $null = $pack.Links.Add(@{Main = (Read-Text $source); Font = (Read-Int $source)}) }
    $pack.Versions = New-Object Collections.ArrayList
    for ($left = Read-Int $source; $left -gt 0; $left--) { $null = $pack.Versions.Add((Read-Text $source)) }
    foreach ($name in 'AssetLayout', 'FontLayout', 'MaterialLayout', 'TextureLayout') { $pack[$name] = Read-Layout $source }
    if ($source.P -ne $source.B.Length) { throw 'Unsupported any-build data file.' }
    return $pack
}

# --- The Unity serialized file (unity_serialized.py is the Python twin).
function Read-Big([byte[]]$Bytes, [int]$At, [int]$Size) { $value = [long]0; for ($i = 0; $i -lt $Size; $i++) { $value = $value * 256 + $Bytes[$At + $i] }; return $value }
function Write-Big([byte[]]$Bytes, [int]$At, [long]$Value, [int]$Size) { for ($i = $Size - 1; $i -ge 0; $i--) { $Bytes[$At + $i] = [byte]($Value -band 255); $Value = $Value -shr 8 } }
function Get-Aligned([long]$Value, [int]$To) { return ($Value + $To - 1) -band (-$To) }
# The object table, from the bytes before the data section ($Bytes may end there) and the length of the whole file.
function Read-ObjectTable([byte[]]$Bytes, [long]$Length) {
    if ($Length -lt 64) { throw 'not a Unity serialized file' }
    if ((Read-Big $Bytes 8 4) -ne 22) { throw "unsupported SerializedFile version $(Read-Big $Bytes 8 4)" }
    if ($Bytes[40] -ne 0) { throw 'big-endian SerializedFile is not supported' }
    $named = Read-Big $Bytes 24 8; if ($named -ne $Length) { throw "the header names $named bytes, the file has $Length" }
    $file = @{Meta = [int](Read-Big $Bytes 20 4); Offset = [int](Read-Big $Bytes 32 8)}; $end = 48 + $file.Meta
    $file.DataAlign = if ((Get-Aligned $end 16) -eq $file.Offset) { 16 } elseif ((Get-Aligned $end 4096) -eq $file.Offset) { 4096 } else { throw 'unexpected header or metadata padding layout' }
    for ($i = $end; $i -lt $file.Offset; $i++) { if ($Bytes[$i] -ne 0) { throw 'unexpected metadata padding' } }
    foreach ($i in 0..7 + 12..19) { if ($Bytes[$i] -ne 0) { throw 'unexpected header' } }
    $at = [Array]::IndexOf($Bytes, [byte]0, 48); $file.Unity = [Text.Encoding]::ASCII.GetString($Bytes, 48, $at - 48); $at += 5
    if ($Bytes[$at] -ne 0) { throw 'a file with type trees is not supported' }; $at++
    $types = [BitConverter]::ToInt32($Bytes, $at); $at += 4; if ($types -lt 0 -or $types -gt $file.Meta / 23) { throw "implausible type count $types" }
    $classes = New-Object int[] $types
    for ($i = 0; $i -lt $types; $i++) { $classes[$i] = [BitConverter]::ToInt32($Bytes, $at); $at += 23; if ($classes[$i] -eq 114) { $at += 16 } }
    $file.CountAt = $at; $count = [BitConverter]::ToInt32($Bytes, $at); $at = ($at + 7) -band -4; $file.TableAt = $at; $file.Count = $count
    if ($count -le 0 -or $count -gt $file.Meta / 24) { throw "implausible object count $count" }
    $ids = New-Object long[] $count; $start = New-Object long[] $count; $size = New-Object long[] $count; $type = New-Object int[] $count; $class = New-Object int[] $count
    $index = New-Object 'Collections.Generic.Dictionary[long,int]' $count; $top = [long]0
    for ($i = 0; $i -lt $count; $i++) {
        $id = [BitConverter]::ToInt64($Bytes, $at); $ids[$i] = $id; $start[$i] = [BitConverter]::ToInt64($Bytes, $at + 8); $size[$i] = [BitConverter]::ToUInt32($Bytes, $at + 16)
        $type[$i] = [BitConverter]::ToInt32($Bytes, $at + 20); $class[$i] = $classes[$type[$i]]; $index.Add($id, $i); if ($id -gt $top) { $top = $id }
        $at += 24
    }
    $order = [int[]](0..($count - 1)); [Array]::Sort([long[]]$start.Clone(), $order); $cursor = [long]0
    foreach ($i in $order) { if ($start[$i] -ne (($cursor + 15) -band -16)) { throw 'objects are not packed the way this mod knows' }; $cursor = $start[$i] + $size[$i] }
    if ($file.Offset + $cursor -ne $Length) { throw 'data after the last object' }
    $file.TableEnd = $at; $file.Ids = $ids; $file.Start = $start; $file.Size = $size; $file.Type = $type; $file.Class = $class
    $file.Index = $index; $file.Top = $top; $file.Order = $order
    return $file
}
function Get-ObjectBytes($File, [long]$Id) {
    if (!$File.Index.ContainsKey($Id)) { throw "missing object $Id" }
    $i = $File.Index[$Id]; $bytes = New-Object byte[] $File.Size[$i]
    [Buffer]::BlockCopy($File.Data, $File.Offset + $File.Start[$i], $bytes, 0, $bytes.Length)
    return , $bytes
}

# --- The I2 text table. Every string is read and every padding byte checked, so an object that is not one throws. CellAt: the
# position of each term's cell in the wanted language column. Written out flat: it reads some 40,000 strings.
function Read-TextTable([byte[]]$B, [string]$Column) {
    $q = 56; $terms = [BitConverter]::ToInt32($B, $q); $q += 4; if ($terms -le 0 -or $terms -gt 1000000) { throw 'implausible term count' }
    $keys = New-Object string[] $terms; $kinds = New-Object int[] $terms; $cells = New-Object object[] $terms
    for ($t = 0; $t -lt $terms; $t++) {
        $n = [BitConverter]::ToInt32($B, $q); if ($n -lt 0) { throw 'count' }
        $keys[$t] = $strictUtf8.GetString($B, $q + 4, $n); $q += 4 + $n; while ($q -band 3) { if ($B[$q] -ne 0) { throw 'padding' }; $q++ }
        $kinds[$t] = [BitConverter]::ToInt32($B, $q); $width = [BitConverter]::ToInt32($B, $q + 4); $q += 8; if ($width -lt 0 -or $width -gt 200) { throw 'width' }
        $row = New-Object int[] $width
        for ($c = 0; $c -lt $width; $c++) {
            $row[$c] = $q; $n = [BitConverter]::ToInt32($B, $q); if ($n -lt 0) { throw 'count' }
            $null = $strictUtf8.GetCharCount($B, $q + 4, $n); $q += 4 + $n; while ($q -band 3) { if ($B[$q] -ne 0) { throw 'padding' }; $q++ }
        }
        $cells[$t] = $row; if ([BitConverter]::ToInt32($B, $q) -ne $width) { throw 'flags' }
        $q += 4 + $width; while ($q -band 3) { if ($B[$q] -ne 0) { throw 'padding' }; $q++ }
        $touched = [BitConverter]::ToInt32($B, $q); $q += 4; if ($touched -lt 0) { throw 'count' }
        for ($c = 0; $c -lt $touched; $c++) {
            $n = [BitConverter]::ToInt32($B, $q); if ($n -lt 0) { throw 'count' }
            $null = $strictUtf8.GetCharCount($B, $q + 4, $n); $q += 4 + $n; while ($q -band 3) { if ($B[$q] -ne 0) { throw 'padding' }; $q++ }
        }
    }
    $source = @{B = $B; P = $q + 8}; $null = Read-Text $source; Skip-Padding $source; $languages = Read-Int $source; $at = -1
    for ($c = 0; $c -lt $languages; $c++) {
        $name = Read-Text $source; Skip-Padding $source; $code = Read-Text $source; Skip-Padding $source
        if ($B[$source.P + 1] -or $B[$source.P + 2] -or $B[$source.P + 3]) { throw 'language flags' }; $source.P += 4
        if ($name -ceq $Column -or $code -ceq $Column) { if ($at -ge 0) { throw "two $Column columns" }; $at = $c }
    }
    if ($at -lt 0) { throw "no $Column column" }
    $cellAt = New-Object int[] $terms
    for ($t = 0; $t -lt $terms; $t++) { if ($cells[$t].Length -ne $languages) { throw 'term width' }; $cellAt[$t] = $cells[$t][$at] }
    return @{Keys = $keys; Kinds = $kinds; CellAt = $cellAt; Languages = $languages; Raw = $B}
}
# Every large MonoBehaviour that reads as a text table, and the ids of the MonoBehaviours holding each wanted name.
function Find-TextAndFonts($File, [string]$Column, [string[]]$Wanted) {
    $names = New-Object 'Collections.Generic.Dictionary[string,object]' ([StringComparer]::Ordinal)
    foreach ($name in $Wanted) { $names[$name] = New-Object Collections.ArrayList }
    $tables = New-Object Collections.ArrayList; $data = $File.Data; $class = $File.Class; $size = $File.Size; $start = $File.Start; $offset = $File.Offset; $cursor = $offset
    foreach ($i in $File.Order) {
        $at = $offset + $start[$i]
        while ($cursor -lt $at) { if ($data[$cursor] -ne 0) { throw 'non-zero padding between objects' }; $cursor++ }
        $cursor = $at + $size[$i]
        if ($class[$i] -ne 114 -or $size[$i] -lt 32) { continue }
        $n = [BitConverter]::ToInt32($data, $at + 28)
        if ($n -gt 0 -and $n -le 200 -and $n -le $size[$i] - 32) {
            $name = [Text.Encoding]::UTF8.GetString($data, $at + 32, $n)
            if ($names.ContainsKey($name)) { $null = $names[$name].Add($File.Ids[$i]) }
        }
        if ($size[$i] -ge 200000) {
            try { $table = Read-TextTable (Get-ObjectBytes $File $File.Ids[$i]) $Column } catch [OutOfMemoryException] { throw } catch { continue }  # any other large object
            $table.Id = $File.Ids[$i]; $null = $tables.Add($table)
        }
    }
    return @{Names = $names; Tables = $tables}
}
function Get-OneFont($Look, [string]$Name) {
    $ids = $Look.Names[$Name]; if ($ids.Count -ne 1) { throw "expected one font asset ""$Name"", found $($ids.Count)" }
    return $ids[0]
}
# What a game file is, by reading it: `clean` (the game's own file, no Thai of any mod in the column or the fonts), `thai`
# (already patched) or `unreadable` (not a file this release knows), with Why for the last two.
function Read-GameFile([string]$Path, $Pack) {
    $look = @{Kind = 'unreadable'; Why = $null; Size = (Get-Item -LiteralPath $Path).Length}
    if ($look.Size -gt $maximumAssetBytes) { $look.Why = "it is larger than $maximumAssetBytes bytes"; return $look }
    $data = [IO.File]::ReadAllBytes($Path); $look.Sha = Get-SpanSha $data 0 $data.Length
    try {
        $file = Read-ObjectTable $data $data.Length; $file.Data = $data
        if (!$Pack.Versions.Contains(($file.Unity.Split('.')[0..1] -join '.'))) { throw "Unity $($file.Unity) is not a version this mod knows" }
        $mains = @($Pack.Links | ForEach-Object { $_.Main })
        $found = Find-TextAndFonts $file $Pack.Column (@($Pack.Template) + $mains + @($Pack.Fonts | ForEach-Object { $_.Asset }))
        $look.File = $file; $look.Names = $found.Names
        foreach ($font in $Pack.Fonts) { if ($found.Names[$font.Asset].Count) { $look.Kind = 'thai'; $look.Why = 'it already holds the Thai fonts'; return $look } }
        if ($found.Tables.Count -ne 1) { throw "expected exactly one text table, found $($found.Tables.Count)" }
        $table = $found.Tables[0]; $look.Table = $table
        for ($i = 0; $i -lt $table.Keys.Length; $i++) {
            if ($table.Kinds[$i] -ne 0) { continue }
            $at = $table.CellAt[$i]
            if ($strictUtf8.GetString($table.Raw, $at + 4, [BitConverter]::ToInt32($table.Raw, $at)) -match '[\u0E00-\u0E7F]') { $look.Kind = 'thai'; $look.Why = "its text already holds Thai ($($table.Keys[$i]))"; return $look }
        }
        foreach ($name in @($Pack.Template) + $mains) { $null = Get-OneFont $look $name }
        $look.Kind = 'clean'
    } catch [OutOfMemoryException] { throw } catch { $look.Why = $_.Exception.Message }
    return $look
}

# --- Fonts: an empty dynamic copy of the template's six objects per Thai font (tmp_font.py is the Python twin).
function Get-Pointer([long]$Id) { return @{m_FileID = 0; m_PathID = $Id} }
function Get-PointerBytes([long]$Id) { return , ([byte[]](@(0, 0, 0, 0) + [BitConverter]::GetBytes($Id))) }
function Get-Local($Pointer, [string]$What) { if ($Pointer.m_FileID -ne 0 -or $Pointer.m_PathID -eq 0) { throw "$What is not a local object" }; return $Pointer.m_PathID }
function Get-LocalAt($Array, [int]$At, [string]$What) {
    if ([BitConverter]::ToInt32($Array.Raw, 12 * $At) -ne 0) { throw "$What is not a local object" }
    return [BitConverter]::ToInt64($Array.Raw, 12 * $At + 4)
}
function Get-MainTexture($Material) {
    foreach ($entry in $Material.m_SavedProperties.m_TexEnvs.Items) { if ($entry.first -ceq '_MainTex') { return $entry.second } }
    throw 'material has no _MainTex'
}
function New-EmptyArray { return @{N = 0; Raw = (New-Object byte[] 0); Items = (New-Object Collections.ArrayList)} }
# Whether a TrueType font maps any code from $First to $Last.
function Test-FontCodes([byte[]]$Font, [int]$First, [int]$Last) {
    $table = -1
    for ($i = 0; $i -lt (Read-Big $Font 4 2); $i++) { if ([Text.Encoding]::ASCII.GetString($Font, 12 + 16 * $i, 4) -ceq 'cmap') { $table = Read-Big $Font (20 + 16 * $i) 4 } }
    if ($table -lt 0) { throw 'a game font has no cmap' }
    $sub = -1
    foreach ($key in @(3, 10), @(0, 4), @(3, 1), @(0, 3)) {
        for ($i = 0; $i -lt (Read-Big $Font ($table + 2) 2) -and $sub -lt 0; $i++) {
            if ((Read-Big $Font ($table + 4 + 8 * $i) 2) -eq $key[0] -and (Read-Big $Font ($table + 6 + 8 * $i) 2) -eq $key[1]) { $sub = $table + (Read-Big $Font ($table + 8 + 8 * $i) 4) }
        }
    }
    if ($sub -lt 0) { throw 'a game font has no Unicode cmap' }
    $format = Read-Big $Font $sub 2
    if ($format -eq 12) {
        for ($i = 0; $i -lt (Read-Big $Font ($sub + 12) 4); $i++) { if ((Read-Big $Font ($sub + 16 + 12 * $i) 4) -le $Last -and (Read-Big $Font ($sub + 20 + 12 * $i) 4) -ge $First) { return $true } }
        return $false
    }
    if ($format -ne 4) { throw "unsupported cmap format $format" }
    $seg = Read-Big $Font ($sub + 6) 2; $ends = $sub + 14; $starts = $ends + 2 + $seg; $deltas = $starts + $seg; $ranges = $deltas + $seg
    for ($i = 0; $i -lt $seg; $i += 2) {
        $to = Read-Big $Font ($ends + $i) 2; if ($to -lt $First) { continue }
        $from = Read-Big $Font ($starts + $i) 2; if ($from -gt $Last) { break }
        for ($code = [Math]::Max($First, $from); $code -le [Math]::Min($Last, $to); $code++) {
            $range = Read-Big $Font ($ranges + $i) 2
            $glyph = if ($range -eq 0) { ($code + (Read-Big $Font ($deltas + $i) 2)) -band 0xFFFF } else { Read-Big $Font ($ranges + $i + $range + 2 * ($code - $from)) 2 }
            if ($glyph) { return $true }
        }
    }
    return $false
}
# The Thai fonts draw their joined glyphs at private-use codes: a game font that uses one of them would draw its own shape.
function Assert-CodesFree($File, $Pack, [long]$Id, $Seen) {
    if (!$Seen.Add($Id)) { return }
    $asset = Read-Object $Pack.AssetLayout (Get-ObjectBytes $File $Id) "font asset $Id"; $clash = $false; $codes = $asset.m_CharacterTable
    $names = $Pack.AssetLayout.Names; $item = $Pack.AssetLayout.Fields[$names.IndexOf('m_CharacterTable')].Item; $codeAt = 0
    for ($i = 0; $item.Names[$i] -cne 'm_Unicode'; $i++) { $codeAt += $item.Fields[$i].Fixed }
    for ($i = 0; $i -lt $codes.N; $i++) { $code = [BitConverter]::ToUInt32($codes.Raw, $i * $item.Fixed + $codeAt); if ($code -ge $Pack.First -and $code -le $Pack.Last) { $clash = $true } }
    if ($asset.m_AtlasPopulationMode -eq 1) {
        $ttf = (Read-Object $Pack.FontLayout (Get-ObjectBytes $File (Get-Local $asset.m_SourceFontFile 'source font')) 'source font').m_FontData
        if ($ttf.Length -and (Test-FontCodes $ttf $Pack.First $Pack.Last)) { $clash = $true }
    }
    if ($clash) { throw "the game's font $($asset.m_Name) already uses the codes the Thai fonts need" }
    for ($i = 0; $i -lt $asset.m_FallbackFontAssetTable.N; $i++) { Assert-CodesFree $File $Pack (Get-LocalAt $asset.m_FallbackFontAssetTable $i 'fallback font') $Seen }
}
function Set-FaceInfo($Info, $Font) {
    $point = [double]$Info.m_PointSize; $em = $Font.Em; $scale = $point / $em; $mean = [Math]::Ceiling($Font.XHeight * $scale); $line = $Font.UnderlineSize * $scale
    $up = $Font.Box[0] * $point; $down = $Font.Box[1] * $point
    $values = @{
        m_FaceIndex = 0; m_FamilyName = $Font.Family; m_StyleName = $Font.Style; m_Scale = 1.0; m_UnitsPerEM = $em; m_LineHeight = $Font.Box[2] * $point
        m_AscentLine = $up; m_CapLine = [Math]::Ceiling($Font.CapHeight * $scale); m_MeanLine = $mean; m_Baseline = 0.0; m_DescentLine = $down
        m_SuperscriptOffset = $up; m_SuperscriptSize = 0.5; m_SubscriptOffset = $down; m_SubscriptSize = 0.5
        m_UnderlineOffset = ($Font.UnderlineAt - [Math]::Floor($Font.UnderlineSize / 2.0)) * $scale; m_UnderlineThickness = $line
        m_StrikethroughOffset = $mean / 2.5; m_StrikethroughThickness = $line; m_TabWidth = [Math]::Floor($Font.SpaceAdvance * $scale + 0.5)
    }
    foreach ($name in $values.Keys) { $Info[$name] = $values[$name] }
}
# The six objects of a font chain in the order they are added: role, layout, Unity class.
$chainRoles = @('font_texture', 'TextureLayout', 28), @('font_material', 'MaterialLayout', 21), @('font', 'FontLayout', 128), @('atlas', 'TextureLayout', 28), @('material', 'MaterialLayout', 21), @('asset', 'AssetLayout', 114)
function Get-TemplateChain($File, $Pack, [long]$AssetId) {
    $asset = Read-Object $Pack.AssetLayout (Get-ObjectBytes $File $AssetId) 'template font asset'
    if ($asset.m_AtlasPopulationMode -ne 1 -or !$asset.m_ClearDynamicDataOnBuild -or $asset.m_AtlasTextures.N -ne 1) { throw 'the template font is not dynamic' }
    if ($asset.m_FaceInfo.m_PointSize -ne $Pack.Point -or $asset.m_AtlasPadding -ne $Pack.Padding) { throw 'the template font sampling size changed' }
    $chain = @{asset = $AssetId; font = (Get-Local $asset.m_SourceFontFile 'template source font'); atlas = (Get-LocalAt $asset.m_AtlasTextures 0 'template atlas'); material = (Get-Local $asset.m_Material 'template material')}
    $font = Read-Object $Pack.FontLayout (Get-ObjectBytes $File $chain.font) 'template font'
    $chain.font_texture = Get-Local $font.m_Texture 'font texture'; $chain.font_material = Get-Local $font.m_DefaultMaterial 'font material'
    foreach ($role in $chainRoles) { if (!$File.Index.ContainsKey($chain[$role[0]]) -or $File.Class[$File.Index[$chain[$role[0]]]] -ne $role[2]) { throw "template $($role[0]) has another class" } }
    foreach ($pair in @('material', 'atlas'), @('font_material', 'font_texture')) {
        $material = Read-Object $Pack.MaterialLayout (Get-ObjectBytes $File $chain[$pair[0]]) $pair[0]
        if ((Get-Local (Get-MainTexture $material).m_Texture '_MainTex') -ne $chain[$pair[1]]) { throw "$($pair[0]) does not draw its $($pair[1])" }
    }
    if ((Read-Object $Pack.TextureLayout (Get-ObjectBytes $File $chain.atlas) 'template atlas').m_StreamData.size -ne 0) { throw 'the template atlas streams from another file' }
    return $chain
}
function Add-FontChain($File, $Pack, $Chain, $Font, $Added) {
    $made = @{}; foreach ($role in $chainRoles) { $made[$role[0]] = Read-Object $Pack[$role[1]] (Get-ObjectBytes $File $Chain[$role[0]]) "template $($role[0])" }
    $ids = $Font.Ids; $guid = (Get-SpanSha $Font.Ttf 0 $Font.Ttf.Length).Substring(0, 32); $side = $Font.AtlasSide
    (Get-MainTexture $made.font_material).m_Texture = Get-Pointer $ids.font_texture
    $source = $made.font; $size = [double]$source.m_FontSize; $em = $Font.Em
    $source.m_Name = $Font.Stem; $source.m_DefaultMaterial = Get-Pointer $ids.font_material; $source.m_Texture = Get-Pointer $ids.font_texture
    $source.m_CharacterRects = New-EmptyArray; $source.m_KerningValues = New-EmptyArray; $source.m_FallbackFonts = New-EmptyArray; $source.m_FontData = $Font.Ttf
    $family = New-EmptyArray; $family.N = 1; $null = $family.Items.Add($Font.Family); $source.m_FontNames = $family
    $source.m_LineSpacing = ($Font.Ascender - $Font.Descender + $Font.LineGap) * $size / $em; $source.m_Ascent = $Font.Ascender * $size / $em; $source.m_Descent = $Font.Descender * $size / $em
    $made.atlas.m_Name = "$($Font.Stem) Atlas"; $made.material.m_Name = "$($Font.Stem) Atlas Material"; (Get-MainTexture $made.material).m_Texture = Get-Pointer $ids.atlas
    $asset = $made.asset; $settings = $asset.m_CreationSettings; $settings.atlasWidth = $side; $settings.atlasHeight = $side; $settings.sourceFontFileGUID = $guid
    $asset.m_Name = $Font.Asset; Set-FaceInfo $asset.m_FaceInfo $Font; $asset.m_AtlasWidth = $side; $asset.m_AtlasHeight = $side
    $asset.m_Material = Get-Pointer $ids.material; $asset.m_SourceFontFileGUID = $guid; $asset.m_SourceFontFile = Get-Pointer $ids.font
    $asset.m_AtlasTextures = @{N = 1; Raw = (Get-PointerBytes $ids.atlas)}; $asset.m_AtlasTextureIndex = 0; $asset.m_GetFontFeatures = 1; $asset.m_AtlasPopulationMode = 1; $asset.m_IsMultiAtlasTexturesEnabled = 1
    $asset.m_FreeGlyphRects = @{N = 1; Raw = [byte[]](@(0) * 8 + [BitConverter]::GetBytes([int]($side - 1)) + [BitConverter]::GetBytes([int]($side - 1)))}
    foreach ($name in 'm_GlyphTable', 'm_CharacterTable', 'm_UsedGlyphRects', 'm_FallbackFontAssetTable', 'm_glyphInfoList', 'fallbackFontAssets') { $asset[$name] = New-EmptyArray }
    foreach ($name in @($asset.m_FontFeatureTable.Keys)) { $asset.m_FontFeatureTable[$name] = New-EmptyArray }
    $asset.m_KerningTable.m_KerningPairs = New-EmptyArray
    foreach ($role in $chainRoles) { $null = $Added.Add(@{Id = $ids[$role[0]]; Type = $File.Type[$File.Index[$Chain[$role[0]]]]; Data = (ConvertTo-Object $Pack[$role[1]] $made[$role[0]])}) }
}

# --- The patch. `Read-GameFile` read $Look from the original; the result goes to the new file $Path.
# The table with each known line's cell replaced; a changed or new line keeps its English and is counted.
function Get-ThaiTable($Look, $Pack) {
    $table = $Look.Table; $raw = $table.Raw; $sha = New-FastSha; $out = New-Object IO.MemoryStream; $at = 0
    $result = @{Thai = 0; Changed = 0; New = 0; Written = (New-Object bool[] $table.Keys.Length)}; $used = New-Object 'Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)
    for ($i = 0; $i -lt $table.Keys.Length; $i++) {
        if ($table.Kinds[$i] -ne 0) { continue }
        $cell = $table.CellAt[$i]; $size = [BitConverter]::ToInt32($raw, $cell); $key = $table.Keys[$i]
        if (!$Pack.Rows.ContainsKey($key)) { if (!$Pack.Left.Contains($key) -and $strictUtf8.GetString($raw, $cell + 4, $size).Trim()) { $result.New++ }; continue }
        if (!$used.Add($key)) { throw "the text table repeats the key $key" }
        $row = $Pack.Rows[$key]
        if ((ConvertTo-Hex ($sha.ComputeHash($raw, $cell + 4, $size))) -cne $row.English) { $result.Changed++; continue }
        $out.Write($raw, $at, $cell - $at); Write-Block $out $row.Thai; $at = $cell + 4 + (($size + 3) -band -4); $result.Written[$i] = $true; $result.Thai++
    }
    $out.Write($raw, $at, $raw.Length - $at); $result.Raw = $out.ToArray()
    if ($result.Thai * 100 -lt $Pack.Share * $Pack.Rows.Count) { throw "only $($result.Thai) of the $($Pack.Rows.Count) lines this release translates still have the English it was made from" }
    return $result
}
function Write-UnityPatch($Look, $Pack, [string]$Path) {
    $file = $Look.File; $data = $file.Data; $text = Get-ThaiTable $Look $Pack
    $replace = New-Object 'Collections.Generic.Dictionary[int,object]'; $replace[$file.Index[$Look.Table.Id]] = $text.Raw
    $chain = Get-TemplateChain $file $Pack (Get-OneFont $Look $Pack.Template)
    $next = $file.Top + 1
    foreach ($font in $Pack.Fonts) { $font.Box = $null; $font.Ids = @{}; foreach ($role in $chainRoles) { $font.Ids[$role[0]] = $next; $next++ } }
    foreach ($link in $Pack.Links) {
        [GC]::Collect(); $id = Get-OneFont $Look $link.Main; Assert-CodesFree $file $Pack $id (New-Object 'Collections.Generic.HashSet[long]')
        $main = Read-Object $Pack.AssetLayout (Get-ObjectBytes $file $id) $link.Main; $info = $main.m_FaceInfo; $font = $Pack.Fonts[$link.Font]
        # A Thai font takes the tallest line box, in em, of the English fonts it stands behind.
        $em = [double]$info.m_Scale / [double]$info.m_PointSize; $up = [double]$info.m_AscentLine * $em; $down = [double]$info.m_DescentLine * $em; $line = [double]$info.m_LineHeight * $em
        if ($font.Box) { $up = [Math]::Max($font.Box[0], $up); $down = [Math]::Min($font.Box[1], $down); $line = [Math]::Max($font.Box[2], $line) }
        $font.Box = @($up, $down, $line)
        $main.m_FallbackFontAssetTable = @{N = $main.m_FallbackFontAssetTable.N + 1; Raw = [byte[]](@($main.m_FallbackFontAssetTable.Raw) + (Get-PointerBytes $font.Ids.asset))}
        $replace[$file.Index[$id]] = ConvertTo-Object $Pack.AssetLayout $main
    }
    $added = New-Object Collections.ArrayList
    foreach ($font in $Pack.Fonts) { [GC]::Collect(); Add-FontChain $file $Pack $chain $font $added }

    # The new object table: every object in its old order at the next 16-byte boundary, then the added ones.
    $extra = 24 * $added.Count; $metaSize = $file.Meta + $extra; $offset = Get-Aligned (48 + $metaSize) $file.DataAlign; $meta = New-Object byte[] $offset
    [Buffer]::BlockCopy($data, 0, $meta, 0, $file.TableEnd); [Buffer]::BlockCopy($data, $file.TableEnd, $meta, $file.TableEnd + $extra, 48 + $file.Meta - $file.TableEnd)
    $cursor = [long]0; $start = $file.Start; $size = $file.Size; $count = $file.Count; $entry = $file.TableAt; $order = $file.Order; $newStart = New-Object long[] $count
    foreach ($i in $order) {
        $at = ($cursor + 15) -band -16; $newStart[$i] = $at; $n = $size[$i]
        if ($replace.ContainsKey($i)) { $n = $replace[$i].Length; [Buffer]::BlockCopy([BitConverter]::GetBytes([uint32]$n), 0, $meta, $entry + 24 * $i + 16, 4) }
        [Buffer]::BlockCopy([BitConverter]::GetBytes([long]$at), 0, $meta, $entry + 24 * $i + 8, 8); $cursor = $at + $n
    }
    $entry += 24 * $count
    foreach ($object in $added) {
        $object.Start = ($cursor + 15) -band -16
        [Buffer]::BlockCopy([byte[]]([BitConverter]::GetBytes([long]$object.Id) + [BitConverter]::GetBytes([long]$object.Start) + [BitConverter]::GetBytes([uint32]$object.Data.Length) + [BitConverter]::GetBytes([int]$object.Type)), 0, $meta, $entry, 24)
        $cursor = $object.Start + $object.Data.Length; $entry += 24
    }
    $length = $offset + $cursor
    if ($length -gt $maximumAssetBytes) { throw "the patched file would be larger than $maximumAssetBytes bytes" }
    [Buffer]::BlockCopy([BitConverter]::GetBytes([int]($count + $added.Count)), 0, $meta, $file.CountAt, 4)
    Write-Big $meta 20 $metaSize 4; Write-Big $meta 24 $length 8; Write-Big $meta 32 $offset 8
    # Untouched neighbours move together, so they are copied and checked as whole runs.
    $runs = New-Object Collections.ArrayList; $run = $null
    foreach ($i in $order) {
        if ($replace.ContainsKey($i)) { $run = $null; continue }
        if (!$run) { $run = @{In = $file.Offset + $start[$i]; Out = $offset + $newStart[$i]; N = 0}; $null = $runs.Add($run) }
        $run.N = $file.Offset + $start[$i] + $size[$i] - $run.In
        if ($newStart[$i] - $start[$i] -ne $run.Out - $offset - $run.In + $file.Offset) { throw 'an unchanged run moved unevenly' }
    }
    $plan = @{File = $file; Table = $Look.Table; Text = $text; Replace = $replace; Added = $added; Runs = $runs; Start = $newStart; Offset = $offset; Length = $length; Extra = $extra}
    $stream = [IO.File]::Open($Path, [IO.FileMode]::CreateNew, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
    try {
        $stream.Write($meta, 0, $meta.Length); $stream.SetLength($length)
        foreach ($run in $runs) { $stream.Position = $run.Out; $stream.Write($data, $run.In, $run.N) }
        foreach ($i in $replace.Keys) { $stream.Position = $offset + $newStart[$i]; $stream.Write($replace[$i], 0, $replace[$i].Length) }
        foreach ($object in $added) { $stream.Position = $offset + $object.Start; $stream.Write($object.Data, 0, $object.Data.Length) }
        $stream.Flush($true)
        Assert-UnityPatch $stream $plan $Pack
        return @{sha256 = (Get-StreamSha $stream 0 $stream.Length); size = $stream.Length; Thai = $text.Thai; Changed = $text.Changed; New = $text.New}
    } finally { $stream.Dispose() }
}
# Reads the written file back from disk: the metadata outside the object table, every untouched object, every cell of the
# text table and every font are what they must be. Throws on the first difference.
function Assert-UnityPatch($Stream, $Plan, $Pack) {
    $file = $Plan.File; $data = $file.Data; $offset = $Plan.Offset; $back = Read-Exact $Stream 0 $offset; $new = Read-ObjectTable $back $Stream.Length
    if ($Stream.Length -ne $Plan.Length -or $new.Offset -ne $offset -or $new.Count -ne $file.Count + $Plan.Added.Count) { throw 'the written file does not read back' }
    $tail = 48 + $file.Meta - $file.TableEnd
    if ((Get-SpanSha $back 40 ($file.CountAt - 40)) -cne (Get-SpanSha $data 40 ($file.CountAt - 40)) -or
        (Get-SpanSha $back ($file.TableEnd + $Plan.Extra) $tail) -cne (Get-SpanSha $data $file.TableEnd $tail)) { throw 'the written metadata changed outside the object table' }
    for ($i = 0; $i -lt $file.Count; $i++) {
        if ($new.Ids[$i] -ne $file.Ids[$i] -or $new.Type[$i] -ne $file.Type[$i] -or $new.Start[$i] -ne $Plan.Start[$i]) { throw 'an object id, type or place changed' }
        if (!$Plan.Replace.ContainsKey($i) -and $new.Size[$i] -ne $file.Size[$i]) { throw 'another object changed' }
    }
    foreach ($run in $Plan.Runs) { if ((Get-StreamSha $Stream $run.Out $run.N) -cne (Get-SpanSha $data $run.In $run.N)) { throw 'another object changed' } }
    $read = { param([long]$Id) $i = $new.Index[$Id]; , (Read-Exact $Stream ($offset + $new.Start[$i]) $new.Size[$i]) }

    $old = $Plan.Table; $table = Read-TextTable (& $read $old.Id) $Pack.Column
    if ($table.Keys.Length -ne $old.Keys.Length -or $table.Languages -ne $old.Languages) { throw 'the text table changed shape' }
    $between = @{}; foreach ($side in @('old', $old), @('new', $table)) { $between[$side[0]] = New-FastSha; $side[1].At = 0 }
    for ($i = 0; $i -lt $old.Keys.Length; $i++) {
        $was = $old.CellAt[$i]; $now = $table.CellAt[$i]; $wasSize = [BitConverter]::ToInt32($old.Raw, $was); $nowSize = [BitConverter]::ToInt32($table.Raw, $now)
        $expected = if ($Plan.Text.Written[$i]) { [Convert]::ToBase64String($Pack.Rows[$old.Keys[$i]].Thai) } else { [Convert]::ToBase64String($old.Raw, $was + 4, $wasSize) }
        if ([Convert]::ToBase64String($table.Raw, $now + 4, $nowSize) -cne $expected) { throw "the line $($old.Keys[$i]) was not written as planned" }
        $null = $between.old.TransformBlock($old.Raw, $old.At, $was - $old.At, $null, 0); $old.At = $was + 4 + (($wasSize + 3) -band -4)
        $null = $between.new.TransformBlock($table.Raw, $table.At, $now - $table.At, $null, 0); $table.At = $now + 4 + (($nowSize + 3) -band -4)
    }
    $null = $between.old.TransformFinalBlock($old.Raw, $old.At, $old.Raw.Length - $old.At); $null = $between.new.TransformFinalBlock($table.Raw, $table.At, $table.Raw.Length - $table.At)
    if ((ConvertTo-Hex $between.old.Hash) -cne (ConvertTo-Hex $between.new.Hash)) { throw 'the text table changed outside the language column' }

    foreach ($object in $Plan.Added) {
        $bytes = & $read $object.Id
        if ($new.Type[$new.Index[$object.Id]] -ne $object.Type -or (Get-SpanSha $bytes 0 $bytes.Length) -cne (Get-SpanSha $object.Data 0 $object.Data.Length)) { throw 'a Thai font object was not written as planned' }
    }
    foreach ($font in $Pack.Fonts) {
        $asset = Read-Object $Pack.AssetLayout (& $read $font.Ids.asset) $font.Asset; $source = Read-Object $Pack.FontLayout (& $read (Get-Local $asset.m_SourceFontFile $font.Asset)) $font.Stem
        if ($asset.m_Name -cne $font.Asset -or $source.m_Name -cne $font.Stem -or (Get-LocalAt $asset.m_AtlasTextures 0 $font.Asset) -ne $font.Ids.atlas -or (Get-Local $asset.m_Material $font.Asset) -ne $font.Ids.material -or
            (Get-SpanSha $source.m_FontData 0 $source.m_FontData.Length) -cne (Get-SpanSha $font.Ttf 0 $font.Ttf.Length)) { throw "the Thai font $($font.Stem) was not written as planned" }
    }
    foreach ($i in $Plan.Replace.Keys) {
        $id = $file.Ids[$i]; if ($id -eq $old.Id) { continue }
        $main = Read-Object $Pack.AssetLayout (& $read $id) "font asset $id"; $fallbacks = $main.m_FallbackFontAssetTable; $last = Get-LocalAt $fallbacks ($fallbacks.N - 1) 'Thai fallback'
        $link = @($Pack.Links | Where-Object { $_.Main -ceq $main.m_Name })
        if ($link.Count -ne 1 -or $last -ne $Pack.Fonts[$link[0].Font].Ids.asset) { throw "the font $($main.m_Name) does not fall back to its Thai font" }
        $raw = New-Object byte[] ($fallbacks.Raw.Length - 12); [Buffer]::BlockCopy($fallbacks.Raw, 0, $raw, 0, $raw.Length); $main.m_FallbackFontAssetTable = @{N = $fallbacks.N - 1; Raw = $raw}
        $undone = ConvertTo-Object $Pack.AssetLayout $main; $before = Get-ObjectBytes $file $id
        if ((Get-SpanSha $undone 0 $undone.Length) -cne (Get-SpanSha $before 0 $before.Length)) { throw "the font $($main.m_Name) changed beyond its Thai fallback" }
    }
}
# Installs one release on every build of its game: the tested build by its pinned delta, any other build by content
# (installer_unity_text.ps1), with a warning. Needs installer_core.ps1, installer_delta.ps1, installer_unity_text.ps1 and $Action.
#
# $Plan: Target; Own (path and first name part of every file this mod keeps beside the target); Lock; Member (original/output/
# patch); Previous (every shipped release's output: sha256, size, original); PatchPath; DataPath; DataSha; Support (@{path;
# identity} the mod reads but never writes); OriginalBackup (optional).
#
# Beside the target this keeps `<Own>-kept-<sha256>.bak` (a game file from before an install, under its own hash), `<Own>-install.json`
# (every file it ever wrote here and from which, kept after an uninstall: another mod's uninstaller may put one back) and, only while it runs, `<Own>-new.tmp`, `<Own>-keep.tmp` and `<Own>-record.tmp`. Releases up to
# 1.0.13 named their backup `<Own>-original-<build>.bak`, and their scripts delete a backup of that name after a Steam update.
# Every run here that succeeds therefore renames those, so an old script can no longer reach them.
#
# State, by the content of the file and by hashes alone (Get-InstallState), and what Install and Uninstall do in it:
#   original  the tested build's own file                     delta from the backup       leave the file
#   untested  another file without Thai: another build's, or  by content, with a warning  leave the file
#             one another mod changed
#   patched   this release's output                           nothing                     put back the file it came from
#   previous  another release's output                        rebuild from that file      put back the file it came from
#   foreign   unreadable, or Thai we do not know              refuse                      refuse
# A read-only game file that would have to be replaced refuses too.
# Steam's build label decides nothing: three rounds of review (2026-12-23) each found it putting one file over another it should
# have kept. Nothing here can tell which kept file is Steam's own, so none is called the original and none is deleted, except a
# second copy of one just verified.
# A copy carries its source's attributes, and a read-only file can be neither opened for writing, replaced nor deleted. For our own files only.
function Clear-ReadOnly([string]$Path) {
    $file = Get-Item -Force -LiteralPath $Path -ErrorAction SilentlyContinue
    if ($file -and $file.IsReadOnly) { [IO.File]::SetAttributes($Path, [IO.FileAttributes]::Normal) }
}
function Remove-OwnFile([string]$Path) { Clear-ReadOnly $Path; [IO.File]::Delete($Path) }
# The recorded outputs, each with the `original` it was made from.
function Read-InstallRecord($Plan) {
    $path = $Plan.Own + '-install.json'
    if (!(Test-Path -LiteralPath $path -PathType Leaf)) { return }
    # An unreadable record counts as none: the file is then judged by its content, so Steam's verify always leads out.
    try {
        $record = Read-Json $path
        Assert-Keys $record @('schema','outputs'); if ($record.schema -cne 'thai-install-record/v1') { throw 'schema' }
        foreach ($output in @($record.outputs)) { Assert-Keys $output @('sha256','size','data','original'); Assert-Hash $output.sha256; Assert-Hash $output.data; Assert-Identity $output.original }
        return @($record.outputs)
    } catch { return }
}
function Save-InstallRecord($Plan, $Record, $Output, $Original) {
    $path = $Plan.Own + '-install.json'; $stage = $Plan.Own + '-record.tmp'
    $new = [pscustomobject]@{sha256 = $Output.sha256; size = $Output.size; data = $Plan.DataSha; original = $Original}
    $outputs = @(@($Record | Where-Object { $_.sha256 -cne $new.sha256 }) + $new | Sort-Object { $_.sha256 } | ForEach-Object {
        [ordered]@{sha256 = $_.sha256; size = $_.size; data = $_.data; original = [ordered]@{sha256 = $_.original.sha256; size = $_.original.size}} })
    $json = ConvertTo-Json -Compress -Depth 4 ([ordered]@{schema = 'thai-install-record/v1'; outputs = $outputs})
    if ((Test-Path -LiteralPath $path) -and [IO.File]::ReadAllText($path) -ceq $json) { return }
    $bytes = [Text.Encoding]::ASCII.GetBytes($json); $stream = [IO.File]::Open($stage, [IO.FileMode]::Create, [IO.FileAccess]::Write, [IO.FileShare]::None)
    try { $stream.Write($bytes, 0, $bytes.Length); $stream.Flush($true) } finally { $stream.Dispose() }
    Clear-ReadOnly $path
    if (Test-Path -LiteralPath $path) { [IO.File]::Replace($stage, $path, [NullString]::Value) } else { [IO.File]::Move($stage, $path) }
}
# The whole backups beside the target: one that holds the hash in its name, or one under an earlier release's name (Old) that holds
# an original we know. A damaged file, a link or any other file is not listed and never touched.
function Get-Backups($Plan, $Record, [hashtable]$Hashes) {
    $folder = [IO.Path]::GetDirectoryName($Plan.Own); $first = [IO.Path]::GetFileName($Plan.Own); $known = @{}
    if (!(Test-Path -LiteralPath $folder -PathType Container)) { return }
    foreach ($original in @($Plan.Member.original) + @(@($Plan.Previous) + @($Record) | ForEach-Object { $_.original })) { $known[$original.sha256] = [long]$original.size }
    foreach ($file in @(Get-ChildItem -LiteralPath $folder -Filter ($first + '-*.bak') -File -Force)) {
        if (($file.Attributes -band [IO.FileAttributes]::ReparsePoint) -or $file.Name -notmatch ('^' + [regex]::Escape($first) + '-(?:kept-([0-9a-f]{64})(?:-\d+)?|original-.*)\.bak$')) { continue }
        $named = $Matches[1]; if (!$named -and $known.Values -notcontains $file.Length) { continue }
        $path = Join-Path $folder $file.Name; $sha = Get-SeenSha $path $Hashes
        if ($(if ($named) { $sha -eq $named } else { $known.ContainsKey($sha) })) { [pscustomobject]@{Path = $path; Sha = $sha; Old = !$named} }
    }
}
# A name of its own for a new backup: a damaged file may hold the first one.
function Get-FreeBackupPath($Plan, [string]$Sha) {
    $path = "$($Plan.Own)-kept-$Sha.bak"; for ($n = 2; Test-Path -LiteralPath $path; $n++) { $path = "$($Plan.Own)-kept-$Sha-$n.bak" }
    return $path
}
# What the target is and which file it came from. First match wins; the header names the states.
function Get-InstallState($Plan, $Pack, [hashtable]$Hashes) {
    $pinned = $Plan.Member.original; $sha = Get-SeenSha $Plan.Target $Hashes; $record = @(Read-InstallRecord $Plan)
    $seen = [pscustomobject]@{sha256 = $sha; size = (Get-Item -LiteralPath $Plan.Target).Length}
    $found = @{State = 'foreign'; Original = $null; Target = $seen; Record = $record; Look = $null; Backups = @(Get-Backups $Plan $record $Hashes)}
    $written = Find-OwnRelease $record 'sha256' $sha
    $prior = Find-OwnRelease $Plan.Previous 'sha256' $sha
    if ($sha -ceq $pinned.sha256) { $found.State = 'original'; $found.Original = $pinned }
    elseif ($sha -ceq $Plan.Member.output.sha256) { $found.State = 'patched'; $found.Original = $pinned }
    elseif ($written -and ($found.Look = Read-GameFile $Plan.Target $Pack).Kind -eq 'thai') {  # the record alone proves nothing: it may be edited
        $found.State = if ($written.data -ceq $Plan.DataSha) { 'patched' } else { 'previous' }; $found.Original = $written.original; $found.Look = $null
    }
    elseif ($prior) { $found.State = 'previous'; $found.Original = $prior.original }
    else {
        if (!$found.Look) { $found.Look = Read-GameFile $Plan.Target $Pack }
        if ($found.Look.Kind -eq 'clean') { $found.State = 'untested'; $found.Original = $seen }
    }
    return $found
}
function Get-Kept($Now) { return $Now.Backups | Where-Object { $Now.Original -and $_.Sha -ceq $Now.Original.sha256 } | Select-Object -First 1 }
function Get-VerifyAdvice {
    return 'In Steam: right-click the game > Properties > Installed Files > Verify integrity of game files' +
        $(if ($Action -eq 'Install') { ', then run Install.cmd again. If it says this again, wait for an updated Thai release.' } else { ". That brings back Steam's own file, without this mod." })
}
# Steam's verify overwrites the game file. Unless that is the tested build's own, one of ours or one kept here, the player hears it first.
function Get-VerifyWarning($Now) {
    if ($Now.State -in 'untested','foreign' -and @($Now.Backups | ForEach-Object { $_.Sha }) -notcontains $Now.Target.sha256) { ' Verify replaces the current file, and this mod has no copy of it. If another mod changed it, copy it somewhere else first.' }
}
function Get-CopyList($Backups) {
    $files = @($Backups | ForEach-Object { Get-Item -LiteralPath $_.Path -Force })
    if ($files.Count) { "copies of the game file are kept ($([Math]::Ceiling(($files | Measure-Object Length -Sum).Sum / 1MB)) MB): $(($files | ForEach-Object { $_.FullName }) -join '; ')." }
}
function Get-StateRefusal($Now, $Plan) {
    $name = [IO.Path]::GetFileName($Plan.Target); $verify = "$(Get-VerifyAdvice)$(Get-VerifyWarning $Now)"; $installed = $Now.State -in 'patched','previous'
    if ($Now.State -eq 'foreign' -and $Now.Look.Kind -eq 'thai') { return "$name holds Thai text this release does not recognize. Nothing was changed, and every backup is kept. $verify" }
    if ($Now.State -eq 'foreign') { return "This release cannot read $name ($($Now.Look.Why)). Nothing was changed, and every backup is kept. $verify" }
    # User 2026-10-28 met this after a test install made outside the installer; say how to recover.
    if ($installed -and !(Get-Kept $Now) -and !$Plan.OriginalBackup) { return "$name is already modified and this mod has no whole backup of the file from before. Nothing was changed. $verify" }
    $writes = if ($Action -eq 'Install') { $Now.State -ne 'patched' } else { $installed }
    if ($writes -and (Get-Item -LiteralPath $Plan.Target -Force).IsReadOnly) { return "$name is marked read-only, so it cannot be replaced. Nothing was changed. Right-click $($Plan.Target) > Properties, untick Read-only, then run $Action.cmd again." }
}
# A copy that is on the disk, not only in the cache, before it takes the place of a file the player needs.
function Copy-ToDisk([string]$From, [string]$To) {
    [IO.File]::Copy($From, $To, $false); Clear-ReadOnly $To
    $stream = [IO.File]::Open($To, [IO.FileMode]::Open, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
    try { $stream.Flush($true) } finally { $stream.Dispose() }
}
# Puts every backup out of reach of the earlier releases' scripts. A second copy goes only after the one that stays is read again.
function Rename-OldBackups($Plan, $Now) {
    foreach ($old in @($Now.Backups | Where-Object { $_.Old })) {
        $whole = $Now.Backups | Where-Object { !$_.Old -and $_.Sha -ceq $old.Sha } | Select-Object -First 1
        if (!$whole) { $path = Get-FreeBackupPath $Plan $old.Sha; [IO.File]::Move($old.Path, $path); $old.Path = $path; $old.Old = $false }
        elseif ((Get-Sha $whole.Path) -ceq $old.Sha) { Remove-OwnFile $old.Path; $Now.Backups = @($Now.Backups | Where-Object { $_ -ne $old }) }
    }
}
# What a finished run says: its result, then every other game file it keeps.
function Get-RunReport($Now, [string]$Result) {
    $Result
    $others = Get-CopyList @($Now.Backups | Where-Object { $_.Sha -cne $Now.Original.sha256 })
    if ($others) { "Other $others This mod does not use them now. Steam's Verify integrity of game files brings back Steam's own file.$(Get-VerifyWarning $Now)" }
}
function Invoke-AnyBuildInstall($Plan) {
    $target = $Plan.Target; $member = $Plan.Member; $stage = $Plan.Own + '-new.tmp'; $keepStage = $Plan.Own + '-keep.tmp'; $unfinished = $stage, $keepStage, ($Plan.Own + '-record.tmp')
    foreach ($path in @($target, $Plan.Lock, ($Plan.Own + '-install.json')) + $unfinished) { Assert-SafePath $path }
    $hashes = @{}
    if (!(Test-Path -LiteralPath $target -PathType Leaf)) {
        $copies = Get-CopyList @(Get-Backups $Plan @(Read-InstallRecord $Plan) $hashes)
        throw "$([IO.Path]::GetFileName($target)) is missing from $([IO.Path]::GetDirectoryName($target)). Nothing was changed. $(Get-VerifyAdvice)$(if ($copies) { " This mod's $copies" })"
    }
    $lock = $null; $held = @(); $lockIsNew = !(Test-Path -LiteralPath $Plan.Lock); $worked = $false
    try {
        foreach ($path in $Plan.PatchPath, $Plan.DataPath) { $held += Open-Shared $path }
        $steam = Read-SteamBuild
        Assert-GameStopped
        if ($Action -ne 'Status') {
            Clear-ReadOnly $Plan.Lock
            try { $lock = [IO.File]::Open($Plan.Lock, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None) }
            catch [IO.IOException] { if (($_.Exception.GetBaseException().HResult -band 0xFFFF) -notin 32, 33) { throw }  # any other than a file in use, such as a full disk
                throw 'Another install or uninstall of this mod is running. Wait for it to finish, then try again.' }
            if ($lock.Length -ne 0) { $lock.Dispose(); $lock = $null; throw 'Unknown lock content; refusing ownership.' }
        }
        $support = @(foreach ($file in @($Plan.Support)) {
            $path = Assert-Contained $GameRoot (Join-Path $GameRoot $file.path); $seen = $null
            if (Test-Path -LiteralPath $path -PathType Leaf) { $held += Open-Shared $path; $seen = Get-Sha $path }
            [pscustomobject]@{path = $file.path; full = $path; seen = $seen; tested = ($seen -ceq $file.identity.sha256)}
        })
        $differs = @($support | Where-Object { !$_.tested } | ForEach-Object { $_.path })
        $pack = Read-AnyBuildData $Plan.DataPath
        $now = Get-InstallState $Plan $pack $hashes
        $tested = $null -eq $now.Original -or $now.Original.sha256 -ceq $member.original.sha256
        if ($Action -eq 'Status') { return "State=$($now.State); backup=$($null -ne (Get-Kept $now)); steam_changed=$([bool]$steam.Changed); tested_support=$($differs.Count -eq 0); build=$($Game.Build); tested_build=$tested" }
        $refusal = Get-StateRefusal $now $Plan
        if ($refusal) { throw $refusal }
        if ($differs.Count -and $tested -and $Action -eq 'Install') { Write-Warning (($differs -join ', ') + ' differs from the tested build. Thai text may misbehave; run Uninstall if it does.') }
        # Our own unfinished files are never evidence, so a rerun starts them again.
        foreach ($path in $unfinished) { Remove-OwnFile $path }

        $installed = $now.State -in 'patched','previous'; $made = $null
        if ($Action -eq 'Install' -and !$tested -and $now.State -ne 'patched') {
            # From the file's bytes in memory, before anything else is written: a build this does not fit leaves no trace.
            if ($installed) { $kept = Get-Kept $now; $now.Look = Read-GameFile $(if ($kept) { $kept.Path } else { $Plan.OriginalBackup }) $pack }
            try {
                if ($now.Look.Kind -ne 'clean') { throw $now.Look.Why }
                if ($now.Look.Sha -cne $now.Original.sha256) { throw 'the file changed while it was read' }
                $made = Write-UnityPatch $now.Look $pack $stage
            } catch [IO.IOException], [UnauthorizedAccessException], [OutOfMemoryException] { throw }  # a full disk or memory, not a verdict on the build
            catch {
                throw "This release does not fit this build of the game: $($_.Exception.Message). The game file was not changed. Wait for an updated Thai release."
            }
        }
        $now.Look = $null; $worked = $true
        Rename-OldBackups $Plan $now
        if (!(Get-Kept $now) -and ($installed -or $Action -eq 'Install')) {
            $source = if ($installed) { $Plan.OriginalBackup } else { $target }; $path = Get-FreeBackupPath $Plan $now.Original.sha256
            Assert-File $source $now.Original; Copy-ToDisk $source $keepStage; Assert-File $keepStage $now.Original; [IO.File]::Move($keepStage, $path)
            $now.Backups += [pscustomobject]@{Path = $path; Sha = $now.Original.sha256; Old = $false}
        }
        $kept = Get-Kept $now
        if ($kept) {
            $held += Open-Shared $kept.Path
            $now.Original = [pscustomobject]@{sha256 = $kept.Sha; size = (Get-Item -LiteralPath $kept.Path -Force).Length}  # the file's own size: a record's may be edited
            Assert-File $kept.Path $now.Original
        }
        if ($Action -eq 'Uninstall' -and !$installed) {
            return Get-RunReport $now $(if ($tested) { 'Already original.' } else { "$([IO.Path]::GetFileName($target)) holds no Thai from this mod, so it was left as it is." })
        }
        if ($Action -eq 'Install' -and $now.State -eq 'patched') {
            Save-InstallRecord $Plan $now.Record $now.Target $now.Original
            return Get-RunReport $now 'Already installed.'
        }
        if ($Action -eq 'Uninstall') { Copy-ToDisk $kept.Path $stage; $expected = $now.Original }
        elseif ($made) { $expected = [pscustomobject]@{sha256 = $made.sha256; size = $made.size} }
        else { Expand-Delta $kept.Path $stage $member $Plan.PatchPath; $expected = $member.output }
        Assert-File $stage $expected
        Assert-GameStopped
        if ((Get-Sha $target) -cne $now.Target.sha256) { throw 'Target changed during operation.' }
        foreach ($file in $support) { if ($file.seen -and (Get-Sha $file.full) -cne $file.seen) { throw "Game file changed during operation: $($file.path)" } }
        # Before the swap: the record keeps the file being replaced too, so it is right whether or not the swap happens.
        if ($Action -eq 'Install') { Save-InstallRecord $Plan $now.Record $expected $now.Original }
        [IO.File]::Replace($stage, $target, [NullString]::Value)
        Assert-File $target $expected
        if ($made) { Write-Warning "This game build was not tested with this release. $($made.Thai) lines are in Thai; $($made.Changed + $made.New) lines stay in English ($($made.Changed) changed and $($made.New) new since the tested build). If something looks wrong, close the game and run Uninstall.cmd: it puts back the game file from before the Thai mod." }
        return Get-RunReport $now "$Action complete. SHA256=$($expected.sha256)"
    } finally {
        foreach ($handle in $held) { $handle.Dispose() }
        if ($lock) {
            foreach ($path in $unfinished) { Remove-OwnFile $path }
            $lock.Dispose()
            if ($lockIsNew -and !$worked) { try { [IO.File]::Delete($Plan.Lock) } catch [IO.IOException] { } }
        }
    }
}

try {
    $manifestPath = Join-Path $PSScriptRoot 'manifest.json'
    # Every identity the package may claim is pinned below; the manifest hash binds the rest, so a package cannot widen them.
    if (!(Test-Path -LiteralPath $manifestPath -PathType Leaf) -or (Get-Sha $manifestPath) -cne '95e6e4b72d06360c547ae98a121f51371af30878b2f3bc62bc02a6eb5d1b6b91') { throw 'Package manifest differs from the installer pin.' }
    $manifest = Read-Json $manifestPath
    Assert-Keys $manifest @('schema','buildid','appid','profile','mode','target','dll_path','asset','any_build','original_dll','test_only','runtime_proof','runtime_proof_source','static_verification','release_check','fonts')
    $member = $manifest.asset
    Assert-Keys $member @('original','output','patch')
    Assert-Keys $member.patch @('file','sha256','size','operations')
    if ($manifest.schema -cne 'cb-thai-release-en-v1' -or $manifest.buildid -cne '27464573' -or $manifest.appid -cne '3569420' -or
        $manifest.mode -cne 'replace:en' -or $manifest.dll_path -cne 'GameAssembly.dll' -or
        $manifest.target -cne 'ChainedBeasts_Data/resources.assets' -or $member.patch.file -cne 'resources.cbd') { throw 'Unsupported package manifest/path.' }
    if ($manifest.test_only -isnot [bool]) { throw 'Manifest test_only must be a boolean.' }
    Assert-Identity $member.original
    Assert-Identity $member.output
    Assert-Identity $manifest.original_dll
    foreach ($record in @($member.patch)) {
        Assert-Hash $record.sha256
        Assert-PositiveInteger $record.size $maximumAssetBytes
    }
    Assert-PositiveInteger $member.patch.operations 1000000
    if ($member.output.sha256 -cne 'd0850d7e2f6f7f45b835e55fbf9f11e06bf721913fed4fe18d9e8040d9b4fefd' -or $member.output.size -ne 160797764 -or
        $member.patch.sha256 -cne '55c27c57291f42da1f8d931f3812a0aa22f67916d4f4b57f691291dea77bd34a' -or $member.patch.size -ne 3668751 -or
        $member.patch.operations -ne 11) { throw 'Package output or patch identity differs from the installer pins.' }
    Assert-Keys $manifest.any_build @('file','sha256','size')
    if ($manifest.any_build.file -cne 'any-build.dat' -or $manifest.any_build.sha256 -cne '026e538b238453ea682d9a12179dccb7f29a196bd7fda631c21b28f574530a6b' -or $manifest.any_build.size -ne 968859) { throw 'Package data identity differs from the installer pins.' }
    if ($member.patch.size -lt 29 -or $member.patch.operations -gt [Math]::Floor(($member.patch.size - 12) / 17)) {
        throw 'Invalid operation count/patch size.'
    }
    $runtimeTest = $manifest.test_only -and $manifest.profile -ceq 'test'; if ($runtimeTest) { Write-Warning 'TEST PACKAGE: for the in-game check only, not a release.' }
    if ($manifest.test_only -and !$runtimeTest) {
        if (!$AllowTestPackage -or $manifest.profile -cne 'synthetic-fixture' -or
            $member.original.sha256 -cne '2e2489566f66ca46e96548a3f159d9752ebb31a8cfa613b9753894fd7da560e5' -or $member.original.size -ne 528 -or
            $manifest.original_dll.sha256 -cne '6b4e935cf89342d785fb5873a99feca4bac88aacafef43f4704671fff4a04492' -or $manifest.original_dll.size -ne 200 -or
            $null -ne $manifest.runtime_proof -or $null -ne $manifest.runtime_proof_source -or
            $null -ne $manifest.static_verification -or $null -ne $manifest.release_check) { throw 'Unsupported synthetic fixture profile.' }
    }
    if (!$manifest.test_only -or $runtimeTest) {
        if (($manifest.profile -cne 'production' -and !$runtimeTest) -or $member.original.size -ne 160060268 -or
            $member.original.sha256 -cne '139207478fe7d6c2b557f3f7565839ce0af21b9400239df067e1ed1bfd302bb4' -or
            $manifest.original_dll.size -ne 89522688 -or $manifest.original_dll.sha256 -cne '98c97e081220ae79626b0eee4d19f0378640137066d53fef468fc25ffe006d9c') { throw 'Unsupported production original identities.' }
        if ($runtimeTest) { if ($null -ne $manifest.runtime_proof -or $null -ne $manifest.runtime_proof_source) { throw 'A test package carries no runtime proof.' } } else {
        $proof = $manifest.runtime_proof
        $waived = $null -ne $proof -and $proof -is [pscustomobject] -and @($proof.PSObject.Properties.Name) -ccontains 'schema' -and $proof.schema -ceq 'cb-thai-runtime-waiver-en-v1'
        # A waived release carries the user's decision to skip the in-game check instead of four observed outcomes.
        if ($waived) { Assert-Keys $proof @('schema','buildid','release','reason','user_words','date') }
        else { Assert-Keys $proof @('schema','buildid','release','provenance','evidence','english_selection_displays_thai','restart_persistence','another_original_language','rendering_smoke') }
        Assert-Keys $proof.release @('asset','original_dll')
        Assert-Keys $proof.release.asset @('original','output')
        Assert-Identity $proof.release.asset.original
        Assert-Identity $proof.release.asset.output
        Assert-Identity $proof.release.original_dll
        if (($proof.schema -cne 'cb-thai-runtime-attestation-en-v1' -and !$waived) -or $proof.buildid -cne $manifest.buildid -or
            $proof.release.asset.original.sha256 -cne $member.original.sha256 -or $proof.release.asset.original.size -ne $member.original.size -or
            $proof.release.asset.output.sha256 -cne $member.output.sha256 -or $proof.release.asset.output.size -ne $member.output.size -or
            $proof.release.original_dll.sha256 -cne $manifest.original_dll.sha256 -or $proof.release.original_dll.size -ne $manifest.original_dll.size) { throw 'Runtime attestation missing or mismatched.' }
        if ($waived) {
            foreach ($value in @($proof.reason,$proof.user_words,$proof.date)) {
                if ($value -isnot [string] -or [string]::IsNullOrWhiteSpace($value)) { throw 'Runtime waiver reason, words or date missing.' }
            }
        } else {
            foreach ($outcome in @($proof.english_selection_displays_thai,$proof.restart_persistence,$proof.another_original_language,$proof.rendering_smoke)) { Assert-TrueBoolean $outcome }
            Assert-Keys $proof.provenance @('observer','observed_at','method')
            foreach ($value in @($proof.provenance.observer,$proof.provenance.observed_at,$proof.provenance.method)) {
                if ($value -isnot [string] -or [string]::IsNullOrWhiteSpace($value)) { throw 'Runtime attestation provenance missing.' }
            }
            if (@($proof.evidence).Count -lt 1) { throw 'Runtime attestation evidence missing.' }
            foreach ($evidence in @($proof.evidence)) {
                Assert-Keys $evidence @('reference','sha256')
                Assert-Hash $evidence.sha256
                if ($evidence.reference -isnot [string] -or [string]::IsNullOrWhiteSpace($evidence.reference)) { throw 'Runtime evidence reference missing.' }
            }
        }
        Assert-Hash $manifest.runtime_proof_source.sha256
        Assert-Keys $manifest.runtime_proof_source @('reference','sha256')
        if ([string]::IsNullOrWhiteSpace($manifest.runtime_proof_source.reference)) { throw 'Runtime proof reference missing.' }
        }
        $verification = $manifest.static_verification
        Assert-TrueBoolean $verification.result.ok
        Assert-Hash $verification.verifier_sha256
        if ($verification.verifier -cne 'adapters.chained_beasts.verify' -or $verification.input_sha256 -cne $member.original.sha256 -or
            $verification.output_sha256 -cne $member.output.sha256) { throw 'Static verification binding missing or mismatched.' }
        Assert-TrueBoolean $manifest.release_check.result.ok
        Assert-Hash $manifest.release_check.verifier_sha256
        if ($manifest.release_check.verifier -cne 'adapters.chained_beasts_batch.release_check') { throw 'Release-check provenance missing.' }
    }
    $patchPath = Join-Path $PSScriptRoot 'resources.cbd'
    Assert-File $patchPath $member.patch
    $dataPath = Join-Path $PSScriptRoot 'any-build.dat'
    Assert-File $dataPath $manifest.any_build
    if (!$GameRoot) { $GameRoot = Find-SteamGame }
    $GameRoot = [IO.Path]::GetFullPath($GameRoot).TrimEnd([char[]]@('\','/'))
    Assert-SafePath $GameRoot
    Assert-GameStopped
    if ($manifest.test_only -and !$runtimeTest -and ((Test-Path -LiteralPath (Join-Path $GameRoot 'ChainedBeasts.exe')) -or
        ![IO.File]::Exists((Join-Path $GameRoot '.cb-synthetic-fixture')) -or
        [IO.File]::ReadAllText((Join-Path $GameRoot '.cb-synthetic-fixture')) -cne 'cb-replace-en-synthetic-v1')) { throw 'Synthetic fixture root required without game executable.' }
    # Every shipped release's output and the original it was built from (ui/shipped_releases.json at build time).
    $previous = Read-PinnedList '[{"sha256":"ad99b590eaf422cc7f6abb53ac47e2b21bdc9b4dfb1a629e120ff6d31f1bf4d3","size":121035428,"original":{"sha256":"7cbe524a07847be4918358e13bdd9b01076e3a71182ac1a7b856350844991284","size":120316364}},{"sha256":"5c142a4f4a293dddcb9a19be01eda7c8c0301493c6e560fbaef215ade9cc7cfc","size":121035428,"original":{"sha256":"7cbe524a07847be4918358e13bdd9b01076e3a71182ac1a7b856350844991284","size":120316364}},{"sha256":"c882bc713fa5376abd2a3587f7bab07807996f2a3079b7ab205544962872846c","size":121035252,"original":{"sha256":"7cbe524a07847be4918358e13bdd9b01076e3a71182ac1a7b856350844991284","size":120316364}},{"sha256":"ea56dfc2e619fc0c8653df51e861492ab81f87d8901fcf6407de6541abdc1797","size":121036548,"original":{"sha256":"7cbe524a07847be4918358e13bdd9b01076e3a71182ac1a7b856350844991284","size":120316364}},{"sha256":"8fc9a112f95b8ef3f81c1acccc84cf8975eebef9ad87d24df2510d9334aa050c","size":121036948,"original":{"sha256":"7cbe524a07847be4918358e13bdd9b01076e3a71182ac1a7b856350844991284","size":120316364}},{"sha256":"79434bbaef9bbbd3dfa558aba60bdf8ff950498d96aaba177efcdc521c5a42bb","size":121108260,"original":{"sha256":"b8bbcf4dd04263896031c10155764b5c0db46ec58fe7ed164165fb8d3c193e22","size":120384444}},{"sha256":"9fc918e271bae704f6058b5114e6729d93518d3c0b14044a33b4a43c9bf2f4f3","size":121111828,"original":{"sha256":"b2fd2c1f93b76605c74c7e8ec33dd392cc9564ef2ad3dce13210169704d427f2","size":120388428}},{"sha256":"e2058671676e2c7661b84f06765c788694673ea4c51852cd78a81dc6194accee","size":152727268,"original":{"sha256":"b89922352cd28a2d962fb587656cc46a6a38981d6d112ce5d2c9c89db98b5cf6","size":151990748}},{"sha256":"3013a5fcbc1b2757668eba9cbb4e3ceba1d78d2c6fb5f0451c0484f730d26547","size":152907044,"original":{"sha256":"fce7b4458ffcf010e6f07f8b630f5df1730d6f64bbf92877e13fdeef6ec3571b","size":152170412}},{"sha256":"40efd27cf53f1a8e48189acb6abed2a2f6f922d0819b871c837852b8bd8f17d5","size":160113476,"original":{"sha256":"3ace0635bd6331a3e2c2af8583ae2748a23ad2d2be87fe3ad0435297880a3bf2","size":159375980}},{"sha256":"efe9ef1f6657a48b2caa6ade79ee785d7e3a73dd662b153a82dc428b59b82798","size":160116052,"original":{"sha256":"e02511ed57f8001a6305f903bd9b374b2834fa538ba5866b6d7858b0c68b6f7f","size":159378556}}]'
    foreach ($prior in $previous) { Assert-Keys $prior @('sha256','size','original'); Assert-Hash $prior.sha256; Assert-PositiveInteger $prior.size $maximumAssetBytes; Assert-Identity $prior.original }
    $data = Join-Path $GameRoot 'ChainedBeasts_Data'
    Write-Output (Invoke-AnyBuildInstall @{
        Target = Join-Path $data 'resources.assets'; Own = Join-Path $data '.cb-thai-en'; Lock = Join-Path $data '.cb-thai.lock'
        Member = $member; Previous = $previous; PatchPath = $patchPath; DataPath = $dataPath; DataSha = $manifest.any_build.sha256; OriginalBackup = $OriginalBackup
        Support = @(@{path = 'GameAssembly.dll'; identity = $manifest.original_dll})
    })
} catch {
    Write-Error -ErrorAction Continue $_
    exit 1
}
