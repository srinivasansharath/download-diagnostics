# POSIX awk: export numeric fields and tightly validated/allowlisted evidence only.
function quote(s,    i,c,out) {
    out="\"";for(i=1;i<=length(s);i++){c=substr(s,i,1);if(c=="\\" || c=="\"")c="\\" c;else if(c=="\n")c="\\n";else if(c=="\r")c="\\r";else if(c=="\t")c="\\t";out=out c}return out "\""
}
function number(s) {return s ~ /^[0-9]+([.][0-9]+)?$/ && length(s)<24 ? sprintf("%.6f",s+0) : "null"}
function integer(s) {return s ~ /^[0-9]+$/ && length(s)<16 ? sprintf("%.0f",s+0) : "null"}
function nullable(s) {return s=="" ? "null" : quote(s)}
function ipv4(s,    a,n,i) {n=split(s,a,".");if(n!=4)return 0;for(i=1;i<=4;i++)if(a[i]!~/^[0-9]+$/ || length(a[i])>3 || a[i]+0>255)return 0;return 1}
function ipv6(s,    a,n,i,p,compress,tail,count) {
    if(s!~/^[0-9A-Fa-f:.]+$/ || index(s,":")==0 || index(s,":::")>0)return 0
    if((substr(s,1,1)==":" && substr(s,1,2)!="::") || (substr(s,length(s),1)==":" && substr(s,length(s)-1)!="::"))return 0
    compress=index(s,"::");if(compress && index(substr(s,compress+2),"::"))return 0
    if(!compress && (substr(s,1,1)==":" || substr(s,length(s),1)==":"))return 0
    n=split(s,a,":");count=0
    for(i=1;i<=n;i++){
        if(a[i]=="")continue
        if(index(a[i],".")){if(i!=n || !ipv4(a[i]))return 0;count+=2}
        else {if(a[i]!~/^[0-9A-Fa-f]+$/ || length(a[i])>4)return 0;count++}
    }
    return compress ? count<8 : count==8
}
function ip(s) {return ipv4(s) || ipv6(s) ? s : ""}
function hostname(s) {return length(s)>0 && length(s)<=260 && s~/^[A-Za-z0-9.-]+(:[0-9]+)?$/ ? s : ""}
function proxyhost(s,    p) {
    if(substr(s,1,1)=="["){p=index(s,"]");return p && ipv6(substr(s,2,p-2)) ? substr(s,2,p-2) : ""}
    s=hostname(s);sub(/:[0-9]+$/,"",s);return s
}
function trim(s) {sub(/^[ \t\r\n]+/,"",s);sub(/[ \t\r\n]+$/,"",s);return s}
function azurecode(s) {
    return s ~ /^(AuthenticationFailed|AuthorizationFailure|AuthorizationPermissionMismatch|AuthorizationResourceTypeMismatch|AuthorizationServiceMismatch|AuthorizationSourceIPMismatch|AuthorizationProtocolMismatch|InvalidAuthenticationInfo|NoAuthenticationInformation|PublicAccessNotPermitted|BlobNotFound|ContainerNotFound|ServerBusy|OperationTimedOut|TooManyRequests|InvalidRange|InvalidHeaderValue|ConditionNotMet|AccountIsDisabled|KeyBasedAuthenticationNotPermitted)$/ ? s : ""
}
function requestid(s,    a,n,i) {
    n=split(s,a,"-");if(n!=5 || length(a[1])!=8 || length(a[2])!=4 || length(a[3])!=4 || length(a[4])!=4 || length(a[5])!=12)return ""
    for(i=1;i<=n;i++)if(a[i]!~/^[0-9a-fA-F]+$/)return ""
    return tolower(s)
}
function loadmetrics(name,    f,line,p,key) {
    f=directory "/" name ".metrics"
    while((getline line < f)>0){p=index(line,"=");if(p){key=substr(line,1,p-1);metric[name,key]=substr(line,p+1)}}close(f)
}
function request(name,method,    f,line,p,key,value,status,contentlen,ctype,code,id,cr,crcount,body,bytes,exitcode,rangevalid,timefields,n,i) {
    f=directory "/" name ".exit";if((getline exitcode < f)<=0){close(f);return ""}close(f)
    f=directory "/" name ".headers"
    contentlen=ctype=code=id=cr="";crcount=0
    while((getline line < f)>0){
        sub(/\r$/,"",line)
        if(line~/^HTTP\/[0-9.]+ [0-9][0-9][0-9]/){contentlen=ctype=code=id=cr="";crcount=0;continue}
        p=index(line,":");if(!p)continue
        key=tolower(trim(substr(line,1,p-1)));value=trim(substr(line,p+1))
        if(key=="content-length")contentlen=value
        else if(key=="content-type")ctype=tolower(value)
        else if(key=="content-range"){cr=value;crcount++}
        else if(key=="x-ms-error-code")code=azurecode(value)
        else if(key=="x-ms-request-id")id=requestid(value)
    }close(f)
    status=integer(metric[name,"http_status"]);if(status=="null")status=0
    if(status>=400 && code==""){
        f=directory "/" name ".body";body=""
        while((getline line < f)>0 && length(body)<65536)body=body line
        close(f)
        if(match(body,/<Code>[A-Za-z]+<\/Code>/))code=azurecode(substr(body,RSTART+6,RLENGTH-13))
    }
    bytes=number(metric[name,"downloaded_bytes"])
    # A forced/capped abort may prevent curl's final write-out. Unknown stays null.
    rangevalid=(method=="GET" && status+0==206 && exitcode+0==0 && bytes!="null" && bytes+0==1 && crcount==1 && cr~/^bytes 0-0\/[0-9]+$/ && substr(cr,11)+0>0)
    if(ctype~/^text\/html([; ]|$)/ || ctype~/^application\/xhtml\+xml([; ]|$)/)ctype="html"
    else if(ctype!="")ctype="other"
    else ctype="unknown"
    if(request_count++)printf ","
    printf "{\"method\":%s,\"exit_code\":%s,\"http_status\":%s,\"proxy_http_status\":%s,",quote(method),integer(exitcode),status,integer(metric[name,"proxy_http_status"])
    printf "\"remote_ip\":%s,\"remote_port\":%s,\"local_ip\":%s,",nullable(ip(metric[name,"remote_ip"])),integer(metric[name,"remote_port"]),nullable(ip(metric[name,"local_ip"]))
    n=split("time_namelookup_seconds time_connect_seconds time_appconnect_seconds time_starttransfer_seconds time_total_seconds",timefields," ")
    for(i=1;i<=n;i++)printf "%s:%s,",quote(timefields[i]),number(metric[name,timefields[i]])
    printf "\"downloaded_bytes\":%s,\"content_length\":%s,\"range_valid\":%s,\"content_type_class\":%s,\"azure_error_code\":%s,\"request_id\":%s,\"tls_verify_result\":%s}",bytes,integer(contentlen),rangevalid?"true":"false",quote(ctype),nullable(code),nullable(id),integer(metric[name,"tls_verify_result"])
}
BEGIN {
    loadmetrics("head");loadmetrics("get")
    if(mode=="remote") {peer=ip(metric["get","remote_ip"]);if(peer=="")peer=ip(metric["head","remote_ip"]);if(peer!="")print peer;exit}
    f=directory "/context.tsv"
    while((getline line < f)>0){p=index(line,"\t");if(p)context[substr(line,1,p-1)]=substr(line,p+1)}close(f)
    status=context["status"];if(status!~/^(complete|unavailable|skipped|interrupted)$/)status="unavailable"
    host=hostname(context["hostname"])
    version=context["client_version"];if(version!~/^[0-9]+[.][0-9]+([.][0-9]+)?$/ || length(version)>30)version=""
    stamp=context["started_utc"];if(stamp!~/^[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9][0-9]:[0-9][0-9]:[0-9][0-9]Z$/)stamp=""
    proxy=context["proxy_mode"];if(proxy!~/^(environment|system_detected|none_detected|unknown)$/)proxy="unknown"
    interface=context["interface"];if(interface!~/^[A-Za-z0-9_.:-]+$/ || length(interface)>32)interface=""
    vpn=context["vpn_hint"]=="possible"?"possible":"unknown"
    printf "{\"schema_version\":1,\"status\":%s,\"client\":\"curl\",\"client_version\":%s,\"endpoint_role\":\"blob_download\",\"hostname\":%s,\"started_utc\":%s,",quote(status),nullable(version),nullable(host),nullable(stamp)
    printf "\"proxy\":{\"mode\":%s,\"path_match\":\"not_verified\",\"hostname\":%s},",quote(proxy),nullable(proxyhost(context["proxy_hostname"]))
    printf "\"local\":{\"interface\":%s,\"gateway\":%s,\"vpn_hint\":%s},\"requests\":[",nullable(interface),nullable(ip(context["gateway"])),quote(vpn)
    request("head","HEAD");request("get","GET")
    printf "],\"limitations\":[\"Probe timings are cumulative and may describe a proxy connection rather than the Azure host.\",\"curl and AzCopy may use different proxy discovery and certificate trust settings; transfer results remain authoritative.\",\"A configured proxy is not proof that a particular request used it; NO_PROXY can bypass it.\",\"GET requests one byte; capture is capped at 64 KiB. Socket buffering can receive additional bytes before an abort.\""
    f=directory "/limitation";getline limitation < f;close(f)
    if(limitation=="missing_curl")printf ",\"curl is unavailable; connection checks were not performed.\""
    if(limitation=="invalid_input")printf ",\"The probe input was not a supported HTTPS URL and hostname.\""
    print "]}"
}
