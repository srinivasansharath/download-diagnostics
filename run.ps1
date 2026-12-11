# Windows PowerShell 5.1 or later. No Python, Node, jq, or Azure CLI required.
[CmdletBinding()]
param(
    [string]$UrlFile,
    [ValidateRange(0,5000)][int]$SizeMB=0,
    [ValidateRange(0,5368709120)][long]$ExpectedBytes=0,
    [ValidateRange(1,32)][int]$Concurrency=1,
    [ValidateRange(1,64)][int]$BlockSizeMiB=4,
    [ValidateRange(1,86400)][int]$MaxSeconds=1800,
    [string]$OutputDir=(Join-Path $PSScriptRoot 'results'),
    [string]$AzCopyPath,
    [switch]$PublicBlob,
    [switch]$AzureTest,
    [string]$Region,
    [switch]$ListRegions,
    [switch]$DiagnosticsOnly,
    [switch]$SkipDiagnostics,
    [switch]$Plain,
    [switch]$SelfTest
)
$ErrorActionPreference='Stop'
$ProgressPreference='SilentlyContinue'
$Invariant=[System.Globalization.CultureInfo]::InvariantCulture
$process=$null; $scratch=$null; $exitStatus=2; $envSaved=@{}
$script:progressActive=$false;$script:progressLength=0
$script:interruptKeyEnabled=$false;$script:originalControlC=$false
$sasTimes=@{expiry='';start=''};$stderrText=''
$probe=$null;$azcopyVersion='10.34.2'
$sourceMode=if($PublicBlob){'public_blob'}else{'sas_url'};$regionName='';$setupError='';$Region=[string]$Region
. (Join-Path $PSScriptRoot 'assets/diagnose-failure.ps1')
function Enable-InterruptKey {
    if([Console]::IsInputRedirected){return}
    try {
        $script:originalControlC=[Console]::TreatControlCAsInput
        [Console]::TreatControlCAsInput=$true
        $script:interruptKeyEnabled=$true
    } catch {}
}
function Test-InterruptKey {
    if(-not $script:interruptKeyEnabled){return $false}
    while([Console]::KeyAvailable){
        $key=[Console]::ReadKey($true)
        if($key.KeyChar -eq [char]3 -or ($key.Key -eq [ConsoleKey]::C -and ($key.Modifiers -band [ConsoleModifiers]::Control))){return $true}
    }
    return $false
}
function Number-OrNull($value) {
    $n=0.0
    if ($null -ne $value -and [double]::TryParse([string]$value,[System.Globalization.NumberStyles]::Float,$Invariant,[ref]$n) -and $n -ge 0 -and -not [double]::IsInfinity($n) -and -not [double]::IsNaN($n)) {return $n}
    return $null
}
function Quote-Argument([string]$value) {
    # Windows native command-line quoting (also understood by ProcessStartInfo on Unix).
    return '"' + [regex]::Replace([regex]::Replace($value,'(\\*)"','$1$1\"'),'(\\+)$','$1$1') + '"'
}
function Format-Statistic($value,[string]$unit='',[double]$divisor=1,[int]$digits=2) {
    if($null -eq $value){return 'Not reported'}
    return (([double]$value/$divisor).ToString("F$digits",$Invariant))+$unit
}
function Write-SummaryRow([string]$label,[string]$value) {
    [Console]::WriteLine(('  {0,-32} {1}' -f $label,$value))
}
function Get-ProgressColumns {
    if([Console]::IsOutputRedirected){return 120}
    $width=80
    try {if([Console]::WindowWidth -gt 1){$width=[Console]::WindowWidth}} catch {}
    return $width-1
}
function Write-LiveLine([string]$line,[int]$columns=0) {
    if([Console]::IsOutputRedirected){[Console]::WriteLine($line);return}
    if($columns -le 0){$columns=Get-ProgressColumns}
    if($line.Length -gt $columns){$line=$line.Substring(0,$columns)}
    $drawWidth=[Math]::Min($columns,[Math]::Max($line.Length,$script:progressLength))
    Write-TerminalText ("`r"+$line.PadRight($drawWidth)) 'accent' -NoNewline
    $script:progressLength=$line.Length;$script:progressActive=$true
}
function Clear-LiveLine {
    if($script:progressActive){
        [Console]::Write("`r"+(' '*$script:progressLength)+"`r")
        $script:progressActive=$false;$script:progressLength=0
    }
}
function Complete-LiveLine {
    if($script:progressActive){[Console]::WriteLine(); $script:progressActive=$false;$script:progressLength=0}
}
function Format-LiveNumber($value,[double]$divisor=1,[int]$digits=1) {
    if($null -eq $value){return '--'}
    return Format-Statistic $value '' $divisor $digits
}
function Show-LiveProgress([string]$line,[hashtable]$state,[double]$elapsed) {
    # Never print raw lines, error messages, or URL-containing AzCopy fields.
    try {
        $envelope=$line | ConvertFrom-Json
        $stamp=[DateTimeOffset]::Parse($envelope.TimeStamp,$Invariant)
        if($null -eq $state.first){$state.first=$stamp}
        if($envelope.MessageType -eq 'Init'){$state.first=$stamp;$state.previous=$stamp;$state.previous_bytes=0;return}
        if($envelope.MessageType -notin @('Progress','EndOfJob')){return}
        $content=if($envelope.MessageContent -is [string]){$envelope.MessageContent | ConvertFrom-Json}else{$envelope.MessageContent}
        if($null -eq $content.JobStatus){return}
    } catch {return}
    $logical=Number-OrNull $content.TotalBytesTransferred
    $total=Number-OrNull $content.TotalBytesEnumerated
    $bytes=Number-OrNull $content.BytesOverWire
    if($null -eq $bytes){$bytes=$logical}
    if($null -ne $state.previous -and $stamp -lt $state.previous){return}
    if($null -ne $bytes -and $null -ne $state.previous -and $null -ne $state.previous_bytes){
        $delta=($stamp-$state.previous).TotalSeconds
        if($delta -gt 0.001 -and $bytes -ge $state.previous_bytes){
            $rate=($bytes-$state.previous_bytes)*8/$delta/1000000
            $state.rate=$rate
            if($null -eq $state.minimum -or $rate -lt $state.minimum){$state.minimum=$rate}
            if($null -eq $state.maximum -or $rate -gt $state.maximum){$state.maximum=$rate}
        }
    }
    # A repeated timestamp may update completion but must not add a speed sample.
    $state.previous=$stamp;$state.previous_bytes=$bytes;$state.last_update=$elapsed
    $percent=if($null -ne $bytes -and $null -ne $total -and $total -gt 0){[Math]::Min(100,$bytes/$total*100)}else{$null}
    $completeNow=($envelope.MessageType -eq 'EndOfJob' -and $content.JobStatus -eq 'Completed' -and $content.TransfersCompleted -eq 1 -and $content.TransfersFailed -eq 0 -and $content.TransfersSkipped -eq 0 -and $logical -eq $total -and $logical -gt 0)
    $percentText=if($completeNow){'100'}elseif($null -eq $percent){'--'}else{'~'+(Format-LiveNumber $percent 1 0)}
    $columns=Get-ProgressColumns
    $duration=($stamp-$state.first).TotalSeconds
    $average=if($null -ne $bytes -and $duration -gt 0){$bytes*8/$duration/1000000}else{$null}
    $speed='Avg {0} | Min {1} | Max {2} Mbps' -f (Format-LiveNumber $average),(Format-LiveNumber $state.minimum),(Format-LiveNumber $state.maximum)
    $display='{0}% | {1}/{2} MB rx | {3} | {4}s' -f $percentText,(Format-LiveNumber $bytes 1000000 0),(Format-LiveNumber $total 1000000 0),$speed,[Math]::Floor($elapsed)
    if($display.Length -gt $columns){$display=$speed+' | '+$percentText+'%'}
    $errors=' | Err {0}% | Busy {1}%' -f (Format-LiveNumber (Number-OrNull $content.NetworkErrorPercentage)),(Format-LiveNumber (Number-OrNull $content.ServerBusyPercentage))
    if(($display.Length+$errors.Length) -le $columns){$display+=$errors}
    Write-LiveLine $display $columns
}
try {
    $scratch=Join-Path ([IO.Path]::GetTempPath()) ('download-diagnostics-private-'+[Guid]::NewGuid().ToString('N'))
    [void][IO.Directory]::CreateDirectory($scratch)
    # Keep report assets stable even if the package is updated during a transfer.
    $assets=Join-Path $scratch 'assets'
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'assets') -Destination $assets -Recurse
    . (Join-Path $assets 'azure-test.ps1')
    . (Join-Path $assets 'network-probe.ps1')
    . (Join-Path $assets 'network-findings.ps1')
    . (Join-Path $assets 'terminal.ps1')
    Initialize-TerminalStyle -Plain:$Plain
    if($DiagnosticsOnly -and ($SkipDiagnostics -or $SelfTest)){$setupError='Choose -DiagnosticsOnly without -SkipDiagnostics or -SelfTest.';throw 'Conflicting modes.'}
    if($ListRegions){Show-TestRegions (Get-TestRegions);exit 0}
    Write-TerminalTitle 'Download Diagnostics  v0.2.2'
    if($Region){$AzureTest=$true}
    if($SelfTest -and $AzureTest){$setupError='Choose -SelfTest or -AzureTest, not both.';throw 'Invalid mode.'}
    if(-not $SelfTest -and -not $AzureTest -and -not $UrlFile -and -not $PublicBlob -and -not [Console]::IsInputRedirected){
        Write-TerminalText 'Download source: 1) Paste a SAS URL  2) Create an Azure test link'
        $choice=Read-Host 'Choice [1]'
        if($choice -eq '2'){$AzureTest=$true}elseif($choice -and $choice -ne '1'){$setupError='Choose 1 or 2.';throw 'Invalid source.'}
    }
    if ($SizeMB -gt 0 -and $ExpectedBytes -gt 0) {throw 'Specify SizeMB or ExpectedBytes, not both.'}
    if ($SizeMB -gt 0) {$ExpectedBytes=[long]$SizeMB*1000000}
    $isWin=($env:OS -eq 'Windows_NT')
    $arch=if (($env:PROCESSOR_ARCHITEW6432 -eq 'ARM64') -or ($env:PROCESSOR_ARCHITECTURE -eq 'ARM64')) {'arm64'} else {'amd64'}
    $platform=if($isWin){"windows-$arch"}else{'powershell-test-host'}
    $sourceHost='synthetic.example.invalid'
    if (-not $SelfTest) {
        if(-not $DiagnosticsOnly){
        if (-not $AzCopyPath) {$AzCopyPath=Join-Path $PSScriptRoot "vendor/windows-$arch/azcopy.exe"}
        if (-not (Test-Path -LiteralPath $AzCopyPath -PathType Leaf)) {throw 'AzCopy is missing. Use the OS-specific release ZIP or AzCopyPath.'}
        $versionOutput=(& $AzCopyPath --version 2>$null | Out-String).Trim()
        if ($LASTEXITCODE -ne 0 -or $versionOutput -ne 'azcopy version 10.34.2') {throw 'This release requires AzCopy 10.34.2.'}
        }else{$azcopyVersion='not run'}
        if($AzureTest){
            $setupError='Use -AzureTest without -UrlFile or -PublicBlob.'
            if($UrlFile -or $PublicBlob){throw 'Conflicting sources.'}
            $setupError='AzureSpeed provides a 104.86 MB file. Omit -SizeMB and -ExpectedBytes for this mode.'
            if($ExpectedBytes -ne 0 -and $ExpectedBytes -ne 104857600){throw 'Unsupported test size.'}
            $setupError='Choose a valid region with -Region; use -ListRegions to see choices.'
            $selected=Select-TestRegion $Region
            $Region=$selected.Id;$regionName=$selected.Name
            Write-LiveLine 'Preparing Azure test file...'
            $setupError='Could not create or verify an AzureSpeed test link. Retry, select another region, or use your own SAS URL.'
            $sasUrl=New-AzureTestUrl $Region
            $ExpectedBytes=104857600;$sourceMode='azure_speed_test';$setupError=''
        } elseif ($UrlFile) {
            if ((Get-Item -LiteralPath $UrlFile).Length -gt 16384) {throw 'URL file is too large.'}
            $sasUrl=[IO.File]::ReadAllText((Resolve-Path -LiteralPath $UrlFile)).TrimEnd("`r","`n")
        } else {
            $prompt=if($PublicBlob){'Paste the public Azure Blob URL (hidden)'}else{'Paste the blob SAS URL (hidden)'}
            $secret=Read-Host $prompt -AsSecureString
            $ptr=[Runtime.InteropServices.Marshal]::SecureStringToBSTR($secret)
            try {$sasUrl=[Runtime.InteropServices.Marshal]::PtrToStringBSTR($ptr)} finally {[Runtime.InteropServices.Marshal]::ZeroFreeBSTR($ptr)}
        }
        $uri=$null
        if (-not [Uri]::TryCreate($sasUrl,[UriKind]::Absolute,[ref]$uri) -or $uri.Scheme -ne 'https' -or $uri.UserInfo -or $sasUrl -match '[\s"\\#*]') {throw 'Use an HTTPS URL for a single blob, without credentials in the hostname or whitespace.'}
        $sourceHost=$uri.Authority
        if ($sourceHost -notmatch '^[A-Za-z0-9.-]+(:[0-9]+)?$' -or $uri.AbsolutePath -notmatch '^/[^/]+/(?:.*/)?[^/]+$') {throw 'Use a URL for one blob, including its container and filename.'}
        if($PublicBlob){
            if($sourceHost -notmatch '^[A-Za-z0-9]+\.blob\.core\.windows\.net$' -or $uri.Query){throw 'Public mode requires an Azure Blob URL without a query string.'}
        } elseif($sasUrl -notmatch '[?&]sig=[^&]+'){throw 'A SAS URL is required unless PublicBlob is specified.'}
        if(-not $PublicBlob){$sasTimes=Get-SasTimes $uri}
    } else {$ExpectedBytes=100000000;$sourceMode='synthetic'}
    [void][IO.Directory]::CreateDirectory($OutputDir)
    $started=[DateTimeOffset]::UtcNow
    $reportDir=Join-Path $OutputDir ('download-diagnostics-'+$started.ToString('yyyyMMddTHHmmssZ')+'-'+[Guid]::NewGuid().ToString('N').Substring(0,8))
    [void][IO.Directory]::CreateDirectory($reportDir)
    Clear-LiveLine
    $sourceSize=if($ExpectedBytes -gt 0){Format-Statistic $ExpectedBytes ' MB' 1000000}else{'size auto'}
    $sourceLine=if($SelfTest){'  Synthetic test | '+$sourceSize}elseif($sourceMode -eq 'azure_speed_test'){'  '+$regionName+' | '+$sourceSize+' | AzureSpeed public test'}else{'  '+$sourceHost+' | '+$sourceSize}
    Write-TerminalText $sourceLine 'muted'
    $stopReason=''
    $probe=[ordered]@{schema_version=1;status='skipped';client=$null;client_version=$null;requests=@();proxy=@{mode='unknown';path_match='not_verified';hostname=$null};local=@{interface=$null;gateway=$null;vpn_hint='unknown'};limitations=@('Connection checks were skipped for this run.')}
    if(-not $SelfTest){
        Write-TerminalText '  Press Ctrl-C to interrupt the file download' 'muted'
        [Console]::WriteLine()
        Enable-InterruptKey
        if(-not $SkipDiagnostics){
            Write-LiveLine 'Checking DNS, TCP, TLS and file access...'
            try{$probe=Invoke-NetworkProbe $sasUrl $sourceHost $scratch { Test-InterruptKey }}catch{$probe=[ordered]@{schema_version=1;status='unavailable';client=$null;requests=@();limitations=@('The connection probe did not return evidence.')}}
            if($probe.status -eq 'interrupted'){$stopReason='interrupted'}
        }
    }
    $started=[DateTimeOffset]::UtcNow
    $clock=[Diagnostics.Stopwatch]::StartNew()
    if($stopReason -eq 'interrupted'){$raw='';$code=130;$wall=0}
    elseif($DiagnosticsOnly){$raw='';$code=0;$wall=0}
    elseif ($SelfTest) {
        $raw=[IO.File]::ReadAllText((Join-Path $assets 'self-test.ndjson'));$code=0;$wall=10
    } else {
        Write-LiveLine 'Downloading...'
        foreach($entry in (Get-ChildItem Env: | Where-Object {$_.Name -like 'AZCOPY_*'})) {$envSaved[$entry.Name]=$entry.Value;Remove-Item -LiteralPath ('Env:'+$entry.Name)}
        $settings=@{
            AZCOPY_CONCURRENCY_VALUE=[string]$Concurrency;AZCOPY_CONCURRENT_FILES='1';AZCOPY_BUFFER_GB='0.25';
            AZCOPY_LOG_LOCATION=(Join-Path $scratch 'logs');AZCOPY_JOB_PLAN_LOCATION=(Join-Path $scratch 'plans');
            AZCOPY_DISABLE_SYSLOG='true';AZCOPY_REQUEST_TRY_TIMEOUT='1'
        }
        foreach($key in $settings.Keys){[Environment]::SetEnvironmentVariable($key,$settings[$key],'Process')}
        [void][IO.Directory]::CreateDirectory($settings.AZCOPY_LOG_LOCATION)
        [void][IO.Directory]::CreateDirectory($settings.AZCOPY_JOB_PLAN_LOCATION)
        $destination=if($isWin){'NUL'}else{'/dev/null'}
        $arguments=@('copy',$sasUrl,$destination,'--from-to=BlobLocal','--recursive=false','--overwrite=true','--check-md5=NoCheck','--check-length=false',"--block-size-mb=$BlockSizeMiB",'--output-type=json','--log-level=ERROR','--disable-telemetry=true')
        $info=New-Object Diagnostics.ProcessStartInfo
        $info.FileName=$AzCopyPath;$info.Arguments=($arguments | ForEach-Object {Quote-Argument $_}) -join ' '
        $info.UseShellExecute=$false;$info.CreateNoWindow=$true;$info.RedirectStandardOutput=$true;$info.RedirectStandardError=$true;$info.RedirectStandardInput=$true
        $process=New-Object Diagnostics.Process;$process.StartInfo=$info
        [void]$process.Start();$process.StandardInput.Close()
        $lineTask=$process.StandardOutput.ReadLineAsync();$errTask=$process.StandardError.ReadToEndAsync()
        $rawLines=New-Object Text.StringBuilder
        $live=@{first=$null;previous=$null;previous_bytes=$null;last_update=0;rate=$null;minimum=$null;maximum=$null}
        $sasUrl=$null;$arguments=$null;$info.Arguments=''
        while ($true) {
            while($null -ne $lineTask -and $lineTask.IsCompleted){
                $line=$lineTask.GetAwaiter().GetResult()
                if($null -eq $line){$lineTask=$null;break}
                [void]$rawLines.AppendLine($line)
                Show-LiveProgress $line $live $clock.Elapsed.TotalSeconds
                $lineTask=$process.StandardOutput.ReadLineAsync()
            }
            if($process.WaitForExit(100)){break}
            if(Test-InterruptKey){$stopReason='interrupted';$process.Kill();break}
            if ($clock.Elapsed.TotalSeconds -ge $MaxSeconds) {$stopReason='timeout';$process.Kill();break}
            if($clock.Elapsed.TotalSeconds-$live.last_update -ge 10){
                Write-LiveLine ('Waiting for download progress: {0} s elapsed...' -f [Math]::Floor($clock.Elapsed.TotalSeconds))
                $live.last_update=$clock.Elapsed.TotalSeconds
            }
        }
        $process.WaitForExit()
        while($null -ne $lineTask){
            $line=$lineTask.GetAwaiter().GetResult()
            if($null -eq $line){break}
            [void]$rawLines.AppendLine($line)
            Show-LiveProgress $line $live $clock.Elapsed.TotalSeconds
            $lineTask=$process.StandardOutput.ReadLineAsync()
        }
        $raw=$rawLines.ToString();$stderrText=$errTask.GetAwaiter().GetResult()
        $code=$process.ExitCode;$wall=[Math]::Ceiling($clock.Elapsed.TotalSeconds)
        Complete-LiveLine
        if($stopReason -eq 'interrupted'){Write-TerminalText 'Transfer stopped. Saving statistics up to the last progress update...' 'muted'}
    }
    $samples=New-Object 'Collections.Generic.List[object]'
    $first=$null;$previous=$null;$previousBytes=0.0;$last=@{};$sawEnd=$false;$basis='unavailable';$zeroProgress=0;$peak=0.0;$minimum=$null
    foreach($line in ($raw -split "`n")) {
        try {$envelope=$line | ConvertFrom-Json} catch {continue}
        $stamp=$null
        try {$stamp=[DateTimeOffset]::Parse($envelope.TimeStamp,$Invariant)} catch {}
        if ($null -ne $stamp -and $null -eq $first) {$first=$stamp}
        if ($envelope.MessageType -eq 'Init' -and $null -ne $stamp) {$first=$stamp;$previous=$stamp;$previousBytes=0}
        if ($envelope.MessageType -notin @('Progress','EndOfJob')) {continue}
        try {$content=if($envelope.MessageContent -is [string]){$envelope.MessageContent | ConvertFrom-Json}else{$envelope.MessageContent}} catch {continue}
        if ($null -eq $content.JobStatus) {continue}
        $last=$content;if($envelope.MessageType -eq 'EndOfJob'){$sawEnd=$true}
        $bytes=Number-OrNull $content.BytesOverWire
        if ($null -ne $bytes){$basis='BytesOverWire'}else{$bytes=Number-OrNull $content.TotalBytesTransferred;$basis='TotalBytesTransferred'}
        if ($null -eq $stamp -or $null -eq $first -or $null -eq $bytes){continue}
        if ($null -eq $previous){$previous=$first;$previousBytes=0}
        $delta=($stamp-$previous).TotalSeconds
        if ($delta -gt 0.001 -and $bytes -ge $previousBytes) {
            $rate=($bytes-$previousBytes)*8/$delta/1000000
            if($bytes -eq $previousBytes -and $previousBytes -gt 0){$zeroProgress++}
            $peak=[Math]::Max($peak,$rate)
            if($null -eq $minimum -or $rate -lt $minimum){$minimum=$rate}
            $samples.Add([ordered]@{elapsed_seconds=[Math]::Round(($stamp-$first).TotalSeconds,3);payload_bytes=$bytes;interval_mbps=[Math]::Round($rate,3)})
        }
        $previous=$stamp;$previousBytes=$bytes
    }
    $completed=Number-OrNull $last.TransfersCompleted;$failed=Number-OrNull $last.TransfersFailed;$skipped=Number-OrNull $last.TransfersSkipped
    $logical=Number-OrNull $last.TotalBytesTransferred;$enumerated=Number-OrNull $last.TotalBytesEnumerated;$wire=Number-OrNull $last.BytesOverWire
    $job=if($last.JobStatus -in @('Completed','CompletedWithErrors','CompletedWithSkipped','CompletedWithErrorsAndSkipped','Failed','Cancelled','Cancelling','InProgress','Paused')){[string]$last.JobStatus}else{'Unknown'}
    $outcome='failed'
    if($sawEnd -and $code -eq 0 -and $job -eq 'Completed' -and $completed -eq 1 -and $failed -eq 0 -and $skipped -eq 0 -and $null -ne $logical -and $null -ne $enumerated -and $logical -eq $enumerated -and $logical -gt 0){$outcome='completed'}
    if($ExpectedBytes -gt 0 -and $outcome -eq 'completed' -and $logical -ne $ExpectedBytes){$outcome='size_mismatch'}
    if($stopReason){$outcome=$stopReason}
    $duration=if($null -ne $previous -and $null -ne $first -and $previous -gt $first){[Math]::Round(($previous-$first).TotalSeconds,3)}else{$null}
    $goodput=if($outcome -eq 'completed' -and $null -ne $duration){[Math]::Round($logical*8/$duration/1000000,3)}else{$null}
    $received=if($null -ne $wire){$wire}else{$logical}
    $observedAverage=if($null -ne $received -and $null -ne $duration){[Math]::Round($received*8/$duration/1000000,3)}else{$null}
    $failureInput=$raw+"`n"+$stderrText
    if($outcome -notin @('completed','interrupted')){
        $logFolder=Join-Path $scratch 'logs'
        if(Test-Path -LiteralPath $logFolder){
            foreach($log in (Get-ChildItem -LiteralPath $logFolder -Filter '*.log')){$failureInput+="`n"+[IO.File]::ReadAllText($log.FullName)}
        }
    }
    $failure=Get-FailureDetails $outcome $failureInput $sasTimes $started (Join-Path $assets 'failure-messages.tsv') $code
    $report=[ordered]@{
        schema_version=1;tool_version='0.2.2';test_mode=[bool]$SelfTest;started_utc=$started.ToString('yyyy-MM-ddTHH:mm:ssZ');platform=$platform;source_host=$sourceHost;azcopy_version=$azcopyVersion;
        source_mode=$sourceMode;region=$Region;region_name=$regionName;
        configuration=[ordered]@{idle_sleep_inhibited=$false;concurrency=$Concurrency;block_size_mib=$BlockSizeMiB;max_seconds=$MaxSeconds;expected_bytes=$ExpectedBytes;destination='discard'};
        outcome=$outcome;failure=$failure;azcopy_job_status=$job;exit_code=$code;has_final_summary=$sawEnd;wall_seconds=$wall;job_observed_seconds=$duration;goodput_mbps=$goodput;average_observed_mbps=$observedAverage;
        bytes_transferred=$logical;bytes_enumerated=$enumerated;payload_bytes_including_retries=$wire;transfers_completed=$completed;transfers_failed=$failed;transfers_skipped=$skipped;
        average_request_ms=(Number-OrNull $last.AverageE2EMilliseconds);network_error_percent=(Number-OrNull $last.NetworkErrorPercentage);server_busy_percent=(Number-OrNull $last.ServerBusyPercentage);
        sample_basis=$basis;zero_progress_intervals=$zeroProgress;min_interval_mbps=$(if($null -ne $minimum){[Math]::Round($minimum,3)}else{$null});peak_interval_mbps=$(if($samples.Count){[Math]::Round($peak,3)}else{$null});samples=@($samples.ToArray())
    }
    $report=Add-NetworkFindings -Report $report -Probe $probe -CatalogPath (Join-Path $assets 'network-findings.tsv') -DiagnosticsOnly:$DiagnosticsOnly
    $outcome=$report.outcome
    $json=($report | ConvertTo-Json -Depth 14).Replace('<','\u003c').Replace('>','\u003e').Replace('&','\u0026')
    $utf8=New-Object Text.UTF8Encoding($false)
    [IO.File]::WriteAllText((Join-Path $reportDir 'report.json'),$json,$utf8)
    $template=[IO.File]::ReadAllText((Join-Path $assets 'report.html'))
    [IO.File]::WriteAllText((Join-Path $reportDir 'report.html'),$template.Replace('__REPORT_DATA__',$json),$utf8)
    $csv=New-Object Text.StringBuilder
    [void]$csv.AppendLine('elapsed_seconds,payload_bytes,interval_mbps')
    foreach($sample in $samples){[void]$csv.AppendLine(($sample.Values | ForEach-Object {([double]$_).ToString('0.###',$Invariant)}) -join ',')}
    [IO.File]::WriteAllText((Join-Path $reportDir 'timeline.csv'),$csv.ToString(),$utf8)
    Clear-LiveLine
    if($SelfTest){Write-TerminalText 'SELF-TEST ONLY: synthetic data; no network was measured.' 'warning'}
    Write-TerminalSummary (Get-DownloadSummary -Report $report) $outcome ([bool]$SelfTest)
    Write-TerminalText ("`nReport: "+(Join-Path $reportDir 'report.html')) 'accent'
    $exitStatus=if($outcome -in @('completed','diagnostics_passed')){0}elseif($outcome -eq 'interrupted'){130}else{1}
} catch {
    Clear-LiveLine
    # Do not print exception messages: an SDK/OS exception can contain the SAS URL.
    if($setupError){[Console]::WriteLine('Error: '+$setupError)}else{[Console]::WriteLine('The diagnostic could not run. Check the AzCopy version, HTTPS SAS URL, input options, and writable output folder. See README.md for setup.')}
    $exitStatus=2
} finally {
    Complete-LiveLine
    if($script:interruptKeyEnabled){[Console]::TreatControlCAsInput=$script:originalControlC}
    if($null -ne $process){try{if(-not $process.HasExited){$process.Kill();$process.WaitForExit()}}catch{};$process.Dispose()}
    if($scratch -and (Test-Path -LiteralPath $scratch)){Remove-Item -LiteralPath $scratch -Recurse -Force -ErrorAction SilentlyContinue}
    if($envSaved.Count -gt 0 -or $null -ne $settings){
        foreach($entry in (Get-ChildItem Env: | Where-Object {$_.Name -like 'AZCOPY_*'})){Remove-Item -LiteralPath ('Env:'+$entry.Name)}
        foreach($key in $envSaved.Keys){[Environment]::SetEnvironmentVariable($key,$envSaved[$key],'Process')}
    }
}
exit $exitStatus
