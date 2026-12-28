# Aurora Tools: manage the GitHub releases — create one (a SemVer tag on the
# latest main: the Release workflow builds and publishes it) or delete one
# (dot-sourced by aurora-tools.ps1). Needs write access to the repository.
# $DryRun (aurora-tools.ps1 -DryRun) prints the GitHub writes instead.

# gh's JSON output as objects, one per array item: Windows PowerShell 5.1
# passes a whole JSON array down the pipeline as a single object, so
# @(gh … | ConvertFrom-Json) would count 1. Writing out the assigned value
# enumerates it.
function Invoke-GhJson([string[]]$Arguments) {
    $json = gh @Arguments 2>$null
    if ($LASTEXITCODE -ne 0 -or -not $json) { return }
    $items = ($json -join "`n") | ConvertFrom-Json
    $items
}

function Test-ReleaseRights($Repo) {
    if ($Repo.Slug -cne 'etherealkeshii/Aurora-Viewer') { return $false }
    $actor = gh api user --jq .login 2>$null
    if ($LASTEXITCODE -ne 0 -or $actor -cne 'etherealkeshii') { return $false }
    $perm = gh api "repos/$($Repo.Slug)" --jq '.permissions' 2>$null | ConvertFrom-Json
    [bool]($perm -and $perm.admin)
}

function Get-ReleaseList($Repo) {
    @(Invoke-GhJson @('release', 'list', '-R', $Repo.Slug, '--limit', '30', '--json', 'tagName,name,isPrerelease,isLatest,isDraft,publishedAt'))
}

# A version tag: vMAJOR.MINOR.PATCH, optionally -suffix (a pre-release).
function ConvertTo-Version([string]$Tag) {
    if ($Tag -match '^v?(\d+)\.(\d+)\.(\d+)(-[0-9A-Za-z.-]+)?$') {
        [pscustomobject]@{ Major = [int]$Matches[1]; Minor = [int]$Matches[2]; Patch = [int]$Matches[3]; Suffix = $Matches[4] }
    }
}

function Invoke-KeshiiGit([string[]]$Arguments) {
    $result = @(git -C $Paths.Repo @Arguments)
    if ($LASTEXITCODE -ne 0) { throw "Git failed: $($Arguments -join ' ')" }
    $result
}

function Invoke-KeshiiGh([string[]]$Arguments) {
    $result = @(gh @Arguments)
    if ($LASTEXITCODE -ne 0) { throw "GitHub query failed: $($Arguments -join ' ')" }
    $result
}

function Test-KeshiiAncestor([string]$Ancestor, [string]$Commit) {
    git -C $Paths.Repo merge-base --is-ancestor $Ancestor $Commit
    if ($LASTEXITCODE -gt 1) { throw "Could not check ancestry of $Ancestor." }
    $LASTEXITCODE -eq 0
}

function Get-KeshiiPublishedBase($Releases, [string]$Commit, [string]$ExcludeTag, $Before) {
    $candidates = @($Releases | Where-Object {
        -not $_.isDraft -and $_.publishedAt -and $_.tagName -cne $ExcludeTag -and
        $_.tagName -cmatch '^v[0-9]+\.[0-9]+\.[0-9]+(?:-[0-9A-Za-z.-]+)?-Keshii$' -and
        (-not $Before -or [datetimeoffset]$_.publishedAt -lt [datetimeoffset]$Before)
    } | Sort-Object { [datetimeoffset]$_.publishedAt } -Descending)
    foreach ($release in $candidates) {
        $base = Invoke-KeshiiGit @('rev-parse', '--verify', "$($release.tagName)^{commit}")
        if (Test-KeshiiAncestor $base $Commit) {
            return [pscustomobject]@{ Tag = $release.tagName; Commit = $base; PublishedAt = $release.publishedAt }
        }
    }
}

function Get-KeshiiPolicyBase {
    # Preserve the existing policy inheritance independently of the changelog.
    $last = Invoke-KeshiiGit @('tag', '--list', 'v*') | ForEach-Object {
        $v = ConvertTo-Version $_
        if ($v -and $_ -cmatch '-Keshii$') { [pscustomobject]@{ Tag = $_; V = $v } }
    } | Sort-Object { $_.V.Major }, { $_.V.Minor }, { $_.V.Patch }, { $_.Tag } | Select-Object -Last 1
    if ($last) { $last.Tag }
}

function Get-KeshiiCommitRows([string]$Range) {
    foreach ($line in @(Invoke-KeshiiGit @('log', '--no-merges', '--format=%H%x09%s', $Range))) {
        $parts = $line -split "`t", 2
        if ($parts.Count -ne 2 -or $parts[0] -notmatch '^[0-9a-f]{40}$') { throw 'Malformed Git history.' }
        [pscustomobject]@{ Sha = $parts[0]; Subject = $parts[1] }
    }
}

function ConvertTo-KeshiiNoteText([string]$Subject) {
    $text = $Subject -replace '^(?:feat|fix|perf|docs|test|ci|chore|refactor|style|build|revert)(?:\([^)]*\))?!?:\s*', '' -replace '\s+\((?:Aurora-Viewer)?#\d+\)$', ''
    $text = ($text -replace '\s+', ' ').Trim()
    if (-not $text) { throw 'Empty release-note title.' }
    $text = $text.Substring(0, 1).ToUpperInvariant() + $text.Substring(1)
    $text.Replace('&', '&amp;').Replace('<', '&lt;').Replace('>', '&gt;').Replace('[', '\[').Replace(']', '\]').Replace('@', '&#64;').Replace('`', '\`')
}

function Test-KeshiiUserFacing([string]$Subject) {
    $Subject -notmatch '^(?:docs|test|ci|chore|refactor|style)(?:\([^)]*\))?!?:' -and
    $Subject -notmatch '^(?:docs|fix|feat|chore|test|ci|refactor)\(tooling\):'
}

