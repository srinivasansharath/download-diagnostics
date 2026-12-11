# PowerShell 5.1. Private, bounded HTTP probes; never export raw headers/body/errors.
function Get-ProbeNumber($value) {
    $n=0.0
    if($null -ne $value -and [double]::TryParse([string]$value,[Globalization.NumberStyles]::Float,[Globalization.CultureInfo]::InvariantCulture,[ref]$n) -and $n -ge 0 -and -not [double]::IsInfinity($n) -and -not [double]::IsNaN($n)){return $n}
    return $null
}
function Get-ProbeIP($value) {
    $parsed=$null;$s=[string]$value
    if($s -match '^[0-9A-Fa-f:.]+$' -and [Net.IPAddress]::TryParse($s,[ref]$parsed)){return $parsed.ToString()}
    return $null
}
function Get-ProbeHost($value) {
    $s=[string]$value
    if($s.Length -le 253 -and $s -match '^[A-Za-z0-9.-]+(:[0-9]{1,5})?$'){return $s.ToLowerInvariant()}
    return $null
}
function New-ProbeRequest([string]$method) {
    return [ordered]@{method=$method;exit_code=0;exit_code_kind='curl_compatible';http_status=0;proxy_http_status=0;remote_ip=$null;remote_port=$null;local_ip=$null;time_namelookup_seconds=$null;time_connect_seconds=$null;time_appconnect_seconds=$null;time_starttransfer_seconds=$null;time_total_seconds=$null;downloaded_bytes=0;content_length=$null;range_valid=$false;content_type_class='unknown';azure_error_code=$null;request_id=$null;tls_verify_result=$null}
}
function Set-ProbeEvidence($result,[hashtable]$headers,[byte[]]$body) {
    $length=Get-ProbeNumber $headers['content-length']
    if($null -ne $length -and $length -eq [Math]::Floor($length)){$result.content_length=$length}
    $type=[string]$headers['content-type']
    if($type -match '^\s*(text/html|application/xhtml\+xml)(;|\s|$)'){$result.content_type_class='html'}elseif($type){$result.content_type_class='other'}
    $allowed=@('AuthenticationFailed','InvalidAuthenticationInfo','NoAuthenticationInformation','AuthorizationPermissionMismatch','AuthorizationResourceTypeMismatch','AuthorizationServiceMismatch','AuthorizationSourceIPMismatch','AuthorizationProtocolMismatch','AuthorizationFailure','PublicAccessNotPermitted','BlobNotFound','ContainerNotFound','ServerBusy','OperationTimedOut','TooManyRequests','InvalidRange','InvalidHeaderValue','AccountIsDisabled')
    $errorCode=[string]$headers['x-ms-error-code']
    if($result.http_status -ge 400 -and $errorCode -cnotin $allowed -and $null -ne $body -and $body.Length -le 65536){
        $content=[Text.Encoding]::UTF8.GetString($body)
        $match=[regex]::Match($content,'<Code>([A-Za-z]{1,64})</Code>')
        if($match.Success){$errorCode=$match.Groups[1].Value}
    }
    if($result.http_status -ge 400 -and $errorCode -cin $allowed){$result.azure_error_code=$errorCode}
    $id=[string]$headers['x-ms-request-id']
    if($id -match '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'){$result.request_id=$id.ToLowerInvariant()}
    $range=[string]$headers['content-range']
    $result.range_valid=($result.method -eq 'GET' -and $result.http_status -eq 206 -and $result.exit_code -eq 0 -and $result.downloaded_bytes -eq 1 -and $range -match '^bytes 0-0/[1-9][0-9]*$')
}
function Get-ProbeProxy([Uri]$uri) {
    $mode='none_detected';$hostname=$null;$environment=$false
    foreach($key in @('HTTPS_PROXY','https_proxy','ALL_PROXY','all_proxy')){
        $value=[Environment]::GetEnvironmentVariable($key,'Process')
        if($value){
            $environment=$true;$mode='environment';$proxyUri=$null
            if([Uri]::TryCreate($value,[UriKind]::Absolute,[ref]$proxyUri)){$hostname=Get-ProbeHost $proxyUri.Authority.Split('@')[-1]}
            break
        }
    }
    # Do not trigger PAC/WPAD network discovery just to describe a configured proxy.
    if(-not $environment -and $env:OS -eq 'Windows_NT'){
        $mode='unknown'
        try {
            $settings=Get-ItemProperty -LiteralPath 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings' -ErrorAction Stop
            if($settings.ProxyEnable -or $settings.AutoConfigURL){$mode='system_detected'}else{$mode='none_detected'}
        } catch {}
    }
    return [ordered]@{mode=$mode;path_match='not_verified';hostname=$hostname}
}
function Get-ProbeLocal($requests) {
    $local=[ordered]@{interface=$null;gateway=$null;vpn_hint='unknown'}
    $address=@($requests | Where-Object {$_.local_ip} | Select-Object -Last 1)
    if(-not $address.Count){return $local}
    try {
        foreach($network in [Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()){
            $properties=$network.GetIPProperties()
            if(@($properties.UnicastAddresses | Where-Object {$_.Address.ToString() -eq $address[0].local_ip}).Count){
                if($network.Name -match '^[A-Za-z][A-Za-z0-9_.-]{0,31}$'){$local.interface=$network.Name}
                else {try {$local.interface='ifIndex '+$properties.GetIPv4Properties().Index}catch{}}
                if($network.NetworkInterfaceType -in @([Net.NetworkInformation.NetworkInterfaceType]::Tunnel,[Net.NetworkInformation.NetworkInterfaceType]::Ppp) -or $network.Name -match '^(utun|tun|tap|ppp|wg)[0-9]'){$local.vpn_hint='possible'}
                break
            }
        }
    } catch {}
    return $local
}
function Quote-ProbeArgument([string]$value) {
    return '"'+[regex]::Replace([regex]::Replace($value,'(\\*)"','$1$1\"'),'(\\+)$','$1$1')+'"'
}
function Invoke-ProbeProcess([string]$executable,[string[]]$arguments,[string]$inputText,[int]$milliseconds,[scriptblock]$IsCancelled) {
    $process=New-Object Diagnostics.Process
    $info=New-Object Diagnostics.ProcessStartInfo
    $info.FileName=$executable;$info.Arguments=($arguments | ForEach-Object {Quote-ProbeArgument $_}) -join ' '
    $info.UseShellExecute=$false;$info.CreateNoWindow=$true;$info.RedirectStandardInput=$true;$info.RedirectStandardOutput=$true;$info.RedirectStandardError=$true
    $process.StartInfo=$info
    $status=[ordered]@{code=2;stdout='';interrupted=$false;timed_out=$false}
    try {
        [void]$process.Start()
        $output=$process.StandardOutput.ReadToEndAsync();$errors=$process.StandardError.ReadToEndAsync()
        if($inputText){$process.StandardInput.Write($inputText)}
        $process.StandardInput.Close()
        $clock=[Diagnostics.Stopwatch]::StartNew()
        while(-not $process.WaitForExit(40)){
            if($null -ne $IsCancelled -and (& $IsCancelled)){$status.interrupted=$true;$status.code=42;break}
            if($clock.ElapsedMilliseconds -ge $milliseconds){$status.timed_out=$true;$status.code=28;break}
        }
        if(-not $process.HasExited){$process.Kill();[void]$process.WaitForExit(1000)}
        if($process.HasExited){
            # Process exit can precede ReadToEndAsync completion. Include pipe
            # draining in the same deadline, including inherited child pipes.
            while(-not $status.interrupted -and -not $status.timed_out -and (-not $output.IsCompleted -or -not $errors.IsCompleted)){
                if($null -ne $IsCancelled -and (& $IsCancelled)){$status.interrupted=$true;$status.code=42;break}
                $remaining=$milliseconds-$clock.ElapsedMilliseconds
                if($remaining -le 0){$status.timed_out=$true;$status.code=28;break}
                [void][Threading.Tasks.Task]::WaitAll([Threading.Tasks.Task[]]@($output,$errors),[int][Math]::Min(40,$remaining))
            }
            if(-not $status.interrupted -and -not $status.timed_out){$status.code=$process.ExitCode}
            if($output.IsCompleted){$status.stdout=$output.GetAwaiter().GetResult()}
            if($errors.IsCompleted){[void]$errors.GetAwaiter().GetResult()}
        }
    } catch {
        if(-not $status.interrupted -and -not $status.timed_out){$status.code=2}
    }
    finally {
        try {if(-not $process.HasExited){$process.Kill()}} catch {}
        $process.Dispose()
    }
    return $status
}
function Invoke-CurlProbe([string]$curl,[string]$url,[string]$method,[string]$scratch,[int]$milliseconds,[scriptblock]$IsCancelled) {
    $result=New-ProbeRequest $method
    $headerPath=Join-Path $scratch ('probe-'+$method+'-headers.txt')
    $bodyPath=Join-Path $scratch ('probe-'+$method+'-body.bin')
    $format='http_status=%{http_code}\nproxy_http_status=%{http_connect}\nremote_ip=%{remote_ip}\nremote_port=%{remote_port}\nlocal_ip=%{local_ip}\ntime_namelookup_seconds=%{time_namelookup}\ntime_connect_seconds=%{time_connect}\ntime_appconnect_seconds=%{time_appconnect}\ntime_starttransfer_seconds=%{time_starttransfer}\ntime_total_seconds=%{time_total}\ndownloaded_bytes=%{size_download}\ntls_verify_result=%{ssl_verify_result}\n'
    $args=@('-q','--globoff','--config','-','--silent','--proto','=https','--connect-timeout','5','--max-time',([Math]::Max(0.1,$milliseconds/1000).ToString('0.###',[Globalization.CultureInfo]::InvariantCulture)),'--dump-header',$headerPath,'--output',$bodyPath,'--write-out',$format)
    if($method -eq 'HEAD'){$args+='--head'}else{$args+=@('--range','0-0','--max-filesize','65536')}
    $run=Invoke-ProbeProcess $curl $args ('url = "'+$url+'"'+"`n") $milliseconds $IsCancelled
    $result.exit_code=$run.code
    foreach($line in ($run.stdout -split "`n")){
        $pair=$line -split '=',2
        if($pair.Count -ne 2){continue}
        $key=$pair[0];$value=$pair[1].Trim()
        if($key -in @('remote_ip','local_ip')){$result[$key]=Get-ProbeIP $value}
        elseif($key -in @('http_status','proxy_http_status','remote_port','time_namelookup_seconds','time_connect_seconds','time_appconnect_seconds','time_starttransfer_seconds','time_total_seconds','downloaded_bytes','tls_verify_result')){
            $number=Get-ProbeNumber $value
            if($null -ne $number){$result[$key]=$number}
        }
    }
    foreach($key in @('http_status','proxy_http_status')){if($result[$key] -lt 100 -or $result[$key] -gt 599 -or $result[$key] -ne [Math]::Floor($result[$key])){$result[$key]=0}}
    if($null -ne $result.remote_port -and ($result.remote_port -lt 1 -or $result.remote_port -gt 65535 -or $result.remote_port -ne [Math]::Floor($result.remote_port))){$result.remote_port=$null}
    $headers=@{};$body=$null
    try {
        if((Test-Path -LiteralPath $headerPath) -and (Get-Item -LiteralPath $headerPath).Length -le 1048576){
            foreach($line in [IO.File]::ReadLines($headerPath)){
                if($line -match '^HTTP/[0-9.]+\s+[0-9]{3}'){$headers=@{};continue}
                if($line -match '^(Content-Length|Content-Type|Content-Range|x-ms-error-code|x-ms-request-id):\s*(.*)$' -and $Matches[2].Length -le 256){$headers[$Matches[1].ToLowerInvariant()]=$Matches[2].Trim()}
            }
        }
        if($method -eq 'GET' -and (Test-Path -LiteralPath $bodyPath) -and (Get-Item -LiteralPath $bodyPath).Length -le 65536){$body=[IO.File]::ReadAllBytes($bodyPath)}
        Set-ProbeEvidence $result $headers $body
    } catch {}
    finally {foreach($p in @($headerPath,$bodyPath)){if(Test-Path -LiteralPath $p){Remove-Item -LiteralPath $p -Force -ErrorAction SilentlyContinue}}}
    return [ordered]@{request=$result;interrupted=$run.interrupted}
}
function Initialize-DotNetProbe {
    if('DownloadDiagnostics.BoundedHttp' -as [type]){return}
    Add-Type -WarningAction SilentlyContinue -ErrorAction Stop -IgnoreWarnings -TypeDefinition @'
using System;
using System.IO;
using System.Net;
using System.Diagnostics;
using System.Threading.Tasks;
namespace DownloadDiagnostics {
 public sealed class ProbeData {
  public int ExitCode; public int HttpStatus; public int Bytes; public double Total;
  public string Length, Range, Type, AzureCode, RequestId;
  public byte[] Body;
 }
 public sealed class PendingProbe {
  public HttpWebRequest Request; public Task<ProbeData> Task;
  public void Abort() { try { Request.Abort(); } catch {} }
 }
 public static class BoundedHttp {
  public static int ErrorCode(WebExceptionStatus status) {
   switch(status) {
    case WebExceptionStatus.NameResolutionFailure:return 6;
    case WebExceptionStatus.ProxyNameResolutionFailure:return 5;
    case WebExceptionStatus.ConnectFailure:return 7;
    case WebExceptionStatus.Timeout:return 28;
    case WebExceptionStatus.TrustFailure:return 60;
    case WebExceptionStatus.SecureChannelFailure:return 35;
    case WebExceptionStatus.RequestCanceled:return 42;
    default:return 56;
   }
  }
  public static byte[] ReadBounded(Stream stream, int maximum) {
   using(var output=new MemoryStream()) {
    var buffer=new byte[4096];
    while(output.Length<maximum) {
     var n=stream.Read(buffer,0,Math.Min(buffer.Length,maximum-(int)output.Length));
     if(n==0)break;output.Write(buffer,0,n);
    }
    return output.ToArray();
   }
  }
  public static PendingProbe Start(string url,string method,int milliseconds,string proxy) {
   var request=(HttpWebRequest)WebRequest.Create(url);
   request.Method=method;request.AllowAutoRedirect=false;request.Timeout=milliseconds;request.ReadWriteTimeout=milliseconds;
   request.KeepAlive=false;request.AutomaticDecompression=DecompressionMethods.None;
   if(proxy!=null)request.Proxy=new WebProxy(proxy);
   if(method=="GET")request.AddRange(0,0);
   var pending=new PendingProbe();pending.Request=request;
   pending.Task=Task.Factory.StartNew(()=>Run(request,method));return pending;
  }
  private static ProbeData Run(HttpWebRequest request,string method) {
   var data=new ProbeData();var clock=Stopwatch.StartNew();HttpWebResponse response=null;
   try {
    try {response=(HttpWebResponse)request.GetResponse();}
    catch(WebException e) {response=e.Response as HttpWebResponse;if(response==null){data.ExitCode=ErrorCode(e.Status);return data;}}
    data.HttpStatus=(int)response.StatusCode;
    data.Length=response.Headers["Content-Length"];data.Range=response.Headers["Content-Range"];
    data.Type=response.Headers["Content-Type"];data.AzureCode=response.Headers["x-ms-error-code"];data.RequestId=response.Headers["x-ms-request-id"];
    if(method=="GET") {
     if(response.ContentLength>65536){data.ExitCode=63;request.Abort();return data;}
     using(var stream=response.GetResponseStream()) {data.Body=ReadBounded(stream,65536);data.Bytes=data.Body.Length;}
     if(data.Bytes>=65536){data.ExitCode=63;request.Abort();}
    }
   } catch(WebException e) {data.ExitCode=ErrorCode(e.Status);}
     catch {data.ExitCode=56;}
   finally {if(response!=null)response.Close();data.Total=clock.Elapsed.TotalSeconds;}
   return data;
  }
 }
}
'@ | Out-Null
}
function Invoke-DotNetProbe([string]$url,[string]$method,[int]$milliseconds,[scriptblock]$IsCancelled) {
    $result=New-ProbeRequest $method;$interrupted=$false;$pending=$null
    try {
        $pending=[DownloadDiagnostics.BoundedHttp]::Start($url,$method,$milliseconds,$null)
        $clock=[Diagnostics.Stopwatch]::StartNew()
        while(-not $pending.Task.IsCompleted){
            if($null -ne $IsCancelled -and (& $IsCancelled)){$interrupted=$true;$result.exit_code=42;break}
            if($clock.ElapsedMilliseconds -ge $milliseconds){$result.exit_code=28;break}
            Start-Sleep -Milliseconds 40
        }
        if($pending.Task.IsCompleted){
            $data=$pending.Task.GetAwaiter().GetResult()
            $result.exit_code=$data.ExitCode;$result.http_status=$data.HttpStatus;$result.downloaded_bytes=$data.Bytes;$result.time_total_seconds=$data.Total
            if($data.HttpStatus -eq 407){$result.proxy_http_status=407}
            $headers=@{'content-length'=$data.Length;'content-range'=$data.Range;'content-type'=$data.Type;'x-ms-error-code'=$data.AzureCode;'x-ms-request-id'=$data.RequestId}
            Set-ProbeEvidence $result $headers $data.Body
        }
    } catch {$result.exit_code=2}
    finally {if($null -ne $pending){$pending.Abort()}}
    return [ordered]@{request=$result;interrupted=$interrupted}
}
function Invoke-NetworkProbe([string]$Url,[string]$Hostname,[string]$Scratch,[scriptblock]$IsCancelled=$null) {
    $clock=[Diagnostics.Stopwatch]::StartNew();$requests=New-Object 'Collections.Generic.List[object]'
    $result=[ordered]@{schema_version=1;status='unavailable';client='curl';client_version=$null;hostname=(Get-ProbeHost $Hostname);started_utc=[DateTimeOffset]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ');proxy=[ordered]@{mode='unknown';path_match='not_verified';hostname=$null};local=[ordered]@{interface=$null;gateway=$null;vpn_hint='unknown'};requests=@();limitations=@('Probe and AzCopy proxy discovery, TLS trust and connection behavior may differ.','Timings are cumulative; a configured proxy can resolve and connect on behalf of the destination.','The GET requests one byte and captures at most 64 KiB; socket buffering can receive additional bytes before cancellation.')}
    $uri=$null
    if(-not [Uri]::TryCreate($Url,[UriKind]::Absolute,[ref]$uri) -or $uri.Scheme -ne 'https' -or $uri.UserInfo -or $Url -match '[\s"\\#*]' -or -not $result.hostname){return $result}
    $hostUri=$null
    if(-not [Uri]::TryCreate(('https://'+$result.hostname),[UriKind]::Absolute,[ref]$hostUri) -or $uri.Authority.ToLowerInvariant() -ne $hostUri.Authority.ToLowerInvariant()){return $result}
    $result.proxy=Get-ProbeProxy $uri
    try {
        if($null -ne $IsCancelled -and (& $IsCancelled)){$result.status='interrupted';return $result}
        $name=if($env:OS -eq 'Windows_NT'){'curl.exe'}else{'curl'}
        $commands=@(Get-Command $name -CommandType Application -ErrorAction SilentlyContinue)
        $curl=$null
        if($commands.Count){
            $candidate=$commands[0].Source
            $version=Invoke-ProbeProcess $candidate @('-q','--version') '' 1500 $IsCancelled
            if($version.interrupted){$result.status='interrupted';return $result}
            if($version.code -eq 0 -and $version.stdout -match '^curl ([0-9]+\.[0-9]+\.[0-9]+)(\s|$)'){
                $number=[version]$Matches[1]
                # Since curl 8.4, max-filesize bounds bodies with unknown length too.
                if($number -ge [version]'8.4.0'){$curl=$candidate;$result.client_version=$Matches[1]}
            }
        }
        if(-not $curl){
            $result.client='.NET';$result.client_version=[Environment]::Version.ToString()
            if($result.proxy.mode -eq 'environment'){
                $result.limitations+= 'The bounded fallback cannot verify the environment proxy configuration; transfer diagnostics were not run.'
                return $result
            }
            Initialize-DotNetProbe
            $result.limitations+='Fallback phase timings and destination IP are unavailable; failures use normalized curl-style codes.'
        }
        foreach($method in @('HEAD','GET')){
            if($null -ne $IsCancelled -and (& $IsCancelled)){$result.status='interrupted';break}
            $remaining=19000-[int]$clock.ElapsedMilliseconds
            if($remaining -lt 100){break}
            $timeout=[Math]::Min($(if($method -eq 'HEAD'){7500}else{11000}),$remaining)
            if($curl){$probe=Invoke-CurlProbe $curl $Url $method $Scratch $timeout $IsCancelled}
            else {$probe=Invoke-DotNetProbe $Url $method $timeout $IsCancelled}
            $requests.Add($probe.request)
            if($probe.interrupted){$result.status='interrupted';break}
        }
        if($result.status -ne 'interrupted'){$result.status='complete'}
    } catch {$result.status='unavailable'}
    finally {$result.requests=@($requests.ToArray());$result.local=Get-ProbeLocal $requests}
    return $result
}
