#!/bin/sh
# pwmeta-lan.sh on|off [iface]  全屋局域网流量透明进 mihomo(web->7892, dns->7874, QUIC drop)
# on 幂等:先 off 再插;off 彻底还原直连。路由自身流量(OUTPUT)不受影响。
# DNSIP 运行时从 $IF 自动探测,换网段/新设备免改代码;off 兼容删旧硬编码残留规则。
IF=${2:-br-lan}
DNSIP=$(ip -4 addr show dev $IF scope global 2>/dev/null | awk '/inet /{gsub("/.*","",$2);print $2;exit}')
[ -z "$DNSIP" ] && DNSIP=$(ip -4 addr show dev $IF 2>/dev/null | awk '/inet /{gsub("/.*","",$2);print $2;exit}')
case "$1" in
on)
  [ -n "$DNSIP" ] || { echo "ERR: no IPv4 on $IF"; exit 1; }
  sh $0 off "$IF"
  iptables -t nat -I PREROUTING 1 -i $IF -p tcp -m multiport --dports 80,443 -j REDIRECT --to-ports 7892
  iptables -t nat -I PREROUTING 2 -i $IF -p udp --dport 53 -j DNAT --to-destination $DNSIP:7874
  iptables -t nat -I PREROUTING 3 -i $IF -p tcp --dport 53 -j DNAT --to-destination $DNSIP:7874
  iptables -I FORWARD 1 -i $IF -p udp --dport 443 -m comment --comment PWMBQ -j DROP
  echo "ON: $IF($DNSIP) -> mihomo(7892/7874)"
  iptables -t nat -S PREROUTING | head -4
  exit 0 ;;
off)
  while iptables -D FORWARD -i $IF -p udp --dport 443 -m comment --comment PWMBQ -j DROP 2>/dev/null; do :; done
  while iptables -t nat -D PREROUTING -i $IF -p tcp -m multiport --dports 80,443 -j REDIRECT --to-ports 7892 2>/dev/null; do :; done
  # 按 7874 端口匹配删除,不依赖当前探测到的 IP(换网段后旧 IP 的残留规则也能清掉)
  iptables -t nat -S PREROUTING 2>/dev/null | grep -- "-i $IF" | grep -- ":7874" | sed 's/^-A/-D/;s/ --comment.*PWMBQ.*"//' | while read -r r; do
    set -- $r; iptables -t nat "$@" 2>/dev/null
  done
  conntrack -F 2>/dev/null
  echo "OFF: $IF back to direct"
  exit 0 ;;
*)
  echo "usage: $0 on|off [iface]"
  exit 1 ;;
esac
