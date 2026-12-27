function Invoke-KriticalParallel {
<#
.SYNOPSIS
    The one parallel engine: runs a script block once per input item in throttled runspaces.
.DESCRIPTION
    A drop-in for `ForEach-Object -Parallel`: $_ is the item and $using:name reads the caller's variable. On top of that:
    output, warnings and errors come back in INPUT order; one item's failure never stops the others; -ItemTimeoutSeconds
    stops a single item; -CpuCeilingPercent holds back new items while the machine is busy.
    Canonical copy: Kritical.PS.OmniFramework. PSGH carries the same file (tests compare them).
.PARAMETER InputObject
    The items, from the pipeline or as an argument.
.PARAMETER ScriptBlock
    Run once per item, in its own runspace. Modules and functions of the caller are not there, as with -Parallel.
.PARAMETER ThrottleLimit
    Most items at once. Default 5, as -Parallel.
.PARAMETER ItemTimeoutSeconds
    Stop an item that runs longer. 0 = no limit.
.PARAMETER CpuCeilingPercent
    Above this CPU load, start no new item while one is already running. 0 = no ceiling.
.PARAMETER CpuProbe
    Returns the CPU load in percent. Default: the Windows processor load; elsewhere no ceiling applies.
.PARAMETER PassThruResult
    Emit one record per item (Index, Input, Output, Errors, Ok, TimedOut) instead of the items' output.
.EXAMPLE
    $repos | Invoke-KriticalParallel -ThrottleLimit 4 -ScriptBlock { git -C $_ status --porcelain }
#>
    [CmdletBinding()]
    param(
        [Parameter(ValueFromPipeline)][AllowNull()][object]$InputObject,
        [Parameter(Mandatory, Position = 0)][scriptblock]$ScriptBlock,
        [ValidateRange(1, 256)][int]$ThrottleLimit = 5,
        [ValidateRange(0, 86400)][int]$ItemTimeoutSeconds = 0,
        [ValidateRange(0, 100)][int]$CpuCeilingPercent = 0,
        [scriptblock]$CpuProbe,
        [switch]$PassThruResult
    )
    begin { $__items = [System.Collections.Generic.List[object]]::new() }
    process {
        if ($MyInvocation.ExpectingInput) { $__items.Add($InputObject) }
        elseif ($PSBoundParameters.ContainsKey('InputObject')) { foreach ($i in $InputObject) { $__items.Add($i) } }
    }
    end {
        if (-not $__items.Count) { return }

        # $using:name cannot be used in a runspace we start ourselves, so it is rewritten to a lookup table.
        $sbAst = $ScriptBlock.Ast
        $text = $sbAst.Extent.Text
        $from = $sbAst.Extent.StartOffset
        $using = @{}
        $uses = @($sbAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.UsingExpressionAst] }, $true) | Sort-Object { $_.Extent.StartOffset } -Descending)
        foreach ($u in $uses) {
            # $using:x, $using:x.y and $using:x[0] all hang off one variable; only that variable is replaced
            $v = $u.SubExpression
            while ($v -isnot [System.Management.Automation.Language.VariableExpressionAst]) { $v = if ($v -is [System.Management.Automation.Language.IndexExpressionAst]) { $v.Target } else { $v.Expression } }
            $name = $v.VariablePath.UserPath
            if (-not $using.ContainsKey($name)) {
                # the caller's variable. Another session state (a script or module calling into this module): ask it directly.
                # The same one: walk up the scopes, which skips this function's own locals.
                $found = $null
                if ($PSCmdlet.SessionState.Module -ne $MyInvocation.MyCommand.Module) { $found = $PSCmdlet.SessionState.PSVariable.Get($name) }
                else {
                    for ($depth = 1; -not $found -and $depth -le 64; $depth++) {
                        try { $found = Get-Variable -Name $name -Scope $depth -ErrorAction Ignore } catch { break }
                    }
                }
                if (-not $found) { throw "Invoke-KriticalParallel: `$using:$name is not defined in the caller." }
                $using[$name] = $found.Value
            }
            $new = "`${__krit_using}['$name']"
            if ($u.Parent -is [System.Management.Automation.Language.ExpandableStringExpressionAst]) { $new = "`$($new)" }
            $at = $v.Extent.StartOffset - $from
            $text = $text.Substring(0, $at) + $new + $text.Substring($at + $v.Extent.Text.Length)
        }
        if ($text.StartsWith('{') -and $text.EndsWith('}')) { $text = $text.Substring(1, $text.Length - 2) }

        $runner = 'param($__krit_item, $__krit_text, $__krit_using, $__krit_location) Set-Location -LiteralPath $__krit_location; $__krit_body = [scriptblock]::Create($__krit_text); , $__krit_item | ForEach-Object -Process $__krit_body'
        $location = (Get-Location -PSProvider FileSystem).ProviderPath
        if (-not $CpuProbe -and $CpuCeilingPercent -and $IsWindows) {
            $CpuProbe = { (Get-CimInstance -ClassName Win32_Processor -ErrorAction SilentlyContinue | Measure-Object -Property LoadPercentage -Average).Average }
        }

        $pool = [runspacefactory]::CreateRunspacePool(1, $ThrottleLimit)
        $pool.Open()
        $running = [System.Collections.Generic.Dictionary[int, object]]::new()
        $done = [System.Collections.Generic.Dictionary[int, object]]::new()
        $next = 0; $emit = 0
        $cpuAt = [datetime]::MinValue; $busy = $false
        try {
            while ($emit -lt $__items.Count) {
                while ($next -lt $__items.Count -and $running.Count -lt $ThrottleLimit) {
                    if ($CpuCeilingPercent -and $CpuProbe -and $running.Count -gt 0) {
                        if (([datetime]::UtcNow - $cpuAt).TotalSeconds -ge 2) { $busy = [double](& $CpuProbe) -gt $CpuCeilingPercent; $cpuAt = [datetime]::UtcNow }
                        if ($busy) { break }
                    }
                    $ps = [powershell]::Create()
                    $ps.RunspacePool = $pool
                    $null = $ps.AddScript($runner).AddArgument($__items[$next]).AddArgument($text).AddArgument($using).AddArgument($location)
                    $in = [System.Management.Automation.PSDataCollection[object]]::new(); $in.Complete()
                    $out = [System.Management.Automation.PSDataCollection[object]]::new()
                    $running[$next] = [pscustomobject]@{ Shell = $ps; Output = $out; Handle = $ps.BeginInvoke($in, $out); Clock = [System.Diagnostics.Stopwatch]::StartNew() }
                    $next++
                }
                foreach ($index in @($running.Keys)) {
                    $r = $running[$index]
                    $timedOut = $false
                    if (-not $r.Handle.IsCompleted) {
                        if (-not $ItemTimeoutSeconds -or $r.Clock.Elapsed.TotalSeconds -lt $ItemTimeoutSeconds) { continue }
                        $r.Shell.Stop(); $timedOut = $true
                    }
                    $errors = [System.Collections.Generic.List[object]]::new()
                    if (-not $timedOut) {
                        try { $null = $r.Shell.EndInvoke($r.Handle) }
                        catch {
                            $inner = $_.Exception; while ($inner.InnerException) { $inner = $inner.InnerException }
                            $record = if ($inner -is [System.Management.Automation.IContainsErrorRecord]) { $inner.ErrorRecord } else { [System.Management.Automation.ErrorRecord]::new($inner, 'KriticalParallelItemFailed', 'NotSpecified', $__items[$index]) }
                            $errors.Add($record)
                        }
                    }
                    $all = [System.Collections.Generic.List[object]]::new()
                    foreach ($e in $r.Shell.Streams.Error) { $all.Add($e) }
                    $all.AddRange($errors)
                    if ($timedOut) {
                        $all.Add([System.Management.Automation.ErrorRecord]::new([System.TimeoutException]::new("item $index ran longer than $ItemTimeoutSeconds s and was stopped"), 'KriticalParallelItemTimeout', 'OperationTimeout', $__items[$index]))
                    }
                    $done[$index] = [pscustomobject]@{ Output = @($r.Output); Errors = @($all); Warnings = @($r.Shell.Streams.Warning); Verbose = @($r.Shell.Streams.Verbose); Information = @($r.Shell.Streams.Information); TimedOut = $timedOut }
                    $r.Shell.Dispose()
                    $null = $running.Remove($index)
                }
                while ($done.ContainsKey($emit)) {
                    $d = $done[$emit]; $null = $done.Remove($emit)
                    foreach ($w in $d.Warnings) { $PSCmdlet.WriteWarning($w.Message) }
                    foreach ($v in $d.Verbose) { $PSCmdlet.WriteVerbose($v.Message) }
                    foreach ($i in $d.Information) { $PSCmdlet.WriteInformation($i) }
                    if ($PassThruResult) {
                        [pscustomobject]@{ Index = $emit; Input = $__items[$emit]; Output = $d.Output; Errors = $d.Errors; Ok = (-not $d.Errors.Count); TimedOut = $d.TimedOut }
                    } else {
                        foreach ($o in $d.Output) { $PSCmdlet.WriteObject($o) }
                        foreach ($e in $d.Errors) { $PSCmdlet.WriteError($e) }
                    }
                    $emit++
                }
                if ($emit -lt $__items.Count) { Start-Sleep -Milliseconds 15 }
            }
        }
        finally {
            foreach ($r in @($running.Values)) { try { $r.Shell.Stop(); $r.Shell.Dispose() } catch { Write-Verbose "stop: $($_.Exception.Message)" } }
            $pool.Close(); $pool.Dispose()
        }
    }
}