function Test-KeshiiViewerChange([string]$Sha) {
    $files = @(Invoke-KeshiiGit @('diff-tree', '--root', '--no-commit-id', '--name-only', '-r', $Sha))
    $runtime = @($files | Where-Object {
        $_ -match '^crates/' -and
        $_ -notmatch '(^|/)(tests?|benches|fixtures|testdata|examples)(/|$)' -and
        $_ -notmatch '(^|/)(tests?|test_[^/]+|[^/]+_tests?)\.rs$' -and
        $_ -notmatch '\.md$'
    })
    $runtime.Count -gt 0
}

function Get-KeshiiCommitTrailer([string]$Sha, [string]$Key) {
    Invoke-KeshiiGit @('show', '-s', "--format=%(trailers:key=$Key,valueonly,unfold)", $Sha) |
        ForEach-Object { $_.Trim() } |
        Where-Object { $_ }
}

function Get-KeshiiPrLine($Pr) {
    $descriptions = @{
        4461 = 'Automatic closure of the notification panel when the final notification is dismissed'
        4488 = 'Option to hide the editing beam'
        4556 = 'Silent dropdown and context menu navigation'
        4651 = 'Configurable avatar rotation thresholds'
        4694 = 'Correct macOS Option key labelling with the ⌥ symbol'
        4823 = 'Clickable People location pins'
        4835 = 'Consistent American English spelling in the canonical English catalogue'
        4962 = 'Independently selectable American, British and Australian English, with automatic system locale detection'
        5026 = 'Batch outfit photography remains accessible after completion'
        5084 = 'Three-quarter outfit portraits: a fourth framing option for individual and batch capture'
        5110 = 'Session controls in the root menu and optional quit confirmation'
        5202 = 'Conversation text no longer overflows into the sidebar'
        5204 = 'Colour emoji are preserved when copying profile text'
        5213 = 'Restored relevance ranking for Places search results'
        5268 = 'Continuous, rate-controlled object contents transfers with confirmation of item arrivals, interruption handling and clear timeout feedback'
        5367 = 'Folder creation in the Legacy Places Landmarks tab'
        5372 = 'Legacy Places inventory management: cut, copy, paste, rename and delete'
        5379 = 'Spelling suggestions and standard text-editing actions in the standalone Local Chat bar'
        5446 = 'Colour emoji in scripted dialog messages and buttons'
        5557 = 'Immediate foreground placement of user-activated windows, including profile photo previews'
        5734 = 'Preservation of local instant message history when server-side conversation archives are incomplete'
        5748 = 'Restored inventory thumbnail drag and drop and clipboard operations'
        6084 = 'Independently configurable Now Playing text colour in Local Chat'
        6119 = 'Correct handling of whitespace in inventory name searches'
        6123 = 'Confirmation before taking locked objects into inventory'
        6136 = 'Correct conversion of consecutive emoji shortcodes'
        6235 = 'Accurate instant message receipt timestamps following grid clock refinement'
        6240 = 'Dedicated context menus for web hyperlinks in chat'
        6247 = 'Preservation of command-line login requests during startup update checks'
        6252 = 'Correct whitespace alignment in floating text'
        6258 = 'Restoration of retained photo mode camera framing'
        6260 = 'Environment dropdowns use the available horizontal space'
        6275 = 'Moderator badges on your own group chat messages'
        6859 = 'Audio streams continue playing when their sample rate changes'
        7014 = 'Speakers worn by blocked residents are silenced'
        7443 = 'Restored drag and drop of text and attachments within notecards'
        7482 = 'Group leave confirmation displays the current fee to rejoin'
    }
    $number = [int]$Pr.number
    $text = if ($descriptions.ContainsKey($number)) { $descriptions[$number] } else { ConvertTo-KeshiiNoteText $Pr.title }
    $credit = if ($number -eq 6240) { ' Additional regression testing contributed by @Diviniity.' } else { '' }
    "- $text ([#$number](https://github.com/Aurora-Viewer/Aurora-Viewer/pull/$number)).$credit"
}

function Get-KeshiiPatchId([string]$Sha) {
    git -C $Paths.Repo cat-file -e "${Sha}^{commit}" 2>$null
    if ($LASTEXITCODE -ne 0) { return }
    $diff = @(Invoke-KeshiiGit @('show', '--format=', '--no-color', '--no-ext-diff', '--no-textconv', '--binary', $Sha))
    $OutputEncoding = [Text.UTF8Encoding]::new($false)
    $id = @($diff | git -C $Paths.Repo patch-id --stable)
    if ($LASTEXITCODE -ne 0) { throw 'Could not compare patch identities.' }
    if ($id.Count -eq 1) { ($id[0] -split '\s+')[0] }
}

