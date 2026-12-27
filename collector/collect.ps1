# Reads every feed in sources.json and writes one news.json for the app.
# Runs on Windows PowerShell 5.1 and on PowerShell 7 (GitHub Actions).
# Keep this file plain ASCII: PowerShell 5.1 misreads other characters.
param(
  [string]$OutFile = (Join-Path $PSScriptRoot '../site/news.json'),
  [string]$PreviousUrl = '',   # last published news.json, used when a feed is down
  [int]$MaxPerSource = 60,
  [int]$MaxAgeHours = 36
)
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Net.Http
if ($PSVersionTable.PSVersion.Major -lt 6) {
  [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
  [Net.ServicePointManager]::DefaultConnectionLimit = 8
}

$handler = New-Object System.Net.Http.HttpClientHandler
$handler.AutomaticDecompression = [Net.DecompressionMethods]::GZip -bor [Net.DecompressionMethods]::Deflate
$http = New-Object System.Net.Http.HttpClient($handler)
$http.Timeout = [TimeSpan]::FromSeconds(20)
[void]$http.DefaultRequestHeaders.TryAddWithoutValidation('User-Agent', 'Mozilla/5.0 (compatible; NewsReader/1.0)')

$now = [DateTimeOffset]::UtcNow
$utf8 = New-Object System.Text.UTF8Encoding($false)

function Get-ChildText($node, [string]$name) {
  foreach ($c in $node.ChildNodes) { if ($c.Name -eq $name) { return $c.InnerText.Trim() } }
  return ''
}

function ConvertTo-PlainText([string]$html, [int]$max) {
  $t = [regex]::Replace($html, '<[^>]+>', ' ')
  $t = [Net.WebUtility]::HtmlDecode($t)
  $t = [regex]::Replace($t, '<[^>]+>', ' ')
  $t = [regex]::Replace($t, '\s+', ' ').Trim()
  if ($max -gt 0 -and $t.Length -gt $max) {
    $t = $t.Substring(0, $max)
    $cut = $t.LastIndexOf(' ')
    if ($cut -gt 0) { $t = $t.Substring(0, $cut) }
    $t = $t.TrimEnd(' ', ',', '.', ';', ':') + [char]0x2026
  }
  return $t
}

function Get-ImageUrl($node) {
  $best = ''; $bestWidth = -1
  foreach ($n in $node.SelectNodes('.//*')) {
    if ($n.Name -eq 'image:loc' -and -not $best) { $best = $n.InnerText.Trim(); continue }
    if ($n.Name -in 'media:content', 'media:thumbnail', 'enclosure') {
      $url = $n.GetAttribute('url')
      $type = $n.GetAttribute('type')
      if (-not $url -or ($type -and $type -notlike 'image*') -or $n.GetAttribute('medium') -eq 'video') { continue }
      $w = 0; [void][int]::TryParse($n.GetAttribute('width'), [ref]$w)
      if ($w -gt $bestWidth) { $best = $url; $bestWidth = $w }
    }
  }
  if (-not $best) {
    $m = [regex]::Match($node.InnerText, '<img[^>]+src="([^"]+)"')
    if ($m.Success) { $best = $m.Groups[1].Value }
  }
  $best = [Net.WebUtility]::HtmlDecode($best)
  # WordPress feeds hand out a 150px crop; the full picture has the same name without the size.
  $best = [regex]::Replace($best, '-150x150(\.\w+)$', '$1')
  if ($best -like 'https://*') { return $best }
  return ''
}

$previous = @()
if ($PreviousUrl) {
  try { $previous = @(($http.GetStringAsync($PreviousUrl).Result | ConvertFrom-Json).items) }
  catch { Write-Host 'No earlier news.json to fall back on.' }
}

$sources = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'sources.json'), $utf8) | ConvertFrom-Json
$items = New-Object System.Collections.ArrayList
$status = New-Object System.Collections.ArrayList

# Ask every site at the same time; the answers are read one by one below.
$tasks = @{}
foreach ($s in $sources) { if (-not $tasks.ContainsKey($s.url)) { $tasks[$s.url] = $http.GetByteArrayAsync($s.url) } }

