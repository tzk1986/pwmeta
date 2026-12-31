# pwmeta — OpenWrt + mihomo (Clash Meta) 薄控制面

在 OpenWrt 路由器上用**裸 mihomo 内核 + 一组轻脚本/LuCI 面板**替代 PassWall2 全家桶：
单内核常驻、分流/订阅/站点绑定全部 Web 可管、配置热加载零瞬断。

适用：内存 ≤512MB 的小闪存路由器（实测 GL-MT3000 491MB / arm64），内核 mihomo v1.19.36。
已实测设备类型：GL-MT3000（OpenWrt 23.05，LAN 192.168.11.1）、GL-BE3600（Gl.iNet 4.10.3 / OpenWrt 23.05，aarch64 / 908MB，LAN 192.168.12.1，2026-12-29 起为现行设备；MT3000 已撤除）。

## 文件清单

| 文件 | 落位 | 作用 |
|---|---|---|
| `controller-pwmeta.lua` | `/usr/lib/lua/luci/controller/pwmeta.lua` | LuCI 面板：状态/节点组/站点绑定/运维/日志 五页 + `/act` JSON API |
| `view-page.htm` | `/usr/lib/lua/luci/view/pwmeta/page.htm` | 面板模板（含 act 请求封装、确认文案、执行中 loading 遮罩；**12-29 加手机适配**：表格自动包进横向滚动容器 + ≤640px 窄屏压缩单元格/下拉/按钮、长地址自动换行，五页通用） |
| `mihomo-init` | `/etc/init.d/mihomo` | procd 服务脚本（开机拉起、崩溃自动 respawn；启动前自动把 config 的 `dns.listen` 同步为 br-lan 当前 IP，换网段免改 config） |
| `pwmeta-lan-init` | `/etc/init.d/pwmeta-lan` | 透明接管服务脚本；开机等 9090 就绪上限 40s（MT3000 慢闪存冷加载 geoip 用，真超时则接管空开由 wd 6 败撤梯自愈） |
| `pwmeta-lan.sh` | `/root/pwmeta-lan.sh` | 接管开关：80/443 REDIRECT→7892、53 DNAT→7874、QUIC DROP；`on/off` 幂等可全还原；off 附带 conntrack 清零防在途连接挂旧口；**DNSIP 运行时从网口自动探测（12-29 起），换网段/新设备免改代码；off 按 :7874 端口匹配删除，旧网段残留规则也能清** |
| `pwmeta-wd.sh` | `/root/pwmeta-wd.sh` | 看门狗（cron */2 + flock）：3 败先"刷订阅→绿缓存秒切→组测速解钉"，仍死才重启内核 → 6 败撤接管回纯直连 → 2 好自动恢复；另探 7874 fake-ip 功能（连 3 败重启；探测 IP 自动读取，br-lan 无 IP 时跳过不误判）、br-lan 出现 IPv6 全局地址告警一次；面板"应急暂停"立免战牌 |
| `dl-zb.sh` | `/root/dl-zb.sh` | 下载 zashboard 到 `/etc/mihomo/ui` 作 external-ui |
| `pwmeta-diag.sh` | `/root/pwmeta-diag.sh` | **（v1.0.6）**出口诊断采集（只读）：时间/verfile/内核进程/v4v6 默认路由/地址/DNS 上游/双解析对比/`curl -4 -6 双栈`分栈探测国内 ip/兜底境外探测/接管规则现值/rc.d 自启链/logread/看门狗状态/crontab——供远程定位"本机直连超时、接管未自启"类问题，配合面板"出口诊断"按钮，报告截图回传即可 |
| `pwmeta-hc.sh` | 一次性 | 加固：9090 防火墙限源 + dnsmasq 不监听 WAN + 注册每日备份 cron（幂等）；**PC IP 自动取当前 SSH 会话来源、WAN 口按默认路由探测，换网段/新设备免改脚本**（也可参数覆盖：`sh pwmeta-hc.sh [PC-IP] [WAN口]`）；注意 firewall4 设备规则落 nft（`nft list ruleset` 查，`iptables -S` 看不到属正常） |
| `pwmeta-bk.sh` | `/root/pwmeta-bk.sh` | 每日 3:17 备份 config/providers/cache.db(槽位绑节点记忆)/面板/脚本，gzip 轮转保留 7 份，自证文件数；内核二进制与 geoip.metadb 单独 md5-gated 存一份（变更才重存） |
| `geo-edit.sh` | 一次性 | **（12-29 口径反转，仅存历史）**旧版删 geoip.metadb 瘦身——结果微信/小程序等按裸 IP 连国内云的流量全漏兜底走节点（实测直连省 4.8s/次），已恢复 GEOIP,CN,DIRECT + metadb（8.6MB 必要文件勿删）；IP-CIDR 私域清单保留 |
| `fix-cfg.sh` | 一次性 | 订阅 exclude-filter/健康检查关闭（历史参考，可跳过）；站点槽位初始化脚本已因含真实绑定域名于 3ead461 移出仓库 |
| `slot-test.lua` / `slot-test2.lua` | 测试用 | 槽位增删逻辑干跑脚本 / write_cfg 原子写+subadd 插入索引修复的隔离实跑副本 |
| `update.map` | `/tmp`（仅拉取用，不落位） | **在线更新清单**：`仓库文件|设备目标路径|权限` 九行（controller/view/mihomo-init/pwmeta-lan-init/pwmeta-lan.sh/pwmeta-wd.sh/pwmeta-bk.sh/dl-zb.sh/pwmeta-diag.sh）。面板"立即更新"按此定址拉包；**config/订阅/secret/内核二进制/geoip 一律不在列，在线更新绝不触碰**。增删受更文件只改本表即可，无需动代码。**第 4 列为可选的期望 md5**（`git show HEAD:文件 | md5sum` 取得）：全部行带齐时"检查更新"只拉清单本地对拍、不下载文件（36s→约 3-10s）；缺列自动回退逐件下载比对的老逻辑 |
| `VERSION` | 随更新拉取（不落位） | 人类可读版本号（如 `v1.0.2`）；发版时与 tag 一起 bump。面板徽章/弹窗显示用它，`/etc/pwmeta-version` 记录格式 `<完整sha> <版本号>`（旧格式纯 sha 也兼容显示） |