function Get-KeshiiIncludedPrs($OwnPrs, $ForkRows) {
    # Copies already shipped before cherry-pick -x was used, including the
    # manually resolved Legacy Places inventory change. Match by identity,
    # never by a similar title or by the current state of a PR alone.
    $historicalCopies = @{
        '657e4a55a' = 4823; '736925364' = 5084; 'eb08c6bd2' = 5110
        'abd250fb8' = 5268; 'bf4d8a074' = 5367; '598847548' = 5372
        '0e2fd1fbe' = 5379; '0e3a12bf6' = 5446; '4adaccdd7' = 5557
        '10eaba0c5' = 5734; '2dd3172f3' = 5748
        '9a75b10fb' = 6084
        'd44261bdb' = 5268; '12af91a7b' = 5268
        '550ac037d' = 5268; 'f06b61845' = 5268
        'ec72faec0' = 5268
        'e3abb4c25a541f926e84cdc9f76fa086cef36792' = 5268
        '4e837a8ae1145b8a6032fbcebea775985aa8dfd0' = 5268
        '0bb938bd7f37b52bd5b1da7a01b3d9762c7516b2' = 6260
        'c7bcb2e1932786bf7c8c93e3762fe8d7b1d96b9d' = 6258
        '9eae2381cd74137315fd58e81311aa4f859e7ae4' = 6252
        '22efb2d757157f8cb66ef828ac17fa267402e83a' = 6247
        'fcad2fd20929f46130a06f0728bef529a7d39e5e' = 6240
        'fb60fac45f7a2d50650ddbabccf1b15483d6b020' = 6240
        'f740d6d15b14492f5400bab852e3e53c453e5029' = 6235
        'e433ed0687dd6389d1d72504c989d0993014a1fe' = 6123
        'd95077cd081065df6e99850a8994c46bd39d933f' = 6119
        '0592afac5a57c7023ddc69e02ec1feb63c74c15e' = 5557
        'e8edbb11f' = 7014; '48d6779b2' = 7014
        '509bb541f' = 7443
    }
    $bySource = @{}
    $byPatch = @{}
    foreach ($pr in $OwnPrs) {
        foreach ($c in @($pr.commits)) {
            if (-not $c.oid) { continue }
            $bySource[$c.oid] = $pr
        }
    }
    $result = @{}
    $unmatched = @()
    foreach ($row in $ForkRows) {
        $number = $null
        foreach ($prefix in $historicalCopies.Keys) {
            if ($row.Sha.StartsWith($prefix, [StringComparison]::Ordinal)) { $number = $historicalCopies[$prefix]; break }
        }
        $pr = $null
        if ($number) {
            $pr = $OwnPrs | Where-Object { $_.number -eq $number } | Select-Object -First 1
            if (-not $pr) { throw "Missing metadata for included PR #$number." }
        } elseif ($bySource.ContainsKey($row.Sha)) {
            $pr = $bySource[$row.Sha]
        } else {
            $provenance = @(Get-KeshiiCommitTrailer $row.Sha 'Keshii-Upstream-PR')
            if ($provenance.Count) {
                if ($provenance.Count -ne 1 -or $provenance[0] -notmatch '^[1-9][0-9]*$') {
                    throw "Invalid upstream PR provenance on $($row.Sha)."
                }
                $number = [int]$provenance[0]
                $pr = $OwnPrs | Where-Object { $_.number -eq $number } | Select-Object -First 1
                if (-not $pr) { throw "Missing upstream PR metadata for #$number." }
            } else {
                $body = (Invoke-KeshiiGit @('show', '-s', '--format=%b', $row.Sha)) -join "`n"
                if ($body -match '\(cherry picked from commit ([0-9a-f]{40})\)' -and $bySource.ContainsKey($Matches[1])) {
                    $pr = $bySource[$Matches[1]]
                }
            }
        }
        if ($pr) { $result[$row.Sha] = $pr } else { $unmatched += $row }
    }
    # Also recognise unchanged cherry-picks without a provenance trailer.
    # An amended/conflict-resolved copy should use cherry-pick -x.
    if ($unmatched.Count) {
        foreach ($oid in $bySource.Keys) {
            $pr = $bySource[$oid]
            $id = Get-KeshiiPatchId $oid
            if ($id) {
                if ($byPatch.ContainsKey($id) -and $byPatch[$id].number -ne $pr.number) { $byPatch[$id] = $null }
                elseif (-not $byPatch.ContainsKey($id)) { $byPatch[$id] = $pr }
            }
        }
        foreach ($row in $unmatched) {
            $id = Get-KeshiiPatchId $row.Sha
            if ($id -and $byPatch.ContainsKey($id) -and $byPatch[$id]) { $result[$row.Sha] = $byPatch[$id] }
        }
    }
    return $result
}

# Fetch the exact PR numbers from the included upstream history, in bounded
# GraphQL batches rather than one gh process per commit.
function Get-KeshiiUpstreamPrs([int[]]$Numbers, [switch]$CommitOids) {
    $numbers = @($Numbers | Sort-Object -Unique)
    $result = @{}
    $batchSize = 40
    $label = if ($CommitOids) { 'Keshii contribution commits' } else { 'upstream PR metadata' }
    $selection = if ($CommitOids) {
        'number commits(first: 100) { nodes { commit { oid } } pageInfo { hasNextPage endCursor } }'
    } else {
        'number title state mergeCommit { oid } author { login __typename }'
    }
    for ($start = 0; $start -lt $numbers.Count; $start += $batchSize) {
        $end = [Math]::Min($start + $batchSize, $numbers.Count)
        Write-Host "  Reading $label ($($start + 1)-$end of $($numbers.Count))..."
        $fields = @(for ($i = $start; $i -lt $end; $i++) {
            $number = $numbers[$i]
            "p${number}: pullRequest(number: $number) { $selection }"
        })
        $query = 'query($owner: String!, $name: String!) { repository(owner: $owner, name: $name) { ' + ($fields -join ' ') + ' } }'
        $raw = (Invoke-KeshiiGh @('api', 'graphql', '-f', 'owner=Aurora-Viewer', '-f', 'name=Aurora-Viewer', '-f', "query=$query")) -join "`n"
        $response = $raw | ConvertFrom-Json
        if ($response.errors -or -not $response.data.repository) { throw 'Could not retrieve upstream PR metadata.' }
        for ($i = $start; $i -lt $end; $i++) {
            $number = $numbers[$i]
            $property = $response.data.repository.PSObject.Properties["p$number"]
            $pr = if ($property) { $property.Value }
            if (-not $pr -or $pr.number -ne $number) { throw "Missing metadata for upstream PR #$number." }
            if ($CommitOids) {
                $connection = $pr.commits
                if (-not $connection -or -not $connection.pageInfo) { throw "Missing commit history for PR #$number." }
                $commits = @($connection.nodes | ForEach-Object { $_.commit })
                while ($connection.pageInfo.hasNextPage) {
                    $cursor = $connection.pageInfo.endCursor
                    if (-not $cursor) { throw "Missing commit cursor for PR #$number." }
                    $nextQuery = 'query($owner: String!, $name: String!, $number: Int!, $cursor: String!) { repository(owner: $owner, name: $name) { pullRequest(number: $number) { commits(first: 100, after: $cursor) { nodes { commit { oid } } pageInfo { hasNextPage endCursor } } } } }'
                    $nextRaw = (Invoke-KeshiiGh @('api', 'graphql', '-f', 'owner=Aurora-Viewer', '-f', 'name=Aurora-Viewer', '-F', "number=$number", '-f', "cursor=$cursor", '-f', "query=$nextQuery")) -join "`n"
                    $next = $nextRaw | ConvertFrom-Json
                    $connection = $next.data.repository.pullRequest.commits
                    if ($next.errors -or -not $connection.pageInfo -or $connection.pageInfo.endCursor -eq $cursor) {
                        throw "Could not retrieve the next commit page for PR #$number."
                    }
                    $commits += @($connection.nodes | ForEach-Object { $_.commit })
                }
                $result[$number] = $commits
            } else {
                $result[$number] = $pr
            }
        }
    }
    return $result
}

