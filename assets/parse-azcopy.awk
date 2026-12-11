# POSIX awk. Read AzCopy NDJSON; emit only allowlisted statistics, never URLs,
# error text, source paths, credentials, or arbitrary strings from AzCopy.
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
function number(s) {return s ~ /^[0-9]+([.][0-9]+)?$/ ? s+0 : "null"}
function epoch(s,    y,m,d,days,i,sec,tail,offset,parts) {
    if(s !~ /^[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T/)return -1
    y=substr(s,1,4)+0;m=substr(s,6,2)+0;d=substr(s,9,2)+0
    days=365*(y-1970)+int((y-1)/4)-492-int((y-1)/100)+19+int((y-1)/400)-4+d-1
    split("31 28 31 30 31 30 31 31 30 31 30 31",parts," ")
    for(i=1;i<m;i++)days+=parts[i]
    if(m>2 && y%4==0 && (y%100!=0 || y%400==0))days++
    sec=days*86400+substr(s,12,2)*3600+substr(s,15,2)*60+substr(s,18)+0
    tail=substr(s,20)
    if(match(tail,/[+-][0-9][0-9]:[0-9][0-9]$/)) {
        offset=substr(tail,RSTART+1,2)*3600+substr(tail,RSTART+4,2)*60
        sec+=(substr(tail,RSTART,1)=="+" ? -offset : offset)
    }
    return sec
}
function safe_status(s) {
    return s ~ /^(Completed|CompletedWithErrors|CompletedWithSkipped|CompletedWithErrorsAndSkipped|Failed|Cancelled|Cancelling|InProgress|Paused)$/ ? s : "Unknown"
}
function metric(key) {return number(get(last,key))}
function display_number(value,unit,divisor,digits) {
    return value=="null" ? "Not reported" : sprintf("%.*f%s",digits,value/divisor,unit)
}
function summary_row(label,value) {printf "  %-32s %s\n",label,value > summary_file}
function live_number(value,divisor,digits) {
    return value=="null" ? "--" : sprintf("%.*f",digits,value/divisor)
}
function decode_url(s,    out,i,c,a,b,hex) {
    hex="0123456789abcdef";out=""
    for(i=1;i<=length(s);i++) {
        c=substr(s,i,1)
        if(c=="%") {
            a=index(hex,tolower(substr(s,i+1,1)));b=index(hex,tolower(substr(s,i+2,1)))
            if(a && b){c=sprintf("%c",(a-1)*16+b-1);i+=2}
        }
        out=out c
    }
    return out
}
function safe_time(s,    y,m,d,h,n,sec,months) {
    if(s !~ /^[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9][0-9]:[0-9][0-9]:[0-9][0-9]([.][0-9]+)?(Z|[+-][0-9][0-9]:[0-9][0-9])$/)return ""
    y=substr(s,1,4)+0;m=substr(s,6,2)+0;d=substr(s,9,2)+0
    h=substr(s,12,2)+0;n=substr(s,15,2)+0;sec=substr(s,18,2)+0
    split("31 28 31 30 31 30 31 31 30 31 30 31",months," ")
    if(y%4==0 && (y%100!=0 || y%400==0))months[2]=29
    if(y<1970 || m<1 || m>12 || d<1 || d>months[m] || h>23 || n>59 || sec>59)return ""
    if(s !~ /Z$/ && (substr(s,length(s)-4,2)+0>14 || substr(s,length(s)-1,2)+0>59))return ""
    return s
}
function json_quote(s,    out,i,c) {
    out="\""
    for(i=1;i<=length(s);i++) {
        c=substr(s,i,1)
        if(c=="\\")out=out "\\\\"
        else if(c=="\"")out=out "\\\""
        else if(c=="\n")out=out "\\n"
        else if(c=="\r")out=out "\\r"
        else if(c=="\t")out=out "\\t"
        else out=out c
    }
    return out "\""
}
function capture_failure(message,    i,key) {
    message=tolower(message)
    gsub(/https?:\/\/[^ \t\r\n"<>]+/,"",message)
    for(i=1;i<=rule_count;i++) {
        key=rule_order[i]
        if(rule_pattern[key]!="-" && message ~ rule_pattern[key])matched[key]=1
    }
}
function diagnose(    i,key) {
    failure_category=""
    if(outcome=="completed" || outcome=="interrupted")return
    failure_category="unknown"
    if(outcome=="timeout" || outcome=="size_mismatch")failure_category=outcome
    else if(exit_code==137)failure_category="process_terminated"
    else if(sas_expiry!="" && epoch(sas_expiry)<=epoch(started))failure_category="sas_expired"
    else if(sas_start!="" && epoch(sas_start)>epoch(started))failure_category="sas_not_yet_valid"
    else for(i=1;i<=rule_count;i++)if(matched[rule_order[i]]){failure_category=rule_order[i];break}
    failure_reason=rule_reason[failure_category];failure_action=rule_action[failure_category];failure_evidence=rule_evidence[failure_category]
    if(failure_reason=="") {
        failure_category="unknown";failure_reason="Download failed; details unavailable"
        failure_action="Check the URL and diagnostic package, then retry."
        failure_evidence="No recognized failure detail was available."
    }
}
BEGIN {
    if(!live && !sas_metadata)print "elapsed_seconds,payload_bytes,interval_mbps" > timeline
    first=previous=-1;previous_bytes=0;count=0;no_progress=0;peak=0;saw_end=0;last="{}"
    series="";basis="unavailable";last_rate="null";minimum="null";live_first=-1
    # Keep run-wide extrema and the start time after old messages leave the tail window.
    if(live && live_state!="" && (getline saved < live_state)>0) {
        split(saved,speeds," ")
        minimum=number(speeds[1]);peak=number(speeds[2]);last_rate=number(speeds[3])
        if(peak=="null")peak=0
        live_first=number(speeds[4]);if(live_first=="null")live_first=-1
    }
    if(live_state!="")close(live_state)
    if(!live && !sas_metadata && diagnostic_catalog!="") {
        while((getline catalog_line < diagnostic_catalog)>0) {
            if(split(catalog_line,fields,"\t")!=5)continue
            key=fields[1];rule_order[++rule_count]=key;rule_pattern[key]=fields[2]
            rule_reason[key]=fields[3];rule_action[key]=fields[4];rule_evidence[key]=fields[5]
        }
        close(diagnostic_catalog)
    }
    sas_expiry=safe_time(sas_expiry);sas_start=safe_time(sas_start)
}
{
    if(sas_metadata) {
        query=$0;sub(/^[^?]*\?/,"",query);split(query,query_parts,"&")
        for(k in query_parts) {
            if(query_parts[k] ~ /^se=/)sas_expiry=safe_time(decode_url(substr(query_parts[k],4)))
            if(query_parts[k] ~ /^st=/)sas_start=safe_time(decode_url(substr(query_parts[k],4)))
        }
        next
    }
    kind=get($0,"MessageType");stamp=epoch(get($0,"TimeStamp"))
    if(!live && kind=="Error")capture_failure(get($0,"MessageContent"))
    if(stamp>=0 && first<0)first=stamp
    if(kind=="Init" && stamp>=0){first=stamp;previous=stamp;previous_bytes=0}
    if(kind!="Progress" && kind!="EndOfJob")next
    content=get($0,"MessageContent")
    if(substr(content,1,1)!="{")next
    last=content
    if(!live)capture_failure(get(content,"ErrorMsg"))
    if(kind=="EndOfJob")saw_end=1
    bytes=number(get(content,"BytesOverWire"))
    if(bytes!="null")basis="BytesOverWire"
    else {bytes=number(get(content,"TotalBytesTransferred"));basis="TotalBytesTransferred"}
    if(stamp<0 || first<0 || bytes=="null")next
    if(previous<0){previous=first;previous_bytes=0}
    elapsed=stamp-first;delta=stamp-previous
    if(delta>0.001 && bytes>=previous_bytes) {
        rate=(bytes-previous_bytes)*8/delta/1000000
        last_rate=rate
        if(bytes==previous_bytes && previous_bytes>0)no_progress++
        if(rate>peak)peak=rate
        if(minimum=="null" || rate<minimum)minimum=rate
        if(!live) {
            printf "%.3f,%.0f,%.3f\n",elapsed,bytes,rate > timeline
            series=series (count ? "," : "") sprintf("{\"elapsed_seconds\":%.3f,\"payload_bytes\":%.0f,\"interval_mbps\":%.3f}",elapsed,bytes,rate)
        }
        count++
    }
    previous=stamp;previous_bytes=bytes
}
END {
    if(sas_metadata){print sas_expiry "|" sas_start;exit}
    completed=metric("TransfersCompleted");failed=metric("TransfersFailed");skipped=metric("TransfersSkipped")
    logical=metric("TotalBytesTransferred");enumerated=metric("TotalBytesEnumerated");wire=metric("BytesOverWire")
    if(live) {
        if(first>=0 && (live_first<0 || first<live_first))live_first=first
        if(live_state!="") {
            printf "%s %s %s %.6f\n",minimum,peak,last_rate,live_first > live_state
            close(live_state)
        }
        if(last=="{}") {printf "Waiting for download progress: %d s elapsed...\n",wall_seconds;exit}
        received=(wire!="null" ? wire : logical)
        duration=previous-live_first
        average=(received!="null" && live_first>=0 && duration>0) ? received*8/duration/1000000 : "null"
        percent=(received!="null" && enumerated!="null" && enumerated>0) ? received/enumerated*100 : "null"
        if(percent!="null" && percent>100)percent=100
        complete_now=(saw_end && get(last,"JobStatus")=="Completed" && completed==1 && failed==0 && skipped==0 && logical==enumerated && logical>0)
        percent_text=complete_now ? "100" : (percent=="null" ? "--" : "~" live_number(percent,1,0))
        speed=sprintf("Avg %s | Min %s | Max %s Mbps",live_number(average,1,1),live_number(minimum,1,1),live_number(minimum!="null" ? peak : "null",1,1))
        line=sprintf("%s%% | %s/%s MB rx | %s | %ds",percent_text,live_number(received,1000000,0),live_number(enumerated,1000000,0),speed,wall_seconds)
        if(columns>0 && length(line)>columns)line=speed " | " percent_text "%"
        errors=sprintf(" | Err %s%% | Busy %s%%",live_number(metric("NetworkErrorPercentage"),1,1),live_number(metric("ServerBusyPercentage"),1,1))
        if(columns<=0 || length(line errors)<=columns)line=line errors
        print line
        exit
    }
    job=safe_status(get(last,"JobStatus"))
    outcome="failed"
    if(saw_end && exit_code==0 && job=="Completed" && completed==1 && failed==0 && skipped==0 && logical!="null" && enumerated!="null" && logical==enumerated && logical>0)outcome="completed"
    if(expected>0 && logical!="null" && logical!=expected && outcome=="completed")outcome="size_mismatch"
    if(stop_reason=="timeout")outcome="timeout"
    if(stop_reason=="interrupted")outcome="interrupted"
    if(error_file!="") {
        while((getline error_line < error_file)>0)capture_failure(error_line)
        close(error_file)
    }
    diagnose()
    duration=previous-first
    goodput=(outcome=="completed" && duration>0) ? sprintf("%.3f",logical*8/duration/1000000) : "null"
    received=(wire!="null" ? wire : logical)
    observed_average=(received!="null" && duration>0) ? sprintf("%.3f",received*8/duration/1000000) : "null"
    printf "{\n  \"schema_version\":1,\"tool_version\":\"0.2.1\",\"test_mode\":%s,\n",test_mode ? "true":"false"
    printf "  \"started_utc\":\"%s\",\"platform\":\"%s\",\"source_host\":\"%s\",\"azcopy_version\":\"%s\",\n",started,platform,source_host,azcopy_version
    printf "  \"source_mode\":%s,\"region\":%s,\"region_name\":%s,\n",json_quote(source_mode),json_quote(region),json_quote(region_name)
    printf "  \"configuration\":{\"concurrency\":%d,\"block_size_mib\":%d,\"max_seconds\":%d,\"expected_bytes\":%.0f,\"destination\":\"discard\",\"idle_sleep_inhibited\":%s},\n",concurrency,block_size,max_seconds,expected,idle_sleep_inhibited ? "true":"false"
    printf "  \"outcome\":\"%s\",\"azcopy_job_status\":\"%s\",\"exit_code\":%d,\"has_final_summary\":%s,\n",outcome,job,exit_code,saw_end ? "true":"false"
    if(failure_category!="")printf "  \"failure\":{\"category\":%s,\"reason\":%s,\"next_step\":%s,\"evidence\":%s,\"sas_expiry\":%s,\"sas_start\":%s},\n",json_quote(failure_category),json_quote(failure_reason),json_quote(failure_action),json_quote(failure_evidence),json_quote(sas_expiry),json_quote(sas_start)
    else print "  \"failure\":null,"
    printf "  \"wall_seconds\":%d,\"job_observed_seconds\":%s,\"goodput_mbps\":%s,\"average_observed_mbps\":%s,\n",wall_seconds,(duration>0?sprintf("%.3f",duration):"null"),goodput,observed_average
    printf "  \"bytes_transferred\":%s,\"bytes_enumerated\":%s,\"payload_bytes_including_retries\":%s,\n",logical,enumerated,wire
    printf "  \"transfers_completed\":%s,\"transfers_failed\":%s,\"transfers_skipped\":%s,\n",completed,failed,skipped
    printf "  \"average_request_ms\":%s,\"network_error_percent\":%s,\"server_busy_percent\":%s,\n",metric("AverageE2EMilliseconds"),metric("NetworkErrorPercentage"),metric("ServerBusyPercentage")
    printf "  \"sample_basis\":\"%s\",\"zero_progress_intervals\":%d,\"min_interval_mbps\":%s,\"peak_interval_mbps\":%s,\"samples\":[%s]\n}\n",basis,no_progress,(count ? sprintf("%.3f",minimum) : "null"),(count ? sprintf("%.3f",peak) : "null"),series
    print outcome > status_file
    if(summary_file!="") {
        if(failure_category!="") {
            print "\nDOWNLOAD FAILED" > summary_file
            summary_row("Reason",failure_reason)
            summary_row("Next step",failure_action)
            if(failure_category=="sas_expired")summary_row("SAS expiry",sas_expiry)
            if(failure_category=="sas_not_yet_valid")summary_row("SAS valid from",sas_start)
            if(received!="null" && received>0) {
                summary_row("Received payload",display_number(received," MB",1000000,2) " (may include retries)")
                if(observed_average!="null")summary_row("Average to last update",display_number(observed_average," Mbps",1,2))
            } else summary_row("Measurements","No download statistics available; speed was not assessed.")
            summary_row("Elapsed",display_number(wall_seconds," s",1,2))
            exit
        }
        print "\nDOWNLOAD RESULTS" > summary_file
        print "---------------------------------------------------------------------" > summary_file
        summary_row("Result",toupper(outcome))
        summary_row("Source host",source_host)
        if(source_mode=="azure_speed_test")summary_row("Test region",region_name " (AzureSpeed)")
        summary_row("Logical data / source size",display_number(logical," MB",1000000,2) " / " display_number(enumerated," MB",1000000,2))
        summary_row("Payload including retries",display_number(wire," MB",1000000,2))
        summary_row("Average completed-file speed",display_number(goodput," Mbps",1,2))
        summary_row("Average speed to last update",display_number(observed_average," Mbps",1,2))
        summary_row("Minimum interval speed",display_number(minimum," Mbps",1,2))
        summary_row("Peak interval speed",display_number(count ? peak : "null"," Mbps",1,2))
        summary_row("Wall elapsed time",display_number(wall_seconds," s",1,2))
        summary_row("Observed job time",display_number(duration>0 ? duration : "null"," s",1,2))
        summary_row("Average request latency",display_number(metric("AverageE2EMilliseconds")," ms",1,2))
        summary_row("Network request errors",display_number(metric("NetworkErrorPercentage"),"%",1,2))
        summary_row("Server-busy responses",display_number(metric("ServerBusyPercentage"),"%",1,2))
        summary_row("Zero-progress intervals",no_progress)
        summary_row("Completed / failed / skipped",display_number(completed,"",1,0) " / " display_number(failed,"",1,0) " / " display_number(skipped,"",1,0))
        summary_row("Final summary received",saw_end ? "Yes" : "No - counters may be incomplete")
        summary_row("Profile",concurrency " concurrent request(s), " display_number(block_size*1048576," MB",1000000,2) " chunks")
        summary_row("Diagnostic / AzCopy version","0.2.1 / " azcopy_version)
        print "MB are decimal. Live rx and average to last update include retried payload." > summary_file
        print "Request errors are not packet loss; pauses are coarse samples." > summary_file
        if(outcome!="completed")print "The test did not complete successfully; counters may be partial. No completed-file speed is reported." > summary_file
    }
}