## config.yaml 关键设计

```yaml
external-controller: 0.0.0.0:9090   # 建议收紧 bind-address
mode: rule
dns: { enable, listen: 路由器LAN IP:7874, fake-ip, fake-ip-range: 198.19.0.0/16 }
proxy-providers:   # 订阅源，exclude-filter 剔除"续费/剩余"类非节点行；interval: 21600（6h 自动刷新，订阅换血自救）
rule-providers:
  cndirect:        # 国内直连大列表（type: http 才可用）
proxy-groups:
  pwautog:   { type: url-test, use: [订阅A, 订阅B] }   # 兜底自动组
  pwsite_N:  { type: select,   use: [...] }            # 站点槽位（数量动态）
rules:
  - IP-CIDR 私域直连清单…   # 保留（no-resolve，防 fake-ip 段误判）
  # BEGIN pwsite_N          ← 面板"站点绑定"页维护的内联域名块
  - DOMAIN-SUFFIX,x.com,pwsite_N
  # END pwsite_N
  - RULE-SET,cndirect,DIRECT
  - DOMAIN-SUFFIX,gstatic.com,pwautog   # 有国内边缘的境外域钉在 GEOIP 前防误判
  - GEOIP,CN,DIRECT                     # 12-29 恢复：裸IP连国内云(微信/小程序)靠它，geoip.metadb 勿删
  - MATCH,pwautog
```

## 面板功能

- **状态**：内核版本/内存/出口 IP（直连 vs 代理对照；**12-30 修**：直连行改国内回显 myip.ipip.net——原用境外 api.ip.sb，大陆直连必不通属恒红假故障；代理行仍用 ip.sb geoip 带国家）
- **开机自启（持久关/开）** 在**运维**页，状态页不重复显示
- **节点组**：Selector/URLTest/Fallback 全部支持下拉切换（PUT /proxies 热切零瞬断）；
  自动组按 `fixed` 字段显钉选状态徽章（📌已钉选/自动择优），钉选态一键解钉=全组测速择优；
  注意：单节点测速 GET /proxies/{n}/delay 不解钉，全组测速 GET /group/{g}/delay 才解钉；
  页顶"更新订阅并全组测速"一键链（先 PUT providers 刷新再逐组 delay），绿标按节点缓存
  跨组复用（/tmp/pwmeta-delay.last，30min 过期），绿✔=探测 google 204 可达+毫秒，红✘=不通