function Get-ReleaseContext($Repo, [string]$Commit, [string]$ExcludeTag, $Before) {
    if ($Repo.Slug -cne 'etherealkeshii/Aurora-Viewer') { throw 'Unsafe release-notes repository.' }
    Write-Host '  Fetching release history and tags...'
    $null = Invoke-KeshiiGit @('fetch', 'fork', '--tags', '--quiet')
    $null = Invoke-KeshiiGit @('fetch', 'origin', '--tags', '--quiet')
    # The REST pagination includes every published release, not unpublished tags.
    $releaseRows = @(Invoke-KeshiiGh @('api', '--paginate', "repos/$($Repo.Slug)/releases?per_page=100", '--jq', '.[] | select(.draft == false) | [.tag_name, .published_at] | @tsv'))
    $releases = @(foreach ($line in $releaseRows) {
        $parts = $line -split "`t", 2
        if ($parts.Count -ne 2) { throw 'Malformed release history.' }
        [pscustomobject]@{ tagName = $parts[0]; publishedAt = $parts[1]; isDraft = $false }
    })
    $last = Get-KeshiiPublishedBase $releases $Commit $ExcludeTag $Before
    $upstream = Invoke-KeshiiGit @('merge-base', $Commit, 'refs/remotes/origin/main')
    $oldUpstream = if ($last) { Invoke-KeshiiGit @('merge-base', $last.Commit, 'refs/remotes/origin/main') }
    if ($oldUpstream -and -not (Test-KeshiiAncestor $oldUpstream $upstream)) { throw 'The included upstream history is not a forward update.' }
    Write-Host '  Reading Keshii contribution metadata...'
    $ownJson = (Invoke-KeshiiGh @('pr', 'list', '-R', 'Aurora-Viewer/Aurora-Viewer', '--author', 'etherealkeshii', '--state', 'all', '--limit', '1000', '--json', 'number,title,state,mergeCommit')) -join "`n"
    if (-not $ownJson.Trim().StartsWith('[')) { throw 'Malformed PR history.' }
    $ownItems = $ownJson | ConvertFrom-Json
    $ownPrs = @($ownItems | Where-Object { $_ })
    if ($ownPrs.Count -ge 1000) { throw 'PR history exceeded the query limit; release notes need a paginated query.' }
    $commitMetadata = Get-KeshiiUpstreamPrs @($ownPrs | ForEach-Object number) -CommitOids
    foreach ($pr in $ownPrs) {
        $pr | Add-Member -NotePropertyName commits -NotePropertyValue @($commitMetadata[[int]$pr.number]) -Force
    }
    Write-Host '  Classifying contributions in the distribution...'
    $integrated = @($ownPrs | Where-Object { $_.state -eq 'MERGED' -and $_.mergeCommit.oid -and (Test-KeshiiAncestor $_.mergeCommit.oid $upstream) } | Sort-Object number)
    $integratedNumbers = @($integrated | ForEach-Object number)
    $forkRows = @(Get-KeshiiCommitRows "$upstream..$Commit")
    $viewerRows = @($forkRows | Where-Object { Test-KeshiiViewerChange $_.Sha })
    $viewerShas = @{}
    foreach ($row in $viewerRows) { $viewerShas[$row.Sha] = $true }
    $mapped = Get-KeshiiIncludedPrs $ownPrs $viewerRows
    $included = @($mapped.Values | Where-Object { $_.number -notin $integratedNumbers } | Sort-Object number -Unique)
    $new = @()
    $newNumbers = @()
    foreach ($row in $forkRows) {
        if ($last -and (Test-KeshiiAncestor $row.Sha $last.Commit)) { continue }
        if ($mapped.ContainsKey($row.Sha)) {
            $pr = $mapped[$row.Sha]
            if ($pr.number -notin $integratedNumbers -and $pr.number -notin $newNumbers) {
                $new += Get-KeshiiPrLine $pr
                $newNumbers += $pr.number
            }
        } else {
            $explicit = @(Get-KeshiiCommitTrailer $row.Sha 'Keshii-Release-Note')
            if ($explicit.Count -gt 1) {
                throw "Multiple release-note descriptions on $($row.Sha)."
            }
            if ($explicit.Count -eq 1) {
                $description = ConvertTo-KeshiiNoteText $explicit[0]
                $new += "- $($description.TrimEnd('.'))."
            } elseif ($viewerShas.ContainsKey($row.Sha)) {
                throw "Unclassified viewer change $($row.Sha): $($row.Subject). Provide verified PR provenance or an explicit release-note description."
            }
        }
    }
    $latest = @()
    $prs = @()
    $seenPrs = @{}
    if ($oldUpstream -and $oldUpstream -ne $upstream) {
        $upstreamRows = @(Get-KeshiiCommitRows "$oldUpstream..$upstream" | Where-Object { Test-KeshiiUserFacing $_.Subject })
        $numbers = @(foreach ($row in $upstreamRows) {
            if ($row.Subject -match '\((?:Aurora-Viewer)?#(\d+)\)$' -and [int]$Matches[1] -notin $integratedNumbers) {
                [int]$Matches[1]
            }
        })
        $metadata = Get-KeshiiUpstreamPrs $numbers
        foreach ($row in $upstreamRows) {
            if (-not (Test-KeshiiUserFacing $row.Subject)) { continue }
            $text = ConvertTo-KeshiiNoteText $row.Subject
            if ($row.Subject -match '\((?:Aurora-Viewer)?#(\d+)\)$') {
                $number = [int]$Matches[1]
                if ($number -in $integratedNumbers -or $seenPrs.ContainsKey($number)) { continue }
                $pr = $metadata[$number]
                if ($pr.state -eq 'MERGED' -and $pr.mergeCommit.oid -eq $row.Sha) {
                    $credit = if ($pr.author.login -match '^[A-Za-z0-9][A-Za-z0-9-]{0,38}$' -and $pr.author.__typename -ne 'Bot') { " by @$($pr.author.login)" } else { '' }
                    $latest += "- $text ([#$number](https://github.com/Aurora-Viewer/Aurora-Viewer/pull/$number))$credit."
                    $prs += $pr
                    $seenPrs[$number] = $true
                    continue
                }
            }
            $latest += "- $text."
        }
    }
    [pscustomobject]@{
        Last = $last
        PolicyBaseTag = Get-KeshiiPolicyBase
        Prs = @($prs)
        New = @($new)
        Included = @($included | ForEach-Object { Get-KeshiiPrLine $_ })
        Integrated = @($integrated | ForEach-Object { Get-KeshiiPrLine $_ })
        Upstream = @($latest)
    }
}

