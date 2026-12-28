#!/bin/sh
# 一次性:站点绑定槽位 pwsite_1/2/3 = rule-provider(file) + select组(use双订阅) + rules行
# javdb 两域迁到 site1;删除旧测试组 pwsite_test;校验失败自动回滚
set -e
CFG=/etc/mihomo/config.yaml
PR=/etc/mihomo/providers
[ -f /tmp/cfg.pre-site ] || cp $CFG /tmp/cfg.pre-site
mkdir -p $PR
printf 'DOMAIN-SUFFIX,javdb.com\nDOMAIN-SUFFIX,jdbstatic.com\n' > $PR/site1.txt
[ -f $PR/site2.txt ] || : > $PR/site2.txt
[ -f $PR/site3.txt ] || : > $PR/site3.txt
grep -q 'pwsite_1:' $CFG && { echo "already inited"; exit 0; }

awk '
/^rule-providers:$/ {print;
  for(i=1;i<=3;i++){
    printf "  pwsite_%d:\n",i; print "    type: file";
    print "    behavior: domain"; print "    format: text";
    printf "    url: ./providers/site%d.txt\n",i }
  next}
/^proxy-groups:$/ {print;
  for(i=1;i<=3;i++){
    printf "  - name: pwsite_%d\n",i; print "    type: select";
    print "    use: [yundun, trojan]"; print "    proxies:"; print "      - DIRECT" }
  next}
/^  - RULE-SET,cndirect,DIRECT$/ {
  for(i=1;i<=3;i++) printf "  - RULE-SET,pwsite_%d,pwsite_%d\n",i,i
  print; next}
/^  - DOMAIN-SUFFIX,javdb.com,pwsite_test$/ {next}
/^  - DOMAIN-SUFFIX,jdbstatic.com,pwsite_test$/ {next}
/^  - name: pwsite_test$/ {skip=1}
skip && /^rules:/ {skip=0}
skip {next}
{print}
' $CFG > /tmp/cfg.new

cp /tmp/cfg.new $CFG
if mihomo -d /etc/mihomo -t >/tmp/mt.out 2>&1; then
	/etc/init.d/mihomo restart >/dev/null 2>&1
	echo "OK: slots inited, mihomo restarted"
else
	echo "TEST FAIL, rolled back:"; tail -3 /tmp/mt.out
	cp /tmp/cfg.pre-site $CFG
fi
grep -n 'pwsite_' $CFG | head -12