- **站点绑定**：
  - 订阅源两列独立勾选（自动组用哪些源 / 站点组用哪些源），各列至少保留 1
  - 订阅源增删改（新源默认两列启用；写后 `mihomo -t` 校验，失败自动回滚）
  - 站点槽位动态增删（上限 20），每槽绑定一个出口节点 + 多域名
  - 域名增删=写内联规则块 + `PUT /configs` 热加载，实测即时生效不断流
  - 槽位"启用"勾选：取消=块内域名改走自动组 pwautog（域名+节点绑定原样保留，重勾即恢复），同样热载零瞬断；
    页顶"更新订阅并测速全部站点槽位"一键链；DIRECT 红✘=直连不能出国(测速按 google 204 判)，属正常语义
- **使用说明**：显式代理用法页——HTTP/SOCKS5 代理地址、本机 127.0.0.1、DNS 端口、API 地址
  全部按路由器实况自动渲染（IP 探测 br-lan、端口现读 config 的 mixed-port/external-controller/listen），
  换网段或改端口此页自动跟变；每行带复制按钮（execCommand 兼容 http 明文），附 git/npm/curl 即用命令块与
  socks5h 远程解析、QUIC 回落等注意事项
- **运维**：热加载 / 重启内核 / 开-关透明接管 / 应急暂停（免战牌）/ 开机自启持久关-开 / 清日志 / **出口诊断**（v1.0.6：只读采集约20-40s，报告渲染在本页下方，手机截图回传即可远程定位；结果文件 `/tmp/pwmeta-diag.out`，可一键清除）
- **高级面板**：zashboard 链接只带 API 不带 secret（12-30 起，防落浏览器历史/Referer）；
  API/secret 在面板页展示，首次打开手填一次，zashboard 自存浏览器
- **写操作串行锁**（12-30）：站点/订阅/槽位类 act 操作经 `/tmp/pwmeta-act.d` mkdir 原子锁互斥，
  等待上限 30s，持锁者崩溃由 180s 时间戳自动接管；回滚备份点 `/etc/mihomo/backup/cfg.pre-*`（重启不丢）
- **日志**：logread 尾部（logd 内存环 64KB，自动滚动，零 flash 写入）
- **在线更新（运维页）**：设备不接电脑也能自助升级脚本/面板——`检查更新` 比对 GitHub main 最新 sha 与线上文件（不改文件），`立即更新` 走 jsdelivr 按 sha 定址拉 `update.map` 所列 8 件 → 语法校验(lua loadfile / sh -n / htm 非空) → 备份现网(`/etc/mihomo/backup/upd-*` 滚动留 3 份) → 逐件 `cp临时+mv` 原子替换 + md5 复核 → **任一步失败整体回滚** → 成功清 `/tmp` 下载包、写 `/etc/pwmeta-version`、清 LuCI 缓存。**只更代码，绝不碰 config/订阅/内核/geoip**；controller/view 本身在清单内，故本面板可自升级。拉取经本机 7890 代理优先、不通退直连。版本徽章显示仓库 `VERSION` 版本号+短 sha（如 `v1.0.2（774529f1）`）。（**内核 mihomo 版本升级不在一键里**——风险高一档，仍手动：设备自下新二进制+校验+换+起，同样不接电脑，只是不走这个按钮）

## 已知坑（v1.19.36 实测）