function Show-ReleaseList($Releases) {
    $tagWidth = [Math]::Max(32, ($Releases | ForEach-Object { $_.tagName.Length + 3 } | Measure-Object -Maximum).Maximum)
    $versionPattern = '^v?[0-9]+\.[0-9]+\.[0-9]+(?:-[0-9A-Za-z.-]+)?-Keshii$'
    Write-Rule ($tagWidth + 76)
    Write-Color ('  ' + 'Tag'.PadRight($tagWidth) + 'Name'.PadRight(40) + 'Published'.PadRight(14) + 'Type') muted
    Write-Rule ($tagWidth + 76)
    if (-not $Releases) { Write-Color '  No release.' muted }
    foreach ($r in $Releases) {
        $kind = if ($r.tagName -cnotmatch $versionPattern) { 'assets (protected)' } elseif ($r.isDraft) { 'draft' } elseif ($r.isPrerelease) { 'pre-release' } elseif ($r.isLatest) { 'latest' } else { 'release' }
        $name = if ($r.name.Length -gt 38) { $r.name.Substring(0, 37) + '…' } else { $r.name }
        Write-Color ('  ' + $r.tagName.PadRight($tagWidth)) violet_light -NoNewline
        Write-Color $name.PadRight(40) ink -NoNewline
        Write-Color ([datetime]$r.publishedAt).ToString('yyyy-MM-dd').PadRight(14) muted -NoNewline
        Write-Color $kind $(if ($kind -eq 'latest') { 'success' } elseif ($kind -like 'assets*') { 'teal' } else { 'muted' })
    }
    Write-Rule ($tagWidth + 76)
}

function Invoke-Releases {
    $repo = [pscustomobject]@{ Slug = 'etherealkeshii/Aurora-Viewer' }
    if (-not $repo) { Write-Color '  GitHub repository not found (remote origin).' danger; Wait-Back; return }
    while ($true) {
        Show-Logo 'Releases'
        Write-Color "  Repository: $($repo.Slug)" muted
        Write-Color '  Reading the releases and your rights on GitHub…' muted_dim
        $releases = Get-ReleaseList $repo
        $rights = Test-ReleaseRights $repo
        if (-not $rights) {
            Show-Logo 'Releases'
            Write-Color "  Repository: $($repo.Slug)" muted
            Show-ReleaseList $releases
            Write-Color '  Your GitHub account has no write access to this repository: creating and deleting are unavailable.' warn
            Wait-Back
            return
        }
        $pick = Show-Menu 'Manage releases' @(
            @{ Key = '1'; Label = 'Create a release'; Hint = 'Keshii version tag on the distribution branch, published by CI' }
            @{ Key = '2'; Label = 'Delete a release'; Hint = 'release and tag, cannot be undone' }
        ) { Show-Logo 'Releases'; Write-Color "  Repository: $($repo.Slug)" muted; Show-ReleaseList $releases }
        switch ($pick.Key) {
            '1' { New-AuroraRelease $repo }
            '2' { Remove-AuroraRelease $repo $releases }
            default { return }
        }
    }
}

function Join-KeshiiNoteSection($Lines, [string]$Empty) {
    if (@($Lines).Count -and $Lines) { $Lines -join "`n" } else { $Empty }
}

