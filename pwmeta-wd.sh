#!/bin/sh
# pwmeta 看门狗(cron */2): 探 -x7890 gstatic 204;
# 3败: 先刷订阅+解钉pwautog再复探,仍死才重启内核; 6败: 撤接管回纯直连;
# 应急态(OFF)下保内核存活+每15败再试重启,连2探好自动恢复接管。
# 辅助: 7874 fake-ip 功能探针(连3败也重启); br-lan 出现 IPv6 全局地址时告警一次(v6 不经接管)。
S=/tmp/pwmeta-wd
C=/etc/mihomo/config.yaml
LAN=/root/pwmeta-lan.sh
probe() { curl -sf -m 6 -x http://127.0.0.1:7890 http://www.gstatic.com/generate_204 >/dev/null 2>&1; }
LANIP=$(ip -4 addr show dev br-lan scope global 2>/dev/null | awk '/inet /{gsub("/.*","",$2);print $2;exit}')
export LANIP

# IPv6 旁路告警(出现时报一次,消失后复位)
if ip -6 addr show dev br-lan scope global 2>/dev/null | grep -q inet6; then
	[ -f $S.v6 ] || { logger -t pwmeta-wd "WARN: IPv6 global on br-lan, LAN v6 traffic bypasses takeover"; touch $S.v6; }
else
	rm -f $S.v6
fi

# 面板"应急暂停"立免战牌: 用户主动暂停期间 wd 完全静默
[ -f $S.manual ] && exit 0
# "持久关"禁用自启后: /tmp 免战牌不跨重启,以 rc.d 链为准——服务被 disable 期间看门狗不保活
ls /etc/rc.d/ 2>/dev/null | grep -q mihomo || exit 0
fail=$(cat $S.fail 2>/dev/null || echo 0)
good=$(cat $S.good 2>/dev/null || echo 0)
wtoff=$(cat $S.off 2>/dev/null || echo 0)

if probe; then
	echo 0 > $S.fail
	# 7874 fake-ip 功能探测: 手工 DNS 查询应得 198.19.x 响应
	if [ -z "$LANIP" ]; then
		: # br-lan 无 IP(未起来),跳过 DNS 探测,不误判
	elif timeout 4 lua -e 'local ip=os.getenv("LANIP") s=require"nixio".socket("inet","dgram");s:sendto("\0\0\1\0\0\1\0\0\0\0\0\0\3www\6google\003com\0\0\1\0\1",ip,7874);r=s:recv(512);os.exit(r and r:find(string.char(198,19),1,true) and 0 or 1)' 2>/dev/null; then
		rm -f $S.dns
	else
		d=$(cat $S.dns 2>/dev/null || echo 0)
		d=$((d+1)); echo $d > $S.dns
		if [ $d -ge 3 ]; then
			logger -t pwmeta-wd "3 dns fails -> restart mihomo"
			/etc/init.d/mihomo restart >/dev/null 2>&1
			rm -f $S.dns
		fi
	fi
	if [ "$wtoff" = 1 ]; then
		good=$((good+1)); echo $good > $S.good
		if [ $good -ge 2 ]; then
			pgrep -f '[m]ihomo -d' >/dev/null || /etc/init.d/mihomo start >/dev/null 2>&1
			sleep 2
			sh $LAN on >/dev/null 2>&1; conntrack -F 2>/dev/null
			echo 0 > $S.off; echo 0 > $S.good
			logger -t pwmeta-wd "recovered: takeover back on"
		fi
	else
		echo 0 > $S.good
	fi
	exit 0
fi

fail=$((fail+1)); echo $fail > $S.fail
if [ "$wtoff" = 1 ]; then
	echo 0 > $S.good
	pgrep -f '[m]ihomo -d' >/dev/null || { /etc/init.d/mihomo start >/dev/null 2>&1; logger -t pwmeta-wd "start in OFF state"; }
	if [ $((fail % 15)) -eq 0 ]; then
		/etc/init.d/mihomo restart >/dev/null 2>&1
		logger -t pwmeta-wd "still OFF (fail=$fail), retry restart"
	fi
	exit 0
fi

if [ $fail -ge 3 ]; then
	SEC=$(awk -F'"' '/^secret:/{print $2}' $C)
	PS=$(awk '/^proxy-providers:/{f=1;next} f&&/^[^ ]/{exit} f&&/^  [A-Za-z0-9._-]+:/{sub(":","",$1);print $1}' $C)
	logger -t pwmeta-wd "fail=$fail: refresh providers + cache-green switch + unpin pwautog"
	for p in $PS; do
		curl -s -m 30 -X PUT -H "Authorization: Bearer $SEC" "http://127.0.0.1:9090/providers/proxies/$p" >/dev/null 2>&1
	done
	sleep 3
	# 升级梯1: 用 30min 内测速标绿的最快节点直接热切(零网络开销)
	G=$(lua -e 'local now=os.time() local best,bms for l in io.lines("/tmp/pwmeta-delay.last") do local k,v,t=l:match("^(.*)|(-?%d+)|(%d+)$") local n=tonumber(v) if k and n and n>=0 and tonumber(t) and now-tonumber(t)<=1800 then if not best or n<bms then best,bms=k,n end end end if best then io.write(best) end' 2>/dev/null)
	if [ -n "$G" ]; then
		printf '{"name":"%s"}' "$G" > /tmp/pwmeta-switch.json
		curl -s -m 10 -o /dev/null -X PUT -H "Authorization: Bearer $SEC" -H 'Content-Type: application/json' -d @/tmp/pwmeta-switch.json http://127.0.0.1:9090/proxies/pwautog >/dev/null 2>&1
		sleep 2
		if probe; then
			echo 0 > $S.fail
			logger -t pwmeta-wd "recovered: switched to cached green node"
			rm -f /tmp/pwmeta-switch.json
			exit 0
		fi
		rm -f /tmp/pwmeta-switch.json
	fi
	# 升级梯2: 全组实时测速解钉重择优
	curl -s -m 20 -H "Authorization: Bearer $SEC" "http://127.0.0.1:9090/group/pwautog/delay?timeout=3000&url=https://www.gstatic.com/generate_204" >/dev/null 2>&1
	sleep 2
	if probe; then
		echo 0 > $S.fail
		logger -t pwmeta-wd "recovered: unpin/refresh worked, no restart"
		exit 0
	fi
	if [ $fail -eq 3 ]; then
		logger -t pwmeta-wd "3 fails -> restart mihomo"
		/etc/init.d/mihomo restart >/dev/null 2>&1
		exit 0
	fi
fi

if [ $fail -ge 6 ]; then
	logger -t pwmeta-wd "6 fails -> takeover OFF (pure direct fallback)"
	sh $LAN off >/dev/null 2>&1; conntrack -F 2>/dev/null
	echo 1 > $S.off; echo 0 > $S.fail
fi
