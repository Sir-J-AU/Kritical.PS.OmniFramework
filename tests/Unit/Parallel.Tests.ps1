#requires -Version 7.0
# Equivalence with ForEach-Object -Parallel (same results, same errors) plus input order, per-item timeout and the CPU ceiling.
BeforeAll {
    . (Join-Path $PSScriptRoot '..\..\src\Public\Invoke-KriticalParallel.ps1')
    $script:Items = 1..12
}
Describe 'Invoke-KriticalParallel equivalence' {
    It 'returns the same results, in input order, when later items finish first' {
        $factor = 3
        $new = @($script:Items | Invoke-KriticalParallel -ThrottleLimit 4 -ScriptBlock { Start-Sleep -Milliseconds ((13 - $_) * 20); $_ * $using:factor })
        $old = @($script:Items | ForEach-Object -ThrottleLimit 4 -Parallel { Start-Sleep -Milliseconds ((13 - $_) * 20); $_ * $using:factor })
        ($new | Sort-Object) -join ',' | Should -Be (($old | Sort-Object) -join ',')
        $new -join ',' | Should -Be (($script:Items | ForEach-Object { $_ * 3 }) -join ',')
    }
    It 'reads $using: with members, indexes, inside strings and when named like its own parameters' {
        $ThrottleLimit = 'mine'; $text = 't'; $map = @{ a = @{ b = 'deep' } }; $arr = 7, 8
        $got = 1 | Invoke-KriticalParallel -ScriptBlock { "$using:ThrottleLimit|$($using:map.a.b)|$($using:arr[1])|$using:text" }
        $got | Should -Be 'mine|deep|8|t'
    }
    It 'keeps the other items when one throws, and reports the same error text' {
        $new = @(); $old = @(); $ErrorActionPreference = 'Continue'
        $n = @(1..4 | Invoke-KriticalParallel -ScriptBlock { if ($_ -eq 2) { throw "boom $_" }; $_ } -ErrorVariable new -ErrorAction SilentlyContinue)
        $o = @(1..4 | ForEach-Object -Parallel { if ($_ -eq 2) { throw "boom $_" }; $_ } -ErrorVariable old 2>$null)
        ($n | Sort-Object) -join ',' | Should -Be (($o | Sort-Object) -join ',')
        "$($new[-1])" | Should -Be "$($old[-1])"
    }
    It 'keeps non-terminating errors and warnings' {
        $e = @(); $w = @()
        $null = 1..2 | Invoke-KriticalParallel -ScriptBlock { Write-Error "e$_"; Write-Warning "w$_" } -ErrorVariable e -WarningVariable w -ErrorAction SilentlyContinue -WarningAction SilentlyContinue
        @($e | ForEach-Object { "$_" }) -join ',' | Should -Be 'e1,e2'
        $w -join ',' | Should -Be 'w1,w2'
    }
    It 'runs in the caller location, emits arrays item by item, and does nothing for no input' {
        Push-Location $TestDrive
        try { (1 | Invoke-KriticalParallel -ScriptBlock { (Get-Location).ProviderPath }) | Should -Be (Get-Location).ProviderPath } finally { Pop-Location }
        @(1..2 | Invoke-KriticalParallel -ScriptBlock { $_, $_ }).Count | Should -Be 4
        @(@() | Invoke-KriticalParallel -ScriptBlock { 'x' }).Count | Should -Be 0
    }
    It 'honours the throttle' {
        $bag = [System.Collections.Concurrent.ConcurrentQueue[int]]::new()
        $live = [int[]]::new(1)
        $null = 1..9 | Invoke-KriticalParallel -ThrottleLimit 3 -ScriptBlock { $l = $using:live; $b = $using:bag; $b.Enqueue([System.Threading.Interlocked]::Increment([ref]$l[0])); Start-Sleep -Milliseconds 80; $null = [System.Threading.Interlocked]::Decrement([ref]$l[0]) }
        ($bag.ToArray() | Measure-Object -Maximum).Maximum | Should -BeLessOrEqual 3
    }
}
Describe 'Invoke-KriticalParallel from inside a module' {
    It 'reads a script caller''s variable when the engine lives in a module, and a module function''s own' {
        $engine = Join-Path $PSScriptRoot '..\..\src\Public\Invoke-KriticalParallel.ps1'
        $m = New-Module -Name KritEngineProbe -ScriptBlock { param($p) . $p; function Get-Inside { $text = 'inside'; 1 | Invoke-KriticalParallel -ScriptBlock { $using:text } }; Export-ModuleMember -Function * } -ArgumentList $engine | Import-Module -PassThru -Force
        try {
            $text = 'outside'
            (1 | Invoke-KriticalParallel -ScriptBlock { $using:text }) | Should -Be 'outside'
            Get-Inside | Should -Be 'inside'
        } finally { Remove-Module $m }
    }
}
Describe 'Invoke-KriticalParallel extras' {
    It 'stops only the item that runs too long' {
        $r = @(1..3 | Invoke-KriticalParallel -ItemTimeoutSeconds 2 -PassThruResult -ScriptBlock { if ($_ -eq 2) { Start-Sleep 30 }; $_ })
        ($r.TimedOut -join ',') | Should -Be 'False,True,False'
        ($r.Ok -join ',') | Should -Be 'True,False,True'
        "$($r[2].Output)" | Should -Be '3'
    }
    It 'runs one at a time while the CPU is over the ceiling' {
        $live = [int[]]::new(1)
        $peaks = @(1..4 | Invoke-KriticalParallel -ThrottleLimit 4 -CpuCeilingPercent 50 -CpuProbe { 99 } -ScriptBlock { $l = $using:live; [System.Threading.Interlocked]::Increment([ref]$l[0]); Start-Sleep -Milliseconds 60; $null = [System.Threading.Interlocked]::Decrement([ref]$l[0]) })
        ($peaks | Measure-Object -Maximum).Maximum | Should -Be 1
    }
}
