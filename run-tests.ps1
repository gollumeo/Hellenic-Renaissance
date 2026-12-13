param([switch]$Full)

& {
    $game = 'C:\Program Files (x86)\Steam\steamapps\common\Victoria 3'
    $data = "$env:USERPROFILE\Documents\Paradox Interactive\Victoria 3"
    $tests = Join-Path $game 'game\tools\scripted_tests'
    $vanillaSuites = @('germany.txt', 'ip3.txt', 'italy.txt', 'springtime.txt')
    $renamed = @()
    $process = $null
    $report = $null
    $result = $null
    $lastXmlRejection = $null
    $textReport = @()
    $expectedNonPass = @{}
    $fixtureDirectory = Join-Path $PSScriptRoot 'tests\fixtures'
    $fixtureDispatcher = Join-Path $fixtureDirectory 'religious_succession_on_actions.txt'
    $fixtureTargetDirectory = Join-Path $PSScriptRoot 'common\on_actions'
    $stagedFixtures = @()

    if (Get-Process -Name victoria3 -ErrorAction SilentlyContinue) {
        throw 'Victoria 3 is already running'
    }

    if (-not (Test-Path -LiteralPath $fixtureDispatcher -PathType Leaf)) {
        throw 'Test fixture dispatcher is missing'
    }

    # All top-level .txt files in tests/fixtures are test-only on_actions.
    $fixturePlan = @(
        Get-ChildItem -LiteralPath $fixtureDirectory -Filter '*.txt' -File -ErrorAction Stop |
            Sort-Object Name |
            ForEach-Object {
                [PSCustomObject]@{
                    Source = $_.FullName
                    Target = Join-Path $fixtureTargetDirectory ("hr_test_" + $_.Name)
                }
            }
    )

    # Check every destination before modifying any file.
    foreach ($fixture in $fixturePlan) {
        if (Test-Path -LiteralPath $fixture.Target) {
            throw "Test fixture already exists: $($fixture.Target); inspect and remove it before running tests"
        }
    }

    try {
        foreach ($fixture in $fixturePlan) {
            $stagedFixtures += $fixture.Target
            Copy-Item -LiteralPath $fixture.Source -Destination $fixture.Target -ErrorAction Stop
        }
        Write-Output "Test fixtures staged: $($stagedFixtures.Count)"

        foreach ($file in $vanillaSuites) {
            Rename-Item -LiteralPath (Join-Path $tests $file) `
                -NewName "$file.disabled" -ErrorAction Stop
            $renamed += $file
        }

        $config = Get-Content "$data\content_load.json" -Raw -ErrorAction Stop | ConvertFrom-Json
        $modNames = @($config.enabledMods | ForEach-Object { Split-Path $_.path -Leaf })
        Write-Output "Mods: $($modNames -join ', '); UGC: $(@($config.enabledUGC | Where-Object { $null -ne $_ }).Count); disabled DLC: $(@($config.disabledDLC | Where-Object { $null -ne $_ }).Count)"
        Write-Output "Vanilla suites disabled: $($renamed.Count)"

        $startedAt = [DateTime]::UtcNow
        $process = Start-Process -FilePath "$game\binaries\victoria3.exe" `
            -WorkingDirectory "$game\binaries" `
            -ArgumentList @('-nographics', '-handsoff', '-scripted_tests', '-no_save_after_failed_test') `
            -PassThru -ErrorAction Stop

        $deadline = (Get-Date).AddSeconds(120)
        do {
            Start-Sleep -Seconds 1
            $process.Refresh()
            $candidate = Get-ChildItem "$game\binaries" -Filter '*_GameTests_testoutput.xml' |
                Where-Object { $_.LastWriteTimeUtc -ge $startedAt } |
                Sort-Object LastWriteTimeUtc -Descending | Select-Object -First 1

            if ($candidate) {
                try {
                    [xml]$parsed = Get-Content -LiteralPath $candidate.FullName -Raw -ErrorAction Stop
                    if ($null -eq $parsed.SelectSingleNode('/testsuites')) { throw 'Unexpected XML root' }
                    $result = $parsed
                    $report = $candidate
                } catch {
                    $lastXmlRejection = "$($candidate.Name): $($_.Exception.Message)"
                    $report = $null
                }
            }
        } until ($report -or $process.HasExited -or (Get-Date) -ge $deadline)

        $duration = [math]::Round(([DateTime]::UtcNow - $startedAt).TotalSeconds, 2)
        Write-Output "Duration: $duration s"
        if ($process.HasExited) { Write-Output "Engine exited: $($process.ExitCode)" }

        $textFile = Get-Item "$data\tests.txt" -ErrorAction SilentlyContinue
        if ($textFile -and $textFile.LastWriteTimeUtc -ge $startedAt) {
            $textReport = @(Get-Content -LiteralPath $textFile.FullName -Encoding UTF8)
        }

        if (-not $report) {
            Write-Output 'REPORT MISSING: no fresh, readable XML report'
            if ($lastXmlRejection) { Write-Output "Last XML rejection: $lastXmlRejection" }
            if (-not $Full -and $textReport.Count) {
                Write-Output '=== Fresh text report (fallback; not a substitute for XML) ==='
                $textReport | Write-Output
            }
        } else {
            $cases = @()
            foreach ($suite in $result.SelectNodes('/testsuites/testsuite')) {
                $suiteCases = @(
                    foreach ($test in $suite.SelectNodes('testcase')) {
                        $status = if ($test.SelectSingleNode('error')) { 'ERROR' }
                            elseif ($test.SelectSingleNode('failure')) { 'FAIL' }
                            elseif ($test.SelectSingleNode('skipped')) { 'SKIPPED' }
                            else { 'PASS' }
                        [PSCustomObject]@{ Suite = $suite.GetAttribute('name'); Name = $test.GetAttribute('classname'); Status = $status }
                    }
                )
                $cases += $suiteCases
                $shortName = [IO.Path]::GetFileNameWithoutExtension($suite.GetAttribute('name'))
                Write-Output ("{0}: {1}/{2} PASS" -f $shortName, @($suiteCases | Where-Object Status -eq 'PASS').Count, $suiteCases.Count)
            }

            Write-Output ("Total: {0} tests | {1} PASS | {2} FAIL | {3} SKIPPED | {4} ERROR" -f `
                $cases.Count, @($cases | Where-Object Status -eq 'PASS').Count, `
                @($cases | Where-Object Status -eq 'FAIL').Count, @($cases | Where-Object Status -eq 'SKIPPED').Count, `
                @($cases | Where-Object Status -eq 'ERROR').Count)

            foreach ($case in $cases) {
                if ($expectedNonPass.ContainsKey($case.Name)) {
                    $expected = $expectedNonPass[$case.Name]
                    $label = if ($case.Status -eq $expected) { 'expected' } else { "UNEXPECTED; expected $expected" }
                    Write-Output "$($case.Status) $($case.Name) ($label)"
                } elseif ($case.Status -ne 'PASS') {
                    Write-Output "$($case.Status) $($case.Name) (UNEXPECTED)"
                }
            }
            foreach ($name in $expectedNonPass.Keys) {
                if (-not ($cases | Where-Object Name -eq $name)) { Write-Output "MISSING CONTROL: $name" }
            }
            if ($cases.Count -ne [int]$result.DocumentElement.GetAttribute('tests')) {
                Write-Output 'WARNING: XML test count differs from parsed test cases'
            }
        }

        $errorSummary = @($textReport | Where-Object { $_ -match 'Error log:' })
        if ($errorSummary.Count) { $errorSummary | Write-Output }
        elseif (-not $textReport.Count) { Write-Output 'Text report missing or stale' }
        else { Write-Output 'No error-log count reported in tests.txt' }

        if ($Full) {
            if ($report) { Get-Content -LiteralPath $report.FullName }
            $textReport | Write-Output
        }
    }
    finally {
        try {
            if ($process) {
                $process.Refresh()
                if (-not $process.HasExited) {
                    Stop-Process -Id $process.Id -ErrorAction Stop
                    $process.WaitForExit()
                }
                Write-Output 'Engine stopped.'
            }
        }
        finally {
            try {
                foreach ($file in $renamed) {
                    Rename-Item -LiteralPath (Join-Path $tests "$file.disabled") `
                        -NewName $file -ErrorAction Stop
                }
                Write-Output "Vanilla suites restored: $($renamed.Count)"
            }
            finally {
                $removedFixtures = 0
                $cleanupFailures = @()
                foreach ($target in $stagedFixtures) {
                    try {
                        if (Test-Path -LiteralPath $target) {
                            Remove-Item -LiteralPath $target -ErrorAction Stop
                            $removedFixtures++
                        }
                    } catch {
                        $cleanupFailures += "$($target): $($_.Exception.Message)"
                    }
                }
                Write-Output "Test fixtures removed: $removedFixtures"
                if ($cleanupFailures.Count -gt 0) {
                    throw ("Test fixture cleanup failed: " + ($cleanupFailures -join '; '))
                }
            }
        }
    }

    # Compact diagnostics; familiar families are not a pass/fail allowlist.
    $log = Get-Item "$data\logs\error.log" -ErrorAction SilentlyContinue
    if (-not $log -or $log.LastWriteTimeUtc -lt $startedAt) {
        Write-Output 'Engine diagnostics missing or stale'
        return
    }
    $entries = @(
        $entry = $null
        foreach ($line in (Get-Content -LiteralPath $log.FullName -Encoding UTF8)) {
            if ($line -match '^\[[^\]]+\]\[(?<source>[^\]]+)\]:\s*(?<message>.*)$') {
                if ($entry) { $entry }
                $entry = [PSCustomObject]@{ Source = $Matches.source; Message = $Matches.message; Detail = @() }
            } elseif ($entry -and $line.Trim()) {
                $entry.Detail += $line
            }
        }
        if ($entry) { $entry }
    )
    $diagnostics = foreach ($entry in $entries) {
        $category = switch -Regex ($entry.Source) {
            '^pdx_entity\.cpp:408$' { if ($entry.Message -match "^Couldn't find particle system '") { 'Particles (known family)' } else { 'Other' }; break }
            '^jomini_effect\.cpp:1140$' { if ($entry.Message -match "^Variable 'hr_test_[^']+' is set but is never used") { 'Unused HR test variables' } elseif ($entry.Message -match "^Variable 'ottoman_grand_collapse' is set but is never used") { 'Unused vanilla variable' } else { 'Other' }; break }
            '^jomini_eventmanager\.cpp:376$' { if ($entry.Message -match '^Event hr_spike\.\d+ is orphaned$') { 'Orphan HR spike events' } else { 'Other' }; break }
            '^travel_network_definition\.cpp:371$' { if ($entry.Message -match '^State Region STATE_PANAMA, port hub province xD0EF40 does not contain the port spline anchor, which lies in province x8A8A20$') { 'Panama port anchor' } else { 'Other' }; break }
            default { 'Other' }
        }
        [PSCustomObject]@{ Category = $category; Source = $entry.Source; Message = $entry.Message; Detail = $entry.Detail }
    }
    Write-Output "Diagnostics (current error.log): $($entries.Count)"
    $diagnostics | Group-Object Category | Sort-Object Count -Descending | ForEach-Object {
        Write-Output "  $($_.Name): $($_.Count)"
    }
    $other = @($diagnostics | Where-Object Category -eq 'Other')
    if ($other.Count) {
        Write-Output '=== Unclassified diagnostics (first 10) ==='
        $other | Select-Object -First 10 | ForEach-Object {
            Write-Output "[$($_.Source)] $($_.Message)"
            $_.Detail | Write-Output
        }
        if ($other.Count -gt 10) { Write-Output "Additional unclassified entries: $($other.Count - 10)" }
    }
    if ($Full) {
        Write-Output '=== Full current error.log ==='
        Get-Content -LiteralPath $log.FullName -Encoding UTF8
    }
    if ($report) { Write-Output "XML: $($report.Name)" }
}
