#Requires -Version 5.1
<#
universal.ps1 - Windows port of universal.sh for Amazon Fire TV devices (2022+ / Fire OS 7-8):
  - debloat via `pm disable-user` (reversible: every change is recorded to a restore script)
  - optionally disable the Fire TV system-update checker
  - optionally uninstall (not just disable) a handful of streaming/social apps on request
  - install your chosen apps (TizenTube Cobalt, PhairPlay, Stremio, Myspoti, NetGuard, FreeMyTV)
  - optionally install the Home-redirect helper (fork's dev release) so pressing Home reopens
    FreeMyTV, or install the third-party Home Redirect app instead (any launcher, Fire OS 7/8)

Usage:
  .\universal.ps1                       interactive run against an already-adb-connected
                                         device, or prompts for the TV's IP
  $env:TV_HOST = "192.168.1.246"; .\universal.ps1   skip the IP prompt
  .\universal.ps1 -Restore              re-enable everything the most recent run disabled

Kept in sync with universal.sh by hand -- this is a separate port, not auto-generated, so if you
change one, change the other.

Differences from universal.sh (Windows has no bash, so a few things are simplified):
  - Downloads run one at a time instead of in the background while other questions are asked.
  - FreeMyTV's local source build (build.sh is itself a bash script) isn't ported here -- this
    script always installs FreeMyTV from the fork's dev-release APK, or the generic upstream
    release if that's unreachable. For a local build with your own config.properties, use Git
    Bash or WSL and run build.sh directly, same as before.
  - The Home-redirect helper (extras/home-redirect, a plain Gradle Android project) CAN still
    be built locally here with gradlew.bat if you have a JDK + Android SDK, same as the fork's
    dev release being tried first either way.
  - The arrow-key checkbox app picker becomes a numbered toggle list (type numbers to flip them,
    Enter to confirm) -- simpler and more portable across Windows PowerShell 5.1 and PowerShell 7+.
#>

param(
    [switch]$Restore
)

$ErrorActionPreference = 'Continue'

### ---------------------------------------------------------------- helpers
function Write-Info { param([string]$Msg) Write-Host "-> $Msg" -ForegroundColor Cyan }
function Write-Ok   { param([string]$Msg) Write-Host "OK  $Msg" -ForegroundColor Green }
function Write-Warn2 { param([string]$Msg) Write-Host "!   $Msg" -ForegroundColor Yellow }
function Write-Err2  { param([string]$Msg) Write-Host "X   $Msg" -ForegroundColor Red }
function Write-Box {
    param([string]$Text)
    $line = " $Text "
    $dash = '-' * $line.Length
    Write-Host "+$dash+" -ForegroundColor Green
    Write-Host "|$line|" -ForegroundColor Green
    Write-Host "+$dash+" -ForegroundColor Green
}

function Confirm-Action {
    param([string]$Question, [string]$DefaultAns = 'Y')
    $hint = if ($DefaultAns -eq 'N') { '[y/N]' } else { '[Y/n]' }
    $ans = Read-Host "$Question $hint"
    if ([string]::IsNullOrWhiteSpace($ans)) { $ans = $DefaultAns }
    return $ans -match '^[Yy]'
}

function Test-CommandExists {
    param([string]$Name)
    return [bool](Get-Command $Name -ErrorAction SilentlyContinue)
}

function Assert-Command {
    param([string]$Name, [string]$Hint)
    if (-not (Test-CommandExists $Name)) {
        Write-Err2 "$Name not found. $Hint"
        exit 1
    }
}

# Select-Multiple "Title" @("label1","label2",...) @(1,0,...) -- a numbered toggle list standing
# in for universal.sh's arrow-key checkbox (no portable raw-console-key reading across Windows
# PowerShell 5.1 and PowerShell 7+). Type space-separated numbers to flip them, 'a'/'n' for
# all/none, blank Enter to confirm. Returns a bool array in the same order as Items.
function Select-Multiple {
    param([string]$Title, [string[]]$Items, [int[]]$Defaults)
    $checked = [bool[]]($Defaults | ForEach-Object { $_ -eq 1 })
    while ($true) {
        Write-Host ""
        Write-Host "$Title" -ForegroundColor White
        for ($i = 0; $i -lt $Items.Count; $i++) {
            $mark = if ($checked[$i]) { '[x]' } else { '[ ]' }
            Write-Host ("  {0,2}) {1} {2}" -f ($i + 1), $mark, $Items[$i])
        }
        $resp = Read-Host "Numbers to toggle (space-separated), 'a' all, 'n' none, blank Enter to confirm"
        if ([string]::IsNullOrWhiteSpace($resp)) { break }
        if ($resp -match '^[Aa]$') { for ($i = 0; $i -lt $checked.Count; $i++) { $checked[$i] = $true }; continue }
        if ($resp -match '^[Nn]$') { for ($i = 0; $i -lt $checked.Count; $i++) { $checked[$i] = $false }; continue }
        foreach ($tok in ($resp -split '\s+')) {
            if ($tok -match '^\d+$') {
                $idx = [int]$tok - 1
                if ($idx -ge 0 -and $idx -lt $checked.Count) { $checked[$idx] = -not $checked[$idx] }
            }
        }
    }
    return $checked
}

$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$StateDir = Join-Path $env:USERPROFILE '.firetv-universal'
New-Item -ItemType Directory -Force -Path $StateDir | Out-Null
$Ts = Get-Date -Format 'yyyyMMdd-HHmmss'
$WorkDir = Join-Path $env:TEMP "firetv-universal-$Ts-$(Get-Random)"
New-Item -ItemType Directory -Force -Path $WorkDir | Out-Null
$StateFile = Join-Path $StateDir "restore-$Ts.ps1"
$Device = ''
$Arch = 'arm64-v8a'

try {

### ---------------------------------------------------------------- adb connect
function Assert-Adb { Assert-Command 'adb' "Install it with: winget install Google.PlatformTools" }

function Connect-Device {
    Assert-Adb
    $existing = (& adb devices) -split "`n" | Select-Object -Skip 1 |
        Where-Object { $_ -match '\bdevice$' } | ForEach-Object { ($_ -split '\s+')[0] } | Select-Object -First 1
    if ($existing) {
        $script:Device = $existing
        Write-Info "Using already-connected ADB device: $existing"
        return
    }

    while ($true) {
        $ip = $env:TV_HOST
        if ([string]::IsNullOrWhiteSpace($ip)) {
            $ip = Read-Host "No ADB device connected. Enter the Fire TV's IP address"
        }
        $env:TV_HOST = ''   # only honor it once; a retry always re-prompts
        if ([string]::IsNullOrWhiteSpace($ip)) { Write-Err2 "No IP given."; continue }
        if ($ip -notmatch ':') { $ip = "${ip}:5555" }
        Write-Info "Connecting to $ip ..."
        Write-Info "First connection: the TV will show an 'Allow USB debugging?' prompt -- accept it there; this waits for it instead of giving up right away."
        & adb connect $ip | Out-Null

        $waited = 0; $maxWait = 45; $lastState = ''
        $connected = $false
        while ($waited -lt $maxWait) {
            $line = (& adb devices) -split "`n" | Where-Object { $_ -match [regex]::Escape($ip) } | Select-Object -First 1
            $state = if ($line) { ($line -split '\s+')[1] } else { '' }
            if ($state -eq 'device') { $script:Device = $ip; Write-Ok "Connected: $ip"; $connected = $true; break }
            if ($state -ne $lastState) {
                switch ($state) {
                    'unauthorized' { Write-Info "Reached the TV -- waiting for you to accept 'Allow USB debugging?' on screen ..." }
                    'offline'      { Write-Info "Device showed up offline, retrying the connect ..." }
                    default        { Write-Info "No response yet from $ip, retrying ..." }
                }
                $lastState = $state
            }
            Write-Host -NoNewline ("`r  waiting ({0,2}s/{1}s, adb state: {2})   " -f $waited, $maxWait, $(if ($state) { $state } else { 'none' }))
            Start-Sleep -Seconds 1
            $waited++
            & adb connect $ip | Out-Null
        }
        Write-Host ""
        if ($connected) { return }

        Write-Err2 "Could not connect to $ip after ${maxWait}s."
        Write-Err2 "Check: Settings > My Fire TV > Developer options > ADB debugging is ON, and accept the on-TV prompt."
        if (-not (Confirm-Action "Try again (same or a different IP)?" 'Y')) { exit 1 }
    }
}

### ---------------------------------------------------------------- restore mode
if ($Restore) {
    Connect-Device
    $latest = Get-ChildItem -Path $StateDir -Filter 'restore-*.ps1' -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if (-not $latest) { Write-Err2 "No saved restore file in $StateDir"; exit 1 }
    Write-Info "Restoring from $($latest.FullName) ..."
    & $latest.FullName $Device
    Write-Ok "Restore done."
    exit 0
}

### ---------------------------------------------------------------- device detection
$Manufacturer = ''; $Model = ''; $Brand = ''; $FireOs = ''; $AndroidVer = ''; $Abis = ''
$FireOsMajor = ''
$PkgListAll = ''; $PkgListDisabled = ''

function Get-Prop { param([string]$Name) (& adb -s $Device shell getprop $Name) -replace "`r", '' }

function Get-DeviceInfo {
    $script:Manufacturer = Get-Prop 'ro.product.manufacturer'
    $script:Model = Get-Prop 'ro.product.model'
    $script:Brand = Get-Prop 'ro.product.brand'
    $script:FireOs = Get-Prop 'ro.build.version.fireos'
    $script:AndroidVer = Get-Prop 'ro.build.version.release'
    $script:Abis = Get-Prop 'ro.product.cpu.abilist'

    Write-Info "Reading the device's installed-package list ..."
    $script:PkgListAll = ((& adb -s $Device shell pm list packages) -join "`n") -replace "`r", ''
    $script:PkgListDisabled = ((& adb -s $Device shell pm list packages -d) -join "`n") -replace "`r", ''
    $hasLauncher = $PkgListAll -split "`n" | Where-Object { $_.Trim() -eq 'package:com.amazon.tv.launcher' }

    Write-Host ""
    Write-Info "Device: $(if ($Model) { $Model } else { 'unknown' })  (brand: $(if ($Brand) { $Brand } else { '?' }), manufacturer: $(if ($Manufacturer) { $Manufacturer } else { '?' }))"
    if ($FireOs) { Write-Info "Fire OS: $FireOs  (Android $AndroidVer)" }
    Write-Info "CPU ABIs: $(if ($Abis) { $Abis } else { 'unknown' })"

    if ($Manufacturer -match 'Amazon' -or $FireOs -or $hasLauncher) {
        Write-Ok "Detected a Fire TV device."
    } else {
        Write-Warn2 "This does not look like a Fire TV (no Fire OS build property, no com.amazon.tv.launcher)."
        Write-Warn2 "universal.ps1 is written and tested for Fire TV only -- package names below assume Fire OS."
        if (-not (Confirm-Action "Continue anyway on this non-Fire-TV device?" 'N')) { Write-Err2 "Aborted."; exit 1 }
    }

    if ($FireOs) {
        $script:FireOsMajor = ($FireOs -split '\.')[0]
        if ($FireOsMajor -match '^\d+$' -and [int]$FireOsMajor -lt 7) {
            Write-Warn2 "Fire OS $FireOs detected -- this script targets 2022-and-up Fire TV devices (Fire OS 7/8)."
            Write-Warn2 "Older Fire OS may refuse 'pm disable-user' outright (needs 'pm hide' + root instead),"
            Write-Warn2 "and some package names below may not exist on it."
            Write-Warn2 "Note: the Home-redirect helper (Home button -> FreeMyTV) on Fire OS 6 uses a different,"
            Write-Warn2 "newer, less-tested mechanism (accessibility services never start there at all) --"
            Write-Warn2 "just the Home button, not the quick-app remote buttons."
            if (-not (Confirm-Action "Continue anyway?" 'N')) { Write-Err2 "Aborted."; exit 1 }
        }
    }

    $script:Arch = if ($Abis -match 'arm64-v8a') { 'arm64-v8a' } else { 'armeabi-v7a' }
}

### ---------------------------------------------------------------- debloat engine
$NeverTouch = @(
    'com.amazon.tv.launcher', 'com.amazon.tv.settings', 'com.amazon.tv.settings.v2',
    'com.amazon.venezia', 'com.amazon.tigris', 'com.amazon.tv.ime',
    'com.amazon.vizzini', 'com.amazon.aria', 'com.amazon.cardinal',
    'com.amazon.cast.sink', 'com.amazon.dialservice', 'com.amazon.ssdpservice',
    'com.amazon.whisperlink.core.sdk.android', 'com.amazon.whisperplay.fling.receiver',
    'com.amazon.tv.oobe', 'com.amazon.firebat', 'com.amazon.tv.support', 'com.amazon.logan'
)
function Test-Protected { param([string]$Pkg) return $NeverTouch -contains $Pkg }

function Test-PkgPresent {
    param([string[]]$Pkgs)
    foreach ($p in $Pkgs) { if ($PkgListAll -split "`n" | Where-Object { $_.Trim() -eq "package:$p" }) { return $true } }
    return $false
}
function Test-PkgDisabled { param([string]$Pkg) return [bool]($PkgListDisabled -split "`n" | Where-Object { $_.Trim() -eq "package:$Pkg" }) }

function Test-CategoryDone {
    param([string]$PkgsStr)
    foreach ($pkg in ($PkgsStr -split '\s+' | Where-Object { $_ })) {
        if ((Test-PkgPresent @($pkg)) -and -not (Test-PkgDisabled $pkg)) { return $false }
    }
    return $true
}

"# Re-enables what this universal.ps1 run (at $Ts) disabled. Usage: & '$StateFile' <adb-serial>" | Set-Content -Path $StateFile
$DisabledCount = 0

function Disable-Pkgs {
    param([string]$Label, [string[]]$Pkgs)
    foreach ($pkg in $Pkgs) {
        if (Test-Protected $pkg) { Write-Warn2 "skip (protected by universal.ps1): $pkg"; continue }
        $present = (& adb -s $Device shell pm list packages $pkg) -replace "`r", ''
        if (-not $present) { continue }
        $wasDisabled = (& adb -s $Device shell pm list packages -d $pkg) -replace "`r", ''
        $out = (& adb -s $Device shell pm disable-user --user 0 $pkg 2>&1) -join "`n" -replace "`r", ''
        if ($out -match 'disabled') {
            Write-Host "   disabled  $pkg   # $Label"
            $script:DisabledCount++
            if (-not $wasDisabled) {
                "& adb -s `$args[0] shell pm enable $pkg | Out-Null; Write-Host 're-enabled $pkg'" | Add-Content -Path $StateFile
            }
        } else {
            Write-Warn2 "could not disable $pkg (protected by Fire OS, or needs root): $out"
        }
    }
}

### ---------------------------------------------------------------- package data
$PkgsTelemetry = 'com.amazon.client.metrics.api com.amazon.metrics.api com.amazon.tv.fw.metrics com.amazon.wirelessmetrics.service com.amazon.perfcollection com.amazon.dp.logger com.amazon.ceviche com.amazon.tv.developer.dataservice com.amazon.wifilocker com.amazon.device.telemetry.emitter'
$PkgsAds = 'com.amazon.kso.blackbird com.amazon.sneakpeek com.amazon.hybridadidservice com.amazon.hedwig com.amazon.tv.easyupgrade com.amazon.device.sale.service com.amazon.shoptv.client com.amazon.shoptv.firetv.client com.amazon.minitv.android.app com.amazon.imdb.tv.android.app com.amazon.csm.htmlruntime'
$PkgsBloat = 'com.amazon.tahoe com.amazon.bueller.music com.amazon.bueller.photos com.amazon.cloud9 com.amazon.tv.website_launcher com.imdb.livingroom.firetv com.amazon.tmm.tutorial com.amazon.storm.lightning.tutorial com.amazon.whad com.amazon.whasettings com.amazon.wha.mediabrowserservice com.amazon.whisperjoin.middleware.np com.amazon.whisperjoin.wss.wifiprovisioner com.amazon.tv.ffsprovisioneeclient com.amazon.ods.kindleconnect com.amazon.gamehub com.amazon.livedeviceservice com.amazon.franktvinput com.amazon.tv.livetv com.amazon.recess com.amazon.naatyam com.amazon.neodelegate com.android.printspooler'
$PkgsNoise = 'com.amazon.privacypassservice com.amazon.providers.contentsupport com.amazon.systemnotices com.amazon.tv.releasenotes com.amazon.uxnotification'
$PkgsAlexaExtras = 'com.amazon.tv.alexaalerts com.amazon.tv.alexanotifications com.amazon.alexa.externalmediaplayer.fireos com.amazon.alexamediaplayer.runtime.ftv com.amazon.aiondec'
$OtaPackages = 'com.amazon.device.software.ota'
$ExtraDisable = ''

# Get-CleanYourTvDebloat -- same idea as universal.sh's fetch_cleanyourtv_debloat: pulls this exact
# device model's debloat list from github.com/Gathin23/cleanyourtv (300+ device examples) and
# merges it into the categories above. Needs the `gh` CLI (same as universal.sh); skipped quietly
# if it isn't installed.
function Get-CleanYourTvDebloat {
    param([string]$ModelName)
    if ([string]::IsNullOrWhiteSpace($ModelName)) { return }
    if (-not (Test-CommandExists 'gh')) { return }
    $path = (& gh api "search/code?q=$ModelName+repo:Gathin23/cleanyourtv" --jq '.items[] | select(.path | test("^examples/.*/debloat\\.txt$")) | .path' 2>$null) | Select-Object -First 1
    if (-not $path) { Write-Info "No cleanyourtv list found for $ModelName -- using the built-in debloat list."; return }
    $url = "https://raw.githubusercontent.com/Gathin23/cleanyourtv/main/$path"
    try { $content = (Invoke-WebRequest -Uri $url -UseBasicParsing -ErrorAction Stop).Content } catch {
        Write-Warn2 "Found $path on cleanyourtv but couldn't fetch it -- using the built-in debloat list."; return
    }
    if (-not $content) { return }
    $section = ''
    $buckets = @{ telemetry = @(); ads = @(); bloat = @(); alexa = @(); noise = @() }
    foreach ($line in ($content -split "`n")) {
        $line = $line.TrimEnd("`r")
        if ($line.Trim() -eq '') { continue }
        if ($line.StartsWith('#')) {
            if ($line -match '(?i)telemetry|metrics, logs') { $section = 'telemetry' }
            elseif ($line -match '(?i)^# ads,|sponsored') { $section = 'ads' }
            elseif ($line -match '(?i)preloaded') { $section = 'bloat' }
            elseif ($line -match '(?i)alexa extras') { $section = 'alexa' }
            elseif ($line -match '(?i)system notices|notices, releas') { $section = 'noise' }
            elseif ($line -match '(?i)streaming apps') { $section = 'skip' }
            continue
        }
        $pkg = ($line -split '\s+')[0] -replace '#.*$', ''
        if (-not $pkg) { continue }
        if ($buckets.ContainsKey($section)) { $buckets[$section] += $pkg }
    }
    if ($buckets.telemetry) { $script:PkgsTelemetry += ' ' + ($buckets.telemetry -join ' ') }
    if ($buckets.ads) { $script:PkgsAds += ' ' + ($buckets.ads -join ' ') }
    if ($buckets.bloat) { $script:PkgsBloat += ' ' + ($buckets.bloat -join ' ') }
    if ($buckets.alexa) { $script:PkgsAlexaExtras += ' ' + ($buckets.alexa -join ' ') }
    if ($buckets.noise) { $script:PkgsNoise += ' ' + ($buckets.noise -join ' ') }
    Write-Ok "Merged $ModelName's package list from cleanyourtv ($path) into the categories above."
}

### ---------------------------------------------------------------- github release helper
function Get-GithubAsset {
    param([string]$Repo, [string]$Pattern, [bool]$AllowPre = $false)
    try {
        $releases = Invoke-RestMethod -Uri "https://api.github.com/repos/$Repo/releases?per_page=10" -UseBasicParsing -ErrorAction Stop
    } catch { return $null }
    function Find-Asset([bool]$allowPrerelease) {
        foreach ($rel in $releases) {
            if ($rel.prerelease -and -not $allowPrerelease) { continue }
            foreach ($a in $rel.assets) {
                if ($a.name -match $Pattern) { return $a.browser_download_url }
            }
        }
        return $null
    }
    $url = Find-Asset $AllowPre
    if (-not $url -and -not $AllowPre) { $url = Find-Asset $true }
    return $url
}

function Install-ApkFromUrl {
    param([string]$Label, [string]$Url)
    if (-not $Url) { Write-Err2 "No download URL for $Label."; return $false }
    $file = Join-Path $WorkDir (Split-Path -Leaf ($Url -replace '\?.*$', ''))
    Write-Info "Downloading $Label ..."
    try { Invoke-WebRequest -Uri $Url -OutFile $file -UseBasicParsing -ErrorAction Stop } catch {
        Write-Err2 "Download failed for $Label ($Url): $_"; return $false
    }
    return Install-LocalApk -Label $Label -File $file
}

$script:LastInstallFailReason = ''
function Install-LocalApk {
    param([string]$Label, [string]$File)
    if (-not (Test-Path $File)) { Write-Err2 "${Label}: file not found: $File"; return $false }
    Write-Info "Installing $Label on the TV ..."
    $out = (& adb -s $Device install -r -g $File 2>&1) -join "`n"
    $script:LastInstallFailReason = ''
    if ($out -match '(?i)success') { Write-Ok "$Label installed."; return $true }
    switch -Regex ($out) {
        'INSTALL_FAILED_OLDER_SDK' {
            $script:LastInstallFailReason = 'older_sdk'
            Write-Err2 "$Label needs a newer Android version than this TV has (Android $AndroidVer). Not a signing issue -- retrying won't help."
        }
        'INSTALL_FAILED_NO_MATCHING_ABIS' {
            $script:LastInstallFailReason = 'abi'
            Write-Err2 "$Label has no native code for this TV's CPU ($Abis). Wrong architecture, not a signing issue."
        }
        '(INSTALL_FAILED_UPDATE_INCOMPATIBLE|INSTALL_FAILED_VERSION_DOWNGRADE|signatures.*do.*not.*match)' {
            $script:LastInstallFailReason = 'signature'
            Write-Warn2 "${Label}: a different signing key than what's already on the TV (e.g. switching sources)."
        }
        default {
            $script:LastInstallFailReason = 'other'
            Write-Warn2 "$Label install may have failed:"
        }
    }
    Write-Host $out
    return $false
}

### ---------------------------------------------------------------- Home-redirect helper
function Find-BuildTools {
    $jdkCandidates = @($env:JAVA_HOME, "$env:ProgramFiles\Android\Android Studio\jbr", "$env:LOCALAPPDATA\Programs\Android Studio\jbr") | Where-Object { $_ }
    $jh = $jdkCandidates | Where-Object { Test-Path (Join-Path $_ 'bin\javac.exe') } | Select-Object -First 1
    if (-not $jh) { Write-Err2 "No JDK found (checked `$env:JAVA_HOME and Android Studio's bundled JBR)."; return $false }
    $env:JAVA_HOME = $jh
    $env:Path = "$jh\bin;$env:Path"

    $sdkCandidates = @($env:ANDROID_HOME, $env:ANDROID_SDK_ROOT, "$env:LOCALAPPDATA\Android\Sdk") | Where-Object { $_ }
    $sdk = $sdkCandidates | Where-Object { Test-Path (Join-Path $_ 'build-tools') } | Select-Object -First 1
    if (-not $sdk) { Write-Err2 "No Android SDK found (checked `$env:ANDROID_HOME/`$env:ANDROID_SDK_ROOT and the default install location)."; return $false }
    $env:ANDROID_HOME = $sdk
    $env:ANDROID_SDK_ROOT = $sdk
    Write-Info "Using JDK: $env:JAVA_HOME"
    Write-Info "Using Android SDK: $env:ANDROID_HOME"
    return $true
}

function Build-FreeMyTV {
    Write-Info "Trying the fork's dev release (github.com/JObersi10/free-my-tv) first ..."
    $url = Get-GithubAsset -Repo 'JObersi10/free-my-tv' -Pattern '\.apk$' -AllowPre $true
    if ($url) { return Install-ApkFromUrl -Label 'FreeMyTV (fork dev release)' -Url $url }
    Write-Warn2 "Fork's dev release wasn't reachable -- falling back to the generic upstream release"
    Write-Warn2 "(github.com/simbasjungles/free-my-tv). That build won't have our customizations (location,"
    Write-Warn2 "theme, crypto ticker, extra shelf apps, Unsplash background). FreeMyTV's local source build"
    Write-Warn2 "(build.sh) is a bash script -- not ported here; use Git Bash/WSL for a customized local build."
    $url = Get-GithubAsset -Repo 'simbasjungles/free-my-tv' -Pattern '\.apk$' -AllowPre $false
    return Install-ApkFromUrl -Label 'FreeMyTV (generic release)' -Url $url
}

function Build-AndInstallHomeRedirect {
    param([int]$ReplaceHome = 1)
    $launcherDir = Join-Path $ScriptDir 'extras\home-redirect'
    if ($FireOsMajor -match '^\d+$' -and [int]$FireOsMajor -lt 7) {
        Write-Warn2 "Fire OS 6: using the newer, less-tested fallback (HomeWatcherService) -- its own"
        Write-Warn2 "accessibility service never starts there at all. Just the Home button, not the"
        Write-Warn2 "quick-app remote buttons or the keycode watcher below."
    }
    $apk = Join-Path $launcherDir 'app\build\outputs\apk\debug\app-debug.apk'
    Write-Info "Trying the fork's dev release (github.com/JObersi10/free-my-tv) first ..."
    $url = Get-GithubAsset -Repo 'JObersi10/free-my-tv' -Pattern '^HomeRedirect\.apk$' -AllowPre $true
    $installedAlready = $false
    if ($url) {
        if (-not (Install-ApkFromUrl -Label 'Home-redirect helper (fork dev release)' -Url $url)) { return $false }
        $installedAlready = $true
    } else {
        Write-Warn2 "Fork's dev release wasn't reachable -- trying a local build instead."
        if (Test-Path $launcherDir) {
            if (Find-BuildTools) {
                Write-Info "Building the Home-redirect helper (first build downloads Gradle + deps, can take a few minutes) ..."
                "sdk.dir=$($env:ANDROID_HOME -replace '\\', '/')" | Set-Content -Path (Join-Path $launcherDir 'local.properties')
                Push-Location $launcherDir
                & .\gradlew.bat assembleDebug -q --console=plain
                $buildOk = $LASTEXITCODE -eq 0
                Pop-Location
                if (-not $buildOk) { Write-Err2 "Build failed -- see Gradle's output above."; return $false }
            } elseif (Test-Path $apk) {
                Write-Warn2 "No local JDK/SDK either -- installing the app-debug.apk already sitting in extras\home-redirect\ instead. That's whatever was last built there; it may predate recent fixes."
            } else {
                Write-Err2 "No dev release reachable, no local JDK/SDK, and no app-debug.apk already built locally -- skipping the Home-redirect helper."
                return $false
            }
        } else {
            Write-Err2 "extras\home-redirect not found next to universal.ps1 -- skipping."
            return $false
        }
    }
    if (-not $installedAlready) {
        if (-not (Test-Path $apk)) { Write-Err2 "Build did not produce $apk"; return $false }
        if (-not (Install-LocalApk -Label 'Home-redirect helper' -File $apk)) { return $false }
    }
    & adb -s $Device shell pm grant com.gathin.tvhome android.permission.WRITE_SECURE_SETTINGS | Out-Null
    & adb -s $Device shell pm grant com.gathin.tvhome android.permission.READ_LOGS | Out-Null
    & adb -s $Device shell settings put secure enabled_accessibility_services com.gathin.tvhome/com.gathin.tvhome.HomeRedirectService | Out-Null
    & adb -s $Device shell settings put secure accessibility_enabled 1 | Out-Null
    "& adb -s `$args[0] shell pm uninstall com.gathin.tvhome | Out-Null; Write-Host 'removed home-redirect helper'" | Add-Content -Path $StateFile
    & adb -s $Device shell "run-as com.gathin.tvhome mkdir -p files" 2>$null | Out-Null
    if ($ReplaceHome -eq 1) {
        & adb -s $Device shell "run-as com.gathin.tvhome sh -c 'rm -f files/home_redirect_off'" 2>$null | Out-Null
        Write-Ok "Home-redirect helper installed and enabled."
        Write-Info "Escape hatch: FreeMyTV's Shortcuts row has a 'Fire TV Home' button that pauses the redirect for 45s."
        Write-Info "Testing it -- sending a Home keypress in 3s (gives the accessibility service a moment to finish registering) ..."
        Start-Sleep -Seconds 3
        & adb -s $Device shell input keyevent KEYCODE_HOME | Out-Null
    } else {
        & adb -s $Device shell "run-as com.gathin.tvhome sh -c 'touch files/home_redirect_off'" 2>$null | Out-Null
        Write-Ok "Home-redirect helper installed and enabled (Home button left alone -- only used for remapping app buttons below)."
    }
    return $true
}

# Install-HomeRedirectThirdParty -- github.com/Home-Redirect/firetv-home-redirect: a separately
# maintained, more full-featured alternative. Launcher-agnostic, self-updating, and handles Live
# TV + preset app-button remapping itself. Tested on Fire OS 7 and 8 per its own README. Never
# offered alongside the custom helper above -- both grab Home through the same accessibility
# service, so running both is a conflict, not a combination.
function Install-HomeRedirectThirdParty {
    Write-Info "Installing Home Redirect (github.com/Home-Redirect/firetv-home-redirect) ..."
    $url = Get-GithubAsset -Repo 'Home-Redirect/firetv-home-redirect' -Pattern '^home-redirect\.apk$' -AllowPre $false
    if (-not (Install-ApkFromUrl -Label 'Home Redirect (third-party)' -Url $url)) { return $false }
    Write-Info "Running its own setup command (grants the permissions its README lists: WRITE_SECURE_SETTINGS,"
    Write-Info "READ_LOGS, SYSTEM_ALERT_WINDOW, the deviceidle whitelist, REQUEST_INSTALL_PACKAGES) ..."
    & adb -s $Device shell "content read --uri content://app.homeredirect.tv/setup | sh" 2>$null | Out-Null
    "& adb -s `$args[0] shell `"content read --uri content://app.homeredirect.tv/undo | sh`" | Out-Null; & adb -s `$args[0] shell pm uninstall app.homeredirect.tv | Out-Null; Write-Host 'removed Home Redirect (third-party)'" | Add-Content -Path $StateFile
    Write-Ok "Home Redirect installed and set up. Open it on the TV once -- it'll ask which launcher Home should open (pick FreeMyTV, or whatever you're using) and offers Live TV/preset-button remapping from its own settings screen."
    return $true
}

# Set-ButtonRedirects -- lets the remote's dedicated quick-launch app buttons (Netflix, Prime
# Video, Disney+, Peacock, ...) open something else instead, or just bounce back. Needs the custom
# Home-redirect helper already installed+enabled. Fire OS never hands these buttons to
# accessibility's onKeyEvent, so this watches for the real app's window appearing and jumps away
# before the user settles on it -- nothing here is hardcoded, it detects each button live.
function Set-ButtonRedirects {
    param([int]$InstalledHomeRedirect)
    Write-Host ""
    if (-not (Confirm-Action "Remap the remote's dedicated app-launch buttons (Netflix/Prime Video/Disney+/Peacock/Live TV/etc. -- whichever ones your remote actually has, not every remote has all of them) to open something else, or turn them off?" 'N')) { return }
    Write-Info "When a remapped button's app is actually installed, a brief on-screen notice shows for about 2s"
    Write-Info "before the redirect -- press Enter/center on the remote to skip it right away. Buttons whose app"
    Write-Info "isn't installed redirect silently (there's no app window to name)."

    if ($InstalledHomeRedirect -ne 1) {
        Write-Info "This needs the same small Home-redirect helper app (just the Home button itself stays alone,"
        Write-Info "since you said no to replacing it -- only the app-button remapping below uses it)."
        if (-not (Build-AndInstallHomeRedirect -ReplaceHome 0)) { Write-Err2 "Couldn't install it -- skipping button remapping."; return }
    }

    # Live TV's button works through the same generic "press it, see what opens" detection loop
    # below as any other quick-launch button -- but com.amazon.tv.livetv is in the "bloat" debloat
    # category above, so an already-debloated device has it disabled, and a disabled app opens
    # nothing to detect. Catch that case and offer the one-call fix instead of making the person
    # retrace which earlier menu did it.
    if ((Test-PkgPresent @('com.amazon.tv.livetv')) -and (Test-PkgDisabled 'com.amazon.tv.livetv')) {
        Write-Warn2 "Your remote may have a dedicated Live TV button -- it's currently disabled (from the debloat"
        Write-Warn2 "menu above), so pressing it won't open anything to detect. Skip this if your remote has no"
        Write-Warn2 "Live TV button, or you don't want it back."
        if (Confirm-Action "Re-enable Live TV (com.amazon.tv.livetv) so its button can be detected and remapped below?" 'Y') {
            & adb -s $Device shell pm enable com.amazon.tv.livetv | Out-Null
        }
    }

    Write-Info "Fetching the apps actually installed on this TV ..."
    $appPkgs = ((& adb -s $Device shell "cmd package query-activities --brief -a android.intent.action.MAIN -c android.intent.category.LEANBACK_LAUNCHER") -join "`n") -replace "`r", '' -split "`n" |
        Where-Object { $_ -match '^\s*[A-Za-z0-9_.]+/[A-Za-z0-9_.]+\s*$' } |
        ForEach-Object { ($_.Trim() -split '/')[0] } | Sort-Object -Unique
    if (-not $appPkgs -or $appPkgs.Count -eq 0) { Write-Err2 "Couldn't read this TV's installed-app list -- skipping button remapping."; return }
    Write-Ok "Found $($appPkgs.Count) openable app(s) on this TV."

    Write-Warn2 "Heads up: if the button's app is actually installed, remapping it means that app stops opening"
    Write-Warn2 "entirely -- not just from this button. Fire OS can't tell 'pressed the button' from 'tapped the"
    Write-Warn2 "app's own icon', so this redirect fires either way."

    Write-Info "Button layout differs by remote, so press each one you want to remap (one at a time) -- I'll"
    Write-Info "detect what it currently opens. If its app isn't installed, pressing it opens the Amazon"
    Write-Info "Appstore -- I can still remap that button by reading the raw keypress from the log instead."
    Write-Info "Press Enter with nothing typed when you're done."

    $detected = @()
    while ($detected.Count -lt 8) {
        $n = Read-Host "Press a quick-launch button now, then Enter here (blank Enter to stop)"
        if ([string]::IsNullOrWhiteSpace($n)) { break }
        $dump = (& adb -s $Device shell dumpsys activity activities) -join "`n"
        $m = [regex]::Match($dump, 'mResumedActivity.*u0 ([^ /]+)/')
        $pkg = if ($m.Success) { $m.Groups[1].Value } else { '' }
        if (-not $pkg) { Write-Warn2 "Couldn't read what's in front right now -- try again."; continue }

        if ($pkg -eq 'com.amazon.venezia') {
            $logLine = ((& adb -s $Device shell "logcat -d | grep -m1 'Remote button pressed'") -join "`n")
            $km = [regex]::Match($logLine, 'keyCode: (\d+)')
            if (-not $km.Success) {
                Write-Warn2 "That opened the Amazon Appstore (app not installed) and I couldn't read the keycode from the log -- either install the app and press the button again, or try again now."
                continue
            }
            $keycode = $km.Groups[1].Value
            $pkg = "KEY$keycode"
            Write-Ok "Detected: button sends keycode $keycode (its app isn't installed, so it opens the Appstore)"
            if (-not (Confirm-Action "Reprogram this button?" 'Y')) { Write-Info "Skipping it -- press a different button, or blank Enter to stop."; continue }
            if ($detected -contains $pkg) { Write-Warn2 "keycode $keycode was already detected -- press a different button, or blank Enter to stop."; continue }
            $detected += $pkg
            continue
        }
        if ($pkg -eq 'com.amazon.tv.launcher') {
            Write-Warn2 "That opened Amazon's own home screen, not a separate app -- can't remap this one via"
            Write-Warn2 "window-watching, skipping it. Two different things cause this, in order of likelihood:"
            Write-Warn2 "  1. Live TV (com.amazon.tv.livetv) is disabled -- the actual root cause in a real report"
            Write-Warn2 "     (github.com/toolicious/home-on-fire/issues/12). If you declined re-enabling it above,"
            Write-Warn2 "     go back and do that, then try this button again."
            Write-Warn2 "  2. Rarer: some Fire OS 8 'tab bar' home screens route Live TV to a highlighted tab inside"
            Write-Warn2 "     the launcher itself (distinguishable only by which nav tab has accessibility focus, not"
            Write-Warn2 "     by package) instead of opening a separate window at all -- still unconfirmed and"
            Write-Warn2 "     unresolved even upstream as of github.com/toolicious/home-on-fire/issues/10, so this"
            Write-Warn2 "     isn't handled here."
            continue
        }
        if ($pkg -in @('io.freemytv', 'com.gathin.tvhome')) {
            Write-Warn2 "That opened $pkg (your own launcher/helper) -- that's not a quick-launch app button, skipping it."
            continue
        }
        if ($detected -contains $pkg) { Write-Warn2 "$pkg was already detected -- press a different button, or blank Enter to stop."; continue }
        Write-Ok "Detected: $pkg"
        if (-not (Confirm-Action "Reprogram this button?" 'Y')) { Write-Info "Skipping $pkg -- press a different button, or blank Enter to stop."; continue }
        $detected += $pkg
    }

    if ($detected.Count -eq 0) { Write-Info "No buttons detected -- nothing remapped."; return }

    $lines = @()
    foreach ($src in $detected) {
        Write-Host ""
        $label = if ($src -like 'KEY*') { "the button that opened the Appstore (keycode $($src.Substring(3)), app not installed)" } else { $src }
        Write-Info "What should $label's button open instead?"
        for ($i = 0; $i -lt $appPkgs.Count; $i++) { Write-Host ("  {0,2}) {1}" -f ($i + 1), $appPkgs[$i]) }
        $choice = Read-Host "Number, 'off' to disable it, or Enter to leave it alone"
        if ([string]::IsNullOrWhiteSpace($choice)) { continue }
        $target = ''
        if ($choice -match '^(off|OFF)$') { $target = 'OFF' }
        elseif ($choice -match '^\d+$' -and [int]$choice -ge 1 -and [int]$choice -le $appPkgs.Count) { $target = $appPkgs[[int]$choice - 1] }
        else { Write-Warn2 "Not a valid choice -- leaving $src alone."; continue }
        $lines += "$src=$target"
        Write-Ok "$label -> $target"
    }

    if ($lines.Count -eq 0) { Write-Info "No buttons remapped."; return }

    $cfg = Join-Path $WorkDir 'button_redirects.txt'
    @('# Written by universal.ps1 - source.package=target.package, or source.package=OFF.') + $lines | Set-Content -Path $cfg
    & adb -s $Device shell "run-as com.gathin.tvhome mkdir -p files" 2>$null | Out-Null
    Get-Content $cfg -Raw | & adb -s $Device shell "run-as com.gathin.tvhome sh -c 'cat > files/button_redirects.txt'"
    if ($LASTEXITCODE -ne 0) { Write-Err2 "Couldn't push the config into com.gathin.tvhome's storage -- button remapping not applied."; return }
    Write-Ok "Button remapping applied -- takes effect immediately, no restart needed."
    "& adb -s `$args[0] shell `"run-as com.gathin.tvhome sh -c 'rm -f files/button_redirects.txt'`" | Out-Null" | Add-Content -Path $StateFile
}

### ---------------------------------------------------------------- uninstall engine (opt-in)
function Uninstall-Pkgs {
    param([string]$Label, [string[]]$Pkgs)
    foreach ($pkg in $Pkgs) {
        if (Test-Protected $pkg) { Write-Warn2 "skip (protected by universal.ps1): $pkg"; continue }
        $present = (& adb -s $Device shell pm list packages $pkg) -replace "`r", ''
        if (-not $present) { continue }
        $out = (& adb -s $Device shell pm uninstall --user 0 $pkg 2>&1) -join "`n"
        if ($out -match 'Success') { Write-Host "   uninstalled  $pkg   # $Label" }
        else { Write-Warn2 "could not uninstall $pkg (protected by Fire OS, or needs root): $out" }
    }
}
function Invoke-UninstallItem {
    param([string]$Label, [string[]]$Pkgs)
    if (-not (Test-PkgPresent $Pkgs)) { return }
    if (Confirm-Action "  Uninstall $Label? (removed outright, not just disabled -- reinstall from the Appstore if you change your mind)" 'N') {
        Uninstall-Pkgs -Label $Label -Pkgs $Pkgs
    }
}

### =================================================================== MAIN
Write-Host ""
Write-Host "  _____ _          _______      __"      -ForegroundColor Blue
Write-Host " |  ___(_)_ __ ___|_   _\ \    / /"       -ForegroundColor Blue
Write-Host " | |_  | | '__/ _ \ | |  \ \  / /"         -ForegroundColor Blue
Write-Host " |  _| | | | |  __/ | |   \ \/ / "         -ForegroundColor Blue
Write-Host " |_|   |_|_|  \___| |_|    \__/   universal.ps1" -ForegroundColor Blue
Write-Host ""
Write-Info "Debloats, installs apps, and (optionally) replaces the Home button -- all reversible with -Restore."
Write-Host ""
Connect-Device
Get-DeviceInfo
Get-CleanYourTvDebloat -ModelName $Model

if ($ExtraDisable) { Disable-Pkgs -Label 'extra (your one-off list)' -Pkgs ($ExtraDisable -split '\s+') }

Write-Host ""
Write-Info "Debloat menu -- each category only disables packages (nothing is uninstalled), and every"
Write-Info "change is reversible with: .\universal.ps1 -Restore"

function Invoke-AskCategory {
    param([string]$Question, [string]$DefaultAns, [string]$PkgsStr, [string]$Label)
    if (Test-CategoryDone $PkgsStr) { Write-Ok "${Label}: already disabled (or not on this device) -- skipping."; return }
    if (Confirm-Action $Question $DefaultAns) { Disable-Pkgs -Label $Label -Pkgs ($PkgsStr -split '\s+') }
}
Invoke-AskCategory "Disable telemetry, crash & usage reporting?" 'Y' $PkgsTelemetry 'telemetry'
Invoke-AskCategory "Disable ads, sponsored rows & upsell promos?" 'Y' $PkgsAds 'ads'
Invoke-AskCategory "Disable unused preloaded Amazon apps (Kids/FreeTime, Music, Photos, Silk browser, IMDb, whole-home audio, device-pairing helpers)?" 'Y' $PkgsBloat 'bloat'
Invoke-AskCategory "Disable system notices, release notes & UX popups?" 'Y' $PkgsNoise 'system noise'
Invoke-AskCategory "Disable Alexa EXTRAS -- alarms/timers/notifications/Alexa-controlled music? (voice search itself stays on either way)" 'N' $PkgsAlexaExtras 'Alexa extras'

Write-Host ""
$StreamPkgsAll = 'com.hulu.plus com.hbo.hbonow com.peacock.peacockfiretv com.tubitv.ott tv.pluto.android com.cbs.ott com.espn.gtv com.foxsports.videogo com.fox.fts.android com.fubo.firetv.screen com.nbcuni.telemundostation.houston.firetv com.amazon.webapps.nbc.telemundo com.univision.android com.adultswim.firetv com.amazon.rialto.cordova.webapp.webapp855cc15add08457a8a1fe62312eab585'
function Invoke-StreamItem {
    param([string]$Label, [string[]]$Pkgs)
    if (-not (Test-PkgPresent $Pkgs)) { return }
    $pkgsStr = $Pkgs -join ' '
    if (Test-CategoryDone $pkgsStr) { Write-Ok "  ${Label}: already disabled -- skipping."; return }
    if (Confirm-Action "  Disable $Label?" 'Y') { Disable-Pkgs -Label $Label -Pkgs $Pkgs }
}
if ((Test-PkgPresent ($StreamPkgsAll -split '\s+')) -and (Confirm-Action "Go through the preinstalled streaming apps on this device you don't use?" 'Y')) {
    Invoke-StreamItem 'Hulu' @('com.hulu.plus')
    Invoke-StreamItem 'Max (HBO)' @('com.hbo.hbonow')
    Invoke-StreamItem 'Peacock' @('com.peacock.peacockfiretv')
    Invoke-StreamItem 'Tubi' @('com.tubitv.ott')
    Invoke-StreamItem 'Pluto TV' @('tv.pluto.android')
    Invoke-StreamItem 'Paramount+' @('com.cbs.ott')
    Invoke-StreamItem 'ESPN' @('com.espn.gtv', 'com.foxsports.videogo')
    Invoke-StreamItem 'FOX' @('com.fox.fts.android')
    Invoke-StreamItem 'fuboTV' @('com.fubo.firetv.screen')
    Invoke-StreamItem 'Telemundo' @('com.nbcuni.telemundostation.houston.firetv', 'com.amazon.webapps.nbc.telemundo')
    Invoke-StreamItem 'Univision' @('com.univision.android')
    Invoke-StreamItem 'Adult Swim' @('com.adultswim.firetv')
    Invoke-StreamItem 'Fox News web app' @('com.amazon.rialto.cordova.webapp.webapp855cc15add08457a8a1fe62312eab585')
}

$UninstallPkgsAll = @('com.amazon.avod.thirdpartyclient', 'com.disney.disneyplus', 'com.instagram.android', 'com.microsoft.xcloud', 'com.amazon.luna', 'com.netflix.ninja')
if (Test-PkgPresent $UninstallPkgsAll) {
    Write-Host ""
    if (Confirm-Action "Go through streaming/social apps you'd rather uninstall outright than just disable (Prime Video, Disney+, Instagram, Xbox, Luna, Netflix)?" 'N') {
        Invoke-UninstallItem 'Prime Video' @('com.amazon.avod.thirdpartyclient')
        Invoke-UninstallItem 'Disney+' @('com.disney.disneyplus')
        Invoke-UninstallItem 'Instagram' @('com.instagram.android')
        Invoke-UninstallItem 'Xbox' @('com.microsoft.xcloud')
        Invoke-UninstallItem 'Luna' @('com.amazon.luna')
        Invoke-UninstallItem 'Netflix' @('com.netflix.ninja')
    }
}

Write-Host ""
Write-Info "Debloat done -- $DisabledCount package(s) newly disabled this run."

### ---------------------------------------------------------------- app installer
Write-Host ""
Write-Info "App installer"

$AppKeys = @(); $AppItems = @(); $AppDefaults = @()
function Add-AppItem {
    param([string]$Key, [string]$Label, [int]$DefaultOn, [string[]]$Pkgs = @())
    if ($Pkgs.Count -gt 0 -and (Test-PkgPresent $Pkgs)) {
        Write-Ok "$($Label -replace ' --.*$', ''): already installed -- skipping."
        return
    }
    $script:AppKeys += $Key; $script:AppItems += $Label; $script:AppDefaults += $DefaultOn
}

Add-AppItem 'tizentube' 'TizenTube Cobalt -- ad-free/SponsorBlock YouTube (Cobalt, reisxd''s fork)' 1 @('io.gh.reisxd.tizentube.cobalt')
Add-AppItem 'phairplay' 'PhairPlay -- your AirPlay 2/DLNA receiver' 1 @('com.phairplay.firetv')
Add-AppItem 'stremio' 'Stremio -- media center' 1 @('com.stremio.one')
Add-AppItem 'myspoti' 'Myspoti -- Spotify client for Fire TV/Android TV' 0 @('app.myspoti.stable')
Add-AppItem 'applemusictv' 'Apple Music TV -- your app' 0 @('com.applemusicktv')
Add-AppItem 'netguard' 'NetGuard -- no-root, per-app firewall' 1 @('eu.faircode.netguard')
if (Test-CategoryDone $OtaPackages) { Write-Ok "System-update checker: already disabled -- skipping." }
else { Add-AppItem 'ota' 'Disable updates -- disables the Fire TV system-update checker' 1 }
Add-AppItem 'freemytv' 'FreeMyTV -- clean, ad-free home screen (fork release / generic release)' 1 @('io.freemytv')
Add-AppItem 'aerial' 'AerialViews -- Apple-TV-style aerial drone video screensaver' 1 @('com.neilturner.aerialviews')

$AppSel = @()
if ($AppItems.Count -eq 0) {
    Write-Info "Everything in the app installer is already set up -- nothing to ask."
} else {
    $AppSel = Select-Multiple -Title 'Pick what to install/do:' -Items $AppItems -Defaults $AppDefaults
}
function Test-Picked { param([string]$Key) $i = [array]::IndexOf($AppKeys, $Key); return ($i -ge 0 -and $AppSel[$i]) }

if (Test-Picked 'tizentube') {
    $cobaltArch = if ($Arch -eq 'armeabi-v7a') { 'arm' } else { 'arm64' }
    Install-ApkFromUrl -Label 'TizenTube Cobalt' -Url (Get-GithubAsset -Repo 'reisxd/TizenTubeCobalt' -Pattern "cobalt-$cobaltArch\.apk$" -AllowPre $false) | Out-Null
}
if (Test-Picked 'phairplay') {
    $url = Get-GithubAsset -Repo 'JObersi10/PhairPlay' -Pattern '[Ff]ire[Tt][Vv].*\.apk$|firetv.*\.apk$' -AllowPre $false
    if (-not $url) { $url = Get-GithubAsset -Repo 'JObersi10/PhairPlay' -Pattern 'firetv.*\.apk$' -AllowPre $true }
    Install-ApkFromUrl -Label 'PhairPlay' -Url $url | Out-Null
}
if (Test-Picked 'stremio') {
    $url = "https://dl.strem.io/android/v1.12.1-androidTV/com.stremio.one-1.12.1-$(if ($Arch -eq 'arm64-v8a') { '53145729-arm64-v8a' } else { '51048577-armeabi-v7a' }).apk"
    try {
        $page = (Invoke-WebRequest -Uri 'https://www.stremio.com/downloads' -UseBasicParsing -UserAgent 'Mozilla/5.0' -ErrorAction Stop).Content
        $m = [regex]::Matches($page, "https://dl\.strem\.io/android/v[0-9][^""' ]*-androidTV/[^""' ]*$Arch\.apk") | Select-Object -Last 1
        if ($m) { $url = $m.Value } else { Write-Warn2 "Couldn't scrape stremio.com/downloads -- using a known-good build as fallback." }
    } catch { Write-Warn2 "Couldn't scrape stremio.com/downloads -- using a known-good build as fallback." }
    Install-ApkFromUrl -Label 'Stremio' -Url $url | Out-Null
}
if (Test-Picked 'myspoti') {
    $url = Get-GithubAsset -Repo 'kota-zo/myspoti' -Pattern 'TV\.apk$' -AllowPre $false
    if (-not $url) { $url = 'https://github.com/kota-zo/myspoti/releases/download/v2.4.0/Myspoti-2.4.0-TV.apk' }
    Install-ApkFromUrl -Label 'Myspoti' -Url $url | Out-Null
}
if (Test-Picked 'applemusictv') {
    Install-ApkFromUrl -Label 'Apple Music TV' -Url (Get-GithubAsset -Repo 'JObersi10/apple-music-tv' -Pattern 'AM-TV.*\.apk$|Apple-Music-TV\.apk$' -AllowPre $false) | Out-Null
}

$NetguardPicked = Test-Picked 'netguard'
if ($NetguardPicked) { Install-ApkFromUrl -Label 'NetGuard' -Url (Get-GithubAsset -Repo 'M66B/NetGuard' -Pattern 'release\.apk$' -AllowPre $false) | Out-Null }

$AerialPicked = Test-Picked 'aerial'
if ($AerialPicked) { Install-ApkFromUrl -Label 'AerialViews' -Url (Get-GithubAsset -Repo 'theothernt/AerialViews' -Pattern 'aerial-views.*\.apk$' -AllowPre $false) | Out-Null }

if (Test-Picked 'ota') {
    Disable-Pkgs -Label 'system update checker' -Pkgs ($OtaPackages -split '\s+')
    Write-Warn2 "Note: community reports are mixed on whether this fully blocks OTA installs vs. just the manual check in Settings."
}

$InstalledFreeMyTV = $false
if ((Test-Picked 'freemytv') -and (Build-FreeMyTV)) {
    $InstalledFreeMyTV = $true
    & adb -s $Device shell am start -n io.freemytv/.SettingsActivity | Out-Null
    if (Confirm-Action "Also replace Amazon's screensaver with FreeMyTV's (same idea as the Home redirect, just for idle timeout -- skip this if you'd rather use AerialViews below)?" 'N') {
        $saverClass = '.Screensaver'
        $saverMajor = ($AndroidVer -split '\.')[0]
        if ($saverMajor -in @('11', '12')) { $saverClass = '.ScreensaverAlone' }
        & adb -s $Device shell settings put secure screensaver_components "io.freemytv/$saverClass" | Out-Null
        & adb -s $Device shell settings put secure screensaver_enabled 1 | Out-Null
        Write-Ok "Screensaver set to FreeMyTV ($saverClass for Android $AndroidVer)."
    }
}

$InstalledNetGuard = $false
if ($NetguardPicked -and (& adb -s $Device shell pm list packages eu.faircode.netguard)) {
    $InstalledNetGuard = $true
    Write-Info "Granting NetGuard VPN permission (best-effort -- Fire OS may refuse this without root) ..."
    & adb -s $Device shell appops set eu.faircode.netguard ACTIVATE_VPN allow 2>$null | Out-Null
    if ($LASTEXITCODE -eq 0) { Write-Ok "VPN permission pre-granted." }
    else { Write-Warn2 "Could not pre-grant it -- you'll need to open NetGuard on the TV once and accept the 'VPN connection request' prompt yourself." }
    & adb -s $Device shell am start -n eu.faircode.netguard/.ActivityMain | Out-Null
}

if ($AerialPicked -and (& adb -s $Device shell pm list packages com.neilturner.aerialviews)) {
    if (Confirm-Action "Set AerialViews as the screensaver (overrides any other screensaver choice above)?" 'Y') {
        & adb -s $Device shell settings put secure screensaver_components com.neilturner.aerialviews/.ui.screensaver.DreamActivity | Out-Null
        & adb -s $Device shell settings put secure screensaver_default_component com.neilturner.aerialviews/.ui.screensaver.DreamActivity | Out-Null
        & adb -s $Device shell settings put secure screensaver_enabled 1 | Out-Null
        & adb -s $Device shell settings put secure contextual_screen_off_timeout 300000 | Out-Null
        & adb -s $Device shell settings put secure amazon_ambient_enabled 0 | Out-Null
        & adb -s $Device shell appops set com.neilturner.aerialviews SYSTEM_ALERT_WINDOW allow | Out-Null
        Write-Ok "Screensaver set to AerialViews."
    }
}

$hasFreeMyTv = (& adb -s $Device shell pm list packages io.freemytv) -replace "`r", ''
if (-not $hasFreeMyTv) { Write-Warn2 "FreeMyTV isn't installed -- the helper below would fall back to its own plain screen instead of FreeMyTV." }

$InstalledHomeRedirect = 0
$InstalledHomeRedirect3P = 0
if (Confirm-Action "Actually replace Fire TV's Home-button behavior -- install a tiny helper that reopens FreeMyTV the instant Amazon's home screen appears?" 'Y') {
    if (Build-AndInstallHomeRedirect -ReplaceHome 1) { $InstalledHomeRedirect = 1 }
} elseif (Confirm-Action "Use Home Redirect instead (github.com/Home-Redirect/firetv-home-redirect) -- a more full-featured third-party alternative: any launcher, self-updating, and it remaps the Live TV + preset app buttons itself. Tested working on Fire OS 7 and 8." 'N') {
    if (Install-HomeRedirectThirdParty) { $InstalledHomeRedirect3P = 1 }
}
if ($InstalledHomeRedirect3P -eq 1) {
    Write-Info "Skipping this script's own app-button remapping below -- Home Redirect remaps the Live TV and"
    Write-Info "preset app buttons itself (open it on the TV to set that up)."
} elseif ($InstalledHomeRedirect -eq 1 -and $FireOsMajor -match '^\d+$' -and [int]$FireOsMajor -lt 7) {
    Write-Info "Skipping this script's own app-button remapping below -- it's built on the same accessibility"
    Write-Info "service as the Home redirect, which doesn't run on Fire OS 6 (Home-only fallback above)."
} else {
    Set-ButtonRedirects -InstalledHomeRedirect $InstalledHomeRedirect
}

### ---------------------------------------------------------------- local cache cleanup
# -Restore only ever reads the single newest restore-*.ps1, so older ones in $StateDir are pure
# buildup on this machine. Keep the newest few as a safety margin and clear the rest.
$KeepRestoreFiles = 5
$oldRestores = Get-ChildItem -Path $StateDir -Filter 'restore-*.ps1' -ErrorAction SilentlyContinue |
    Sort-Object LastWriteTime -Descending | Select-Object -Skip $KeepRestoreFiles
if ($oldRestores) {
    $oldRestores | Remove-Item -Force
    Write-Ok "Cleared $($oldRestores.Count) old restore file(s) from $StateDir (kept the newest $KeepRestoreFiles)."
}

### ---------------------------------------------------------------- summary
Write-Host ""
Write-Box "Setup complete"
Write-Host "  Restore script: $StateFile"
Write-Host "  Undo this run's disables with:  .\universal.ps1 -Restore"

if ($InstalledFreeMyTV -and $InstalledHomeRedirect -ne 1 -and $InstalledHomeRedirect3P -ne 1) {
    Write-Host ""
    Write-Warn2 "FreeMyTV: its Settings screen should now be open on the TV. Fire OS always keeps Amazon's"
    Write-Warn2 "launcher bound to the physical Home button (no app can replace that) -- FreeMyTV instead"
    Write-Warn2 "switches itself into 'Free My TV mode' from inside the app over its own local ADB connection."
    Write-Warn2 "On the TV: accept the 'Allow USB debugging?' prompt if it pops up, then turn on Free My TV mode."
}
if ($InstalledHomeRedirect -eq 1) {
    Write-Host ""
    Write-Ok "Home button -> FreeMyTV is wired up: pressing Home now reopens FreeMyTV automatically."
    Write-Ok "To go back to Amazon's real home screen, either uninstall the helper (.\universal.ps1 -Restore"
    Write-Ok "undoes this run, including it) or turn off accessibility services for it on the TV."
}
if ($InstalledHomeRedirect3P -eq 1) {
    Write-Host ""
    Write-Ok "Home Redirect (third-party) is installed. Open it on the TV once to pick which launcher Home"
    Write-Ok "should open and to set up Instant Home (needs the two on-TV prompts its own setup walks through)."
    Write-Ok "If the remote ever gets stuck, hold Back for 10s to release it. .\universal.ps1 -Restore undoes"
    Write-Ok "this run (runs its own 'Undo setup' step, then uninstalls it)."
}
if ($InstalledNetGuard) {
    Write-Warn2 "NetGuard: if the VPN permission wasn't pre-granted above, accept the one-time 'VPN connection"
    Write-Warn2 "request' prompt on the TV, then flip it on from NetGuard's own screen."
}

Write-Host ""
Write-Info "Re-run .\universal.ps1 any time -- it reuses this same flow to pick up newer app releases or"
Write-Info "disable one more package later. No separate update-checker app needed."

}
finally {
    Remove-Item -Recurse -Force $WorkDir -ErrorAction SilentlyContinue
}
