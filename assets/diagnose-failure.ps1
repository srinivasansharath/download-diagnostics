# Only fixed catalog messages and validated timestamps leave this classifier.
# Never expose raw AzCopy output, logs, URLs or query strings.
function Get-SasTimes([Uri]$uri) {
    $times=@{expiry='';start=''}
    foreach($pair in $uri.Query.TrimStart('?').Split('&')) {
        $parts=$pair.Split('=',2)
        if($parts.Count -ne 2 -or $parts[0] -notin @('se','st')){continue}
        try {$value=[Uri]::UnescapeDataString($parts[1])} catch {continue}
        if($value -notmatch '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d+)?(Z|[+-]\d{2}:\d{2})$'){continue}
        $stamp=[DateTimeOffset]::MinValue
        if([DateTimeOffset]::TryParse($value,[Globalization.CultureInfo]::InvariantCulture,[Globalization.DateTimeStyles]::None,[ref]$stamp)){
            $key=if($parts[0] -eq 'se'){'expiry'}else{'start'}
            $times[$key]=$value
        }
    }
    return $times
}
function Get-FailureDetails([string]$outcome,[string]$evidence,[hashtable]$sasTimes,[DateTimeOffset]$started,[string]$catalogPath,[int]$exitCode=0) {
    if($outcome -in @('completed','interrupted')){return $null}
    $catalog=@{};$order=New-Object 'Collections.Generic.List[string]'
    foreach($line in [IO.File]::ReadAllLines($catalogPath)) {
        $fields=$line.Split("`t")
        if($fields.Count -ne 5){continue}
        $catalog[$fields[0]]=$fields;$order.Add($fields[0])
    }
    # Drop URLs before matching so a path/query cannot be mistaken for an error.
    $safeInput=[regex]::Replace($evidence,'https?://[^\s"<>]+','',[Text.RegularExpressions.RegexOptions]::IgnoreCase).ToLowerInvariant()
    $category='unknown'
    if($outcome -in @('timeout','size_mismatch')){$category=$outcome}
    elseif($exitCode -eq 137){$category='process_terminated'}
    elseif($sasTimes.expiry -and [DateTimeOffset]::Parse($sasTimes.expiry) -le $started){$category='sas_expired'}
    elseif($sasTimes.start -and [DateTimeOffset]::Parse($sasTimes.start) -gt $started){$category='sas_not_yet_valid'}
    else {
        foreach($key in $order){
            $pattern=$catalog[$key][1]
            if($pattern -ne '-' -and $safeInput -match $pattern){$category=$key;break}
        }
    }
    $entry=$catalog[$category]
    return [ordered]@{category=$category;reason=$entry[2];next_step=$entry[3];evidence=$entry[4];sas_expiry=$sasTimes.expiry;sas_start=$sasTimes.start}
}
