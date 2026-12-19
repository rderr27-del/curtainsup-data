<#
.SYNOPSIS
  Builds the Curtains Up data feed: site/shows.json and site/manifest.json.

.DESCRIPTION
  Broadway has no free database with an API, so the feed is assembled from:

   1. Wikipedia's "Broadway theatre" article: the "Broadway theaters and current productions" table (one row
      per theater: its current or next show, Type, Opening, Closing) and the "Upcoming productions" table.
   2. Each show's own Wikipedia article: a short summary (the intro's first paragraph), the first preview date
      (found in the prose, e.g. "began previews ... on November 10, 2026"), and its Wikidata id.
   3. extras.json, kept by hand: what no free source has in usable form (weekly schedule, current stars), plus
      corrections that override anything above.

  registry.json remembers every production the feed has ever listed, so a show that closes keeps its details
  (people's "Seen" lists still point at it) and keeps its id. The app works out each show's status from its
  dates; the feed stores dates, never a status.

  Runs on Windows PowerShell 5.1 (this PC) and PowerShell 7 (GitHub Actions). Makes about five requests to
  Wikipedia's API per run. Exits with an error, writing nothing, if the tables look broken (vandalism, a
  reorganized article), so a bad week never replaces a good feed.

.PARAMETER Today
  The New York date to build for (yyyy-MM-dd). Defaults to today in New York. Used for ids and for closing
  shows that vanished from Wikipedia.
