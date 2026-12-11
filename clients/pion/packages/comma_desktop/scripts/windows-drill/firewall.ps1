# The drills' outbound blocks (drill.ps1, twohop.ps1, dot-sourced), judged by the policy in effect (the ActiveStore),
# never by the local persistent settings alone. Anything not shown in effect throws: nothing that could reach a server
# may start without it.

# Every profile of the policy in effect is read and on.
function Assert-FirewallOn {
  $p = @(Get-NetFirewallProfile -PolicyStore ActiveStore -ErrorAction Stop)
  if ($p.Count -lt 3) { throw "the firewall's profiles in effect could not all be read ($($p.Count) of 3)" }
  $off = @($p | Where-Object { "$($_.Enabled)" -ne "True" } | ForEach-Object Name)
  if ($off.Count) { throw "firewall profiles off in effect: $($off -join ', '): a block rule would not hold" }
}

# An outbound block by path for each program, read back from the policy in effect: one rule, enabled, outbound, block,
# every profile, that very path. -Break (fwfail) turns each rule off before it is read back, as a rule that did not take.
function Block-Outbound([string[]]$Paths, [switch]$Break) {
  Assert-FirewallOn
  foreach ($p in $Paths) {
    $name = "comma drill: no outbound for $p"
    if (-not @(Get-NetFirewallRule -PolicyStore PersistentStore -DisplayName $name -ErrorAction SilentlyContinue).Count) {
      $null = New-NetFirewallRule -DisplayName $name -Direction Outbound -Action Block -Profile Any -Program $p -ErrorAction Stop
    }
    if ($Break) { Disable-NetFirewallRule -DisplayName $name -ErrorAction Stop }
    # (the policy in effect takes it within moments: asked again for up to 10 s)
    $ok = $false; $why = ""
    $until = (Get-Date).AddSeconds(10)
    do {
      $r = @(Get-NetFirewallRule -PolicyStore ActiveStore -DisplayName $name -ErrorAction SilentlyContinue)
      if ($r.Count -eq 1) {
        $prog = ($r[0] | Get-NetFirewallApplicationFilter -ErrorAction Stop).Program
        $why = "enabled $($r[0].Enabled), $($r[0].Direction) $($r[0].Action), profile $($r[0].Profile), program $prog"
        $ok = "$($r[0].Enabled)" -eq "True" -and "$($r[0].Direction)" -eq "Outbound" -and "$($r[0].Action)" -eq "Block" -and "$($r[0].Profile)" -eq "Any" -and $prog -ieq $p
      } else { $why = "$($r.Count) such rules in effect" }
      if (-not $ok) { Start-Sleep -Milliseconds 500 }
    } while (-not $ok -and (Get-Date) -lt $until)
    if (-not $ok) { throw "the outbound block for $p is not in effect ($why)" }
  }
}
