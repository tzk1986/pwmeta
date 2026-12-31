#!/bin/sh
# pwmeta 出口诊断采集(只读,不改任何状态):定位 本机直连超时 / 接管未自启 类问题
B="=="
echo "$B date/uptime"; date; uptime
echo; echo "$B version anchor"; cat /etc/pwmeta-version 2>/dev/null || echo "(none)"
echo; echo "$B kernel process"
pgrep -f "[m]ihomo -d" | head -1 || echo "(mihomo not running)"
echo; echo "$B default routes"
ip -4 route show default 2>/dev/null || echo "NO v4 default route"
ip -6 route show default 2>/dev/null | head -2
ip -6 route show default 2>/dev/null | grep -q . || echo "(no v6 default route)"
echo; echo "$B addresses"
ip -4 addr show 2>/dev/null | awk '/inet /{print $2, $NF}' | head -6
ip -6 addr show scope global 2>/dev/null | awk '/inet6/{print $2, $NF}' | head -4
echo; echo "$B dns servers"
grep -h nameserver /tmp/resolv.conf.d/resolv.conf.auto /etc/resolv.conf 2>/dev/null | sort -u | head -5
echo; echo "$B resolve myip.ipip.net via system(127.0.0.1)"
nslookup myip.ipip.net 127.0.0.1 2>&1 | tail -4
echo; echo "$B resolve via 223.5.5.5"
nslookup myip.ipip.net 223.5.5.5 2>&1 | tail -4
echo; echo "$B curl -4 http myip.ipip.net"
curl -4 -s -m 8 http://myip.ipip.net; echo "rc=$?"
echo; echo "$B curl -6 http myip.ipip.net"
curl -6 -s -m 8 http://myip.ipip.net; echo "rc=$?"
echo; echo "$B curl dual-stack (panel same probe)"
curl -s -m 8 http://myip.ipip.net >/dev/null 2>&1; echo "rc=$?"
echo; echo "$B curl -4 https api.ip.sb (panel fallback probe)"
curl -4 -s -m 8 -o /dev/null -w "http=%{http_code}\n" https://api.ip.sb/geoip 2>/dev/null || echo "rc=$?"
echo; echo "$B takeover rules (nat PREROUTING)"
iptables -t nat -S PREROUTING 2>/dev/null | grep -E "7892|7874" | head -5
iptables -S FORWARD 2>/dev/null | grep -c PWMBQ
echo; echo "$B autostart rc.d links"
ls /etc/rc.d/ 2>/dev/null | grep -E "mihomo|pwmeta" || echo "(no links = autostart off)"
echo; echo "$B log: pwmeta/mihomo (tail 15)"
logread 2>/dev/null | grep -iE "pwmeta|mihomo" | tail -15 || echo "(logread empty)"
echo; echo "$B watchdog state"
echo "fail=$(cat /tmp/pwmeta-wd.fail 2>/dev/null || echo '?')"
ls /tmp/pwmeta-wd.manual >/dev/null 2>&1 && echo "(wd manual pause present)"
echo; echo "$B crontab"
crontab -l 2>/dev/null | grep -v "^$" || echo "(empty)"
echo; echo "$B end"; date
