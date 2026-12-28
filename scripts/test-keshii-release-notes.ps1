$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/tools/releases.ps1"

function Assert-Notes([bool]$Condition, [string]$Message) {
    if (-not $Condition) { throw $Message }
}

$root = Join-Path ([IO.Path]::GetTempPath()) ('keshii-notes-fixture-' + [guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($root)
$Paths = @{ Repo = $root }
try {
    $null = Invoke-KeshiiGit @('init', '-q', '-b', 'main')
    $null = Invoke-KeshiiGit @('config', 'user.name', 'Release Notes Fixture')
    $null = Invoke-KeshiiGit @('config', 'user.email', 'fixture@example.invalid')
    $null = Invoke-KeshiiGit @('config', 'commit.gpgsign', 'false')
    $null = Invoke-KeshiiGit @('config', 'tag.gpgsign', 'false')

    function Add-FixtureCommit([string]$File, [string]$Title, [string]$Trailer = '') {
        $path = Join-Path $root $File
        [void][IO.Directory]::CreateDirectory((Split-Path $path -Parent))
        [IO.File]::WriteAllText($path, $Title + "`n", [Text.UTF8Encoding]::new($false))
        $null = Invoke-KeshiiGit @('add', '--', $File)
        $arguments = @('commit', '-q', '-m', $Title)
        if ($Trailer) { $arguments += @('-m', $Trailer) }
        $null = Invoke-KeshiiGit $arguments
        Invoke-KeshiiGit @('rev-parse', 'HEAD')
    }

    $integrated = Add-FixtureCommit 'integrated.txt' 'fix(ui): integrated contribution (#100)'
    $null = Invoke-KeshiiGit @('switch', '-q', '-c', 'distribution')
    $existing = Add-FixtureCommit 'crates/viewer/src/existing.rs' 'feat(ui): existing independent feature'
    $null = Invoke-KeshiiGit @('tag', 'v0.9.1-Keshii')
    $null = Invoke-KeshiiGit @('switch', '-q', 'main')
    $script:fixtureUpstreamCommit = Add-FixtureCommit 'upstream.txt' 'fix(ui): official upstream improvement (#101)'
    $upstreamDocs = Add-FixtureCommit 'docs.txt' 'docs(tooling): internal documentation (#102)'
    $null = Invoke-KeshiiGit @('switch', '-q', '-c', 'source')
    $new = Add-FixtureCommit 'crates/viewer/src/new.rs' 'fix(chat): new independent feature'
    $null = Invoke-KeshiiGit @('switch', '-q', 'distribution')
    $null = Invoke-KeshiiGit @('merge', '-q', '--no-edit', $upstreamDocs)
    $null = Invoke-KeshiiGit @('cherry-pick', $new)
    $copy = Invoke-KeshiiGit @('rev-parse', 'HEAD')
    Assert-Notes ($copy -ne $new) 'The new contribution must be a distinct cherry-picked commit.'
    $null = Add-FixtureCommit 'TASKS.md' 'Record PR reference and clarify validation date' 'Keshii-Upstream-PR: 200'
    $null = Add-FixtureCommit 'docs/TESTING.md' 'Record inventory search validation'
    $null = Add-FixtureCommit 'crates/viewer/src/new_tests.rs' 'Add regression coverage' 'Keshii-Upstream-PR: 200'
    $null = Add-FixtureCommit 'crates/viewer/src/followup.rs' 'Address review findings' 'Keshii-Upstream-PR: 201'
    $null = Add-FixtureCommit 'crates/viewer/src/resolved.rs' 'Conflict-resolved contribution' 'Keshii-Upstream-PR: 203'
    $null = Add-FixtureCommit 'crates/viewer/src/private.rs' 'Internal implementation title' 'Keshii-Release-Note: Improved private viewer behaviour'
    $null = Add-FixtureCommit 'internal.txt' 'docs(tooling): private housekeeping'
    $target = Add-FixtureCommit 'release.txt' 'Support signed releases'
    $null = Invoke-KeshiiGit @('tag', 'v0.9.2-Keshii')
    $null = Invoke-KeshiiGit @('tag', 'v0.9.9-beta.1-Keshii')
    $null = Invoke-KeshiiGit @('switch', '-q', 'main')
    $future = Add-FixtureCommit 'future.txt' 'fix(ui): future upstream contribution (#103)'
    $null = Invoke-KeshiiGit @('update-ref', 'refs/remotes/origin/main', $future)
    $null = Invoke-KeshiiGit @('switch', '-q', 'distribution')

    $own = @(
        @{ number = 100; title = 'fix(ui): integrated contribution'; state = 'MERGED'; mergeCommit = @{ oid = $integrated }; commits = @() },
        @{ number = 200; title = 'feat(ui): existing independent feature'; state = 'OPEN'; commits = @(@{ oid = $existing }) },
        @{ number = 201; title = 'fix(chat): new independent feature'; state = 'OPEN'; commits = @(@{ oid = $new }) },
        @{ number = 202; title = 'feat(ui): unincorporated open PR'; state = 'OPEN'; commits = @() },
        @{ number = 203; title = 'fix(ui): conflict-resolved viewer improvement'; state = 'OPEN'; commits = @() },
        @{ number = 103; title = 'fix(ui): future upstream contribution'; state = 'MERGED'; mergeCommit = @{ oid = $future }; commits = @() }
    )
    function Invoke-KeshiiGit([string[]]$Arguments) {
        if ($Arguments[0] -eq 'fetch') { return }
        $result = @(git -C $Paths.Repo @Arguments)
        if ($LASTEXITCODE -ne 0) { throw "Fixture Git failure: $Arguments" }
        $result
    }
    function Invoke-KeshiiGh([string[]]$Arguments) {
        if ($Arguments[0] -eq 'api' -and $Arguments[1] -eq 'graphql') {
            Assert-Notes ($Arguments -contains 'owner=Aurora-Viewer' -and $Arguments -contains 'name=Aurora-Viewer') 'Upstream metadata must come from the upstream repository.'
            if ($Arguments[-1] -match 'commits\(first: 100\)') {
                $repository = @{}
                foreach ($entry in $own) {
                    Assert-Notes ($Arguments[-1] -match "p$($entry.number): pullRequest") 'Every contribution must have its commits queried.'
                    $repository["p$($entry.number)"] = @{
                        number = $entry.number
                        commits = @{
                            nodes = @($entry.commits | ForEach-Object { @{ commit = $_ } })
                            pageInfo = @{ hasNextPage = $false; endCursor = $null }
                        }
                    }
                }
                @{ data = @{ repository = $repository } } | ConvertTo-Json -Depth 10 -Compress
                return
            }
            Assert-Notes ($Arguments[-1] -match 'p101: pullRequest\(number: 101\)') 'The included upstream PR must be queried.'
            @{ data = @{ repository = @{ p101 = @{ number = 101; title = 'Official upstream improvement'; state = 'MERGED'; author = @{ login = 'fixture-contributor'; __typename = 'User' }; mergeCommit = @{ oid = $script:fixtureUpstreamCommit } } } } } | ConvertTo-Json -Depth 8 -Compress
        } elseif ($Arguments[0] -eq 'api') {
            Assert-Notes ($Arguments -contains 'repos/etherealkeshii/Aurora-Viewer/releases?per_page=100') 'Published releases must come from the fork.'
            "v0.9.2-Keshii`t2026-12-03T00:00:00Z"
            "assets-1`t2026-12-02T00:00:00Z"
            "v0.9.1-Keshii`t2026-12-01T00:00:00Z"
        } elseif ($Arguments[0] -eq 'pr' -and $Arguments[1] -eq 'list') {
            Assert-Notes ($Arguments -contains 'Aurora-Viewer/Aurora-Viewer') 'Contributions must be queried upstream.'
            Assert-Notes ($Arguments[-1] -notmatch '(?:^|,)commits(?:,|$)') 'The PR list must not request nested commits and authors.'
            ConvertTo-Json -InputObject $own -Depth 8 -Compress
        } else { throw "Unexpected GitHub call: $Arguments" }
    }

    $context = Get-ReleaseContext @{ Slug = 'etherealkeshii/Aurora-Viewer' } $target 'v0.9.2-Keshii' '2026-12-03T00:00:00Z'
    Assert-Notes ($context.Last.Tag -eq 'v0.9.1-Keshii') 'The previous published version must win over failed tags and asset releases.'
    Assert-Notes ($context.PolicyBaseTag -eq 'v0.9.9-beta.1-Keshii') 'The policy baseline must remain independent of the notes baseline.'
    Assert-Notes ($context.Included.Count -eq 3 -and ($context.Included -join ' ') -match '#200' -and ($context.Included -join ' ') -match '#201' -and ($context.Included -join ' ') -match '#203') 'Direct, cherry-picked and explicitly mapped contributions must all be recognised.'
    $newText = $context.New -join "`n"
    Assert-Notes ($context.New.Count -eq 3) "Expected three substantive improvements: $newText"
    Assert-Notes ([regex]::Matches($newText, '\[#201\]').Count -eq 1) 'Multiple commits for one PR must produce exactly one entry.'
    Assert-Notes ($newText -match '#203') 'Conflict-resolved changes must retain their PR association.'
    Assert-Notes ($newText -match 'Improved private viewer behaviour') 'Explicit independent release descriptions must be retained.'
    Assert-Notes ($newText -notmatch '#200|housekeeping|Record PR reference|Record inventory search validation|Support signed releases|Add regression coverage|Address review findings|Internal implementation title') 'Administrative commits and raw implementation titles must not appear.'
    Assert-Notes ($context.Integrated.Count -eq 1 -and $context.Integrated[0] -match '#100') 'An upstream merge after the packaged revision must not be called integrated.'
    Assert-Notes ($context.Upstream.Count -eq 1 -and $context.Upstream[0] -match '#101.*@fixture-contributor') "Unexpected upstream notes: $($context.Upstream -join ' | ')"
    $historical = Get-KeshiiIncludedPrs @(@{ number = 5372; title = 'Inventory'; commits = @() }) @(@{ Sha = '5988475480000000000000000000000000000000'; Subject = 'Inventory' })
    Assert-Notes ($historical.Values.Count -eq 1 -and ($historical.Values | Select-Object -First 1).number -eq 5372) 'The previously conflict-resolved inventory copy must be recognised.'

    $policy = @{ minimum_supported_version = '0.9.1'; grace_hours = 168; cache_invalidation_before = $null; settings_reset_before = $null }
    $notes = Get-KeshiiReleaseNotes 'v0.9.2-Keshii' $context $policy -Date ([datetime]'2026-12-03') -Published
    foreach ($part in '## Included viewer features', '## Integrated upstream contributions', '## Latest upstream improvements', '## Downloads', '## Installation', '## Release policy', '@etherealkeshii', 'seven days (168 hours)', 'v0.9.1-Keshii...v0.9.2-Keshii', '**Released:** 3 December 2026') {
        Assert-Notes ($notes.Contains($part)) "Missing release note text: $part"
    }
    Assert-Notes ($notes -notmatch '\b[0-9a-f]{7,40}\b|fix\(ui\):|unincorporated open PR|future upstream contribution') 'No raw commit hashes, raw conventional prefixes or unshipped changes.'
    Assert-Notes ([regex]::Matches($notes, '<!-- KESHII_BUILD_VERIFICATION -->').Count -eq 1) 'Build verification must be added once by CI.'
    $policy.grace_hours = 12
    Assert-Notes ((Get-KeshiiPolicyNotes $policy) -match '12 hours' -and (Get-KeshiiPolicyNotes $policy) -notmatch 'seven days') 'Do not advertise seven days unless that is the selected policy.'
    $policy.grace_hours = 0
    Assert-Notes ((Get-KeshiiPolicyNotes $policy) -match 'must update before signing in') 'Immediate update requirements must be described accurately.'
    $policy.minimum_supported_version = $null
    Assert-Notes ((Get-KeshiiPolicyNotes $policy) -match 'Updates are optional') 'No minimum must not be described as mandatory expiry.'
    $unknown = Add-FixtureCommit 'crates/viewer/src/unknown.rs' 'Unclassified runtime change'
    $rejected = $false
    try {
        $null = Get-ReleaseContext @{ Slug = 'etherealkeshii/Aurora-Viewer' } $unknown 'v0.9.2-Keshii' '2026-12-03T00:00:00Z'
    } catch {
        if ($_.Exception.Message -notmatch 'Unclassified viewer change') { throw }
        $rejected = $true
    }
    Assert-Notes $rejected 'An unexplained runtime change must block automatic release-note generation.'
    Write-Host 'Keshii release notes fixture passed.'
} finally {
    Remove-Item -LiteralPath $root -Recurse -Force
}
