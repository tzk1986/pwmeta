#!/bin/sh
# 下载 zashboard 静态页并解到 /etc/mihomo/ui（mihomo external-ui 托管）
# 依赖 7890 代理可达 github；面板"立即更新"不影响本脚本，二者独立
set -e
URL="https://github.com/Zephyruso/zashboard/archive/refs/heads/gh-pages.zip"
rm -f /tmp/zb.zip
curl -sL --retry 2 -x http://127.0.0.1:7890 -o /tmp/zb.zip "$URL"
ls -la /tmp/zb.zip
unzip -qo -d /tmp/zb /tmp/zb.zip
# 原子换页: 先移走旧的再落新的,更新窗口内 /ui 几乎无 404
[ -d /etc/mihomo/ui ] && mv /etc/mihomo/ui /etc/mihomo/ui.old
mv /tmp/zb/zashboard-gh-pages /etc/mihomo/ui
rm -rf /etc/mihomo/ui.old
ls /etc/mihomo/ui | head -6
du -sh /etc/mihomo/ui
