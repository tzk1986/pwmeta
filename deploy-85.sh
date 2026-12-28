#!/bin/sh
# 一次性:#85 审查修复件落位(controller/view/wd/dl-zb/init*2)+rc链重建+cron加flock+核验
set -e
cp /tmp/controller-pwmeta.lua /usr/lib/lua/luci/controller/pwmeta.lua
cp /tmp/view-page.htm /usr/lib/lua/luci/view/pwmeta/page.htm
cp /tmp/pwmeta-wd.sh /root/pwmeta-wd.sh
cp /tmp/dl-zb.sh /root/dl-zb.sh
cp /tmp/mihomo-init /etc/init.d/mihomo
cp /tmp/pwmeta-lan-init /etc/init.d/pwmeta-lan
chmod 755 /root/pwmeta-wd.sh /root/dl-zb.sh /etc/init.d/mihomo /etc/init.d/pwmeta-lan
sh -n /root/pwmeta-wd.sh && sh -n /root/dl-zb.sh
lua5.1 -e "assert(loadfile('/usr/lib/lua/luci/controller/pwmeta.lua')); print('lua-ok')"
# rc 链重建(enable 不清旧链,先手工清)
rm -f /etc/rc.d/S97mihomo /etc/rc.d/K10mihomo /etc/rc.d/K20mihomo /etc/rc.d/S98pwmeta-lan /etc/rc.d/K10pwmeta-lan
/etc/init.d/mihomo enable
/etc/init.d/pwmeta-lan enable
echo '--- rc.d:'; ls /etc/rc.d | grep -E 'mihomo|pwmeta'
# cron 加 flock(幂等)
grep -q flock /etc/crontabs/root || sed -i 's#sh /root/pwmeta-wd.sh#flock -n /tmp/pwmeta-wd.lock sh /root/pwmeta-wd.sh#' /etc/crontabs/root
echo '--- cron:'; grep pwmeta /etc/crontabs/root
echo '--- md5:'; cd /tmp && md5sum controller-pwmeta.lua view-page.htm pwmeta-wd.sh dl-zb.sh mihomo-init pwmeta-lan-init