foreach ($s in $sources) {
  # Topic feeds are slower and only fill the Topics tab: fewer stories, kept for a week.
  $isTopic = $s.region -eq "topics"
  $max = $MaxPerSource; $hours = $MaxAgeHours; $keep = 24; $textLength = 300
  if ($isTopic) { $max = 20; $hours = 168; $keep = 168; $textLength = 200 }
  $count = 0; $ok = $true
  try {
    # The usual feed first, then the backup if that one fails or comes back empty.
    $nodes = $null; $isSitemap = $false
    foreach ($address in @($s.url, $s.fallback)) {
      if (-not $address) { continue }
      try {
        if ($address -eq $s.url) { $bytes = $tasks[$address].GetAwaiter().GetResult() }
        else { $bytes = $http.GetByteArrayAsync($address).GetAwaiter().GetResult() }
        $xml = New-Object System.Xml.XmlDocument
        $xml.XmlResolver = $null
        $stream = New-Object IO.MemoryStream(, $bytes)
        $xml.Load($stream)
        # CNN and The Times publish a news sitemap (a list of <url> entries) instead of an RSS feed.
        $nodes = $xml.SelectNodes('//item')
        $isSitemap = $nodes.Count -eq 0
        if ($isSitemap) { $nodes = $xml.SelectNodes("//*[local-name()='url']") }
        if ($nodes.Count -gt 0) { break }
        throw 'the feed is empty'
      } catch {
        if ($address -ne $s.url -or -not $s.fallback) { throw }
        Write-Host ("{0}: using the backup feed - {1}" -f $s.id, $_.Exception.Message)
      }
    }
    $seen = @{}; $pos = 0
    foreach ($n in $nodes) {
      if ($count -ge $max) { break }
      $titleText = Get-ChildText $n 'title'; $link = Get-ChildText $n 'link'; $date = Get-ChildText $n 'pubDate'
      if ($isSitemap) {
        $link = Get-ChildText $n 'loc'
        foreach ($m in $n.SelectNodes('.//*')) {
          if ($m.Name -eq 'news:title') { $titleText = $m.InnerText } elseif ($m.Name -eq 'news:publication_date') { $date = $m.InnerText }
        }
      }
      # Bing wraps the article address in its own link
      if ($link -match '^https?://www\.bing\.com/.*[?&]url=([^&]+)') { $link = [Uri]::UnescapeDataString($Matches[1]) }
      if ($s.skip -and $link -match $s.skip) { continue }
      $title = ConvertTo-PlainText $titleText 0
      if ($s.suffix) { $title = [regex]::Replace($title, '\s+[-|]\s+' + [regex]::Escape($s.suffix) + '\s*$', '') }
      # "only" keeps one section of a feed that mixes news, sport and lifestyle.
      if ($s.only -and $link -notlike ('*' + $s.only + '*')) { continue }
      if ($title.Length -lt 12 -or $link -notmatch '^https?://' -or $seen.ContainsKey($title)) { continue }
      $when = $now
      if (-not [DateTimeOffset]::TryParse($date, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeUniversal, [ref]$when)) { continue }
      if ($when -gt $now) { $when = $now }
      $pos++
      if (($now - $when).TotalHours -gt $hours) { continue }
      $seen[$title] = $true
      $text = ''
      if ($s.url -notlike '*news.google.com*') { $text = ConvertTo-PlainText (Get-ChildText $n 'description') $textLength }
      [void]$items.Add([ordered]@{
        source = $s.id; title = $title; url = $link; text = $text
        image = (Get-ImageUrl $n); time = $when.ToUnixTimeSeconds(); pos = $pos
      })
      $count++
    }
    if ($count -eq 0) { throw 'feed had no recent stories' }
    # Some feeds only list the last hour or two, so keep stories from earlier runs.
    $cutoff = $now.AddHours(-$keep).ToUnixTimeSeconds()
    foreach ($p in $previous) {
      if ($count -ge $max) { break }
      if ($p.source -ne $s.id -or $p.time -lt $cutoff -or $seen.ContainsKey($p.title)) { continue }
      $seen[$p.title] = $true
      $p.pos = 99
      [void]$items.Add($p); $count++
    }
  } catch {
    $ok = $false
    Write-Host ("{0}: FAILED - {1}" -f $s.id, $_.Exception.Message)
    $cutoff = $now.AddHours(-$hours).ToUnixTimeSeconds()
    foreach ($p in $previous) {
      if ($p.source -eq $s.id -and $p.time -gt $cutoff) { [void]$items.Add($p); $count++ }
    }
  }
  Write-Host ("{0}: {1} stories" -f $s.id, $count)
  [void]$status.Add([ordered]@{ id = $s.id; name = $s.name; region = $s.region; topic = $s.topic; lang = $s.lang; ordered = [bool]$s.ordered; ok = $ok; count = $count })
}

if ($items.Count -eq 0) { throw 'No feed could be read, so the published news stays as it is.' }

$json = [ordered]@{ updated = $now.ToUnixTimeSeconds(); sources = $status.ToArray(); items = $items.ToArray() } | ConvertTo-Json -Depth 5 -Compress
$full = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutFile)
[IO.File]::WriteAllText($full, $json, $utf8)
Write-Host ("Wrote {0} stories" -f $items.Count)
