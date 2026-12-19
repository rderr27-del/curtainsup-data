<#
.SYNOPSIS
  One-time backfill: adds the Broadway productions of the last three years to registry.json, so each theater's page
  in the app has its history (asked Dec 19, 2026).

.DESCRIPTION
  The feed only knows shows from when it started (Dec 2026). Wikipedia's "Broadway theatre" article has listed each
  theater's current production all along, and old revisions keep the same table. This script reads one revision a
  week from -From until today, follows every production through them, and adds the ones that have closed to
  registry.json as closed shows, with their dates, summary, Wikidata id, first preview and Tonys, read the way
  build-feed.ps1 reads them. The builder keeps closed shows forever, so they stay in the feed from then on.

  It reuses build-feed.ps1's own functions (loaded from that file, not copied), so titles get the same ids, cells
  are read the same way and requests are paced the same way (one at a time, a second apart, backing off on 429).
  About 170 requests in all: a few minutes.

  Shows already in the registry are left alone. A production counts as the registry's when it has the same
  article or title and the two runs overlap; an earlier production of the same title gets its own id (title-year),
  as a revival does in the builder.

  Stops with an error, writing nothing, if a revision's table isn't laid out as expected.

  Afterwards run build-feed.ps1 to publish the shows into site/ (it rebuilds from the registry).

.PARAMETER From
  The first week to read (yyyy-MM-dd). Default Dec 1, 2023: three years before the app's first release, plus a
  few weeks.
.PARAMETER EveryDays
  Days between the revisions read. Default 7. A show that both opened and closed between two of them is missed.
.PARAMETER CacheDir
  Where the revisions read are kept, so a rerun doesn't fetch them again. Default: curtainsup-backfill in TEMP.
.PARAMETER DryRun
  Report what would be added without writing registry.json.
