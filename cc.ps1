# cc.ps1 - command dispatcher behind the cc.cmd shim. Windows PowerShell 5.1, ASCII only.
# Usage: cc [command] [options]     dash forms work too: cc -pick = cc pick
# no param block on purpose: dash forms like -pick must reach $args untouched
$Cmd = 'run'; if ($args.Count -gt 0) { $Cmd = [string]$args[0] }
$Rest = @(); if ($args.Count -gt 1) { $Rest = @($args[1..($args.Count - 1)] | ForEach-Object { [string]$_ }) }
# a first option that is not a command word (for example -Keys 3) means: start normally with these options
if ($Cmd.StartsWith('-') -and ($Cmd.TrimStart('-').ToLower() -notin 'pick','next','list','models','health','selftest','doctor','help','setup','update','uninstall')) {
  $Rest = @($args | ForEach-Object { [string]$_ }); $Cmd = 'run'
}
$ErrorActionPreference = 'Stop'
$here = $PSScriptRoot
trap { if ($env:CCB_DEBUG) { Write-Host ($_ | Out-String) -ForegroundColor Red } else { Write-Host $_.Exception.Message -ForegroundColor Red }; exit 1 }
function ConvertTo-Splat([string[]]$tokens) {
  $h = @{}; $i = 0
  while ($i -lt $tokens.Count) {
    $t = $tokens[$i]
    if ($t -match '^-(\w+)$') {
      $name = $Matches[1]
      if (($i + 1) -lt $tokens.Count -and $tokens[$i + 1] -notmatch '^-') { $h[$name] = $tokens[$i + 1]; $i += 2 } else { $h[$name] = $true; $i++ }
    } else { $i++ }
  }
  return $h
}
function Show-Help {
@'
cc - Claude Code on free models (unofficial community project)

  cc                 start Claude Code on the last used combo
  cc pick            choose a combo from the list
  cc next            switch to the next combo and start
  cc list            show the combos (and which key variables were found)
  cc models          same as list
  cc keys list|add|remove|test|import     manage provider keys (encrypted)
  cc setup           first-run screen: paste a key, get a green tick
  cc health          real test of every model (say hi + file read); updates models.json
  cc selftest        same as health
  cc doctor          check Windows, PowerShell, Claude Code, keys, bridge port
  cc bridge stop     stop a bridge left over after a crash
  cc update          (not built yet)
  cc uninstall       remove ClaudeBridged (asks about saved keys)
  cc help            this text

Options for start/pick/next/list:  -Keys N (keys per provider, default 1)  -Experimental
'@
}
function Run-Doctor {
  $ok = { param($b,$m) if ($b) { Write-Host "[ OK ] $m" -ForegroundColor Green } else { Write-Host "[FAIL] $m" -ForegroundColor Red } }
  & $ok ($PSVersionTable.PSVersion.Major -eq 5) "Windows PowerShell 5.1 (found $($PSVersionTable.PSVersion))"
  $build = [Environment]::OSVersion.Version.Build
  & $ok ($build -ge 17763) "Windows 10 1809 or newer (build $build)"
  & $ok ([bool](Get-Command claude -ErrorAction SilentlyContinue)) 'Claude Code found on PATH (claude)'
  . "$here\keystore.ps1"
  $n = 0; foreach ($pn in $script:Providers.Keys) { $n += @(Read-KeyStore $pn).Count }
  & $ok ($n -gt 0) "Saved keys: $n (run cc setup to add one)"
  $c = New-Object Net.Sockets.TcpClient
  $busy = $false; try { $c.Connect('127.0.0.1',4100); $busy = $true } catch { } finally { $c.Close() }
  & $ok (-not $busy) 'Port 4100 free (cc bridge stop if a bridge is stuck)'
  $home2 = if ($env:CCB_HOME) { $env:CCB_HOME } else { $here }
  & $ok (Test-Path "$home2\python\python.exe") 'Bundled LiteLLM runtime present'
}

$c = $Cmd.TrimStart('-').ToLower()
switch ($c) {
  { $_ -in 'run','' }       { $s = ConvertTo-Splat $Rest; & "$here\cc-run.ps1" @s }
  'pick'                    { $s = ConvertTo-Splat $Rest; $s['Pick'] = $true; & "$here\cc-run.ps1" @s }
  'next'                    { $s = ConvertTo-Splat $Rest; $s['Next'] = $true; & "$here\cc-run.ps1" @s }
  { $_ -in 'list','models' } { $s = ConvertTo-Splat $Rest; $s['List'] = $true; & "$here\cc-run.ps1" @s }
  'keys'                    { if ($Rest.Count -eq 0) { $Rest = @('list') }; & "$here\cc-keys.ps1" @Rest }
  'setup'                   { & "$here\cc-setup.ps1" }
  { $_ -in 'health','selftest' } { $s = ConvertTo-Splat $Rest; & "$here\cc-selftest.ps1" @s }
  'doctor'                  { Run-Doctor }
  'bridge'                  { if ($Rest -and $Rest[0] -eq 'stop') { & "$here\cc-run.ps1" -Stop } else { 'usage: cc bridge stop' } }
  'update'                  { 'cc update is not built yet. Re-run the installer from the latest release.' }
  'uninstall'               { & "$here\cc-install.ps1" -Uninstall }
  { $_ -in 'insight','trend' } { "cc $c is part of the optional pack, which is not installed." }
  { $_ -in 'help','h','?' } { Show-Help }
  default                   { "Unknown command '$Cmd'."; ''; Show-Help }
}
