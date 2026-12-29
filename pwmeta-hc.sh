#!/bin/sh
# 12-28 加固: 9090限源PC + dnsmasq不监听WAN + 每日滚动备份(保留7份)
# 幂等: 已有 pwmeta-9090 规则则跳过防火墙段
grep -q pwmeta-9090-pc /etc/config/firewall || {
	uci add firewall rule >/dev/null
	uci set firewall.@rule[-1].name='pwmeta-9090-pc'
	uci set firewall.@rule[-1].src='lan'
	uci set firewall.@rule[-1].proto='tcp'
	uci set firewall.@rule[-1].dest_port='9090'
	uci set firewall.@rule[-1].source='192.168.12.248'	# 改成你自己管理PC的LAN IP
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

grep -q notinterface.*eth0 /etc/config/dhcp || {
	uci add_list dhcp.@dnsmasq[0].notinterface='eth0'
	uci commit dhcp
	/etc/init.d/dnsmasq restart >/dev/null 2>&1
	echo dnsmasq-wan-off
}

# 备份脚本落位
cp /tmp/pwmeta-bk.sh /root/pwmeta-bk.sh 2>/dev/null && chmod 755 /root/pwmeta-bk.sh
grep -q pwmeta-bk /etc/crontabs/root || {
	echo '17 3 * * * flock -n /tmp/pwmeta-bk.lock sh /root/pwmeta-bk.sh' >> /etc/crontabs/root
	crontabs -r 2>/dev/null; /etc/init.d/cron restart >/dev/null 2>&1
	echo cron-added
}
crontab -l | grep pwmeta