1. REST 写接口一律 **PUT**（POST 全部 405）
2. `type: file` 的 rule-provider 能加载但 **RULE-SET 永不命中**（内核 bug）→ 站点域名改**内联规则块**
3. file 型 provider 字段是 `path:` 不是 `url:`
4. BusyBox：`sed a\` 不支持多行插入（多行写文件改用 Lua io 直写）；无 `$((10#x))`
5. 热加载不重建监听：端口/allow-lan 类参数改动必须重启内核（瞬断 2-3s）
6. `PUT /configs` 后 rules 新增行**立即生效**，无需重启（旧"扰动10-20s"口径作废）
7. BusyBox 探针受限：`nc` 无 `-u`、无 `od`、`nslookup` 不支持自定义端口——探测 7874 DNS 用 `timeout 4 lua` + nixio dgram 手工查询（nixio 无 `settimeo/receive`，用 `recv`+timeout 兜底；且 `recv` 必须带长度参数如 `recv(512)`，`setopt("inet","udp",…)` 在 BE3600 的 nixio 上报 unsupported level）
8. url-test 组钉死节点**不会**压住择优：fixed 记手选、now 自动切健康节点（实测）；真正不自愈的是 select 型站点槽位绑死节点，需手动或走一键链复测
9. `mihomo -t` 阶段 select 组 `proxies:` 显式列 provider 节点名会报 `'xxx' not found`（-t 时 provider 成员集未解析）→ 站点槽正确姿势：组里只列 `DIRECT`，起服后 `PUT /proxies/{槽}` 绑节点（store-selected 持久，重启记忆）——面板增槽逻辑即按此实现
10. `PUT /configs` 热载必须带 JSON body（如 `{"path":"/etc/mihomo/config.yaml"}`），空 body 回 400；config 里 secret 若带引号，取用时 `tr -d '"'` 去引号再拼 Bearer，否则 401
11. 分流完整性：只有域名清单不够——微信/QQ/小程序大量**按裸 IP 直连国内云**（腾讯云/联通段等），无 GEOIP,CN,DIRECT 时全部漏进 MATCH 走节点（实测一次 4.8s vs 直连 0.02s）。geoip.metadb 属必要文件，瘦身勿动
12. `bind-address` **不支持逗号多地址**（v1.19.36 实测）：`"LAN_IP,127.0.0.1"` 会让 redir/tproxy/mixed 全部起不来（`lookup ...: no such host`），单值 `*` 才稳；WAN 暴露面靠 fw4 input 默认 drop 兜底（实测 input_wan 无 22/80/443 放行，无需额外规则）
13. BusyBox `sleep` 不支持小数（`sleep 0.25` 报 invalid number 且调用失败不阻塞）——等待循环用 `sleep 1`
14. LuCI `call` 型 leaf 端点仍要登录会话：设备侧 curl 匿名 POST `/act` 返回登录页 HTML 而非 JSON；act 功能验证须浏览器（登录态）点验，或跑底层等价命令链
15. `update.map` 解析的目标路径正则字符类**必须含 `/`**（`(/[%w_%-%./]+)`）——漏了会把 `/usr/lib/...` 截成 `/usr`、全部命中路径白名单拒收、报"清单空/格式不合法"；且 controller 自身在 map 内，坏底座无法自更（鸡生蛋），修好后须再手工铺一次干净版才能启用自升级通道
16. map **新增文件**时检查/比对/备份/回滚各环节天然兼容（设备无此文件即报变更、无旧件跳过备份、失败即删新装件），但安装目标必须落在既有目录（路径白名单仅 `/usr/lib/lua/luci/`、`/etc/init.d/`、`/root/`）——v1.0.4 起安装链前置 `mkdir -p $(dirname dest)`，全新子目录亦可直装（失败回滚可能残留空目录，无害）；退役清理走显式声明行 `!del|设备路径`（v1.0.5+，仅在安装全部成功后执行，同白名单护栏；旧底座自动忽略该行，故新增退役后的**首轮只装不清、次轮生效**）。map 删行本身仍不清理设备——删除必须走 `!del`，防漏写行变线上事故
17. `update.map` 加 md5 列有**先后次序**：必须先把支持 4 列解析的 controller 铺到设备，再把 map 改成 4 列——旧 controller 的正则只认 3 列，见 4 列会整行失配报"清单空/格式不合法"（又一次鸡生蛋）。改了 map 内受更文件记得同步重算该行 md5，忘改只会让"检查更新"虚报变更、装时按实际内容纠偏（"已是最新仅补记"），无害但误导

## 安装（摘要）

1. 拷贝 `controller-pwmeta.lua` / `view-page.htm` 到 LuCI 对应目录，`rm -f /tmp/luci-indexcache*`
2. config 骨架（proxy-providers + pwautog + rules 标记块）由设备侧一次性 awk 脚本从订阅链接生成（该脚本含真实域名不在本仓库，可参照设备上 `/etc/mihomo/config.yaml` 现有结构手写）
3. `pwmeta-lan.sh on` + `/etc/init.d/mihomo enable` + cron 加 `*/2 * * * * flock -n /tmp/pwmeta-wd.lock sh /root/pwmeta-wd.sh`
4. 面板 secret 读取自 `config.yaml` 顶层 `secret:`（请在自己设备上设置，勿用示例值）
5. **网段自由**：接管/DNS 探测的 LAN IP 全部运行时自动探测（lan.sh、wd.sh、init 三处均无硬编码网段），新设备任意网段直接可用；唯一要求是该设备 LAN 网段别与上游网络撞段。示例 config 里的 `192.168.11.1` 仅为 MT3000 实际值，首次开机 init 会自动改写为本网段网关 IP

## 安全提示

- `external-controller` 默认全网卡监听：建议 `bind-address` 收紧或防火墙限源
- 本仓库不含任何真实订阅 URL / secret；示例占位符 `SET-YOUR-SECRET-IN-CONFIG`
