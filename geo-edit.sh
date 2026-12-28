#!/bin/sh
# 12-28 瘦身①: GEOIP→IP-CIDR 私域显式清单(省 geoip.metadb 8.2MB)
# 幂等执行一次即可; 任一步失败自动回滚 config。注意: 198.19/16 fake-ip 段严禁列入
C=/etc/mihomo/config.yaml
cp $C /tmp/cfg.pre-geo || exit 1
sed -i 's|GEOIP,LAN,DIRECT|IP-CIDR,10.0.0.0/8,DIRECT,no-resolve|; s|GEOIP,PRIVATE,DIRECT|IP-CIDR,192.168.0.0/16,DIRECT,no-resolve|' $C
sed -i '/10\.0\.0\.0\/8/a\  - IP-CIDR,172.16.0.0/12,DIRECT,no-resolve' $C
sed -i '/172\.16\.0\.0\/12/a\  - IP-CIDR,100.64.0.0/10,DIRECT,no-resolve' $C
sed -i '/100\.64\.0\.0\/10/a\  - IP-CIDR,169.254.0.0/16,DIRECT,no-resolve' $C
sed -i '/169\.254\.0\.0\/16/a\  - IP-CIDR,127.0.0.0/8,DIRECT,no-resolve' $C
sed -i '/127\.0\.0\.0\/8/a\  - IP-CIDR6,fc00::/7,DIRECT,no-resolve' $C
sed -i '/fc00::\/7/a\  - IP-CIDR6,fe80::/10,DIRECT,no-resolve' $C
grep -q GEOIP $C && { cp /tmp/cfg.pre-geo $C; echo ROLLBACK-geoip-left; exit 1; }
/usr/sbin/mihomo -t -d /etc/mihomo 2>&1 | tail -1
if ! /usr/sbin/mihomo -t -d /etc/mihomo 2>&1 | grep -q 'test is successful'; then
	cp /tmp/cfg.pre-geo $C; echo ROLLBACK-badcfg; exit 1
fi
S=$(awk -F'"' '/^secret:/{print $2}' $C)
curl -s -m 10 -o /dev/null -w 'reload=%{http_code}\n' -X PUT -H "Authorization: Bearer $S" \
	-H 'Content-Type: application/json' -d '{"path":"/etc/mihomo/config.yaml"}' http://127.0.0.1:9090/configs
rm -f /etc/mihomo/geoip.metadb
echo DONE