#>
param(
    [string]$Today = ''
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$Root = $PSScriptRoot
$SiteDir = Join-Path $Root 'site'
$RegistryPath = Join-Path $Root 'registry.json'
$ExtrasPath = Join-Path $Root 'extras.json'
$OffBroadwayPath = Join-Path $Root 'off-broadway.json'
$UserAgent = 'CurtainsUpFeed/1.0 (weekly feed builder for a free Broadway tracker app)'
$Api = 'https://en.wikipedia.org/w/api.php'
$Culture = [Globalization.CultureInfo]::InvariantCulture
$Utf8 = New-Object Text.UTF8Encoding $false

# Fewer current productions than this means the table was blanked or restructured: stop rather than
# mark every show as closed. (There are 41 Broadway theaters; a few are usually dark.)
$MinCurrentShows = 25

# A first preview is accepted only if it falls this many days or fewer before opening night.
# Broadway previews usually run 3-5 weeks; long ones (big musicals) can run about three months.
$MaxPreviewDays = 120

function Get-NewYorkToday {
    foreach ($id in 'America/New_York', 'Eastern Standard Time') {
        try {
            $tz = [TimeZoneInfo]::FindSystemTimeZoneById($id)
            return [TimeZoneInfo]::ConvertTimeFromUtc([DateTime]::UtcNow, $tz).Date
        } catch { }
    }
    return [DateTime]::UtcNow.AddHours(-5).Date
}

$TodayDate = if ($Today) { [DateTime]::ParseExact($Today, 'yyyy-MM-dd', $Culture) } else { Get-NewYorkToday }

# ── Wikipedia ────────────────────────────────────────────────────────────────

function Invoke-Wiki([hashtable]$Query) {
    $Query['format'] = 'json'
    $Query['formatversion'] = '2'
    $pairs = foreach ($k in $Query.Keys) { "$k=" + [Uri]::EscapeDataString([string]$Query[$k]) }
    $url = $Api + '?' + ($pairs -join '&')
    for ($try = 1; ; $try++) {
        # One request at a time with a pause between them, as Wikimedia's API etiquette asks.
        Start-Sleep -Milliseconds 1000
        try {
            # Read the bytes and decode as UTF-8 ourselves: Windows PowerShell 5.1 can guess the wrong encoding.
            $resp = Invoke-WebRequest -Uri $url -UserAgent $UserAgent -UseBasicParsing -TimeoutSec 60
            $text = $Utf8.GetString($resp.RawContentStream.ToArray())
            return $text | ConvertFrom-Json
        } catch {
            if ($try -ge 5) { throw }
            # "Too many requests" (429): wait as long as asked (Retry-After), else back off a minute or more.
            $wait = 10 * $try
            $r = $_.Exception.Response
            if ($r -and [int]$r.StatusCode -eq 429) {
                $wait = 60 * $try
                $after = 0
                if ($r.Headers -and [int]::TryParse([string]$r.Headers['Retry-After'], [ref]$after) -and $after -gt $wait) { $wait = $after }
            }
            Write-Host "  Wikipedia request failed ($($_.Exception.Message.Split("`n")[0])); retrying in $wait s"
            Start-Sleep -Seconds $wait
        }
    }
}

function Get-PageWikitext([string]$Title) {
    $r = Invoke-Wiki @{ action = 'query'; prop = 'revisions'; rvprop = 'content'; rvslots = 'main'; titles = $Title; redirects = '1' }
    $page = $r.query.pages[0]
    if ($page.PSObject.Properties['missing']) { throw "Wikipedia page '$Title' is missing" }
    return $page.revisions[0].slots.main.content
}

# ── Wikitext cleanup ─────────────────────────────────────────────────────────

function Remove-Refs([string]$s) {
    $s = [regex]::Replace($s, '<ref[^>/]*/>', '')
    $s = [regex]::Replace($s, '(?s)<ref[^>]*>.*?</ref>', '')
    return [regex]::Replace($s, '(?s)<!--.*?-->', '')
}

# Visible text of a cell: links become their label, italics/bold marks and HTML tags go, and hidden sort keys
# (<span style="display:none">2026-11-11</span>) are dropped.
function Get-PlainText([string]$s) {
    $s = [regex]::Replace($s, '<span[^>]*display:\s*none[^>]*>[^<]*</span>', '')
    # {{sortname|The|Last Five Years}} (a template that sorts a title without its "The") -> The Last Five Years
    $s = [regex]::Replace($s, '(?i)\{\{sortname\|([^|}]*)\|([^|}]*)[^}]*\}\}', '$1 $2')
    $s = [regex]::Replace($s, '\[\[([^\]|]*)\|([^\]]*)\]\]', '$2')
    $s = [regex]::Replace($s, '\[\[([^\]]*)\]\]', '$1')
    $s = [regex]::Replace($s, '\{\{(?:TableTBA|TBA|TBD)[^}]*\}\}', '')
    $s = [regex]::Replace($s, '<[^>]+>', '')
    $s = $s -replace "'{2,}", ''
    $s = $s -replace '&nbsp;', ' ' -replace '&amp;', '&'
    return ($s -replace '\s+', ' ').Trim()
}

function ConvertTo-Date([string]$s) {
    $s = ($s -replace '\*', '').Trim()
    $d = [DateTime]::MinValue
    $formats = [string[]]@('MMMM d, yyyy', 'd MMMM yyyy', 'yyyy-MM-dd')
    if ([DateTime]::TryParseExact($s, $formats, $Culture, 'None', [ref]$d)) { return $d }
    return $null
}

function Format-Date($d) { if ($null -eq $d) { $null } else { $d.ToString('yyyy-MM-dd') } }

# A date cell. The visible text wins over the hidden sort key: editors update what readers see, and the two
# sometimes disagree (Dec 2026: "January 19, 2027" over a sort key of 2027-01-18). Text that isn't a date
# ("Fall 2027") is kept as a label.
function Read-DateCell([string]$cell) {
    $visible = Get-PlainText $cell
    $date = ConvertTo-Date $visible
    if ($null -eq $date) {
        $m = [regex]::Match($cell, 'display:\s*none[^>]*>(\d{4}-\d{2}-\d{2})<')
        if ($m.Success -and $visible -notmatch '^(Spring|Summer|Fall|Autumn|Winter|\w+ \d{4}$)') { $date = ConvertTo-Date $m.Groups[1].Value }
    }
    $label = ($visible -replace '\*', '').Trim()
    [pscustomobject]@{
        Date      = $date
        Label     = if ($null -eq $date -and $label) { $label } else { $null }
        Scheduled = $cell.Contains('*')
    }
}

# The show title and, when the link covers the whole title, its Wikipedia article.
# ''[[Chicago (musical)|Chicago]]'' -> Chicago, article "Chicago (musical)". A partial link
# (''[[Blue Man Group]]: A New Holiday Surprise'') isn't the show's own article, so it's ignored.
function Read-TitleCell([string]$cell) {
    $title = Get-PlainText $cell
    $article = $null
    $m = [regex]::Match($cell.Trim(), "^(?:'')?\[\[([^\]|]+)(?:\|([^\]]+))?\]\](?:'')?$")
    if ($m.Success) { $article = $m.Groups[1].Value.Trim() }
    # ''{{sortname|The|Last Five Years}}'' links to "The Last Five Years" (or to its third part, when given).
    $m = [regex]::Match($cell.Trim(), "(?i)^(?:'')?\{\{sortname\|([^|}]*)\|([^|}]*)(?:\|([^|}=]*))?([^}]*)\}\}(?:'')?$")
    if ($m.Success -and $m.Groups[4].Value -notmatch '(?i)nolink') {
        $article = if ($m.Groups[3].Value.Trim()) { $m.Groups[3].Value.Trim() } else { "$($m.Groups[1].Value.Trim()) $($m.Groups[2].Value.Trim())" }
    }
    [pscustomobject]@{ Title = $title; Article = $article }
}

# "W. 45th St. <small>(No. 302)</small>" -> "302 W. 45th St."
function Read-AddressCell([string]$cell) {
    $m = [regex]::Match($cell, '\(No\.\s*(\d+)\)')
    $street = Get-PlainText ([regex]::Replace($cell, '<small>.*?</small>', ''))
    if ($m.Success) { return "$($m.Groups[1].Value) $street" }
    return $street
}

# Rows of the first wikitable after a heading. Returns each row's cells (header cells included, in order).
function Get-TableRows([string]$wikitext, [string]$heading) {
    $start = $wikitext.IndexOf($heading)
    if ($start -lt 0) { throw "Heading '$heading' not found in the Broadway theatre article" }
    $tableStart = $wikitext.IndexOf('{|', $start)
    $tableEnd = $wikitext.IndexOf("`n|}", $tableStart)
    if ($tableStart -lt 0 -or $tableEnd -lt 0) { throw "Table under '$heading' not found" }
    $table = Remove-Refs $wikitext.Substring($tableStart, $tableEnd - $tableStart)
    foreach ($row in ($table -split "`n\|-[^\n]*")) {
        $cells = New-Object System.Collections.Generic.List[string]
        foreach ($line in ($row -split "`n")) {
            if ($line -match '^\s*[!|]' -and $line -notmatch '^\s*\{\|') {
                $body = $line.Trim().Substring(1)
                foreach ($c in ($body -split '\|\||!!')) { $cells.Add($c.Trim()) }
            }
        }
        if ($cells.Count -gt 0) { , $cells.ToArray() }
    }
}

# ── Show articles ────────────────────────────────────────────────────────────

$Months = 'January|February|March|April|May|June|July|August|September|October|November|December'

# The first Broadway preview, from the article's prose. Sentences that mention previews are searched for
# dates; a date counts only if it falls within $MaxPreviewDays before opening night, which skips earlier
# productions (London, out-of-town tryouts). The latest such date wins, since articles often say a preview
# was moved ("a day later than first scheduled"). With no opening date known, the sentence must say Broadway.
function Find-FirstPreview([string]$wikitext, $opening) {
    if (-not $wikitext) { return $null }
    $text = Get-PlainText (Remove-Refs $wikitext)
    $best = $null
    foreach ($sentence in [regex]::Split($text, '(?<=[.!?])\s+(?=[A-Z''])')) {
        if ($sentence -notmatch '(?i)preview') { continue }
        $pattern = "\b(?:($Months) (\d{1,2})(?:, (\d{4}))?|(\d{1,2}) ($Months)(?: (\d{4}))?)\b"
        foreach ($m in [regex]::Matches($sentence, $pattern)) {
            if ($m.Groups[1].Success) { $month = $m.Groups[1].Value; $day = $m.Groups[2].Value; $year = $m.Groups[3].Value }
            else { $month = $m.Groups[5].Value; $day = $m.Groups[4].Value; $year = $m.Groups[6].Value }
            $years = if ($year) { @([int]$year) } elseif ($opening) { @($opening.Year, ($opening.Year - 1)) } else { @() }
            foreach ($y in $years) {
                $d = ConvertTo-Date "$month $day, $y"
                if ($null -eq $d) { continue }
                $ok = if ($opening) {
                    $gap = ($opening - $d).TotalDays
                    # At least a day before: "began previews on March 16 and opened on April 11" names both.
                    $gap -ge 1 -and $gap -le $MaxPreviewDays
                } else {
                    $sentence -match 'Broadway' -and $d -ge $TodayDate.AddYears(-1)
                }
                if ($ok -and ($null -eq $best -or $d -gt $best)) { $best = $d }
            }
        }
    }
    return $best
}

# First paragraph of an intro, shortened at a sentence end to about 600 characters.
function Get-ShortSummary([string]$extract) {
    if (-not $extract) { return $null }
    $para = ($extract -split "`n" | Where-Object { $_.Trim() } | Select-Object -First 1)
    if (-not $para) { return $null }
    $para = $para.Trim()
    if ($para.Length -le 600) { return $para }
    $cut = $para.Substring(0, 600)
    $end = $cut.LastIndexOf('. ')
    if ($end -gt 200) { return $cut.Substring(0, $end + 1) }
    return $cut.TrimEnd() + '…'
}

# Summary, Wikidata id and wikitext for each article, in batches (the API's limits: 20 intros, 50 pages).
function Get-ArticleInfo([string[]]$titles) {
    $info = @{}
    $titles = @($titles | Where-Object { $_ } | Sort-Object -Unique)
    for ($i = 0; $i -lt $titles.Count; $i += 20) {
        $batch = $titles[$i..([Math]::Min($i + 19, $titles.Count - 1))]
        $r = Invoke-Wiki @{
            action = 'query'; prop = 'extracts|pageprops|revisions'; exintro = '1'; explaintext = '1'; exlimit = '20'
            ppprop = 'wikibase_item'; rvprop = 'content'; rvslots = 'main'; redirects = '1'; titles = ($batch -join '|')
        }
        # Map each requested title to the page it ends up at (after normalizing and redirects).
        $final = @{}
        foreach ($t in $batch) { $final[$t] = $t }
        foreach ($list in 'normalized', 'redirects') {
            if ($r.query.PSObject.Properties[$list]) {
                foreach ($n in $r.query.$list) {
                    foreach ($t in @($final.Keys)) { if ($final[$t] -eq $n.from) { $final[$t] = $n.to } }
                }
            }
        }
        foreach ($t in $batch) {
            $page = $r.query.pages | Where-Object { $_.title -eq $final[$t] } | Select-Object -First 1
            if (-not $page -or $page.PSObject.Properties['missing']) { Write-Warning "No Wikipedia article '$t'"; continue }
            $info[$t] = [pscustomobject]@{
                Summary  = if ($page.PSObject.Properties['extract']) { Get-ShortSummary $page.extract } else { $null }
                Wikidata = if ($page.PSObject.Properties['pageprops'] -and $page.pageprops.PSObject.Properties['wikibase_item']) { $page.pageprops.wikibase_item } else { $null }
                Text     = if ($page.PSObject.Properties['revisions']) { $page.revisions[0].slots.main.content } else { $null }
                Title    = $page.title
            }
        }
    }
    return $info
}

# ── Tony Awards ──────────────────────────────────────────────────────────────

# Winners from a Wikipedia "Tony Award for Best …" page: each year's row ('''2016''') is followed by its nominees,
# and the winner's row is shaded (style="background:#B0C4DE"). Returns @{ Year; Article } per winner, or $null if
# the page doesn't look right (fewer than $minimum winners found), so a reorganized page never strips the awards.
function Get-TonyWinners([string]$page, [int]$minimum) {
    $lines = (Get-PageWikitext $page) -split "`n"
    $winners = @()
    $year = $null
    for ($i = 0; $i -lt $lines.Count; $i++) {
        $y = [regex]::Match($lines[$i], "'''(\d{4})'''")
        if ($y.Success -and $lines[$i] -match 'rowspan') { $year = [int]$y.Groups[1].Value }
        if ($lines[$i] -match 'background:\s*#B0C4DE' -and $year) {
            for ($j = $i + 1; $j -lt [Math]::Min($i + 4, $lines.Count); $j++) {
                $m = [regex]::Match($lines[$j], '\[\[([^\]|]+)')
                if ($m.Success) { $winners += [pscustomobject]@{ Year = $year; Article = $m.Groups[1].Value.Trim() }; break }
            }
        }
    }
    if ($winners.Count -lt $minimum) { Write-Warning "Only $($winners.Count) winners read from '$page'; Tony awards left as they were"; return $null }
    return $winners
}

# The Tonys this production won: its article is a winner, in the season it opened (a show opening after the spring
# cutoff competes the next June). An earlier production of the same work doesn't count, so the 1975 Chicago's
# awards wouldn't go to the 1996 revival (which won Best Revival of a Musical in 1997 in its own right).
# Returns a list of @{ award; year }, in the order of $winnersByAward.
function Find-Tonys([string[]]$articles, $opening, $winnersByAward) {
    $won = @()
    if (-not $opening) { return ,$won }
    foreach ($award in $winnersByAward.Keys) {
        foreach ($w in $winnersByAward[$award]) {
            if ($articles -contains $w.Article -and ($w.Year -eq $opening.Year -or $w.Year -eq $opening.Year + 1)) {
                $won += [ordered]@{ award = $award; year = $w.Year }
                break
            }
        }
    }
    return ,$won
}

# ── Ids ──────────────────────────────────────────────────────────────────────

# "& Juliet" -> "and-juliet"; "Oh, Mary!" -> "oh-mary".
function Get-Slug([string]$title) {
    $s = $title.ToLowerInvariant().Normalize([Text.NormalizationForm]::FormD)
    $s = [regex]::Replace($s, '\p{Mn}', '')
    $s = $s -replace '&', ' and ' -replace "['’]", ''
    $s = [regex]::Replace($s, '[^a-z0-9]+', '-').Trim('-')
    if (-not $s) { $s = 'show' }
    return $s
}

# Two listings are the same show if they have the same Wikipedia article or the same title. Either one is
# enough: a show's article may be written after it's first listed, and a title may be reworded. A Broadway and an
# Off-Broadway production are never the same entry (a transfer gets a new id, as a revival does).
function Test-SameShow($a, $b) {
    $da = if ($a.Contains('district') -and $a['district']) { $a['district'] } else { 'Broadway' }
    $db = if ($b.Contains('district') -and $b['district']) { $b['district'] } else { 'Broadway' }
    if ($da -ne $db) { return $false }
    if ($a.wikipedia -and $b.wikipedia -and $a.wikipedia -eq $b.wikipedia) { return $true }
    return (Get-Slug $a.title) -eq (Get-Slug $b.title)
}

# One theater, whatever the spelling: "Stephen Sondheim Theater" and "Stephen Sondheim Theatre" (Wikipedia's tables
# aren't consistent). Upcoming shows take the current table's spelling, so the app lists the house once.
function Get-TheaterKey([string]$name) { return ($name.Trim().ToLowerInvariant() -replace 'theatre', 'theater' -replace '\s+', ' ') }

# ── Build ────────────────────────────────────────────────────────────────────

Write-Host "Building for $($TodayDate.ToString('yyyy-MM-dd')) (New York)"

$broadway = Get-PageWikitext 'Broadway theatre'

# Current productions: Theater ! Address | Capacity | Owner | Current production | Type | Opening | Closing
$current = @()
foreach ($cells in (Get-TableRows $broadway '==Broadway theaters and current productions==')) {
    if ($cells.Count -lt 8 -or $cells[0] -match '^Theat(er|re)$') { continue }
    $title = Read-TitleCell $cells[4]
    if (-not $title.Title) { continue }   # a dark theater
    $theater = Get-PlainText $cells[0]
    $opening = Read-DateCell $cells[6]
    $closingText = Get-PlainText $cells[7]
    $closing = Read-DateCell $cells[7]
    $current += [pscustomobject]@{
        Title = $title.Title; Article = $title.Article; Type = Get-PlainText $cells[5]
        Theater = $theater; Address = Read-AddressCell $cells[1]
        Opening = $opening.Date; OpeningLabel = $opening.Label
        Closing = $closing.Date; OpenRun = ($closingText -match '(?i)open[- ]ended')
    }
}
if ($current.Count -lt $MinCurrentShows) {
    throw "Only $($current.Count) current productions found (expected at least $MinCurrentShows). The Wikipedia table may be broken; nothing was written."
}

$theaterSpelling = @{}
foreach ($c in $current) { $theaterSpelling[(Get-TheaterKey $c.Theater)] = $c.Theater }

# Upcoming productions: Production | Type | Theater | Expected opening | Ref.
$upcoming = @()
foreach ($cells in (Get-TableRows $broadway '===Upcoming productions===')) {
    if ($cells.Count -lt 4 -or $cells[0] -eq 'Production') { continue }
    $title = Read-TitleCell $cells[0]
    if (-not $title.Title) { continue }
    $opening = Read-DateCell $cells[3]
    $theater = Get-PlainText $cells[2]
    if ($theater -and $theaterSpelling.ContainsKey((Get-TheaterKey $theater))) { $theater = $theaterSpelling[(Get-TheaterKey $theater)] }
    $upcoming += [pscustomobject]@{
        Title = $title.Title; Article = $title.Article; Type = Get-PlainText $cells[1]
        Theater = if ($theater) { $theater } else { $null }; Address = $null
        Opening = $opening.Date; OpeningLabel = $opening.Label; Closing = $null; OpenRun = $false
    }
}
Write-Host "Wikipedia: $($current.Count) current productions, $($upcoming.Count) upcoming"

# A show listed in both tables (booked into a theater whose current show is still running) is kept once,
# from the current table, which has its theater's address.
$listed = @($current)
foreach ($u in $upcoming) {
    $dup = $listed | Where-Object { ($u.Article -and $_.Article -eq $u.Article) -or ((Get-Slug $_.Title) -eq (Get-Slug $u.Title)) }
    if (-not $dup) { $listed += $u }
}

# Off-Broadway: no free source lists what's playing, so the shows are kept by hand in off-broadway.json (see
# off-broadway-theaters.md for the research). Each entry: title, type, theater, firstPreview, opening, closing,
# openRun, and optionally wikipedia (for a summary). Addresses come from its theaters map.
foreach ($l in $listed) { $l | Add-Member District 'Broadway' -Force }
$offCount = 0
if (Test-Path $OffBroadwayPath) {
    $ob = [IO.File]::ReadAllText($OffBroadwayPath, $Utf8) | ConvertFrom-Json
    $obTheaters = @{}
    foreach ($p in $ob.theaters.PSObject.Properties) { $obTheaters[$p.Name] = $p.Value }
    # Optional fields may be left out of an entry; read them without tripping strict mode.
    function Get-Field($o, [string]$name) { if ($o.PSObject.Properties[$name]) { $o.$name } else { $null } }
    foreach ($e in $ob.shows) {
        if (-not (Get-Field $e 'title')) { Write-Warning "off-broadway.json: an entry has no title"; continue }
        if ((Get-Field $e 'theater') -and -not $obTheaters.ContainsKey((Get-Field $e 'theater'))) { Write-Warning "off-broadway.json: no address for theater '$((Get-Field $e 'theater'))'" }
        $listed += [pscustomobject]@{
            Title = $e.title; Article = (Get-Field $e 'wikipedia'); Type = (Get-Field $e 'type')
            Theater = (Get-Field $e 'theater'); Address = if ((Get-Field $e 'theater') -and $obTheaters.ContainsKey((Get-Field $e 'theater'))) { $obTheaters[(Get-Field $e 'theater')] } else { $null }
            Opening = ConvertTo-Date (Get-Field $e 'opening'); OpeningLabel = (Get-Field $e 'openingLabel')
            Closing = ConvertTo-Date (Get-Field $e 'closing'); OpenRun = [bool](Get-Field $e 'openRun')
            FirstPreview = ConvertTo-Date (Get-Field $e 'firstPreview'); Stage = (Get-Field $e 'stage')
            District = 'Off-Broadway'
        }
        $offCount++
    }
}
Write-Host "Off-Broadway (by hand): $offCount shows"

$articles = Get-ArticleInfo @($listed | Where-Object { $_.Article } | ForEach-Object { $_.Article })

# Tony winners for the awards the app marks, with the fewest winners each page should yield (the revival awards
# began in 1977 and 1994; Best Original Score has a few years with no award). $null when a page couldn't be read.
$tonyWinners = [ordered]@{}
foreach ($award in @(
        @('Best Musical', 'Tony Award for Best Musical', 60),
        @('Best Play', 'Tony Award for Best Play', 60),
        @('Best Revival of a Musical', 'Tony Award for Best Revival of a Musical', 40),
        @('Best Revival of a Play', 'Tony Award for Best Revival of a Play', 40),
        @('Best Original Score', 'Tony Award for Best Original Score', 55))) {
    $w = Get-TonyWinners $award[1] $award[2]
    if ($null -eq $w) { $tonyWinners = $null; break }
    $tonyWinners[$award[0]] = $w
}

# Theater addresses, so an upcoming show at a known theater gets one too.
$addresses = @{}
foreach ($c in $current) { $addresses[$c.Theater] = $c.Address }

# Registry: every production ever listed, by id.
$registry = [ordered]@{}
if (Test-Path $RegistryPath) {
    $saved = [IO.File]::ReadAllText($RegistryPath, $Utf8) | ConvertFrom-Json
    foreach ($s in $saved.shows) {
        $h = [ordered]@{}
        foreach ($p in $s.PSObject.Properties) { $h[$p.Name] = $p.Value }
        # Older registries stored one award as tonyWin / tonyYear; it's a list (tonys) now.
        if ($h.Contains('tonyWin')) {
            if (-not $h.Contains('tonys')) { $h['tonys'] = @($(if ($h.tonyWin) { [ordered]@{ award = $h.tonyWin; year = $h.tonyYear } })) }
            $h.Remove('tonyWin'); $h.Remove('tonyYear')
        }
        $registry[$s.id] = $h
    }
}

$extras = @{}
if (Test-Path $ExtrasPath) {
    $e = [IO.File]::ReadAllText($ExtrasPath, $Utf8) | ConvertFrom-Json
    foreach ($p in $e.shows.PSObject.Properties) { $extras[$p.Name] = $p.Value }
}

$todayText = Format-Date $TodayDate
$seen = @{}
foreach ($l in $listed) {
    $a = if ($l.Article) { $articles[$l.Article] } else { $null }
    # Off-Broadway dates are all by hand: an article's preview sentence is usually about another production.
    $offB = $l.District -eq 'Off-Broadway'
    $preview = if ($offB) { $l.FirstPreview } elseif ($a) { Find-FirstPreview $a.Text $l.Opening } else { $null }
    $tonys = if ($offB) { @() } elseif ($tonyWinners) { Find-Tonys @($l.Article, $(if ($a) { $a.Title })) $l.Opening $tonyWinners } else { @() }
    $show = [ordered]@{
        id           = $null
        title        = $l.Title
        district     = $l.District
        stage        = if ($l.PSObject.Properties['Stage'] -and $l.Stage) { $l.Stage } else { $null }
        type         = if ($l.Type) { $l.Type } else { $null }
        theater      = $l.Theater
        address      = if ($l.Address) { $l.Address } elseif ($l.Theater -and $addresses.ContainsKey($l.Theater)) { $addresses[$l.Theater] } else { $null }
        firstPreview = Format-Date $preview
        opening      = Format-Date $l.Opening
        openingLabel = $l.OpeningLabel
        closing      = Format-Date $l.Closing
        openRun      = [bool]$l.OpenRun
        summary      = if ($a) { $a.Summary } else { $null }
        schedule     = $null
        stars        = @()
        tonys        = @($tonys | Where-Object { $_ })   # always a list, even when empty
        wikipedia    = if ($a) { $a.Title } else { $null }   # a red link (no article yet) isn't kept
        wikidata     = if ($a) { $a.Wikidata } else { $null }
        lastSeen     = $todayText
    }

    # Same production as one already in the registry: same article (or title), and that one hadn't closed
    # well before this one opens. A revival years later gets a new id.
    $newOpening = if ($l.Opening) { $l.Opening } else { $TodayDate }
    $match = $null
    foreach ($r in $registry.Values) {
        if ($seen.ContainsKey($r.id) -or -not (Test-SameShow $r $show)) { continue }
        $rClosing = if ($r.closing) { ConvertTo-Date $r.closing } else { $null }
        if ($null -eq $rClosing -or $rClosing -ge $newOpening.AddDays(-7)) { $match = $r; break }
    }
    if ($match) {
        $show.id = $match.id
        # Tony pages unreadable this week: keep what the registry already knew.
        if ($null -eq $tonyWinners -and -not $offB -and $match.Contains('tonys')) { $show.tonys = $match.tonys }
    } else {
        $id = Get-Slug $l.Title
        if ($registry.Contains($id)) { $id = "$id-$($newOpening.Year)" }
        $n = 2
        while ($registry.Contains($id)) { $id = "$(Get-Slug $l.Title)-$($newOpening.Year)-$n"; $n++ }
        $show.id = $id
        Write-Host "  new: $id"
    }
    $registry[$show.id] = $show
    $seen[$show.id] = $true
}

# A show that was listed before but isn't now, with no closing date or one still ahead, ended early (or
# was cancelled): it closed on the day it was last seen. If it was only dropped by mistake, it matches its
# old entry again when it reappears and gets its dates back.
foreach ($r in $registry.Values) {
    if ($seen.ContainsKey($r.id)) { continue }
    $rClosing = if ($r.closing) { ConvertTo-Date $r.closing } else { $null }
    if ($null -eq $rClosing -or $rClosing -gt $TodayDate) {
        Write-Host "  no longer listed: $($r.id) (closing set to $($r.lastSeen))"
        $r.closing = $r.lastSeen
        $r.openRun = $false
    }
}

# Published shows: the registry plus hand-kept extras (schedule, stars, corrections).
$known = @('schedule', 'stars', 'nytPick', 'tonys', 'district', 'firstPreview', 'opening', 'closing', 'openRun', 'type', 'theater', 'address', 'summary', 'title')
$shows = foreach ($r in ($registry.Values | Sort-Object { $_.title })) {
    $out = [ordered]@{}
    foreach ($k in $r.Keys) { if ($k -ne 'lastSeen') { $out[$k] = $r[$k] } }
    if ($extras.ContainsKey($r.id)) {
        foreach ($p in $extras[$r.id].PSObject.Properties) {
            if ($known -contains $p.Name) { $out[$p.Name] = $p.Value }
            elseif ($p.Name -notlike '_*') { Write-Warning "extras.json: unknown field '$($p.Name)' for $($r.id)" }
        }
    }
    $out
}
foreach ($id in $extras.Keys) { if (-not $registry.Contains($id)) { Write-Warning "extras.json: no show with id '$id'" } }

# Published files are compact (smaller downloads); registry.json is indented so its changes read well in git.
function Write-Json($obj, [string]$path, [switch]$Compress) {
    $json = ConvertTo-Json -InputObject $obj -Depth 10 -Compress:$Compress
    [IO.File]::WriteAllText($path, ($json -replace "`r`n", "`n") + "`n", $Utf8)
}

Write-Json ([ordered]@{ shows = @($registry.Values | ForEach-Object { $_ }) }) $RegistryPath

New-Item -ItemType Directory -Force $SiteDir | Out-Null
$showsPath = Join-Path $SiteDir 'shows.json'
$oldHash = if (Test-Path $showsPath) { (Get-FileHash $showsPath -Algorithm SHA256).Hash.ToLowerInvariant() } else { '' }
Write-Json ([ordered]@{ schema = 1; shows = @($shows) }) $showsPath -Compress
$hash = (Get-FileHash $showsPath -Algorithm SHA256).Hash.ToLowerInvariant()

# A new version only when the shows changed, so phones don't download the same data again.
$manifestPath = Join-Path $SiteDir 'manifest.json'
if ($hash -ne $oldHash -or -not (Test-Path $manifestPath)) {
    $manifest = [ordered]@{
        schema  = 1
        version = [DateTime]::UtcNow.ToString('yyyy-MM-ddTHHmm', $Culture) + 'Z'
        sources = @('wikipedia', 'wikidata')
        files   = [ordered]@{
            shows = [ordered]@{ path = 'shows.json'; bytes = (Get-Item $showsPath).Length; sha256 = $hash }
        }
    }
    Write-Json $manifest $manifestPath
    Write-Host "Feed version $($manifest.version): $(@($shows).Count) shows"
} else {
    Write-Host "No changes; feed version kept"
}
