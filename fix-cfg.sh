#!/bin/sh
# 一次性:P0-3 provider health-check 关 + exclude-filter 剔广告节点 + cron 看门狗入列
set -e
CFG=/etc/mihomo/config.yaml
cp $CFG /tmp/cfg.pre-p03

# 1) provider health-check 关闭(enable: true -> false)
sed -i '/health-check:/{n;s/enable: true/enable: false/}' $CFG

# 2) exclude-filter(仅 provider 段的两条 path 行,组级无 path)
sed -i '/providers\/yundun.yaml/i\    exclude-filter: "续费|更新订阅|^剩余|^yundun$"' $CFG
sed -i '/providers\/trojan.yaml/i\    exclude-filter: "续费|更新订阅|^剩余|^trojan$"' $CFG

# 3) 看门狗 cron(幂等)
grep -q pwmeta-wd /etc/crontabs/root 2>/dev/null || echo '*/2 * * * * flock -n /tmp/pwmeta-wd.lock sh /root/pwmeta-wd.sh' >> /etc/crontabs/root

grep -n 'exclude-filter\|enable: false' $CFG
tail -2 /etc/crontabs/root
mihomo -d /etc/mihomo -t 2>&1 | tail -1
