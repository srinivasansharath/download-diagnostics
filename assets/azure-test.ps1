function Get-TestRegions {
    return @(Get-Content -LiteralPath (Join-Path $PSScriptRoot 'azure-regions.tsv') | ForEach-Object {
        $parts=$_ -split "`t"; [pscustomobject]@{Id=$parts[0];Name=$parts[1]}
    })
}
function Show-TestRegions($regions) {
    Write-TerminalText 'Azure test regions (availability depends on AzureSpeed):' 'accent'
    for($i=0;$i -lt $regions.Count;$i++){Write-TerminalText ('  {0,2}  {1,-24} {2}' -f ($i+1),$regions[$i].Name,$regions[$i].Id)}
}
function Select-TestRegion([string]$requested) {
    $regions=Get-TestRegions
    if(-not $requested){
        if([Console]::IsInputRedirected){throw 'Select a region with -Region.'}
        Show-TestRegions $regions
        $requested=Read-Host 'Region code or number [southindia]'
        if(-not $requested){$requested='southindia'}
    }
    $number=0
    if([int]::TryParse($requested,[ref]$number) -and $number -ge 1 -and $number -le $regions.Count){return $regions[$number-1]}
    $selected=@($regions | Where-Object {$_.Id -eq $requested})
    if($selected.Count -ne 1){throw 'Unknown region.'}
    return $selected[0]
}
function New-AzureTestUrl([string]$region) {
    # TLS 1.2 is needed by Windows PowerShell 5.1 on older Windows defaults.
    $previousProtocol=[Net.ServicePointManager]::SecurityProtocol
    try {
        [Net.ServicePointManager]::SecurityProtocol=$previousProtocol -bor [Net.SecurityProtocolType]::Tls12
        $response=Invoke-WebRequest -UseBasicParsing -Uri "https://www.azurespeed.com/api/sas?regionName=$region&blobName=100MB.bin&operation=download" -TimeoutSec 30 -MaximumRedirection 0
        if($response.StatusCode -ne 200 -or $response.Content.Length -gt 16384){throw 'Unexpected API response.'}
        $result=$response.Content | ConvertFrom-Json
        $url=[string]$result.url
        $hostPattern='^https://[a-z0-9]+'+[regex]::Escape($region)+'\.blob\.core\.windows\.net/private/100MB\.bin\?'
        if($url -cnotmatch $hostPattern -or $url -match '[\s"\\#*]' -or $url -notmatch '[?&]sig=[^&]+' -or $url -notmatch '[?&]sp=r(&|$)' -or $url -notmatch '[?&]sr=b(&|$)'){throw 'Unexpected test link.'}
        $head=Invoke-WebRequest -UseBasicParsing -Method Head -Uri $url -TimeoutSec 20 -MaximumRedirection 0
        if($head.StatusCode -ne 200 -or [string]$head.Headers['Content-Length'] -ne '104857600'){throw 'Unexpected regional test file.'}
        return $url
    } finally {[Net.ServicePointManager]::SecurityProtocol=$previousProtocol}
}
