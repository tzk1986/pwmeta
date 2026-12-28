#!/bin/sh
# pwmeta 看门狗(cron */2): 探 -x7890 gstatic 204;3败重启内核,6败关接管回纯直连;
# 应急态(WDOFF)下保内核存活+每15败再试重启,连2探好自动恢复接管。
S=/tmp/pwmeta-wd
LAN=/root/pwmeta-lan.sh
# 面板"应急暂停"立免战牌: 用户主动暂停期间 wd 完全静默
[ -f $S.manual ] && exit 0
fail=$(cat $S.fail 2>/dev/null || echo 0)
good=$(cat $S.good 2>/dev/null || echo 0)
wtoff=$(cat $S.off 2>/dev/null || echo 0)

if curl -sf -m 6 -x http://127.0.0.1:7890 http://www.gstatic.com/generate_204 >/dev/null 2>&1; then
	echo 0 > $S.fail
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
if [ $fail -eq 3 ]; then
	logger -t pwmeta-wd "3 fails -> restart mihomo"
	/etc/init.d/mihomo restart >/dev/null 2>&1
	exit 0
fi
if [ $fail -ge 6 ]; then
	logger -t pwmeta-wd "6 fails -> takeover OFF (pure direct fallback)"
	sh $LAN off >/dev/null 2>&1; conntrack -F 2>/dev/null
	echo 1 > $S.off; echo 0 > $S.fail
fi