function Get-KeshiiPolicyNotes($Policy) {
    if (-not $Policy) { throw 'Release policy is required to prepare accurate release notes.' }
    $minimum = $Policy.minimum_supported_version
    $update = if ($minimum) {
        $hours = if ($null -eq $Policy.grace_hours) { 12 } else { [int]$Policy.grace_hours }
        if ($hours -eq 0) { "Versions below $minimum must update before signing in." }
        else {
            $period = if ($hours -eq 168) { 'seven days (168 hours)' } else { "$hours hours" }
            "Versions below $minimum have a grace period of $period from the first time the installation sees that minimum, after which updating is required to sign in."
        }
    } else { 'Updates are optional under the selected minimum-version policy.' }
    $cache = if ($Policy.cache_invalidation_before) { "The cache is cleared for versions before $($Policy.cache_invalidation_before)." } else { 'The cache is retained.' }
    $settings = if ($Policy.settings_reset_before) { "Settings are reset for versions before $($Policy.settings_reset_before)." } else { 'Settings are retained and migrated automatically where necessary.' }
    "$update`n`n$cache $settings"
}

function Get-KeshiiReleaseNotes($Tag, $Context, $Policy, [datetime]$Date = (Get-Date), [switch]$Published) {
    $version = $Tag.TrimStart('v')
    $dateText = $Date.ToString('d MMMM yyyy', [Globalization.CultureInfo]::GetCultureInfo('en-AU'))
    $dateLabel = if ($Published) { 'Released' } else { 'Prepared' }
    $new = Join-KeshiiNoteSection $Context.New 'No new distribution-specific features or changes in this release.'
    $included = Join-KeshiiNoteSection $Context.Included 'No independently included contributions awaiting upstream integration.'
    $integrated = Join-KeshiiNoteSection $Context.Integrated 'No contributions integrated into the included upstream revision.'
    $upstream = Join-KeshiiNoteSection $Context.Upstream $(if ($Context.Last) { 'No new user-facing upstream changes in this release.' } else { 'Initial distribution; there is no previous published release for comparison.' })
    $policyText = Get-KeshiiPolicyNotes $Policy
    $changelog = if ($Context.Last) { "https://github.com/etherealkeshii/Aurora-Viewer/compare/$($Context.Last.Tag)...$Tag" } else { "https://github.com/etherealkeshii/Aurora-Viewer/commits/$Tag" }
    @"
# Aurora Viewer-Keshii

**Version:** $version

**Platforms:** Windows x64, Linux x64, macOS ARM64

**${dateLabel}:** $dateText

This independent distribution of Aurora Viewer includes my contributions, additional features awaiting upstream integration, and official Aurora Viewer improvements.

## New features and improvements

$new

## Included viewer features

$included

## Integrated upstream contributions

$integrated

## Latest upstream improvements

$upstream

## Downloads

| Platform | Architecture | Package |
|---|---|---|
| Windows | x64 | ZIP |
| Linux | x64 | TAR.GZ |
| macOS | Apple Silicon ARM64 | DMG |

Windows debugging symbols are also available for crash diagnostics. They are not required to run the viewer.

## Installation

### Windows

1. Download the Windows x64 ZIP archive.
2. Extract its complete contents into a directory of your choice.
3. Launch aurora-viewer-Keshii.exe.

### Linux

1. Download the Linux x64 TAR.GZ archive.
2. Extract its complete contents.
3. Launch aurora-viewer-Keshii from the extracted directory.

### macOS

1. Download the macOS ARM64 DMG.
2. Mount the disk image.
3. Copy Aurora Viewer-Keshii.app into your Applications folder.
4. Launch Aurora Viewer-Keshii.

The macOS application is ad-hoc signed but is not Apple-notarised. macOS may require manual approval when launching it for the first time.

## Release policy

This distribution operates under an independent signed release policy.

$policyText

Release package checksums and update metadata are independently signed.

<!-- KESHII_BUILD_VERIFICATION -->

## Disclaimer

This is an independent distribution and is not an official Aurora Viewer release. Features awaiting upstream review may differ from those eventually incorporated into the official viewer.

This software is not provided or supported by Linden Lab, the makers of Second Life.

- [Distribution support](https://github.com/etherealkeshii/Aurora-Viewer/issues)
- [Downloads](https://github.com/etherealkeshii/Aurora-Viewer/releases)
- [Upstream project](https://github.com/Aurora-Viewer/Aurora-Viewer)
- [Upstream privacy information](https://aurora-viewer.org/privacy/)

**Maintained by ケシイ (@etherealkeshii).**

https://keshii.me/

**Full Changelog:** $changelog
"@
}

function Read-KeshiiReleaseNotes($Tag, $Commit, $Context, $Policy) {
    $version = $Tag.TrimStart('v')
    $notes = Get-KeshiiReleaseNotes $Tag $Context $Policy

    $file = Join-Path ([IO.Path]::GetTempPath()) "aurora-release-$version.md"

    try {
        [IO.File]::WriteAllText($file, $notes, [Text.UTF8Encoding]::new($false))

        Show-Logo 'Step 5/5 · Release description'
        Write-Color '  Review and edit the proposed release notes; retain the build verification marker.' ink
        Write-Color "  File: $file" muted

        if ($IsMacOS) {
            & open -t $file
        } elseif ($env:OS -eq 'Windows_NT') {
            & notepad $file
        } else {
            & xdg-open $file
        }

        if (-not (Read-YesNo 'Have you finished editing and saved the release notes?')) {
            return
        }

        $result = [IO.File]::ReadAllText($file).Trim()

        if ([string]::IsNullOrWhiteSpace($result)) {
            throw 'Release notes cannot be empty.'
        }
        if ([regex]::Matches($result, [regex]::Escape('<!-- KESHII_BUILD_VERIFICATION -->')).Count -ne 1) {
            throw 'Release notes must retain exactly one build verification marker.'
        }

        return $result
    } finally {
        Remove-Item -LiteralPath $file -Force -ErrorAction SilentlyContinue
    }
}

function New-AuroraRelease($Repo) {
    Show-Logo 'New release'
    if (-not (Test-ReleaseRights $Repo)) { Write-Color '  Release permission denied.' danger; Wait-Back; return }
    $remote = git -C $Paths.Repo remote get-url --push fork
    if ($remote -notin @('https://github.com/etherealkeshii/Aurora-Viewer.git', 'https://github.com/etherealkeshii/Aurora-Viewer', 'git@github.com:etherealkeshii/Aurora-Viewer.git')) {
        Write-Color '  Unsafe release destination.' danger; Wait-Back; return
    }
    git -C $Paths.Repo fetch fork --quiet
    if ($LASTEXITCODE -ne 0) { Write-Color '  Could not fetch the distribution branch.' danger; Wait-Back; return }
    $commit = git -C $Paths.Repo rev-parse --verify refs/remotes/fork/keshii/distribution
    if ($LASTEXITCODE -ne 0) { Write-Color '  Distribution branch not found.' danger; Wait-Back; return }
    Write-Color "  Distribution commit: $commit" muted
    $ctx = Get-ReleaseContext $Repo $commit
    $summary = "$($ctx.Prs.Count) user-facing upstream PRs"

    $tags = @(git -C $Paths.Repo tag --list)
    if ($LASTEXITCODE -ne 0) {
        throw 'Could not retrieve version tags.'
    }

    $suggested = Get-NextKeshiiBetaTag $tags ([datetime]::UtcNow)

    $stable = git -C $Paths.Repo tag --merged $commit --list 'v*' |
        Where-Object { $_ -cmatch '^v[0-9]+\.[0-9]+\.[0-9]+$' } |
        Sort-Object { [version]($_.Substring(1)) } -Descending |
        Select-Object -First 1

    if ($LASTEXITCODE -ne 0) { throw 'Could not identify the upstream stable release.' }

    $items = @()
    if ($stable -and $tags -cnotcontains "$stable-Keshii") {
        $items += @{ Key = '1'; Label = "$stable-Keshii"; Hint = 'official upstream stable release with Keshii suffix'; Tag = "$stable-Keshii" }
    }
    $items += @{ Key = [string]($items.Count + 1); Label = $suggested; Hint = 'next Aurora beta version with Keshii suffix'; Tag = $suggested }
    $items += @{ Key = 'n'; Label = 'Other number…'; Hint = 'enter the Aurora version number'; Tag = $null }
    $pick = Show-Menu 'Step 1/5 · Which number?' $items {
        Show-Logo 'New release'
        Write-Color "  Last release: $(if ($ctx.Last) { $ctx.Last.Tag } else { 'none' })" muted
        Write-Color "  Upstream PRs included since: $($ctx.Prs.Count) ($summary)" muted
        $limit = if ($Interactive) { [Math]::Max(0, [Math]::Min(12, $Host.UI.RawUI.WindowSize.Height - 17)) } else { 12 }
        foreach ($p in $ctx.Prs | Select-Object -First $limit) {
            $line = "    #$($p.number)".PadRight(10) + "$($p.title)"
            if ($Interactive -and $line.Length -ge $Host.UI.RawUI.WindowSize.Width) { $line = $line.Substring(0, [Math]::Max(0, $Host.UI.RawUI.WindowSize.Width - 2)) + '…' }
            Write-Color $line muted_dim
        }
        if ($ctx.Prs.Count -gt $limit) { Write-Color "    … and $($ctx.Prs.Count - $limit) more" muted_dim }
    }
    if (-not $pick) { return }
    $tag = $pick.Tag
    if (-not $tag) {
        $tag = Read-Text 'Aurora version number (empty: cancel):'
        if (-not $tag) { return }
        if ($tag -notmatch '^v') { $tag = "v$tag" }
        if (-not (ConvertTo-Version $tag)) { Write-Color "  '$tag' is not a SemVer number." danger; Wait-Back; return }
    }
    if ($tag -cnotmatch '-Keshii$') { $tag += '-Keshii' }
    if (git -C $Paths.Repo tag --list $tag) { Write-Color "  The tag $tag already exists." danger; Wait-Back; return }
    $policy = Get-UpdatePolicy -RepoPath $Paths.Repo -Tag $tag -BaseTag $ctx.PolicyBaseTag -Ref $commit
    $policy = Read-ReleaseMaintenance $policy
    if (-not $policy) { return }
    $notes = Read-KeshiiReleaseNotes $tag $commit $ctx $policy
    if (-not $notes) { return }
    Show-Logo 'Confirmation of the release'
    Write-Color "  $tag, from distribution commit $commit." ink
    Write-Color '  Windows, Linux and macOS must all build successfully before publication.' ink
    Write-Color '  The completed release will be marked Latest.' teal
    Write-Color "  Update: $(if ($policy.minimum_supported_version) { 'required for versions before ' + $policy.minimum_supported_version + " ($(Get-GraceText $policy.grace_hours) until they update)" } else { 'optional for every version' })." ink
    Write-Color "  Cache: $(if ($policy.cache_invalidation_before) { 'cleared for versions before ' + $policy.cache_invalidation_before } else { 'kept' })." ink
    Write-Color "  Settings: $(if ($policy.settings_reset_before) { 'reset for versions before ' + $policy.settings_reset_before } else { 'kept and migrated automatically if needed' })." ink
    if (-not (Read-YesNo "Create the release ${tag}?")) { return }

    $message = "Aurora Viewer-Keshii $($tag.TrimStart('v'))`n`nAurora-Update-Policy: $($policy | ConvertTo-Json -Compress -Depth 4)"

    $encodedNotes = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($notes))
    $message += "`n`nKeshii-Release-Notes: $encodedNotes"

    if ($DryRun) {
        Write-Color "  [dry run] tag $tag on $commit with policy: $($policy | ConvertTo-Json -Compress -Depth 4)" teal
        Wait-Back; return
    }
    $tagMessageFile = [IO.Path]::GetTempFileName()
    try {
        [IO.File]::WriteAllText($tagMessageFile, $message, [Text.UTF8Encoding]::new($false))
        git -C $Paths.Repo tag -a $tag $commit -F $tagMessageFile
        $tagExit = $LASTEXITCODE
    } finally {
        Remove-Item -LiteralPath $tagMessageFile -Force
    }
    if ($tagExit -ne 0) { Write-Color '  Could not create the tag.' danger; Wait-Back; return }
    git -C $Paths.Repo push fork "refs/tags/$tag"
    if ($LASTEXITCODE -ne 0) {
        git -C $Paths.Repo tag -d $tag | Out-Null
        Write-Color '  GitHub refused the tag push: nothing was published.' danger; Wait-Back; return
    }
    Write-Color "  Tag $tag pushed. Building and publishing the release…" success
    $id = $null
    for ($i = 0; $i -lt 30 -and -not $id; $i++) {
        Start-Sleep -Seconds 2
        $id = Invoke-GhJson @('run', 'list', '-R', $Repo.Slug, '--workflow', 'Release', '--limit', '5', '--json', 'databaseId,headBranch') |
            Where-Object { $_.headBranch -eq $tag } | Select-Object -First 1 -ExpandProperty databaseId
    }
    if ($id) {
        $conclusion = $null
        $apiFailures = 0
        $lastStatus = $null
        $runUrl = "https://github.com/$($Repo.Slug)/actions/runs/$id"

        Write-Color "  Monitor: $runUrl" teal

        while ($true) {
            $raw = gh run view $id -R $Repo.Slug --json status,conclusion 2>$null
            $queryExit = $LASTEXITCODE
            $run = $null

            if ($queryExit -eq 0) {
                try {
                    $run = $raw | ConvertFrom-Json -ErrorAction Stop
                } catch {
                    $run = $null
                }
            }

            if (-not $run -or -not $run.status) {
                $apiFailures++

                if ($apiFailures -ge 5) {
                    Write-Color '  GitHub monitoring unavailable. Release outcome is unknown.' warn
                    break
                }

                Write-Color '  Temporary GitHub API error. Retrying in 15 seconds.' warn
                Start-Sleep -Seconds 15
                continue
            }

            $apiFailures = 0

            if ($run.status -ne $lastStatus) {
                Write-Color "  Workflow status: $($run.status)" teal
                $lastStatus = $run.status
            }

            if ($run.status -eq 'completed' -and $run.conclusion) {
                $conclusion = $run.conclusion
                break
            }

            Start-Sleep -Seconds 15
        }

        if ($conclusion -eq 'success') {
            $url = gh release view $tag -R $Repo.Slug --json url --jq .url 2>$null

            if ($LASTEXITCODE -eq 0 -and $url) {
                Write-Color "  Release published: $url" success
                if (Read-YesNo 'Open it in the browser?') { Open-External $url }
            } else {
                Write-Color '  Workflow succeeded, but publication could not be independently confirmed.' warn
            }
        } elseif ($conclusion) {
            Write-Color "  Release workflow completed: $conclusion" danger
            Write-Color "  Inspect: $runUrl" warn
        } else {
            Write-Color '  Monitoring stopped. The workflow may still be running.' warn
            Write-Color "  Continue monitoring: $runUrl" teal
        }
    } else {
        Write-Color '  Release workflow not found yet: follow it on GitHub (Actions tab).' warn
    }
    Wait-Back
}

function Remove-AuroraRelease($Repo, $Releases) {
    if (-not (Test-ReleaseRights $Repo)) { Write-Color '  Release permission denied.' danger; Wait-Back; return }
    if (-not $Releases) { Write-Color '  No release to delete.' muted; Wait-Back; return }
    $shortcuts = @(1..9 | ForEach-Object { [string]$_ }) + @(97..122 | ForEach-Object { [string][char]$_ })
    $items = @()
    for ($i = 0; $i -lt $Releases.Count -and $i -lt $shortcuts.Count; $i++) {
        $r = $Releases[$i]
        $items += @{ Key = $shortcuts[$i]; Label = $r.tagName; Hint = $r.name; Release = $r }
    }
    $pick = Show-Menu 'Which release to delete?' $items { Show-Logo 'Delete a release' }
    if (-not $pick) { return }
    $tag = $pick.Release.tagName
    # releases that hold assets (assets-1: the 3D emoji font that older commits download)
    if ($tag -cnotmatch '^v?[0-9]+\.[0-9]+\.[0-9]+(?:-[0-9A-Za-z.-]+)?-Keshii$') {
        Write-Color "  $tag is not a version: it holds files older commits need (the 3D emoji font for assets-1). Protected." warn
        Wait-Back; return
    }
    Write-Host ''
    Write-Color "  Deleting $tag erases the release, its files and the tag, on GitHub and here. This cannot be undone." warn
    $typed = Read-Text "To confirm, type '$tag' (empty: cancel):"
    if ($typed -cne $tag) { Write-Color '  Cancelled: nothing was deleted.' muted; Wait-Back; return }
    if ($DryRun) {
        Write-Color "  [dry run] gh release delete $tag --cleanup-tag --yes ; git tag -d $tag" teal
        Wait-Back; return
    }
    gh release delete $tag -R $Repo.Slug --cleanup-tag --yes
    if ($LASTEXITCODE -eq 0) {
        git -C $Paths.Repo tag -d $tag 2>$null | Out-Null
        Write-Color "  Release $tag deleted." success
    } else {
        Write-Color '  GitHub refused the deletion (see above).' danger
    }
    Wait-Back
}
