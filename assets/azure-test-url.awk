# Parse the public API's single URL field. Output is private launcher input only.
{ body=body $0 "\n"; if(length(body)>16384)exit 1 }
END {
    if(length(body)>16384 || !match(body,/^[ \t\r\n]*\{[ \t\r\n]*"url"[ \t\r\n]*:[ \t\r\n]*"/))exit 1
    rest=substr(body,RLENGTH+1);url="";closed=0;hex="0123456789abcdef"
    for(i=1;i<=length(rest);i++) {
        c=substr(rest,i,1)
        if(c=="\""){closed=1;break}
        if(c=="\\") {
            c=substr(rest,++i,1)
            if(c=="u") {
                if(substr(rest,i+1,2)!="00")exit 1
                a=index(hex,tolower(substr(rest,i+3,1)));b=index(hex,tolower(substr(rest,i+4,1)))
                if(!a || !b)exit 1
                n=(a-1)*16+b-1;if(n<33 || n>126)exit 1
                c=sprintf("%c",n);i+=4
            } else if(c!="/" && c!="\\" && c!="\"")exit 1
        }
        url=url c
    }
    if(!closed || substr(rest,i+1)!~/^[ \t\r\n]*\}[ \t\r\n]*$/)exit 1
    if(region!~/^[a-z0-9]+$/ || url!~("^https://[a-z0-9]+" region "\\.blob\\.core\\.windows\\.net/private/100MB\\.bin\\?"))exit 1
    if(url~/[[:space:]"\\#*]/ || url!~/[?&]sig=[^&]+/ || url!~/[?&]sp=r(&|$)/ || url!~/[?&]sr=b(&|$)/)exit 1
    print url
}
