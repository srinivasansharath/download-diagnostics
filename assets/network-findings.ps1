# Enrich allowlisted report data and sanitized preflight results. Never read URLs or raw logs.
# Compatible with Windows PowerShell 5.1 and PowerShell 7.
function Get-NetworkNumber($Value) {
    if ($null -eq $Value) { return $null }
    $parsed = 0.0
    if ([double]::TryParse([string]$Value, [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$parsed) -and $parsed -ge 0 -and -not [double]::IsInfinity($parsed) -and -not [double]::IsNaN($parsed)) { return $parsed }
    return $null
}

function Read-NetworkCatalog([string]$Path) {
    $catalog = @{}
    $catalog.failed_unknown = @{
        code='failed_unknown'; stage='Not determined'; confidence='inconclusive'; owner='Network administrator / Storage administrator';
        finding='The cause could not be established.'; next_step='Share the diagnostic report with the network administrator and the storage administrator.'
    }
    if (Test-Path -LiteralPath $Path) {
        foreach ($line in [IO.File]::ReadAllLines($Path)) {
            $fields = $line.Split("`t")
            if ($fields.Count -ne 6) { continue }
            $catalog[$fields[0]] = @{
                code=$fields[0]; stage=$fields[1]; confidence=$fields[2]; owner=$fields[3]; finding=$fields[4]; next_step=$fields[5]
            }
        }
    }
    return $catalog
}

function New-NetworkAssessment($Catalog,[string]$Code,[string]$Basis) {
    if (-not $Catalog.ContainsKey($Code)) { $Code='failed_unknown' }
    $message=$Catalog[$Code]
    return [ordered]@{
        code=$Code; stage=$message.stage; confidence=$message.confidence; owner=$message.owner;
        finding=$message.finding; next_step=$message.next_step; basis=$Basis
    }
}

function Get-NetworkProbeCode($Probe) {
    if ($Probe.status -eq 'interrupted') { return 'interrupted' }
    if ($Probe.status -eq 'skipped') { return 'skipped' }
    if ($Probe.status -ne 'complete') { return 'unavailable' }
    $request=$null
    foreach ($item in $Probe.requests) { if ($item.method -eq 'GET') { $request=$item } }
    if ($null -eq $request) { return 'incomplete_probe' }
    $rc=Get-NetworkNumber $request.exit_code
    $http=Get-NetworkNumber $request.http_status
    $tunnel=Get-NetworkNumber $request.proxy_http_status
    $tls=Get-NetworkNumber $request.tls_verify_result
    $azure=[string]$request.azure_error_code
    if ($rc -eq 0 -and $http -eq 206 -and $request.range_valid -eq $true -and (Get-NetworkNumber $request.downloaded_bytes) -eq 1) { return 'accessible' }
    if ($http -eq 407 -or $tunnel -eq 407) { return 'proxy_auth' }
    if ($rc -eq 5) { return 'proxy_dns' }
    if ($rc -eq 6) { return 'dns_error' }
    if ($rc -eq 51 -or $rc -eq 60 -or ($tls -gt 0 -and ($null -eq $http -or $http -le 0))) { return 'tls_error' }
    if ($rc -eq 35) { return 'tls_handshake' }
    if ($rc -eq 7) { return 'connection_error' }
    if ($http -eq 401 -or $http -eq 403) {
        if ($azure -match '^(AuthenticationFailed|InvalidAuthenticationInfo|NoAuthenticationInformation)$') { return 'authentication_failed' }
        if ($azure -eq 'AuthorizationSourceIPMismatch') { return 'source_ip_denied' }
        if ($azure -eq 'AuthorizationProtocolMismatch') { return 'protocol_denied' }
        if ($azure -match '^(AuthorizationPermissionMismatch|AuthorizationResourceTypeMismatch|AuthorizationServiceMismatch)$') { return 'permission_denied' }
        return 'access_denied'
    }
    if ($http -eq 404) { return 'not_found' }
    if ($http -eq 429 -or $http -eq 503 -or $tunnel -eq 429 -or $tunnel -eq 503 -or $azure -eq 'ServerBusy') { return 'server_busy' }
    if (($http -ge 300 -and $http -lt 400) -or $request.content_type_class -eq 'html') { return 'unexpected_response' }
    if ($rc -eq 28) {
        $tcp=Get-NetworkNumber $request.time_connect_seconds
        $app=Get-NetworkNumber $request.time_appconnect_seconds
        $ttfb=Get-NetworkNumber $request.time_starttransfer_seconds
        if ($ttfb -gt 0 -or $http -gt 0) { return 'read_timeout' }
        if ($null -ne $ttfb -and $app -gt 0) { return 'response_timeout' }
        if ($null -ne $app -and $tcp -gt 0) { return 'tls_timeout' }
        if ($tcp -eq 0 -and $app -eq 0 -and $ttfb -eq 0) { return 'connection_timeout' }
        return 'probe_timeout'
    }
    if ($http -eq 200 -or ($http -eq 206 -and $request.range_valid -ne $true)) { return 'range_not_supported' }
    return 'read_error'
}

function Get-NetworkTransferAnalysis($Report) {
    $zero=0.0; $longestZero=0.0; $regular=0.0; $gaps=0; $gapSeconds=0.0; $longestGap=0.0
    $observed=0.0; $previous=0.0; $previousBytes=0.0; $run=0.0
    foreach ($sample in $Report.samples) {
        $elapsed=Get-NetworkNumber $sample.elapsed_seconds
        $bytes=Get-NetworkNumber $sample.payload_bytes
        if ($null -eq $elapsed -or $null -eq $bytes -or $elapsed -lt $previous) { continue }
        $delta=$elapsed-$previous
        if ($delta -gt 10) {
            $gaps++; $gapSeconds+=$delta; $longestGap=[Math]::Max($longestGap,$delta); $run=0.0
        } elseif ($delta -gt 0) {
            $regular+=$delta
            if ($bytes -eq $previousBytes) { $zero+=$delta; $run+=$delta; $longestZero=[Math]::Max($longestZero,$run) }
            else { $run=0.0 }
        }
        $previous=$elapsed; $previousBytes=$bytes; $observed=[Math]::Max($observed,$elapsed)
    }
    $jobTime=Get-NetworkNumber $Report.job_observed_seconds
    if ($null -ne $jobTime) { $observed=[Math]::Max($observed,$jobTime) }
    return [ordered]@{
        regular_no_progress_seconds=[Math]::Round($zero,3);
        longest_no_progress_seconds=[Math]::Round($longestZero,3);
        no_progress_percent=$(if($regular -gt 0){[Math]::Round($zero/$regular*100,3)}else{$null});
        missing_update_gap_count=$gaps; missing_update_gap_seconds=[Math]::Round($gapSeconds,3);
        longest_missing_update_gap_seconds=[Math]::Round($longestGap,3);
        observed_seconds=[Math]::Round($observed,3); regular_observed_seconds=[Math]::Round($regular,3); gap_threshold_seconds=10
    }
}

function Add-NetworkFindings {
    param($Report,$Probe,[string]$CatalogPath,[switch]$DiagnosticsOnly)
    # Copy properties so existing callers can supply a hashtable or ConvertFrom-Json object.
    $result=[ordered]@{}
    if ($Report -is [Collections.IDictionary]) {
        foreach ($key in $Report.Keys) { $result[$key]=$Report[$key] }
    } else {
        foreach ($property in $Report.PSObject.Properties) { $result[$property.Name]=$property.Value }
    }
    if ($null -eq $Probe) { $Probe=@{schema_version=1;status='unavailable';requests=@()} }
    $catalog=Read-NetworkCatalog $CatalogPath
    $probeCode=Get-NetworkProbeCode $Probe
    $analysis=Get-NetworkTransferAnalysis $result
    $outcome=[string]$result.outcome
    $basis='azcopy'; $code='failed_unknown'
    if ($result.test_mode -eq $true) { $code='synthetic'; $basis='synthetic' }
    elseif ($outcome -eq 'interrupted' -or ($DiagnosticsOnly -and $Probe.status -eq 'interrupted')) { $code='interrupted'; $basis='operator' }
    elseif ($DiagnosticsOnly) { $code=$probeCode; $basis='probe' }
    elseif ($outcome -eq 'completed') {
        if ($probeCode -notin @('accessible','skipped','unavailable','incomplete_probe')) { $code='probe_mismatch'; $basis='transfer_and_probe' }
        elseif ($analysis.missing_update_gap_count -gt 0) { $code='telemetry_gaps'; $basis='transfer_pattern' }
        elseif ((Get-NetworkNumber $result.server_busy_percent) -gt 0) { $code='transfer_busy_responses'; $basis='azcopy_statistics' }
        elseif ((Get-NetworkNumber $result.network_error_percent) -gt 0) { $code='transfer_request_errors'; $basis='azcopy_statistics' }
        elseif ($analysis.regular_no_progress_seconds -ge 10) { $code='transfer_stalls'; $basis='transfer_pattern' }
        else { $code='completed' }
    } else {
        $native=[string]$result.failure.category
        if ($native -ne '' -and $native -notin @('unknown','timeout') -and $catalog.ContainsKey($native)) {
            $code=if($native -eq 'tls_error'){'tls_handshake'}else{$native}; $basis='azcopy_error'
        } elseif ($analysis.missing_update_gap_count -gt 0) { $code='telemetry_gaps'; $basis='transfer_pattern' }
        elseif ($probeCode -notin @('accessible','skipped','unavailable','incomplete_probe')) { $code=$probeCode; $basis='probe' }
        elseif ($native -eq 'timeout' -or $outcome -eq 'timeout') { $code='timeout'; $basis='launcher' }
    }
    if (-not $catalog.ContainsKey($code)) { $code='failed_unknown' }
    if ($outcome -eq 'interrupted' -or ($DiagnosticsOnly -and $Probe.status -eq 'interrupted')) { $outcome='interrupted' }
    elseif ($DiagnosticsOnly) {
        if ($code -eq 'accessible') { $outcome='diagnostics_passed' }
        elseif ($code -in @('skipped','unavailable','incomplete_probe','range_not_supported','synthetic')) { $outcome='diagnostics_inconclusive' }
        else { $outcome='diagnostics_failed' }
    }
    $result.outcome=$outcome
    if ($DiagnosticsOnly) { $result.failure=$null; $result.exit_code=$null; $result.azcopy_job_status='NotRun' }
    $result.diagnostics=[ordered]@{
        diagnostics_only=[bool]$DiagnosticsOnly; preflight=$Probe;
        preflight_assessment=(New-NetworkAssessment $catalog $probeCode 'probe');
        assessment=(New-NetworkAssessment $catalog $code $basis);
        transfer_analysis=$analysis;
        limitations=@(
            'Probe and AzCopy proxy discovery and certificate trust may differ; their path equivalence is not verified.',
            'Connection and first-response timings include network and possibly proxy delays; they are not Azure server-processing measurements.',
            'Long progress-update gaps do not establish computer sleep, packet loss or a network stall. No OS sleep events were collected by this finding layer.',
            "A successful small read does not validate sustained throughput, completion of a large download, or another application's network access."
        )
    }
    return $result
}

function Format-NetworkNumber($Value,[double]$Divisor=1) {
    $number=Get-NetworkNumber $Value
    if ($null -eq $number) { return '--' }
    return ($number/$Divisor).ToString('0.00',[Globalization.CultureInfo]::InvariantCulture)
}

function Format-ResultTableNumber($Value,[string]$Unit='',[double]$Divisor=1,[int]$Digits=2) {
    $number=Get-NetworkNumber $Value
    if ($null -eq $number) { return 'Not reported' }
    return ($number/$Divisor).ToString(('F'+$Digits),[Globalization.CultureInfo]::InvariantCulture)+$Unit
}

function Format-ResultTableText($Value) {
    if ([string]::IsNullOrEmpty([string]$Value)) { return 'Not reported' }
    return [string]$Value
}

function Add-ResultTableRow($Lines,[string]$Label,[string]$Value) {
    $Lines.Add(('  {0,-32} {1}' -f $Label,$Value))
}

function Format-ProbeTiming($Request,[string]$Stage) {
    $dns=Get-NetworkNumber $Request.time_namelookup_seconds
    $tcp=Get-NetworkNumber $Request.time_connect_seconds
    $tls=Get-NetworkNumber $Request.time_appconnect_seconds
    $seconds=$null
    switch ($Stage) {
        'DNS' {
            if ($null -ne $dns -and ($dns -gt 0 -or $tcp -gt 0)) { $seconds=$dns }
        }
        'TCP' {
            if ($null -ne $dns -and $null -ne $tcp -and $tcp -gt 0 -and $tcp -ge $dns) { $seconds=$tcp-$dns }
        }
        'TLS' {
            if ($null -ne $tcp -and $null -ne $tls -and $tcp -gt 0 -and $tls -gt 0 -and $tls -ge $tcp) { $seconds=$tls-$tcp }
        }
    }
    if ($null -eq $seconds) { return 'Not reported' }
    return Format-ResultTableNumber ($seconds*1000) ' ms'
}

function Get-DownloadSummary {
    param($Report)
    $diagnosticsOnly=$Report.diagnostics.diagnostics_only -eq $true
    $fullTable=-not $diagnosticsOnly -and $Report.outcome -in @('completed','interrupted')
    $title=if($diagnosticsOnly){'CONNECTIVITY CHECK'}elseif($Report.outcome -in @('completed','interrupted')){'DOWNLOAD RESULTS'}else{'DOWNLOAD FAILED'}
    $finding=$Report.diagnostics.assessment
    $label=if($finding.basis -eq 'probe'){'Probe finding'}else{'Finding'}
    $lines=New-Object 'Collections.Generic.List[string]'
    $lines.Add(''); $lines.Add($title)
    if (-not $fullTable) { $lines.Add(('  Result: {0}' -f ([string]$Report.outcome).ToUpperInvariant())) }
    if(-not $fullTable -or $finding.code -notin @('completed','synthetic')) {
        $lines.Add(('  {0} ({1}): {2}' -f $label,$finding.confidence,$finding.finding))
        $lines.Add(('  Next step: {0}' -f $finding.next_step)); $lines.Add(('  Owner: {0}' -f $finding.owner))
    }
    if ($fullTable) {
        $lines.Add(''); $lines.Add(('-'*69))
        $lines.Add('  TRANSFER')
        Add-ResultTableRow $lines 'Result' ([string]$Report.outcome).ToUpperInvariant()
        Add-ResultTableRow $lines 'Logical data / source size' ((Format-ResultTableNumber $Report.bytes_transferred ' MB' 1000000)+' / '+(Format-ResultTableNumber $Report.bytes_enumerated ' MB' 1000000))
        Add-ResultTableRow $lines 'Payload including retries' (Format-ResultTableNumber $Report.payload_bytes_including_retries ' MB' 1000000)
        $goodput=if($Report.outcome -eq 'completed'){$Report.goodput_mbps}else{$null}
        Add-ResultTableRow $lines 'Average completed-file speed' (Format-ResultTableNumber $goodput ' Mbps')
        Add-ResultTableRow $lines 'Average speed to last update' (Format-ResultTableNumber $Report.average_observed_mbps ' Mbps')
        Add-ResultTableRow $lines 'Minimum interval speed' (Format-ResultTableNumber $Report.min_interval_mbps ' Mbps')
        Add-ResultTableRow $lines 'Peak interval speed' (Format-ResultTableNumber $Report.peak_interval_mbps ' Mbps')
        Add-ResultTableRow $lines 'Wall elapsed time' (Format-ResultTableNumber $Report.wall_seconds ' s')
        Add-ResultTableRow $lines 'Observed job time' (Format-ResultTableNumber $Report.job_observed_seconds ' s')
        $lines.Add(''); $lines.Add('  CONNECTION')
        $probeRequest=$null
        if ($Report.diagnostics.preflight.status -in @('complete','interrupted')) {
            foreach ($request in $Report.diagnostics.preflight.requests) {
                if ($request.method -eq 'GET') { $probeRequest=$request }
            }
        }
        Add-ResultTableRow $lines 'DNS lookup (probe)' (Format-ProbeTiming $probeRequest 'DNS')
        Add-ResultTableRow $lines 'TCP connection (probe)' (Format-ProbeTiming $probeRequest 'TCP')
        Add-ResultTableRow $lines 'TLS setup (probe)' (Format-ProbeTiming $probeRequest 'TLS')
        Add-ResultTableRow $lines 'Average request latency' (Format-ResultTableNumber $Report.average_request_ms ' ms')
        $lines.Add(''); $lines.Add('  REQUESTS')
        Add-ResultTableRow $lines 'Network request errors' (Format-ResultTableNumber $Report.network_error_percent '%')
        Add-ResultTableRow $lines 'Server-busy responses' (Format-ResultTableNumber $Report.server_busy_percent '%')
        Add-ResultTableRow $lines 'Zero-progress intervals' (Format-ResultTableNumber $Report.zero_progress_intervals '' 1 0)
        $lines.Add(''); $lines.Add('  TEST DETAILS')
        Add-ResultTableRow $lines 'Source host' (Format-ResultTableText $Report.source_host)
        if ($Report.source_mode -eq 'azure_speed_test') { Add-ResultTableRow $lines 'Test region' ((Format-ResultTableText $Report.region_name)+' (AzureSpeed)') }
        Add-ResultTableRow $lines 'Completed / failed / skipped' ((Format-ResultTableNumber $Report.transfers_completed '' 1 0)+' / '+(Format-ResultTableNumber $Report.transfers_failed '' 1 0)+' / '+(Format-ResultTableNumber $Report.transfers_skipped '' 1 0))
        $final=if($Report.has_final_summary -eq $true){'Yes'}else{'No - counters may be incomplete'}
        Add-ResultTableRow $lines 'Final summary received' $final
        $concurrency=Get-NetworkNumber $Report.configuration.concurrency
        $blockSize=Get-NetworkNumber $Report.configuration.block_size_mib
        $profile='Not reported'
        if ($null -ne $concurrency -and $null -ne $blockSize) { $profile=(Format-ResultTableNumber $concurrency '' 1 0)+' concurrent request(s), '+(Format-ResultTableNumber ($blockSize*1048576) ' MB' 1000000)+' chunks' }
        Add-ResultTableRow $lines 'Profile' $profile
        Add-ResultTableRow $lines 'Diagnostic / AzCopy version' ((Format-ResultTableText $Report.tool_version)+' / '+(Format-ResultTableText $Report.azcopy_version))
        $lines.Add(('-'*69))
        $lines.Add('MB decimal | Avg includes retries | Request errors are not packet loss.')
        $lines.Add('Probe times are per stage; TLS may include proxy negotiation.')
        if ($Report.outcome -eq 'interrupted') { $lines.Add('The test was interrupted; counters may be partial. No completed-file speed is reported.') }
        return $lines -join [Environment]::NewLine
    }
    $received=Get-NetworkNumber $Report.payload_bytes_including_retries
    if ($null -eq $received) { $received=Get-NetworkNumber $Report.bytes_transferred }
    if (-not $diagnosticsOnly -and $null -ne $received) {
        $lines.Add(('  Payload rx: {0} / {1} MB (includes retries)' -f (Format-NetworkNumber $received 1000000),(Format-NetworkNumber $Report.bytes_enumerated 1000000)))
        $average=$Report.average_observed_mbps
        if ($null -ne (Get-NetworkNumber $average) -or $null -ne (Get-NetworkNumber $Report.min_interval_mbps)) {
            $lines.Add(('  Speed: Avg {0} | Min {1} | Max {2} Mbps' -f (Format-NetworkNumber $average),(Format-NetworkNumber $Report.min_interval_mbps),(Format-NetworkNumber $Report.peak_interval_mbps)))
        }
    }
    if (-not $diagnosticsOnly -and $null -eq $received) { $lines.Add('  No download statistics; speed was not assessed.') }
    if (-not $diagnosticsOnly -and $null -ne (Get-NetworkNumber $Report.wall_seconds)) {
        $lines.Add(('  Elapsed: {0} s' -f (Format-NetworkNumber $Report.wall_seconds)))
    }
    return $lines -join [Environment]::NewLine
}
