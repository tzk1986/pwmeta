#!/bin/sh
# 每日备份(3:17): config+providers+面板/脚本 打包 gzip,轮转保留7份(日志式自动清理)
# 大文件(内核二进制/geoip.metadb)单独 md5-gated 存一份:变更才重存,平时不占轮转容量
D=/root/pwmeta-bk
mkdir -p $D
for f in /usr/sbin/mihomo /etc/mihomo/geoip.metadb; do
	[ -f "$f" ] || continue
	b=$(basename "$f")
	h=$(md5sum "$f" 2>/dev/null | cut -d' ' -f1)
	if [ -n "$h" ] && [ "$h" != "$(cat $D/.md5.$b 2>/dev/null)" ]; then
		gzip -c "$f" > $D/$b.gz.new && mv $D/$b.gz.new $D/$b.gz && echo "$h" > $D/.md5.$b
		logger -t pwmeta-bk "big-file refreshed: $b"
	fi
done
T=$(date +%F-%H%M)
tar czf $D/pwmeta-$T.tgz \
	/etc/mihomo/config.yaml /etc/mihomo/providers /etc/mihomo/cache.db \
	/usr/lib/lua/luci/controller/pwmeta.lua /usr/lib/lua/luci/view/pwmeta/page.htm \
	/root/pwmeta-wd.sh /root/pwmeta-lan.sh /root/dl-zb.sh /etc/crontabs/root 2>/dev/null
# 轮转: 按时间只留最新7个
ls -t $D/pwmeta-*.tgz 2>/dev/null | tail -n +8 | while read f; do rm -f "$f"; done
# 完整性自证: 最新包能列出文件数
N=$(tar tzf $D/pwmeta-$T.tgz 2>/dev/null | wc -l)
[ "$N" -ge 5 ] && echo "backup ok: $T ($N files)" || { echo "backup BAD: $T"; logger -t pwmeta-bk "backup verify FAIL $T"; }
# 备份目录本身占用打印(供巡检)
du -sh $D
