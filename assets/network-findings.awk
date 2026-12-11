# Enrich safe report data; no URL or raw log input is read.
# POSIX awk. Inputs are the existing allowlisted report and sanitized preflight JSON.
function unquote(s,    out,i,c,e) {
    if (substr(s,1,1)!="\"") return s
    out=""
    for (i=2;i<length(s);i++) {
        c=substr(s,i,1)
        if (c=="\\") {
            e=substr(s,++i,1)
            if (e=="n") c="\n"
            else if (e=="r") c="\r"
            else if (e=="t") c="\t"
            else if (e=="u") {c="?";i+=4}
            else c=e
        }
        out=out c
    }
    return out
}
function vend(s,p,    i,c,quoted,escaped,depth) {
    quoted=escaped=depth=0
    for (i=p;i<=length(s);i++) {
        c=substr(s,i,1)
        if (quoted) {
            if (escaped) escaped=0
            else if (c=="\\") escaped=1
            else if (c=="\"") {quoted=0;if(depth==0)return i}
        } else {
            if (c=="\"") quoted=1
            else if (c=="{" || c=="[") depth++
            else if (c=="}" || c=="]") {if(depth==0)return i-1;depth--;if(depth==0)return i}
            else if (c=="," && depth==0) return i-1
        }
    }
    return length(s)
}
function get(s,key,    p,e,k,v) {
    p=2
    while(p<=length(s)) {
        while(substr(s,p,1) ~ /[ \t\r\n,]/)p++
        if(substr(s,p,1)!="\"")return ""
        e=vend(s,p);k=unquote(substr(s,p,e-p+1));p=e+1
        while(substr(s,p,1) ~ /[ \t\r\n:]/)p++
        e=vend(s,p);v=substr(s,p,e-p+1);sub(/[ \t\r\n]+$/,"",v)
        if(k==key)return unquote(v)
        p=e+1
    }
    return ""
}
function number(s) {return s ~ /^[0-9]+([.][0-9]+)?([eE][+-]?[0-9]+)?$/ ? s+0 : -1}
function quote(s,    out,i,c) {
    out="\""
    for(i=1;i<=length(s);i++) {
        c=substr(s,i,1)
        if(c=="\\")out=out "\\\\"
        else if(c=="\"")out=out "\\\""
        else if(c in controls)out=out controls[c]
        else if(c=="<")out=out "\\u003c"
        else if(c==">")out=out "\\u003e"
        else if(c=="&")out=out "\\u0026"
        else out=out c
    }
    return out "\""
}
function html_safe(s,    out,i,c) {
    out=""
    for(i=1;i<=length(s);i++) {
        c=substr(s,i,1)
        if(c=="<")out=out "\\u003c"
        else if(c==">")out=out "\\u003e"
        else if(c=="&")out=out "\\u0026"
        else out=out c
    }
    return out
}
function assessment(code,basis,    k) {
    k=(code in finding) ? code : "failed_unknown"
    return "{\"code\":" quote(k) ",\"stage\":" quote(stage[k]) ",\"confidence\":" quote(confidence[k]) ",\"owner\":" quote(owner[k]) ",\"finding\":" quote(finding[k]) ",\"next_step\":" quote(action[k]) ",\"basis\":" quote(basis) "}"
}
function get_request(probe,method,    a,p,e,v,last) {
    a=get(probe,"requests");p=2;last=""
    while(p<length(a)) {
        while(substr(a,p,1)~/[ \t\r\n,]/)p++
        if(substr(a,p,1)!="{")break
        e=vend(a,p);v=substr(a,p,e-p+1)
        if(get(v,"method")==method)last=v
        p=e+1
    }
    return last
}
function probe_code(probe,    status,r,rc,http,tunnel,az,tls,tcp,app,ttfb) {
    status=get(probe,"status")
    if(status=="interrupted")return "interrupted"
    if(status=="skipped")return "skipped"
    if(status!="complete")return "unavailable"
    r=get_request(probe,"GET")
    if(r=="")return "incomplete_probe"
    rc=number(get(r,"exit_code"));http=number(get(r,"http_status"));tunnel=number(get(r,"proxy_http_status"))
    az=get(r,"azure_error_code");tls=number(get(r,"tls_verify_result"))
    if(rc==0 && http==206 && get(r,"range_valid")=="true" && number(get(r,"downloaded_bytes"))==1)return "accessible"
    if(http==407 || tunnel==407)return "proxy_auth"
    if(rc==5)return "proxy_dns"
    if(rc==6)return "dns_error"
    if(rc==51 || rc==60 || (tls>0 && http<=0))return "tls_error"
    if(rc==35)return "tls_handshake"
    if(rc==7)return "connection_error"
    if(http==401 || http==403) {
        if(az ~ /^(AuthenticationFailed|InvalidAuthenticationInfo|NoAuthenticationInformation)$/)return "authentication_failed"
        if(az=="AuthorizationSourceIPMismatch")return "source_ip_denied"
        if(az=="AuthorizationProtocolMismatch")return "protocol_denied"
        if(az ~ /^(AuthorizationPermissionMismatch|AuthorizationResourceTypeMismatch|AuthorizationServiceMismatch)$/)return "permission_denied"
        return "access_denied"
    }
    if(http==404)return "not_found"
    if(http==429 || http==503 || tunnel==429 || tunnel==503 || az=="ServerBusy")return "server_busy"
    if((http>=300 && http<400) || get(r,"content_type_class")=="html")return "unexpected_response"
    if(rc==28) {
        tcp=number(get(r,"time_connect_seconds"));app=number(get(r,"time_appconnect_seconds"));ttfb=number(get(r,"time_starttransfer_seconds"))
        if(ttfb>0 || http>0)return "read_timeout"
        if(ttfb>=0 && app>0)return "response_timeout"
        if(app>=0 && tcp>0)return "tls_timeout"
        if(tcp==0 && app==0 && ttfb==0)return "connection_timeout"
        return "probe_timeout"
    }
    if(http==200 || (http==206 && get(r,"range_valid")!="true"))return "range_not_supported"
    return "read_error"
}
function transfer_analysis(report,    a,p,e,v,t,b,dt,prev,prevbytes,run) {
    zero=longzero=regular=gaps=gapseconds=longgap=observed=0;prev=0;prevbytes=0;run=0
    a=get(report,"samples");p=2
    while(p<length(a)) {
        while(substr(a,p,1)~/[ \t\r\n,]/)p++
        if(substr(a,p,1)!="{")break
        e=vend(a,p);v=substr(a,p,e-p+1);p=e+1
        t=number(get(v,"elapsed_seconds"));b=number(get(v,"payload_bytes"))
        if(t<0 || b<0 || t<prev)continue
        dt=t-prev
        if(dt>10) {gaps++;gapseconds+=dt;if(dt>longgap)longgap=dt;run=0}
        else if(dt>0) {
            regular+=dt
            if(b==prevbytes) {zero+=dt;run+=dt;if(run>longzero)longzero=run}
            else run=0
        }
        prev=t;prevbytes=b;if(t>observed)observed=t
    }
    t=number(get(report,"job_observed_seconds"));if(t>observed)observed=t
    return sprintf("{\"regular_no_progress_seconds\":%.3f,\"longest_no_progress_seconds\":%.3f,\"no_progress_percent\":%s,\"missing_update_gap_count\":%d,\"missing_update_gap_seconds\":%.3f,\"longest_missing_update_gap_seconds\":%.3f,\"observed_seconds\":%.3f,\"regular_observed_seconds\":%.3f,\"gap_threshold_seconds\":10}",zero,longzero,regular>0?sprintf("%.3f",zero/regular*100):"null",gaps,gapseconds,longgap,observed,regular)
}
function choose_code(report,pc,    native) {
    if(get(report,"test_mode")=="true"){basis="synthetic";return "synthetic"}
    if(outcome=="interrupted" || (diagnostics_only && get(probe,"status")=="interrupted")){basis="operator";return "interrupted"}
    if(diagnostics_only){basis="probe";return pc}
    if(outcome=="completed") {
        if(pc!="accessible" && pc!="skipped" && pc!="unavailable" && pc!="incomplete_probe"){basis="transfer_and_probe";return "probe_mismatch"}
        if(gaps>0){basis="transfer_pattern";return "telemetry_gaps"}
        if(number(get(report,"server_busy_percent"))>0){basis="azcopy_statistics";return "transfer_busy_responses"}
        if(number(get(report,"network_error_percent"))>0){basis="azcopy_statistics";return "transfer_request_errors"}
        if(zero>=10){basis="transfer_pattern";return "transfer_stalls"}
        basis="azcopy";return "completed"
    }
    native=get(get(report,"failure"),"category")
    if(native!="" && native!="unknown" && native!="timeout" && (native in finding)) {
        basis="azcopy_error"
        return native=="tls_error" ? "tls_handshake" : native
    }
    if(gaps>0){basis="transfer_pattern";return "telemetry_gaps"}
    if(pc!="accessible" && pc!="skipped" && pc!="unavailable" && pc!="incomplete_probe"){basis="probe";return pc}
    if(native=="timeout" || outcome=="timeout"){basis="launcher";return "timeout"}
    basis="azcopy";return "failed_unknown"
}
function enriched(report,diag,newoutcome,    out,p,e,k,v,ke,first) {
    p=2;out="{";first=1
    while(p<=length(report)) {
        while(substr(report,p,1) ~ /[ \t\r\n,]/)p++
        if(substr(report,p,1)!="\"")break
        ke=vend(report,p);k=unquote(substr(report,p,ke-p+1));p=ke+1
        while(substr(report,p,1) ~ /[ \t\r\n:]/)p++
        e=vend(report,p);v=substr(report,p,e-p+1);sub(/[ \t\r\n]+$/,"",v);p=e+1
        if(k=="diagnostics" || (diagnostics_only && (k=="failure" || k=="exit_code" || k=="azcopy_job_status")))continue
        if(k=="outcome")v=quote(newoutcome)
        out=out (first ? "" : ",") quote(k) ":" v;first=0
    }
    if(diagnostics_only)out=out ",\"failure\":null,\"exit_code\":null,\"azcopy_job_status\":\"NotRun\""
    return out ",\"diagnostics\":" diag "}"
}
function display(value,divisor,    n) {n=number(value);return n<0 ? "--" : sprintf("%.2f",n/divisor)}
function table_number(value,unit,divisor,digits,    n) {
    n=number(value);return n<0 ? "Not reported" : sprintf("%.*f%s",digits,n/divisor,unit)
}
function table_text(value) {return value=="" || value=="null" ? "Not reported" : value}
function table_row(label,value) {printf "  %-32s %s\n",label,value > summary_file}
function probe_timing(stage,    request,dns,tcp,tls,value) {
    if(get(probe,"status") !~ /^(complete|interrupted)$/)return "Not reported"
    request=get_request(probe,"GET")
    dns=number(get(request,"time_namelookup_seconds"));tcp=number(get(request,"time_connect_seconds"));tls=number(get(request,"time_appconnect_seconds"));value=-1
    if(stage=="dns" && dns>=0 && (dns>0 || tcp>0))value=dns
    if(stage=="tcp" && dns>=0 && tcp>0 && tcp>=dns)value=tcp-dns
    if(stage=="tls" && tcp>0 && tls>0 && tls>=tcp)value=tls-tcp
    return value>=0 ? sprintf("%.2f ms",value*1000) : "Not reported"
}
function result_table(report,    config,chunk,concurrency,goodput) {
    print "\n---------------------------------------------------------------------" > summary_file
    print "  TRANSFER" > summary_file
    table_row("Result",toupper(outcome))
    table_row("Logical data / source size",table_number(get(report,"bytes_transferred")," MB",1000000,2) " / " table_number(get(report,"bytes_enumerated")," MB",1000000,2))
    table_row("Payload including retries",table_number(get(report,"payload_bytes_including_retries")," MB",1000000,2))
    goodput=outcome=="completed" ? get(report,"goodput_mbps") : "null"
    table_row("Average completed-file speed",table_number(goodput," Mbps",1,2))
    table_row("Average speed to last update",table_number(get(report,"average_observed_mbps")," Mbps",1,2))
    table_row("Minimum interval speed",table_number(get(report,"min_interval_mbps")," Mbps",1,2))
    table_row("Peak interval speed",table_number(get(report,"peak_interval_mbps")," Mbps",1,2))
    table_row("Wall elapsed time",table_number(get(report,"wall_seconds")," s",1,2))
    table_row("Observed job time",table_number(get(report,"job_observed_seconds")," s",1,2))
    print "\n  CONNECTION" > summary_file
    table_row("DNS lookup (probe)",probe_timing("dns"))
    table_row("TCP connection (probe)",probe_timing("tcp"))
    table_row("TLS setup (probe)",probe_timing("tls"))
    table_row("Average request latency",table_number(get(report,"average_request_ms")," ms",1,2))
    print "\n  REQUESTS" > summary_file
    table_row("Network request errors",table_number(get(report,"network_error_percent"),"%",1,2))
    table_row("Server-busy responses",table_number(get(report,"server_busy_percent"),"%",1,2))
    table_row("Zero-progress intervals",table_number(get(report,"zero_progress_intervals"),"",1,0))
    print "\n  TEST DETAILS" > summary_file
    table_row("Source host",table_text(get(report,"source_host")))
    if(get(report,"source_mode")=="azure_speed_test")table_row("Test region",table_text(get(report,"region_name")) " (AzureSpeed)")
    table_row("Completed / failed / skipped",table_number(get(report,"transfers_completed"),"",1,0) " / " table_number(get(report,"transfers_failed"),"",1,0) " / " table_number(get(report,"transfers_skipped"),"",1,0))
    table_row("Final summary received",get(report,"has_final_summary")=="true" ? "Yes" : "No - counters may be incomplete")
    config=get(report,"configuration");concurrency=number(get(config,"concurrency"));chunk=number(get(config,"block_size_mib"))
    table_row("Profile",concurrency<0 || chunk<0 ? "Not reported" : sprintf("%.0f concurrent request(s), %.2f MB chunks",concurrency,chunk*1048576/1000000))
    table_row("Diagnostic / AzCopy version",table_text(get(report,"tool_version")) " / " table_text(get(report,"azcopy_version")))
    print "---------------------------------------------------------------------" > summary_file
    print "MB decimal | Avg includes retries | Request errors are not packet loss." > summary_file
    print "Probe times are per stage; TLS may include proxy negotiation." > summary_file
    if(outcome=="interrupted")print "The test was interrupted; counters may be partial. No completed-file speed is reported." > summary_file
}
function summary(report,code,    title,received,average,bytes,full_table) {
    title=diagnostics_only ? "CONNECTIVITY CHECK" : ((outcome=="completed" || outcome=="interrupted") ? "DOWNLOAD RESULTS" : "DOWNLOAD FAILED")
    full_table=!diagnostics_only && (outcome=="completed" || outcome=="interrupted")
    print "\n" title > summary_file
    if(!full_table)print "  Result: " toupper(outcome) > summary_file
    if(!full_table || (code!="completed" && code!="synthetic")) {
        print (basis=="probe" ? "  Probe finding (" : "  Finding (") confidence[code] "): " finding[code] > summary_file
        print "  Next step: " action[code] > summary_file
        print "  Owner: " owner[code] > summary_file
    }
    if(full_table){result_table(report);close(summary_file);return}
    received=get(report,"payload_bytes_including_retries")
    if(number(received)<0)received=get(report,"bytes_transferred")
    if(!diagnostics_only && number(received)>=0) {
        print "  Payload rx: " display(received,1000000) " / " display(get(report,"bytes_enumerated"),1000000) " MB (includes retries)" > summary_file
        average=get(report,"average_observed_mbps")
        if(number(average)>=0 || number(get(report,"min_interval_mbps"))>=0)
            print "  Speed: Avg " display(average,1) " | Min " display(get(report,"min_interval_mbps"),1) " | Max " display(get(report,"peak_interval_mbps"),1) " Mbps" > summary_file
    }
    if(!diagnostics_only && number(received)<0)print "  No download statistics; speed was not assessed." > summary_file
    if(!diagnostics_only && number(get(report,"wall_seconds"))>=0)print "  Elapsed: " display(get(report,"wall_seconds"),1) " s" > summary_file
    close(summary_file)
}
BEGIN {
    for(i=1;i<32;i++)controls[sprintf("%c",i)]=sprintf("\\u%04x",i)
    stage["failed_unknown"]="Not determined";confidence["failed_unknown"]="inconclusive";owner["failed_unknown"]="Network administrator / Storage administrator"
    finding["failed_unknown"]="The cause could not be established.";action["failed_unknown"]="Share the diagnostic report with the network administrator and the storage administrator."
    while((getline line < catalog)>0) {
        if(split(line,f,"\t")!=6)continue
        stage[f[1]]=f[2];confidence[f[1]]=f[3];owner[f[1]]=f[4];finding[f[1]]=f[5];action[f[1]]=f[6]
    }
    close(catalog)
    probe=""
    if(probe_file!="")while((getline line < probe_file)>0)probe=probe line "\n"
    close(probe_file)
    sub(/^[ \t\r\n]+/,"",probe)
    if(substr(probe,1,1)!="{")probe="{\"schema_version\":1,\"status\":\"unavailable\",\"requests\":[]}"
    report=""
}
{report=report $0 "\n"}
END {
    sub(/^[ \t\r\n]+/,"",report)
    if(substr(report,1,1)!="{"){print "{}";exit 1}
    outcome=get(report,"outcome");pc=probe_code(probe)
    analysis=transfer_analysis(report)
    code=choose_code(report,pc);if(!(code in finding))code="failed_unknown"
    if(outcome=="interrupted" || (get(probe,"status")=="interrupted" && diagnostics_only))outcome="interrupted"
    else if(diagnostics_only) {
        if(code=="accessible")outcome="diagnostics_passed"
        else if(code ~ /^(skipped|unavailable|incomplete_probe|range_not_supported|synthetic)$/)outcome="diagnostics_inconclusive"
        else outcome="diagnostics_failed"
    }
    limitations="[" quote("Probe and AzCopy proxy discovery and certificate trust may differ; their path equivalence is not verified.") "," quote("Connection and first-response timings include network and possibly proxy delays; they are not Azure server-processing measurements.") "," quote("Long progress-update gaps do not establish computer sleep, packet loss or a network stall. No OS sleep events were collected by this finding layer.") "," quote("A successful small read does not validate sustained throughput, completion of a large download, or another application's network access.") "]"
    diag="{\"diagnostics_only\":" (diagnostics_only ? "true" : "false") ",\"preflight\":" probe ",\"preflight_assessment\":" assessment(pc,"probe") ",\"assessment\":" assessment(code,basis) ",\"transfer_analysis\":" analysis ",\"limitations\":" limitations "}"
    print html_safe(enriched(report,diag,outcome))
    if(outcome_file!=""){print outcome > outcome_file;close(outcome_file)}
    if(summary_file!="")summary(report,code)
}
