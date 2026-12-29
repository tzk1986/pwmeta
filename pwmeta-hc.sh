#!/bin/sh
# 12-28 加固: 9090限源PC + dnsmasq不监听WAN + 每日滚动备份(保留7份)
# 12-29 网段自适应: PC IP 自动取当前 SSH 会话来源($SSH_CLIENT), WAN 口按默认路由探测;
# 换网段/换设备零改动。也可参数覆盖: sh pwmeta-hc.sh [PC-IP] [WAN-口]
PCIP="${1:-${SSH_CLIENT%% *}}"
WANIF="${2:-$(ip route 2>/dev/null | awk '/^default/{print $5; exit}')}"
[ -n "$PCIP" ] || { echo "ERROR: 探测不到PC IP(请在管理PC的ssh会话内运行,或传第1参数)"; exit 1; }
[ -n "$WANIF" ] || { echo "ERROR: 探测不到WAN口(请传第2参数)"; exit 1; }
echo "auto: PC=$PCIP WAN=$WANIF"
# 幂等: 已有 pwmeta-9090 规则则跳过防火墙段
grep -q pwmeta-9090-pc /etc/config/firewall || {
	uci add firewall rule >/dev/null
	uci set firewall.@rule[-1].name='pwmeta-9090-pc'
	uci set firewall.@rule[-1].src='lan'
	uci set firewall.@rule[-1].proto='tcp'
	uci set firewall.@rule[-1].dest_port='9090'
	uci set firewall.@rule[-1].source="$PCIP"
	uci set firewall.@rule[-1].target='ACCEPT'
	uci add firewall rule >/dev/null
	uci set firewall.@rule[-1].name='pwmeta-9090-drop'
	uci set firewall.@rule[-1].src='lan'
	uci set firewall.@rule[-1].proto='tcp'
	uci set firewall.@rule[-1].dest_port='9090'
	uci set firewall.@rule[-1].target='DROP'
	uci commit firewall
	echo fw-rules-added
}
/etc/init.d/firewall restart >/dev/null 2>&1 && echo fw-restarted

grep -q "notinterface.*$WANIF" /etc/config/dhcp || {
	uci add_list dhcp.@dnsmasq[0].notinterface="$WANIF"
	uci commit dhcp
	/etc/init.d/dnsmasq restart >/dev/null 2>&1
	echo dnsmasq-wan-off
}

# 备份脚本落位(同目录优先,其次 /tmp)
D=$(dirname "$0")
[ -f "$D/pwmeta-bk.sh" ] || D=/tmp
cp "$D/pwmeta-bk.sh" /root/pwmeta-bk.sh 2>/dev/null && chmod 755 /root/pwmeta-bk.sh
grep -q pwmeta-bk /etc/crontabs/root || {
	echo '17 3 * * * flock -n /tmp/pwmeta-bk.lock sh /root/pwmeta-bk.sh' >> /etc/crontabs/root
	crontabs -r 2>/dev/null; /etc/init.d/cron restart >/dev/null 2>&1
	echo cron-added
}
crontab -l | grep pwmeta
