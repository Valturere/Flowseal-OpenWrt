# Проверка и нормализация данных. MODE=host или MODE=ip4.
function fail() { bad=1 }
function ipv4(s, a,n,i) {
    n=split(s,a,".")
    if(n!=4) return 0
    for(i=1;i<=4;i++)
        if(a[i]!~/^[0-9]+$/ || length(a[i])>3 || (length(a[i])>1 && substr(a[i],1,1)=="0") || a[i]+0>255) return 0
    ipnum=((a[1]*256+a[2])*256+a[3])*256+a[4]
    iptext=sprintf("%d.%d.%d.%d",a[1],a[2],a[3],a[4])
    return 1
}
function groups(s, a,n,i) {
    if(s=="") return 0
    n=split(s,a,":")
    for(i=1;i<=n;i++) if(a[i]=="" || length(a[i])>4 || a[i]!~/^[0-9a-fA-F]+$/) return -99
    return n
}
function ipv6(s, p,left,right,n,k,tail) {
    if(index(s,".")) {
        n=split(s,seg,":"); tail=seg[n]
        if(!ipv4(tail)) return 0
        s=substr(s,1,length(s)-length(tail)) "0:0"
    }
    if(s!~/^[0-9a-fA-F:]+$/) return 0
    p=index(s,"::")
    if(p) {
        left=substr(s,1,p-1); right=substr(s,p+2)
        if(index(right,"::")) return 0
        n=groups(left); k=groups(right)
        return n>=0 && k>=0 && n+k<8
    }
    return groups(s)==8
}
BEGIN { bad=0; valid=0 }
{
    s=$0
    if(NR==1) sub(/^\357\273\277/,"",s)
    sub(/\r$/,"",s)
    sub(/^[ \t]+/,"",s); sub(/[ \t]+$/,"",s)
    if(s=="" || s~/^[#;]/) next
    sub(/[ \t]+#.*/,"",s)
    if(MODE=="host") {
        s=tolower(s); host=s
        sub(/^\^/,"",host)
        if(length(host)>253 || index(host,".")==0) { fail(); next }
        n=split(host,label,".")
        for(i=1;i<=n;i++)
            if(length(label[i])<1 || length(label[i])>63 || label[i]!~/^[a-z0-9-]+$/ || label[i]~/^-/ || label[i]~/-$/) fail()
        print s; valid++
    } else if(MODE=="ip4") {
        n=split(s,cidr,"/")
        if(n>2 || (n==2 && (cidr[2]!~/^[0-9]+$/ || length(cidr[2])>3))) { fail(); next }
        if(index(cidr[1],":")) {
            if(!ipv6(cidr[1]) || (n==2 && cidr[2]+0>128)) fail()
            next
        }
        if(!ipv4(cidr[1])) { fail(); next }
        prefix=(n==2 ? cidr[2]+0 : 32)
        if(prefix>32 || ipnum % (2^(32-prefix))!=0) { fail(); next }
        print iptext "/" prefix; valid++
    } else fail()
}
END { if(bad || !valid) exit 1 }
