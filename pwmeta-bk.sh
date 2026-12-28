#!/bin/sh
# 每日备份(3:17): config+providers+面板/脚本 打包 gzip,轮转保留7份(日志式自动清理)
D=/root/pwmeta-bk
mkdir -p $D
T=$(date +%F-%H%M)
tar czf $D/pwmeta-$T.tgz \
	/etc/mihomo/config.yaml /etc/mihomo/providers \
	/usr/lib/lua/luci/controller/pwmeta.lua /usr/lib/lua/luci/view/pwmeta/page.htm \
	/root/pwmeta-wd.sh /root/pwmeta-lan.sh /root/dl-zb.sh /etc/crontabs/root 2>/dev/null
# 轮转: 按时间只留最新7个
ls -t $D/pwmeta-*.tgz 2>/dev/null | tail -n +8 | while read f; do rm -f "$f"; done
# 完整性自证: 最新包能列出文件数
N=$(tar tzf $D/pwmeta-$T.tgz 2>/dev/null | wc -l)
[ "$N" -ge 5 ] && echo "backup ok: $T ($N files)" || { echo "backup BAD: $T"; logger -t pwmeta-bk "backup verify FAIL $T"; }
# 备份目录本身占用打印(供巡检)
du -sh $D