#>
param(
    [string]$From = '2023-12-01',
    [int]$EveryDays = 7,
    [switch]$DryRun,
    [string]$CacheDir = (Join-Path $env:TEMP 'curtainsup-backfill')
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

# ── build-feed.ps1's functions and settings ──────────────────────────────────
# Its functions, and the settings above its "Build" section, are loaded from the file itself so the two never drift
# apart. ($TodayDate is left out: it reads the builder's -Today parameter.)
$builderPath = Join-Path $PSScriptRoot 'build-feed.ps1'
$ast = [Management.Automation.Language.Parser]::ParseFile($builderPath, [ref]$null, [ref]$null)
$buildStart = $ast.Extent.Text.IndexOf('# ── Build')
if ($buildStart -lt 0) { throw "build-feed.ps1 has no '# ── Build' section; update this script" }
foreach ($st in $ast.EndBlock.Statements) {
    if ($st.Extent.StartOffset -ge $buildStart) { break }
    if ($st -is [Management.Automation.Language.FunctionDefinitionAst]) {
        . ([scriptblock]::Create($st.Extent.Text))
    } elseif ($st -is [Management.Automation.Language.AssignmentStatementAst] -and $st.Left.Extent.Text -ne '$TodayDate') {
        $Root = $PSScriptRoot   # $PSScriptRoot is this script's folder: the same as the builder's
        . ([scriptblock]::Create($st.Extent.Text))
    }
}
foreach ($name in 'Invoke-Wiki', 'Get-TheaterKey', 'Get-TableRows', 'Read-TitleCell', 'Read-DateCell', 'Read-AddressCell', 'Get-Slug', 'Test-SameShow', 'Get-ArticleInfo', 'Find-FirstPreview', 'Get-TonyWinners', 'Find-Tonys', 'Get-NewYorkToday') {
    if (-not (Get-Command $name -ErrorAction SilentlyContinue)) { throw "build-feed.ps1 no longer has $name; update this script" }
}
foreach ($name in 'RegistryPath', 'UserAgent', 'Api', 'Culture', 'Utf8', 'Months', 'MinCurrentShows', 'MaxPreviewDays') {
    if (-not (Get-Variable $name -ErrorAction SilentlyContinue)) { throw "build-feed.ps1 no longer sets `$$name; update this script" }
}

$TodayDate = Get-NewYorkToday
New-Item -ItemType Directory -Force $CacheDir | Out-Null
$FromDate = [DateTime]::ParseExact($From, 'yyyy-MM-dd', $Culture)
Write-Host "Backfilling Broadway productions from $From to $($TodayDate.ToString('yyyy-MM-dd')), every $EveryDays days"

# ── The revisions to read ────────────────────────────────────────────────────

$all = New-Object System.Collections.Generic.List[object]
$query = @{ action = 'query'; prop = 'revisions'; titles = 'Broadway theatre'; rvlimit = 'max'; rvdir = 'newer'
            rvstart = $FromDate.AddDays(-14).ToString('yyyy-MM-ddT00:00:00Z'); rvprop = 'ids|timestamp' }
while ($true) {
    $r = Invoke-Wiki $query.Clone()
    foreach ($rev in $r.query.pages[0].revisions) {
        $all.Add([pscustomobject]@{ Id = $rev.revid; At = [DateTime]::Parse($rev.timestamp, $Culture, 'AdjustToUniversal') })
    }
    if (-not $r.PSObject.Properties['continue']) { break }
    $query['rvcontinue'] = $r.continue.rvcontinue
}
Write-Host "  $($all.Count) edits in that time"

# For each week, the last revision made by the end of that day (UTC).
$samples = New-Object System.Collections.Generic.List[object]
for ($d = $FromDate; $d -le $TodayDate; $d = $d.AddDays($EveryDays)) {
    $end = $d.AddDays(1)
    $rev = $all | Where-Object { $_.At -lt $end } | Select-Object -Last 1
    if ($rev -and -not ($samples | Where-Object { $_.Id -eq $rev.Id })) {
        $samples.Add([pscustomobject]@{ Id = $rev.Id; Day = $d })
    }
}
Write-Host "  reading $($samples.Count) revisions"

# ── Reading each revision's tables ───────────────────────────────────────────

# The section heading changed spelling over the years ("theatres" in 2023, "theaters" by 2026).
$currentHeadings = '==Broadway theaters and current productions==', '==Broadway theatres and current productions=='

function Get-CurrentRows([string]$text, $sample) {
    $heading = $currentHeadings | Where-Object { $text.Contains($_) } | Select-Object -First 1
    if (-not $heading) { throw "Revision $($sample.Id) ($($sample.Day.ToString('yyyy-MM-dd'))): current productions heading not found" }
    $rows = @(Get-TableRows $text $heading)
    # The columns must be the ones read below: Theater | Address | Capacity | Owner | Current production | Type | Opening | Closing.
    $head = $rows | Where-Object { $_.Count -ge 8 -and $_[0] -match '^Theat(er|re)$' } | Select-Object -First 1
    if (-not $head -or $head[4] -notmatch '(?i)production' -or $head[5] -notmatch '(?i)type' -or $head[6] -notmatch '(?i)open' -or $head[7] -notmatch '(?i)clos') {
        throw "Revision $($sample.Id) ($($sample.Day.ToString('yyyy-MM-dd'))): the current productions table has other columns: $(if ($head) { $head -join ' | ' } else { 'no header row' })"
    }
    return $rows
}

# Theaters renamed since Dec 2023, by their old names (the app lists each house under today's name).
$formerNames = @{ 'american airlines theater' = 'Todd Haimes Theatre' }   # renamed in 2024

# Theater key ("theatre" and "theater" alike, old names as today's) -> latest spelling and address.
$theaterNames = @{}
$theaterAddresses = @{}
function Get-HouseKey([string]$name) {
    $k = Get-TheaterKey $name
    if ($formerNames.ContainsKey($k)) { return Get-TheaterKey $formerNames[$k] }
    return $k
}

# Productions seen in the current table, by theater and title: "booth theater|proof". Each listing replaces the
# dates before it, since editors fix slips within a week or two (a closing a year early, the next show's title
# over the current show's dates); a closing earlier than the opening is a slip and is skipped.
$prods = [ordered]@{}
# Only ever in the upcoming table, by title (reported, not added).
$upcomingOnly = [ordered]@{}

$skipped = 0
$i = 0
foreach ($s in $samples) {
    $i++
    # Old revisions never change, so each is kept on disk: a rerun reads them from there, not from Wikipedia.
    $cached = Join-Path $CacheDir "$($s.Id).txt"
    if (Test-Path $cached) {
        $text = [IO.File]::ReadAllText($cached, $Utf8)
    } else {
        $r = Invoke-Wiki @{ action = 'query'; prop = 'revisions'; revids = [string]$s.Id; rvprop = 'content'; rvslots = 'main' }
        $text = $r.query.pages[0].revisions[0].slots.main.content
        [IO.File]::WriteAllText($cached, $text, $Utf8)
    }
    $rows = Get-CurrentRows $text $s
    $listings = @()
    foreach ($cells in $rows) {
        if ($cells.Count -lt 8 -or $cells[0] -match '^Theat(er|re)$') { continue }
        $theater = Get-PlainText $cells[0]
        if (-not $theater) { continue }
        $title = Read-TitleCell $cells[4]
        if (-not $title.Title) { continue }   # a dark theater
        $listings += [pscustomobject]@{ Theater = $theater; Address = Read-AddressCell $cells[1]; Title = $title; Type = Get-PlainText $cells[5]
                                        Opening = Read-DateCell $cells[6]; Closing = Read-DateCell $cells[7] }
    }
    if ($listings.Count -lt $MinCurrentShows) {
        # A vandalized or half-edited revision: skip it rather than read it (its neighbours cover the week).
        Write-Warning "Revision $($s.Id) ($($s.Day.ToString('yyyy-MM-dd'))) lists only $($listings.Count) current productions; skipped"
        $skipped++
        if ($skipped -gt 5) { throw "Too many revisions look broken; nothing was written" }
        continue
    }
    foreach ($l in $listings) {
        $house = Get-HouseKey $l.Theater
        if (-not $formerNames.ContainsKey((Get-TheaterKey $l.Theater))) { $theaterNames[$house] = $l.Theater }
        if ($l.Address) { $theaterAddresses[$house] = $l.Address }
        $key = "$house|$(Get-Slug $l.Title.Title)"
        $old = if ($prods.Contains($key)) { $prods[$key] } else { $null }
        $opening = if ($l.Opening.Date) { $l.Opening.Date } elseif ($old) { $old.Opening } else { $null }
        $closing = $l.Closing.Date
        if ($closing -and $opening -and $closing -lt $opening) { $closing = $null }   # a slip ("Jan 3, 2026" for 2027)
        if (-not $closing -and $old -and $old.Closing -and (-not $opening -or $old.Closing -ge $opening)) { $closing = $old.Closing }
        $prods[$key] = [pscustomobject]@{
            House = $house; Title = $l.Title.Title
            Article = if ($l.Title.Article) { $l.Title.Article } elseif ($old) { $old.Article } else { $null }
            Type = $l.Type; Opening = $opening; OpeningLabel = $l.Opening.Label; Closing = $closing
            LastSeen = $s.Day; Sightings = $(if ($old) { $old.Sightings + 1 } else { 1 })
        }
    }
    # Upcoming productions: noted, but only shows that reach the current table are added (an upcoming listing
    # alone may have been cancelled).
    if ($text.Contains('===Upcoming productions===')) {
        foreach ($cells in (Get-TableRows $text '===Upcoming productions===')) {
            if ($cells.Count -lt 4 -or $cells[0] -eq 'Production') { continue }
            $title = Read-TitleCell $cells[0]
            if (-not $title.Title) { continue }
            $opening = Read-DateCell $cells[3]
            $upcomingOnly[(Get-Slug $title.Title)] = [pscustomobject]@{
                Title = $title.Title; Article = $title.Article; Theater = Get-PlainText $cells[2]
                Opening = $opening.Date; OpeningLabel = $opening.Label; LastSeen = $s.Day
            }
        }
    }
    if ($i % 10 -eq 0) { Write-Host "  $i of $($samples.Count) ($($s.Day.ToString('yyyy-MM-dd'))): $($prods.Count) productions so far" }
}

# One show listed under two titles at one theater ("A Wonderful World: The Louis Armstrong Musical", then "A Wonderful
# World"): the same opening night at the same house is one production. The latest listing's title and dates win.
foreach ($p in @($prods.Values | Sort-Object LastSeen)) {
    if (-not $prods.Contains("$($p.House)|$(Get-Slug $p.Title)")) { continue }
    $twin = $prods.Values | Where-Object { $_ -ne $p -and $_.House -eq $p.House -and $_.Opening -and $_.Opening -eq $p.Opening -and $_.LastSeen -ge $p.LastSeen } | Select-Object -First 1
    if ($twin) {
        if (-not $twin.Article) { $twin.Article = $p.Article }
        $twin.Sightings += $p.Sightings
        $prods.Remove("$($p.House)|$(Get-Slug $p.Title)")
    }
}
# A show that moved to another house mid-run (Appropriate: the Hayes, then the Belasco) is one production: it keeps
# the later house, so your "seen" stays on one show.
function Test-RunsOverlap($a, $b) {
    $aEnd = if ($a.Closing) { $a.Closing.AddDays(30) } else { [DateTime]::MaxValue }
    $bEnd = if ($b.Closing) { $b.Closing.AddDays(30) } else { [DateTime]::MaxValue }
    $aStart = if ($a.Opening) { $a.Opening } else { [DateTime]::MinValue }
    $bStart = if ($b.Opening) { $b.Opening } else { [DateTime]::MinValue }
    return ($aStart -le $bEnd -and $bStart -le $aEnd)
}
$moves = @{}
foreach ($p in @($prods.Values | Sort-Object LastSeen)) {
    $pKey = "$($p.House)|$(Get-Slug $p.Title)"
    if (-not $prods.Contains($pKey)) { continue }
    $later = $prods.Values | Where-Object {
        $_ -ne $p -and $_.House -ne $p.House -and $_.LastSeen -ge $p.LastSeen -and
        (($p.Article -and $_.Article -eq $p.Article) -or (Get-Slug $_.Title) -eq (Get-Slug $p.Title)) -and (Test-RunsOverlap $p $_)
    } | Select-Object -First 1
    if ($later) {
        if ($p.Opening -and (-not $later.Opening -or $p.Opening -lt $later.Opening)) { $later.Opening = $p.Opening }
        $moves["$($later.House)|$(Get-Slug $later.Title)"] = $p.House
        $prods.Remove($pKey)
    }
}
foreach ($p in $prods.Values) { $upcomingOnly.Remove((Get-Slug $p.Title)) }

# ── Matching against the registry ────────────────────────────────────────────

$registry = [ordered]@{}
foreach ($s in ([IO.File]::ReadAllText($RegistryPath, $Utf8) | ConvertFrom-Json).shows) {
    $h = [ordered]@{}
    foreach ($p in $s.PSObject.Properties) { $h[$p.Name] = $p.Value }
    $registry[$s.id] = $h
}

# Runs overlap (a week's slack either side); a missing opening is "long ago", a missing closing "still running".
function Test-Overlap($aOpen, $aClose, $bOpen, $bClose) {
    $aStart = if ($aOpen) { $aOpen } else { [DateTime]::MinValue }
    $bStart = if ($bOpen) { $bOpen } else { [DateTime]::MinValue }
    $aEnd = if ($aClose) { $aClose.AddDays(7) } else { [DateTime]::MaxValue }
    $bEnd = if ($bClose) { $bClose.AddDays(7) } else { [DateTime]::MaxValue }
    return ($aStart -le $bEnd -and $bStart -le $aEnd)
}

$toAdd = New-Object System.Collections.Generic.List[object]
$known = 0
$guessedClosing = New-Object System.Collections.Generic.List[string]
$cutoff = $TodayDate.AddDays(-14)
foreach ($p in $prods.Values) {
    $probe = [ordered]@{ title = $p.Title; wikipedia = $p.Article; district = 'Broadway' }
    $match = $registry.Values | Where-Object {
        ((Test-SameShow $_ $probe) -and (Test-Overlap (ConvertTo-Date $_.opening) (ConvertTo-Date $_.closing) $p.Opening $p.Closing)) -or
        # The same opening night at the same house is the same show, whatever its title says ("It's a Wonderful Life"
        # was retitled "...: A Live Radio Play").
        ($p.Opening -and $_.theater -and (Get-HouseKey $_.theater) -eq $p.House -and (ConvertTo-Date $_.opening) -eq $p.Opening)
    } | Select-Object -First 1
    if ($match) { $known++; continue }
    if (-not $p.Closing) {
        if ($p.LastSeen -ge $cutoff) {
            # Listed lately but not in the registry: the weekly builder will have it; leave it to the builder.
            Write-Warning "$($p.Title): listed recently with no closing date but not in the registry; left out"
            continue
        }
        # Dropped from the table with no closing date: it closed by the week it was last seen.
        $p.Closing = $p.LastSeen
        $guessedClosing.Add($p.Title)
    }
    $toAdd.Add($p)
}
Write-Host ""
Write-Host "Productions seen: $($prods.Count) ($($upcomingOnly.Count) only ever listed as upcoming, $known already in the registry)"
Write-Host "To add: $($toAdd.Count)"

# ── Details for the new ones, the way the builder reads them ─────────────────

$articles = if ($toAdd.Count) { Get-ArticleInfo @($toAdd | Where-Object { $_.Article } | ForEach-Object { $_.Article }) } else { @{} }
$tonyWinners = [ordered]@{}
foreach ($award in @(
        @('Best Musical', 'Tony Award for Best Musical', 60),
        @('Best Play', 'Tony Award for Best Play', 60),
        @('Best Revival of a Musical', 'Tony Award for Best Revival of a Musical', 40),
        @('Best Revival of a Play', 'Tony Award for Best Revival of a Play', 40),
        @('Best Original Score', 'Tony Award for Best Original Score', 55))) {
    $w = Get-TonyWinners $award[1] $award[2]
    if ($null -eq $w) { throw "Couldn't read '$($award[1])'; nothing was written" }
    $tonyWinners[$award[0]] = $w
}

$sightings = @{}
$movedFrom = @{}
$added = foreach ($p in ($toAdd | Sort-Object Opening)) {
    $a = if ($p.Article -and $articles.ContainsKey($p.Article)) { $articles[$p.Article] } else { $null }
    $tkey = $p.House
    $theater = $theaterNames[$tkey]
    $preview = if ($a) { Find-FirstPreview $a.Text $p.Opening } else { $null }
    $tonys = Find-Tonys @($p.Article, $(if ($a) { $a.Title })) $p.Opening $tonyWinners
    $year = if ($p.Opening) { $p.Opening.Year } else { $p.Closing.Year }
    $id = Get-Slug $p.Title
    if ($registry.Contains($id)) { $id = "$id-$year" }
    $n = 2
    while ($registry.Contains($id)) { $id = "$(Get-Slug $p.Title)-$year-$n"; $n++ }
    # The same fields, in the same order, as the builder writes.
    $show = [ordered]@{
        id           = $id
        title        = $p.Title
        district     = 'Broadway'
        stage        = $null
        # Older tables also said Dance, Concert, Revue, Solo or Magic; the feed has three kinds.
        type         = if (-not $p.Type) { $null } elseif ($p.Type -match '^(?i)(musical|play)$') { (Get-Culture).TextInfo.ToTitleCase($p.Type.ToLowerInvariant()) } else { 'Special' }
        theater      = $theater
        address      = if ($theaterAddresses.ContainsKey($tkey)) { $theaterAddresses[$tkey] } else { $null }
        firstPreview = Format-Date $preview
        opening      = Format-Date $p.Opening
        openingLabel = if ($p.Opening) { $null } else { $p.OpeningLabel }
        closing      = Format-Date $p.Closing
        openRun      = $false
        summary      = if ($a) { $a.Summary } else { $null }
        schedule     = $null
        stars        = @()
        tonys        = @($tonys | Where-Object { $_ })
        wikipedia    = if ($a) { $a.Title } else { $null }
        wikidata     = if ($a) { $a.Wikidata } else { $null }
        lastSeen     = Format-Date $p.LastSeen
    }
    $registry[$id] = $show
    $sightings[$id] = $p.Sightings
    if ($moves.ContainsKey("$($p.House)|$(Get-Slug $p.Title)")) { $movedFrom[$id] = $theaterNames[$moves["$($p.House)|$(Get-Slug $p.Title)"]] }
    $show
}

# ── Report ───────────────────────────────────────────────────────────────────

Write-Host ""
foreach ($g in (@($added) | Group-Object { $_.theater } | Sort-Object Name)) {
    Write-Host "$($g.Name) ($($g.Count))"
    foreach ($s in $g.Group) {
        $flags = @()
        if ($guessedClosing -contains $s.title) { $flags += 'closing = last week listed' }
        if (-not $s.wikipedia) { $flags += 'no article' }
        if ($sightings[$s.id] -eq 1) { $flags += 'listed one week only' }
        if ($movedFrom.ContainsKey($s.id)) { $flags += "moved from $($movedFrom[$s.id])" }
        if (@($s.tonys).Count) { $flags += 'Tony: ' + (($s.tonys | ForEach-Object { $_.award }) -join ', ') }
        Write-Host ("    {0,-44} {1} to {2}{3}" -f $s.id, $s.opening, $s.closing, $(if ($flags) { "  [$($flags -join '; ')]" } else { '' }))
    }
}


if ($upcomingOnly.Count) {
    Write-Host ""
    Write-Host "Only ever listed as upcoming (not added; check by hand if any actually ran):"
    foreach ($p in $upcomingOnly.Values) {
        $probe = [ordered]@{ title = $p.Title; wikipedia = $p.Article; district = 'Broadway' }
        $inRegistry = [bool]($registry.Values | Where-Object { Test-SameShow $_ $probe } | Select-Object -First 1)
        if (-not $inRegistry) { Write-Host "    $($p.Title) ($($p.Theater); opening $(if ($p.Opening) { Format-Date $p.Opening } else { $p.OpeningLabel }); last listed $(Format-Date $p.LastSeen))" }
    }
}

if ($DryRun) { Write-Host ""; Write-Host "Dry run: registry.json not written."; return }
$json = ConvertTo-Json -InputObject ([ordered]@{ shows = @($registry.Values | ForEach-Object { $_ }) }) -Depth 10
[IO.File]::WriteAllText($RegistryPath, ($json -replace "`r`n", "`n") + "`n", $Utf8)
Write-Host ""
Write-Host "registry.json: $(@($added).Count) productions added. Run build-feed.ps1 next to publish them into site/."
