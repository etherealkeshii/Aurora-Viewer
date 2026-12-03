param(
    [Parameter(Mandatory = $true)][string]$Tag,
    [Parameter(Mandatory = $true)][string]$OutputFile
)
$ErrorActionPreference = 'Stop'
$Paths = @{ Repo = (Split-Path $PSScriptRoot -Parent) }
. "$PSScriptRoot/tools/releases.ps1"
. "$PSScriptRoot/tools/update-policy.ps1"

if ($Tag -cnotmatch '^v[0-9]+\.[0-9]+\.[0-9]+(?:-[0-9A-Za-z.-]+)?-Keshii$') { throw 'Not a Keshii release tag.' }
$repo = @{ Slug = 'etherealkeshii/Aurora-Viewer' }
$raw = (Invoke-KeshiiGh @('release', 'view', $Tag, '-R', $repo.Slug, '--json', 'tagName,body,publishedAt,isDraft')) -join "`n"
$release = $raw | ConvertFrom-Json
if ($release.isDraft -or -not $release.publishedAt -or $release.tagName -cne $Tag) { throw 'The release is not published.' }
$null = Invoke-KeshiiGit @('fetch', 'fork', '--tags', '--quiet')
$commit = Invoke-KeshiiGit @('rev-parse', '--verify', "${Tag}^{commit}")
$context = Get-ReleaseContext $repo $commit $Tag $release.publishedAt
$policyJson = (Invoke-KeshiiGh @('release', 'download', $Tag, '-R', $repo.Slug, '--pattern', 'aurora-update-policy.json', '--output', '-')) -join "`n"
$policy = $policyJson | ConvertFrom-Json
Assert-UpdatePolicy $policy $Tag.TrimStart('v')

# A description-only repair must not invent verification results. Keep the
# exact verification block from the already published release.
$pattern = '(?ms)^## Build verification\r?\n.*?(?=^## |^<!--|^\*\*Full Changelog|\z)'
$verification = [regex]::Match($release.body, $pattern)
if (-not $verification.Success) { throw 'Existing release has no build verification block; review it manually.' }
$notes = Get-KeshiiReleaseNotes $Tag $context $policy -Date ([datetimeoffset]$release.publishedAt).LocalDateTime -Published
$notes = $notes.Replace('<!-- KESHII_BUILD_VERIFICATION -->', $verification.Value.TrimEnd())
$path = [IO.Path]::GetFullPath($OutputFile)
if (Test-Path -LiteralPath $path) { throw "Output already exists: $path" }
$parent = Split-Path $path -Parent
[void][IO.Directory]::CreateDirectory($parent)
[IO.File]::WriteAllText($path, $notes + "`n", [Text.UTF8Encoding]::new($false))
Write-Host "Release notes prepared for review: $path"
