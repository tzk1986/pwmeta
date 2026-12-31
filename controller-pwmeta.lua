module("luci.controller.pwmeta", package.seeall)

-- pwmeta: mihomo 轻量管理页（状态/节点组/操作/日志），后端全走 9090 API + /root/pwmeta-lan.sh
-- 铁律：本文件改动必须开页实测（loadfile 过 ≠ 页面不 500，pwmaster M7 事故）

local cfgfile = "/etc/mihomo/config.yaml"
local lan = "/root/pwmeta-lan.sh"
local diag = "/root/pwmeta-diag.sh"
local diagout = "/tmp/pwmeta-diag.out"
local _json
local function cjson()
	if not _json then
		local ok, m = pcall(require, "cjson")
		if ok then _json = m end
	end
	return _json
end

local _secret
local function secret()
	if not _secret then
		local s = luci.util.trim(luci.util.exec("awk -F'\"' '/^secret:/{print $2}' " .. cfgfile .. " 2>/dev/null") or "")
		if s == "" then
			s = luci.util.trim(luci.util.exec("awk '/^secret:/{print $2}' " .. cfgfile .. " 2>/dev/null") or "")
		end
		if s == "" then s = "SET-YOUR-SECRET-IN-CONFIG" end
		_secret = s
	end
	return _secret
end

-- 拼进 shell 命令的标识符清洗：去引号/分号/管道/反引号/美元/尖括号/反斜杠/空字节
local function safe(s)
	s = tostring(s or "")
	s = s:gsub("[%z'\";&|`$<>\\]", "")
	s = s:gsub("%.%.", "")
	return s
end

local function esc(s)
	return ((s or ""):gsub("&", "&amp;"):gsub("<", "&lt;"):gsub(">", "&gt;"):gsub('"', "&quot;"):gsub("'", "&#39;"))
end

-- JSON 字符串值转义(先清杂控制符,再转 \ 与 ", 最后换行类转 \\n)
local function jstr(s)
	s = tostring(s or "")
	s = s:gsub("[%z\1-\8\11\14-\31]", "")
	s = s:gsub("\\", "\\\\"):gsub('"', '\\"')
	s = s:gsub("\10", "\\n"):gsub("\13", "\\r"):gsub("\9", "\\t")
	return s
end

-- 双引号 HTML 属性内的 JS 单引号字符串上下文
local function jsq(s)
	s = tostring(s or "")
	s = s:gsub("\\", "\\\\"):gsub("'", "\\'"):gsub("&", "&amp;"):gsub("<", "&lt;"):gsub(">", "&gt;")
	return s
end

-- UTC 串(内核 updatedAt,如 2026-12-28T20:19:58Z)→ 路由器本地时区显示;时差现算,改时区自动跟变
local function utc2local(s)
	s = tostring(s or "")
	if s == "" or s == "nil" then return "?" end
	local y, mo, d, h, mi, se = s:match("^(%d+)-(%d+)-(%d+)[T ](%d+):(%d+):(%d+)")
	if not y or tonumber(y) < 2000 then return "?" end
	local base = os.time({ year = tonumber(y), month = tonumber(mo), day = tonumber(d),
		hour = tonumber(h), min = tonumber(mi), sec = tonumber(se), isdst = false })
	local n = os.time()
	local off = os.time(os.date("*t", n)) - os.time(os.date("!*t", n))
	return os.date("%Y-%m-%d %H:%M:%S", base + off) .. "（本地）"
end

local function token()
	local t = nixio.fs.readfile("/tmp/pwmeta.token")
	if not t or #t < 8 then
		t = ""
		local f = io.open("/dev/urandom", "rb")
		if f then
			t = (f:read(12):gsub(".", function(c) return string.format("%02x", c:byte()) end))
			f:close()
		end
		if t == "" then t = tostring(os.time()) end
		nixio.fs.writefile("/tmp/pwmeta.token", t)
	end
	return t
end

-- 返回 decoded, raw
local function api(method, path, data, mto)
	local cmd = "curl -s -m " .. (mto or 8) .. " -X " .. method ..
		" -H 'Authorization: Bearer " .. safe(secret()) .. "'"
	if data then
		cmd = cmd .. " --data-binary '" .. data:gsub("'", "'\\''") .. "'"
	end
	-- URL 必须单引号包:& 在 shell 里是命令分隔符(delay 查询带 &url=)
	cmd = cmd .. " 'http://127.0.0.1:9090" .. path .. "' 2>/dev/null"
	local out = luci.util.exec(cmd) or ""
	local cj = cjson()
	if cj then
		local ok, v = pcall(cj.decode, out)
		if ok then return v, out end
	end
	return nil, out
end

-- 只要 HTTP 状态码(mihomo v1.19 写接口一律 PUT 且成功回 204 空 body,POST 全 405)
local function apic(method, path, data, mto)
	local cmd = "curl -s -o /dev/null -w '%{http_code}' -m " .. (mto or 10) ..
		" -X " .. method .. " -H 'Authorization: Bearer " .. safe(secret()) .. "'"
	if data then
		cmd = cmd .. " --data-binary '" .. data:gsub("'", "'\\''") .. "'"
	end
	cmd = cmd .. " 'http://127.0.0.1:9090" .. path .. "' 2>/dev/null"
	return luci.util.trim(luci.util.exec(cmd) or "")
end

local function providers()
	local list = {}
	local out = luci.util.exec("awk '/^proxy-providers:/{f=1;next} f && /^[^ ]/{f=0} f && /^  [A-Za-z0-9_-]+:$/{gsub(/[ \":]/,\"\",$1); print $1}' " .. cfgfile .. " 2>/dev/null") or ""
	for n in out:gmatch("%S+") do list[#list+1] = n end
	return list
end

-- 原子写 config：先写同目录 .tmp 再 os.rename 顶替。
-- 关键：io.open(w) 会先截断目标，写中途掉电=config 半截/空、内核下次起不来；
-- 改写临时文件则真实文件在 rename 前永不截断，掉电最坏只是 tmp 残缺、config 仍完好。
-- tmp 与 config 同 fs(overlay) 才保证 rename 原子；sed -i 类站点已内部原子，不走此处
local function write_cfg(content)
	local tmp = cfgfile .. ".tmp"
	local f = io.open(tmp, "w")
	if not f then return false end
	f:write(content)
	f:close()
	if not os.rename(tmp, cfgfile) then
		os.remove(tmp)
		return false
	end
	return true
end

local function page(title, body)
	-- 勿用 key=token: viewns 内置同名(CSRF authtoken)会盖掉 scope
	luci.template.render("pwmeta/page", { title = title, body = body, pwm_tk = token() })
end

-- ===== 在线更新 =====
-- 链：GitHub API 取 main 最新 sha → jsdelivr 按 @sha 定址拉 update.map 及清单文件到 /tmp
-- → 全部过语法校验才动手 → 现网文件备份(/etc/mihomo/backup/upd-时间戳,留3份)
-- → 逐文件 cp临时+mv 原子替换+md5复核，任一失败=已装的全体回滚(新文件则删除)
-- → 成功：清 /tmp 下载包、写 /etc/pwmeta-version、清 LuCI 索引缓存。config/内核/geoip 绝不动。
local repo = "tzk1986/pwmeta"
local verfile = "/etc/pwmeta-version"
local upddir = "/tmp/pwmeta-upd"

-- 下载：先走本机 mixed 代理 7890（GitHub/jsdelivr 皆境外，墙内直连必挂满超时属常态），
-- 代理不通再退直连（换网段/内核未起时仍可能直连可达海外 CDN 的环境兜底）
local function wfetch(url, dest, mto)
	local q = "'" .. url:gsub("'", "") .. "'"
	local pre = "curl -sf -m " .. (mto or 15) .. " -o "
	if luci.util.trim(luci.util.exec(pre .. dest .. " -x http://127.0.0.1:7890 " .. q .. " 2>/dev/null && echo 1") or "") == "1" then
		return true
	end
	return luci.util.trim(luci.util.exec(pre .. dest .. " " .. q .. " 2>/dev/null && echo 1") or "") == "1"
end

local function fmd5(p)
	return luci.util.trim(luci.util.exec("md5sum '" .. p .. "' 2>/dev/null | cut -d' ' -f1") or "")
end

local function latest_sha()
	luci.util.exec("mkdir -p " .. upddir)
	if not wfetch("https://api.github.com/repos/" .. repo .. "/commits/main?per_page=1", upddir .. "/gh.json", 15) then
		return nil, "取最新版本号失败：GitHub API 直连与代理均不可达（先确认内核/代理在跑）"
	end
	local f = io.open(upddir .. "/gh.json", "r")
	local js = f and f:read("*a") or ""
	if f then f:close() end
	-- commits 响应首个 "sha" 即该 commit 值
	local sha = js:match('"sha"%s*:%s*"(%x+)"')
	if not sha or #sha ~= 40 then return nil, "版本号解析失败（API 响应异常）" end
	return sha
end

-- 解析 update.map：仓库文件|设备路径|权限[|期望md5]；v1.0.5 起支持退役声明行 !del|设备路径
-- 返回 files, dels；旧版底座见 !del 行 match 失败自动跳过（向后兼容），删除仅在 upddo 成功段执行
local function parse_map(p)
	local f = io.open(p, "r")
	if not f then return nil end
	local files, dels = {}, {}
	for line in f:lines() do
		local dpath = line:match("^%!del|(/[%w_%-%./]+)%s*$")
		if dpath then
			-- 退役行同守：拒 ..、限白名单目录；删不存在的文件幂等无害
			if not dpath:match("%.%.") then
				local okd = dpath:sub(1, 18) == "/usr/lib/lua/luci/" or dpath:sub(1, 12) == "/etc/init.d/" or dpath:sub(1, 6) == "/root/"
				if okd then dels[#dels+1] = dpath end
			end
		else
		-- 第4列 md5 可选：有则 updchk 免下载快比
		local src, dest, mode, md5 = line:match("^([%w_%-%.]+)|(/[%w_%-%./]+)|([0-7]+)|([0-9a-fA-F]+)%s*$")
		if not src then
			src, dest, mode = line:match("^([%w_%-%.]+)|(/[%w_%-%./]+)|([0-7]+)%s*$")
		end
		-- 防越界：文件名/路径不含 ..，目标限白名单目录
		if src and dest and not src:match("%.%.") and not dest:match("%.%.") then
			local okd = dest:sub(1, 18) == "/usr/lib/lua/luci/" or dest:sub(1, 12) == "/etc/init.d/" or dest:sub(1, 6) == "/root/"
			if okd then files[#files+1] = { src = src, dest = dest, mode = mode, md5 = md5 } end
		end
		end
	end
	f:close()
	return files, dels
end

-- 拉清单+全部文件到 upddir；成功返回 files, dels；失败返回 nil, err
local function dl_files(sha)
	luci.util.exec("rm -rf " .. upddir .. " && mkdir -p " .. upddir)
	if not wfetch("https://cdn.jsdelivr.net/gh/" .. repo .. "@" .. sha .. "/update.map", upddir .. "/update.map", 20) then
		return nil, "下载 update.map 失败（jsdelivr 不可达？）"
	end
	local files, dels = parse_map(upddir .. "/update.map")
	if not files or #files == 0 then return nil, "update.map 为空或格式不合法" end
	for _, it in ipairs(files) do
		if not wfetch("https://cdn.jsdelivr.net/gh/" .. repo .. "@" .. sha .. "/" .. it.src, upddir .. "/" .. it.src, 30) then
			return nil, "下载失败：" .. it.src
		end
	end
	return files, dels
end

-- 读仓库 VERSION 文件取人类可读版本号（静默失败返回""，绝不挡更新主流程）
local function repo_ver(sha)
	local p = upddir .. "/VERSION"
	if not wfetch("https://cdn.jsdelivr.net/gh/" .. repo .. "@" .. sha .. "/VERSION", p, 10) then
		return ""
	end
	local s = luci.util.trim(nixio.fs.readfile(p) or "")
	return s:match("^[vV]?[0-9][0-9A-Za-z%.%+%-]*") or ""
end

local function check_file(it)
	local p = upddir .. "/" .. it.src
	if it.src:match("%.lua$") then
		return luci.util.trim(luci.util.exec("lua -e 'print(loadfile(\"" .. p .. "\") and 1 or 0)' 2>/dev/null") or "") == "1"
	elseif it.src:match("%.sh$") or it.dest:sub(1, 12) == "/etc/init.d/" then
		return luci.util.trim(luci.util.exec("sh -n '" .. p .. "' 2>&1") or "") == ""
	end
	-- htm 等模板：非空即过
	local sz = tonumber(luci.util.trim(luci.util.exec("wc -c < '" .. p .. "' 2>/dev/null") or "0")) or 0
	return sz > 100
end

function index()
	if not nixio.fs.access(cfgfile) then return end
	local e
	e = entry({"admin", "services", "pwmeta"}, alias("admin", "services", "pwmeta", "status"), "Mihomo", 85)
	e.dependent = true
	e.title = "Mihomo 代理"
	entry({"admin", "services", "pwmeta", "status"}, call("page_status"), "状态", 10).leaf = true
	entry({"admin", "services", "pwmeta", "proxies"}, call("page_proxies"), "节点组", 20).leaf = true
	entry({"admin", "services", "pwmeta", "sites"}, call("page_sites"), "站点绑定", 25).leaf = true
	entry({"admin", "services", "pwmeta", "ops"}, call("page_ops"), "操作", 30).leaf = true
	entry({"admin", "services", "pwmeta", "log"}, call("page_log"), "日志", 40).leaf = true
	entry({"admin", "services", "pwmeta", "guide"}, call("page_guide"), "使用说明", 45).leaf = true
	entry({"admin", "services", "pwmeta", "panel"}, call("page_panel"), "高级面板", 50).leaf = true
	entry({"admin", "services", "pwmeta", "act"}, call("act"), nil).leaf = true
end

function page_panel()
	local http = require "luci.http"
	local host = (http.getenv("HTTP_HOST") or ""):match("^[^:]+") or ""
	if host == "" or host:match("^%a") then
		-- HTTP_HOST 缺失或为主机名时改用 br-lan 实测 IP（网段无关，MT3000/BE3600 通用）
		local lanip = luci.util.trim(luci.util.exec("ip -4 addr show dev br-lan scope global 2>/dev/null | awk '/inet /{gsub(\"/.*\",\"\",$2);print $2;exit}'") or "")
		if lanip ~= "" then host = lanip end
	end
	if host == "" then host = "路由器LAN的IP" end
	local api = "http://" .. host .. ":9090"
	local url = api .. "/ui/"
	local parts = {}
	parts[#parts+1] = "<p><a href='" .. url .. "' target='_blank'><b>&raquo; 打开 zashboard 高级面板（新窗口）</b></a></p>"
	parts[#parts+1] = "<table>"
	parts[#parts+1] = "<tr><td class='k'>API 地址</td><td>" .. esc(api) .. "</td></tr>"
	parts[#parts+1] = "<tr><td class='k'>secret</td><td>" .. esc(secret()) .. "</td></tr>"
	parts[#parts+1] = "</table>"
	parts[#parts+1] = "<p class='k'>首次打开在面板设置里填一次上面两项，zashboard 自存于浏览器，之后免填。"
		.. "（secret 不再拼进链接 URL，避免落浏览器历史/Referer。）面板由 mihomo external-ui 原生托管（/etc/mihomo/ui）；"
		.. "更新面板：跑 /root/dl-zb.sh 后刷新即可，无需重启内核。</p>"
	page("高级面板", table.concat(parts))
end

function page_guide()
	local http = require "luci.http"
	local function awk1(prog, def)
		local o = luci.util.trim(luci.util.exec(prog .. " " .. cfgfile .. " 2>/dev/null") or "")
		if o == "" then o = def end
		return o
	end
	-- 端口全部现读 config,IP 现探测,换网段/改端口此页自动跟变
	local mp = awk1("awk '/^mixed-port:/{print $2}'", "7890")
	local ep = awk1("awk -F: '/^external-controller:/{print $NF}'", "9090")
	local dp = awk1("awk -F: '/^[[:space:]]*listen:/{print $NF;exit}'", "7874")
	local lanip = luci.util.trim(luci.util.exec("ip -4 addr show dev br-lan scope global 2>/dev/null | awk '/inet /{gsub(\"/.*\",\"\",$2);print $2;exit}'") or "")
	if lanip == "" then lanip = (http.getenv("HTTP_HOST") or ""):match("^[^:]+") or "" end
	if lanip == "" then lanip = "路由器LAN的IP" end
	local h = lanip
	local pxy = h .. ":" .. mp
	local parts = {}
	parts[#parts+1] = "<p class='k'>平时不用配——全屋透明接管已覆盖所有设备 HTTP/HTTPS(80/443)。仅当程序走非 80/443 的端口/协议(SSH、FTP、专用客户端等)，或想单独控制某程序时，才用下面地址显式配代理。<b>下方 IP 与端口已按本机实况自动填写，复制即用；换网段或改 config 端口，此页会自动跟着变。</b></p>"
	parts[#parts+1] = "<h3>显式代理地址</h3><table><tr><th>用途</th><th>地址</th><th></th></tr>"
	local function row(name, addr)
		parts[#parts+1] = "<tr><td class='k'>" .. name .. "</td><td><code>" .. esc(addr) .. "</code></td><td><button type='button' onclick='cp(this)' data-v='" .. esc(addr) .. "'>复制</button></td></tr>"
	end
	row("HTTP / HTTPS 代理", "http://" .. pxy)
	row("SOCKS5 代理", "socks5://" .. pxy)
	row("路由器本机程序", "http://127.0.0.1:" .. mp)
	row("DNS（手动指定时）", h .. ":" .. dp)
	row("API / zashboard 面板", "http://" .. h .. ":" .. ep)
	parts[#parts+1] = "</table>"
	parts[#parts+1] = "<p class='k'>" .. mp .. " 为 mixed 混合端口：HTTP 代理与 SOCKS5 共用同一端口，程序按各自支持的方案填即可。"
		.. "（7892 是透明重定向端口，供接管用，手动代理不填它。）</p>"
	local pre = {}
	pre[#pre+1] = "# 临时（当前终端会话）"
	pre[#pre+1] = "export http_proxy=http://" .. pxy
	pre[#pre+1] = "export https_proxy=$http_proxy"
	pre[#pre+1] = "# git（全局）"
	pre[#pre+1] = "git config --global http.proxy  http://" .. pxy
	pre[#pre+1] = "git config --global https.proxy http://" .. pxy
	pre[#pre+1] = "# npm"
	pre[#pre+1] = "npm config set proxy     http://" .. pxy
	pre[#pre+1] = "npm config set https-proxy http://" .. pxy
	pre[#pre+1] = "# 单次验证（应返回 204）"
	pre[#pre+1] = "curl -x http://" .. pxy .. " http://www.gstatic.com/generate_204"
	local raw = table.concat(pre, "\n")
	parts[#parts+1] = "<h3>常见命令行用法（已按实况填好）</h3><button type='button' onclick='cp(this)' data-v='" .. esc(raw) .. "'>复制全部</button><pre>" .. esc(raw) .. "</pre>"
	parts[#parts+1] = "<h3>注意</h3><p class='k'>① 程序选 SOCKS5 时务必勾选“通过代理解析域名 / Remote DNS / Proxy DNS”（等价 socks5h）：域名交给内核解析才能命中站点绑定与按域名分流；若不勾，程序本地先解析会拿到 fake-ip，可能绕过域名规则。HTTP 代理(CONNECT)本身传域名，无此问题。<br>"
		.. "② QUIC（UDP/443）已被接管规则 DROP，浏览器自动回落 TCP，网页不受影响；纯走 UDP 的程序请改用显式 HTTP/SOCKS 代理。<br>"
		.. "③ 本代理端口对整个局域网开放（allow-lan）。多设备共享无碍；若需限制只有部分设备可用，可另配防火墙限源。</p>"
	page("使用说明", table.concat(parts))
end

local function yesno(b, y, n) return b and y or n end

function page_status()
	local parts = {}
	local function row(k, v) parts[#parts+1] = "<tr><td class='k'>" .. k .. "</td><td>" .. v .. "</td></tr>" end
	parts[#parts+1] = "<table>"
	local pid = luci.util.trim(luci.util.exec("pgrep -f '[m]ihomo -d' | head -1") or "")
	row("mihomo 进程", pid ~= "" and ("运行中 PID " .. pid) or "<b style='color:red'>未运行</b>（须保持接管已关，否则透明规则落空断网）")
	local ver = api("GET", "/version", nil, 4)
	row("内核版本", ver and esc(ver.version or "?") .. (ver.meta and " (Meta)" or "") or "API 无响应")
	-- 自启状态/开关统一放"运维"页，此处不再重复
	local cnt = tonumber(luci.util.trim(luci.util.exec("iptables -t nat -S PREROUTING 2>/dev/null | grep -c 'to-ports 7892\\|:7874'") or "0")) or 0
	row("透明接管 (br-lan)", yesno(cnt >= 3, "<b style='color:green'>已开启</b>（劫持规则 " .. cnt .. " 条在位）", "未开启（全网纯直连）"))
	local fakeip = luci.util.trim(luci.util.exec("awk '/fake-ip-range/{print $2}' " .. cfgfile .. " 2>/dev/null") or "")
	row("fake-ip 段", esc(fakeip) .. " <span class='k'>（198.19=绕 PC 本地钩子定案，勿改回 198.18）</span>")
	local q = api("GET", "/proxies/pwautog", nil, 4)
	row("pwautog 当前出口", q and q.now and esc(q.now) or "组不存在/无响应")
	for _, p in ipairs(providers()) do
		local pp = api("GET", "/providers/proxies/" .. safe(p), nil, 4)
		if pp and pp.proxies then
			row("订阅 " .. esc(p), #pp.proxies .. " 节点 · 更新于 " .. esc(utc2local(pp.updatedAt)))
		else
			row("订阅 " .. esc(p), "<span style='color:red'>无响应/拉取失败</span>")
		end
	end
	-- 路由器 OUTPUT 未被劫持：直连探测与经 7890 探测并行展示
	local function exitip(xopt)
		local o = luci.util.trim(luci.util.exec("curl -s -m 6 " .. xopt .. " https://api.ip.sb/geoip 2>/dev/null") or "")
		local cj = cjson()
		if cj and o ~= "" then
			local ok, j = pcall(cj.decode, o)
			if ok and j.ip then return esc(j.ip) .. " (" .. esc(j.country_code or j.country or "") .. ")" end
		end
		return "<span style='color:red'>超时/失败</span>"
	end
	-- 直连行用国内回显测（境外探测点直连必不通，恒红属假故障）
	local function exitip_cn()
		local o = luci.util.trim(luci.util.exec("curl -s -m 6 http://myip.ipip.net 2>/dev/null") or "")
		local ip = o:match("(%d+%.%d+%.%d+%.%d+)")
		if ip then
			local loc = o:match("来自：%s*(.+)")
			return esc(ip) .. " (" .. esc(loc or "国内·直连") .. ")"
		end
		return exitip("")
	end
	row("本机直连出口", exitip_cn())
	row("经 mihomo 出口", exitip("-x http://127.0.0.1:7890"))
	parts[#parts+1] = "</table>"
	page("状态总览", table.concat(parts))
end

-- 全组测速结果缓存（按节点名跨组复用；行格式 节点|ms|时间戳，30分钟内有效）
local delayfile = "/tmp/pwmeta-delay.last"
local DELAY_TTL = 1800

-- 测速结果合并写缓存：本次所测组的成员以本次为准，其他组节点保留未过期数据
local function cache_update(members, d)
	local now = os.time()
	local member = {}
	for _, m2 in ipairs(members or {}) do member[m2] = true end
	local keep = {}
	local f0 = io.open(delayfile)
	if f0 then
		for l in f0:lines() do
			local k, v, t = l:match("^(.*)|(-?%d+)|(%d+)$")
			if k and not member[k] and tonumber(t) and now - tonumber(t) <= DELAY_TTL then
				keep[#keep+1] = l
			end
		end
		f0:close()
	end
	local f = io.open(delayfile, "w")
	if not f then return end
	for _, l in ipairs(keep) do f:write(l .. "\n") end
	for k, v in pairs(d) do
		if type(v) == "number" then
			f:write(k .. "|" .. v .. "|" .. now .. "\n")
		end
	end
	f:close()
end

local function delay_map()
	local f = io.open(delayfile)
	if not f then return nil end
	local now = os.time()
	local m, last, lastexp = {}, 0, 0
	for l in f:lines() do
		local k, v, t = l:match("^(.*)|(-?%d+)|(%d+)$")
		t = tonumber(t)
		if k and t then
			if now - t <= DELAY_TTL then
				m[k] = tonumber(v)
				if t > last then last = t end
			elseif t > lastexp then lastexp = t end
		end
	end
	f:close()
	if last > 0 then return m, last end
	return nil, nil, lastexp > 0 and lastexp or nil
end

function page_proxies()
	local parts = {}
	parts[#parts+1] = "<p><button type='button' onclick=\"postact({op:'subdelay',v:'proxy'})\">更新订阅并全组测速</button> <span class='k'>订阅换血/节点全红时点这个；先刷新订阅再测速，约20-60s；绿标跨组复用，30分钟内免重测</span></p>"
	parts[#parts+1] = "<table><tr><th>组</th><th>类型</th><th>当前节点</th><th>操作</th></tr>"
	local d = api("GET", "/proxies", nil, 10)
	if d and d.proxies then
		local names = {}
		for n, v in pairs(d.proxies) do
			if v.all and (v.type == "Selector" or v.type == "URLTest" or v.type == "Fallback" or v.type == "LoadBalance") then
				names[#names+1] = n
			end
		end
		table.sort(names)
		local i = 0
		for _, n in ipairs(names) do
			i = i + 1
			local v = d.proxies[n]
			local sid = "sel" .. i
			local form = ""
			local dm, dts, dstale
			if (v.type == "Selector" or v.type == "URLTest" or v.type == "Fallback") and v.all and #v.all > 0 then
				dm, dts, dstale = delay_map()
				local opts = {}
				for _, m in ipairs(v.all) do
					local sel = (m == v.now) and " selected" or ""
					local sty, extra = "", ""
					if dm then
						if dm[m] and dm[m] >= 0 then
							sty, extra = " style='color:green'", " ✔ " .. dm[m] .. "ms"
						else
							sty, extra = " style='color:#a00'", " ✘不通"
						end
					end
					opts[#opts+1] = "<option" .. sty .. " value='" .. esc(m) .. "'" .. sel .. ">" .. esc(m .. extra) .. "</option>"
				end
				form = "<select id='" .. sid .. "'>" .. table.concat(opts) .. "</select> " ..
					"<button type='button' onclick=\"psel('" .. sid .. "','" .. jsq(n) .. "')\">切换</button> "
			end
			form = form .. "<button type='button' onclick=\"postact({op:'delay',group:'" .. jsq(n) .. "'})\">测速</button>"
			if dm then form = form .. " <span class='k'>(" .. os.date("%H:%M", dts) .. " 测，绿✔=可用)</span>"
			elseif dstale then form = form .. " <span class='k'>（绿标已过期，点「测速」重取）</span>" end
			local badge = ""
			if v.type == "URLTest" or v.type == "Fallback" or v.type == "LoadBalance" then
				badge = (v.fixed and v.fixed ~= "") and
					" <b style='color:#c60'>📌已钉选</b> <button type='button' style='font-size:11px' onclick=\"postact({op:'delay',group:'" .. jsq(n) .. "'})\">解钉(测速择优)</button>" or
					" <b style='color:green'>自动择优</b>"
			end
			parts[#parts+1] = "<tr><td>" .. esc(n) .. "</td><td>" .. esc(v.type) .. "</td><td>" ..
				esc(v.now or "-") .. badge .. "</td><td>" .. form .. "</td></tr>"
		end
	else
		parts[#parts+1] = "<tr><td colspan='4'>API 无响应（内核未跑或 secret 不匹配）</td></tr>"
	end
	parts[#parts+1] = "</table><p class='k'>切节点=PUT /proxies 热切零瞬断。自动组(URLTest)手动切换=钉选冻结（实测热载后仍保持）；再点一次测速=解除钉选恢复自动择优。测速=全组并行探测（约5-10s），失联含未响应节点。</p>"
	page("节点组", table.concat(parts))
end

-- ============ 站点绑定 + 订阅源管理 ============

-- 逐组解析 use 行 -> { [组名] = {源名=true,...} }
local function read_uses()
	local out = {}
	local f = io.open(cfgfile, "r")
	if not f then return out end
	local cur
	for line in f:lines() do
		local n = line:match("^  %- name: ([%w_-]+)$")
		if n then
			cur = n
		elseif cur and line:match("^    use: ") then
			local set = {}
			for w in line:gmatch("[a-z0-9_%-]+") do
				if w ~= "use" then set[w] = true end
			end
			out[cur] = set
			cur = nil
		end
	end
	f:close()
	return out
end

local function setlist(t)
	local names = {}
	for w in pairs(t or {}) do names[#names+1] = w end
	table.sort(names)
	return table.concat(names, ", ")
end

local function setcnt(t)
	local c = 0
	for _ in pairs(t or {}) do c = c + 1 end
	return c
end

-- 按组重写 use 行(lua 整行替换,免 sed 多组定位),校验+热载,失败回滚
local function apply_uses(groups)
	local f = io.open(cfgfile, "r")
	if not f then return false, "配置文件不可读" end
	local lines = {}
	for l in f:lines() do lines[#lines+1] = l end
	f:close()
	local cur, changed, out = nil, 0, {}
	for _, l in ipairs(lines) do
		local n = l:match("^  %- name: ([%w_-]+)$")
		if n then cur = n end
		if cur and groups[cur] and l:match("^    use: ") then
			l = "    use: [" .. setlist(groups[cur]) .. "]"
			changed = changed + 1
			cur = nil
		end
		out[#out+1] = l
	end
	if changed == 0 then return false, "未找到目标组的 use 行" end
	if not write_cfg(table.concat(out, "\n") .. "\n") then return false, "配置文件不可写" end
	return true
end

-- 现存槽位编号列表(升序)
local function slot_list()
	local o = luci.util.exec("grep -o '# BEGIN pwsite_[0-9][0-9]*$' " .. cfgfile ..
		" 2>/dev/null | sed 's/.*pwsite_//'") or ""
	local t = {}
	for n in o:gmatch("%d+") do t[#t+1] = tonumber(n) end
	table.sort(t)
	return t
end

-- 任取一个现存槽位的启用源集合(站点组共享同一集合)
local function site_uses(uses)
	for _, i in ipairs(slot_list()) do
		local u = uses["pwsite_" .. i]
		if u then return u end
	end
	return {}
end

-- 新建槽位:组追加到 proxy-groups 尾,空规则块插到 rules: 行后
local function slot_write(n, setS)
	local a = {}
	for k in pairs(setS) do a[#a+1] = k end
	table.sort(a)
	local out = {}
	local gdone, rdone = false, false
	for l in io.lines(cfgfile) do
		if not gdone and l:match("^rules%s*:%s*$") then
			out[#out+1] = "  - name: pwsite_" .. n
			out[#out+1] = "    type: select"
			out[#out+1] = "    use: [" .. table.concat(a, ", ") .. "]"
			out[#out+1] = "    proxies:"
			out[#out+1] = "      - DIRECT"
			gdone = true
		end
		out[#out+1] = l
		if not rdone and l:match("^rules%s*:%s*$") then
			out[#out+1] = "  # BEGIN pwsite_" .. n
			out[#out+1] = "  # END pwsite_" .. n
			rdone = true
		end
	end
	if not (gdone and rdone) then return false end
	return write_cfg(table.concat(out, "\n") .. "\n")
end

-- 删除槽位:组块 + BEGIN/END 块(含块内域名)
local function slot_del_write(n)
	local gname = "  - name: pwsite_" .. n
	local bname = "  # BEGIN pwsite_" .. n
	local ename = "  # END pwsite_" .. n
	local out = {}
	local inG, inR = false, false
	for l in io.lines(cfgfile) do
		local keep = true
		if inG then
			if l:match("^  %-% name: ") or l:match("^%S") then
				inG = false
			else
				keep = false
			end
		end
		if keep then
			if inR then
				if l == ename then inR = false end
				keep = false
			elseif l == gname then
				inG = true; keep = false
			elseif l == bname then
				inR = true; keep = false
			end
		end
		if keep then out[#out+1] = l end
	end
	return write_cfg(table.concat(out, "\n") .. "\n")
end

-- setA=自动组启用源, setS=站点组启用源(作用于全部现存槽位)
local function use_apply(setA, setS)
	local sl = slot_list()
	if setcnt(setA) == 0 or (#sl > 0 and setcnt(setS) == 0) then
		return false, "自动组与站点组各须至少启用一个订阅源"
	end
	local bak = "/etc/mihomo/backup/cfg.pre-use"
	luci.util.exec("mkdir -p /etc/mihomo/backup && cp " .. cfgfile .. " " .. bak)
	local groups = { pwautog = setA }
	for _, i in ipairs(sl) do groups["pwsite_" .. i] = setS end
	local ok, msg = apply_uses(groups)
	if not ok then return false, msg end
	local chk = luci.util.exec("mihomo -d /etc/mihomo -t 2>&1") or ""
	if not chk:match("test is successful") then
		luci.util.exec("cp " .. bak .. " " .. cfgfile)
		return false, "配置校验失败已回滚"
	end
	local code = apic("PUT", "/configs?path=" .. cfgfile, "{}", 20)
	if code ~= "204" and code ~= "200" then
		luci.util.exec("cp " .. bak .. " " .. cfgfile)
		apic("PUT", "/configs?path=" .. cfgfile, "{}", 20)
		return false, "热加载失败 HTTP " .. code .. " 已回滚"
	end
	return true, "自动组[" .. setlist(setA) .. "] 站点组[" .. setlist(setS) ..
		"] 已应用（热载零瞬断；站点原绑节点如属被停订阅会回落未绑定，需重选）"
end

-- 槽位域名列表（域名行目标可能是本槽或 pwautog=停用态，都要列出）
local function site_domains(i)
	local out = luci.util.exec("sed -n '/# BEGIN pwsite_" .. i .. "$/,/# END pwsite_" .. i .. "$/p' " .. cfgfile ..
		" 2>/dev/null | sed -n 's/^  - DOMAIN-SUFFIX,\\([a-z0-9%.%-]*\\),[^,]*$/\\1/p'") or ""
	local list = {}
	for d in out:gmatch("%S+") do list[#list+1] = d end
	return list
end

-- 槽位启用态：块内域名若全部指向 pwautog 则视为停用（无域名时算启用）
local function slot_enabled(i)
	local blk = luci.util.exec("sed -n '/# BEGIN pwsite_" .. i .. "$/,/# END pwsite_" .. i .. "$/p' " .. cfgfile .. " 2>/dev/null") or ""
	local tot, own = 0, 0
	for l in blk:gmatch("[^\n]+") do
		if l:match("^  %- DOMAIN%-SUFFIX,") then
			tot = tot + 1
			if l:match(",pwsite_" .. i .. "$") then own = own + 1 end
		end
	end
	return tot == 0 or own > 0
end

-- 节点名 -> 订阅源
local function nodemap()
	local m = {}
	for _, p in ipairs(providers()) do
		local pp = api("GET", "/providers/proxies/" .. safe(p), nil, 6)
		if pp and type(pp.proxies) == "table" then
			for _, x in ipairs(pp.proxies) do
				if type(x) == "table" and x.name then m[x.name] = p end
			end
		end
	end
	return m
end

function page_sites()
	local parts = {}
	local uses = read_uses()
	local onA = uses.pwautog or {}
	local onS = site_uses(uses)
	-- 订阅源区
	parts[#parts+1] = "<h3>订阅源（勾选独立：自动组=测速自动切换的候选源，站点组=站点槽位可选节点所属源；各列至少保留一个）</h3><table>"
	parts[#parts+1] = "<tr><th>自动组</th><th>站点组</th><th>名称</th><th>节点数</th><th>更新时间</th><th></th></tr>"
	for _, p in ipairs(providers()) do
		local pp = api("GET", "/providers/proxies/" .. safe(p), nil, 6)
		local cnt = pp and type(pp.proxies) == "table" and #pp.proxies or "?"
		local ckA = onA[p] and " checked" or ""
		local ckS = onS[p] and " checked" or ""
		parts[#parts+1] = "<tr><td><input type='checkbox'" .. ckA .. " onclick=\"postact({op:'subtoggle',p:'" .. jsq(p) .. "',t:'A',v:this.checked?1:0})\"></td>" ..
			"<td><input type='checkbox'" .. ckS .. " onclick=\"postact({op:'subtoggle',p:'" .. jsq(p) .. "',t:'S',v:this.checked?1:0})\"></td>" ..
			"<td><b>" .. esc(p) .. "</b></td><td>" .. cnt .. "</td><td>" .. esc(pp and pp.updatedAt and utc2local(pp.updatedAt) or "无数据") .. "</td>" ..
			"<td><button type='button' onclick=\"postact({op:'subdel',p:'" .. jsq(p) .. "'})\">删除源</button></td></tr>"
	end
	parts[#parts+1] = "</table>"
	parts[#parts+1] = "<p>新订阅: 名称 <input type='text' id='subn' size=10 placeholder='如 vip1'> URL <input type='text' id='subu' size=44 placeholder='https://...'> " ..
		"<button type='button' onclick=\"psubadd()\">添加并启用</button></p>"
	-- 站点槽位区
	parts[#parts+1] = "<h3>站点槽位（域名走指定节点；改绑/增删均热载零瞬断）</h3>"
	parts[#parts+1] = "<p><button type='button' onclick=\"postact({op:'subdelay',v:'site'})\">更新订阅并测速全部站点槽位</button> <span class='k'>节点全红先点这个（刷新订阅→重测各槽位）；绿标与节点组页共用一份数据</span></p>"
	parts[#parts+1] = "<table><tr><th>槽位</th><th>出口节点（[ ]为所属订阅）</th><th>绑定域名</th></tr>"
	local nm = nodemap()
	for _, i in ipairs(slot_list()) do
		local g = "pwsite_" .. i
		local en = slot_enabled(i)
		local q = api("GET", "/proxies/" .. g, nil, 6)
		local ctl = "<span style='color:red'>组不存在</span>"
		local sdm, sdts, sdstale
		if q and type(q.all) == "table" then
			sdm, sdts, sdstale = delay_map()
			local opts = {}
			for _, m2 in ipairs(q.all) do
				local tag = (m2 == "DIRECT") and "（直连）" or (nm[m2] and (" [" .. nm[m2] .. "]") or "")
				local sel = (m2 == q.now) and " selected" or ""
				local sty = ""
				if sdm then
					if sdm[m2] and sdm[m2] >= 0 then
						sty, tag = " style='color:green'", tag .. " ✔ " .. sdm[m2] .. "ms"
					else
						sty, tag = " style='color:#a00'", tag .. " ✘不通"
					end
				end
				opts[#opts+1] = "<option" .. sty .. " value='" .. esc(m2) .. "'" .. sel .. ">" .. esc(m2 .. tag) .. "</option>"
			end
			local sid = "ss" .. i
			ctl = "<select id='" .. sid .. "'>" .. table.concat(opts) .. "</select> " ..
				"<button type='button' onclick=\"psel('" .. sid .. "','pwsite_" .. i .. "')\">绑定</button> " ..
				"<button type='button' onclick=\"postact({op:'delay',group:'pwsite_" .. i .. "'})\">测速</button> " ..
				"<button type='button' style='color:#a00' onclick=\"postact({op:'slot_del',v:'" .. i .. "'})\">删槽</button> " ..
				"<br><span class='k'>当前: " .. esc(q.now or "-") .. " · 共 " .. #q.all .. " 节点" ..
				(sdm and ("（" .. os.date("%H:%M", sdts) .. " 测，绿✔=可用）") or (sdstale and "（绿标已过期，点「测速」重取）" or "")) .. "</span>"
		end
		local rows = {}
		for _, d in ipairs(site_domains(i)) do
			rows[#rows+1] = "<code>" .. esc(d) .. "</code> <button type='button' onclick=\"postact({op:'site_del',v:'" .. i .. "',dom:'" .. jsq(d) .. "'})\">删</button>"
		end
		if #rows == 0 then rows[1] = "<span class='k'>（未绑域名）</span>" end
		local iid = "in" .. i
		rows[#rows+1] = "<input type='text' id='" .. iid .. "' size=20 placeholder='example.com'> " ..
			"<button type='button' onclick=\"psite('" .. iid .. "'," .. i .. ")\">添加</button>"
		local enhtml = "<label><input type='checkbox'" .. (en and " checked" or "") ..
			" onclick=\"postact({op:'slot_en',v:'" .. i .. "',ck:this.checked?1:0})\"> 启用</label>" ..
			(en and "" or " <b style='color:#888'>停用中·域名走自动组</b>")
		parts[#parts+1] = "<tr><td><b>" .. g .. "</b><br>" .. enhtml .. "</td><td>" .. ctl .. "</td><td>" .. table.concat(rows, "<br>") .. "</td></tr>"
	end
	parts[#parts+1] = "</table>"
	parts[#parts+1] = "<p><button type='button' onclick=\"postact({op:'slot_add'})\">＋ 新增站点槽位（编号自动递增，上限20）</button></p>"
	parts[#parts+1] = "<p class='k'>域名按 DOMAIN-SUFFIX 匹配子域；添加即写入 config rules 标记块并热加载，实测立即生效不断流。删槽会连同该槽全部已绑域名一并移除。" ..
		"取消\"启用\"=块内域名改走自动组 pwautog（绑定与所选节点原样保留，重新勾选即恢复），同样热载零瞬断。</p>"
	page("站点绑定", table.concat(parts))
end

function page_ops()
	local parts = {}
	parts[#parts+1] = "<table>"
	local function row(k, v) parts[#parts+1] = "<tr><td class='k'>" .. k .. "</td><td>" .. v .. "</td></tr>" end
	local function badge(on, ontxt, offtxt, offcolor)
		return on and ("<b style='color:green'>" .. ontxt .. "</b>") or ("<b style='color:" .. (offcolor or "#b60") .. "'>" .. offtxt .. "</b>")
	end
	local opid = luci.util.trim(luci.util.exec("pgrep -f '[m]ihomo -d' | head -1") or "")
	local ocnt = tonumber(luci.util.trim(luci.util.exec("iptables -t nat -S PREROUTING 2>/dev/null | grep -c 'to-ports 7892\\|:7874'") or "0")) or 0
	local oman = luci.util.trim(luci.util.exec("test -f /tmp/pwmeta-wd.manual && echo 1") or "") == "1"
	row("当前状态", badge(opid ~= "", "内核运行中", "内核未运行") .. " ｜ " ..
		badge(ocnt >= 3, "全屋接管已开（" .. ocnt .. " 条规则）", "接管已关·纯直连", "#888") .. " ｜ " ..
		badge(not oman, "看门狗正常", "看门狗免战中（应急暂停）", "#888") ..
		" <button type='button' onclick='location.reload()' style='font-size:12px'>刷新状态</button>")
	row("更新订阅", "<button type='button' onclick=\"postact({op:'sub'})\">拉取全部订阅源</button> <span class='k'>约2-5s，节点集变化后 urltest 自动重选</span>")
	row("配置热加载", "<button type='button' onclick=\"postact({op:'reload'})\">PUT /configs</button> <span class='k'>改完 config.yaml 生效用；12-28 实测零瞬断（rules/组/订阅源变更即时生效，仅端口/allow-lan 等监听参数须走重启）</span>")
	row("重启 mihomo", "<button type='button' onclick=\"postact({op:'restart'})\">重启内核</button> <span class='k'>2-3s 瞬断；监听级参数(端口/allow-lan)只能走这里，热加载不重建监听</span>")
	row("透明接管", "<button type='button' onclick=\"postact({op:'takeover',v:'on'})\">开启全屋接管</button> " ..
		"<button type='button' onclick=\"postact({op:'takeover',v:'off'})\">关闭回纯直连</button>")
	row("应急暂停", "<button type='button' onclick=\"postact({op:'pause'})\">接管关+内核停（纯直连态）</button> " ..
		"<button type='button' onclick=\"postact({op:'resume'})\">恢复内核+接管</button> <span class='k'>铁律：停内核前必先关接管，本按钮已按序封装</span>")
	local ob1 = tonumber(luci.util.trim(luci.util.exec("ls /etc/rc.d/ 2>/dev/null | grep -c mihomo") or "0")) or 0
	local ob2 = tonumber(luci.util.trim(luci.util.exec("ls /etc/rc.d/ 2>/dev/null | grep -c pwmeta-lan") or "0")) or 0
	row("开机自启", badge(ob1 >= 1, "内核自启:开", "内核自启:关(持久关态)") .. " ｜ " ..
		badge(ob2 >= 1, "接管自启:开", "接管自启:关") .. "<br>" ..
		"<button type='button' onclick=\"postact({op:'boot',v:'off'})\">持久关（纯直连+重启不恢复）</button> " ..
		"<button type='button' onclick=\"postact({op:'boot',v:'on'})\">持久开（恢复自启+接管）</button> " ..
		"<span class='k'>关=在应急暂停基础上再禁用自启，看门狗同步静默；开=恢复默认全自动</span>")
	local ovr = luci.util.trim(nixio.fs.readfile(verfile) or "")
	local osha, over = ovr:match("^(%x+)%s+(.+)$")
	if ovr == "" then
		ovr = "未记录(旧版部署)"
	elseif over then
		ovr = over .. "（" .. osha:sub(1, 8) .. "）"
	elseif #ovr == 40 then
		ovr = ovr:sub(1, 12) .. "…"
	end
	row("在线更新", "当前版本: <b>" .. esc(ovr) .. "</b>（源 github.com/" .. repo .. " main，只更脚本/面板，config/订阅/内核不动）<br>" ..
		"<button type='button' onclick=\"postact({op:'updchk'})\">检查更新</button> " ..
		"<button type='button' onclick=\"postact({op:'upddo'})\">立即更新</button> " ..
		"<span class='k'>流程：定 sha 拉包→语法校验→备份→原子替换→失败整体回滚→成功清下载包。更新后刷新本页生效，无需重启内核</span>")
	row("清理日志", "<button type='button' onclick=\"postact({op:'logclear'})\">清空 logread</button>")
	row("出口诊断", "<button type='button' onclick=\"postact({op:'diag'})\">执行诊断</button> " ..
		"<button type='button' onclick=\"postact({op:'diagclean'})\">清除结果</button> " ..
		"<span class='k'>只读采集约20-40秒：路由/DNS/直连分栈探测/接管规则/日志/看门狗，报告附于本页下方，点「复制报告全文」粘贴回传即可远程定位</span>")
	parts[#parts+1] = "</table>"
	local dgs = nixio.fs.readfile(diagout) or ""
	if dgs ~= "" then
		parts[#parts+1] = "<p><button type='button' onclick=\"cp(document.getElementById('pwmdg'))\">复制报告全文</button> <span class='k'>复制后直接粘贴发回即可，无需截图</span></p>"
		parts[#parts+1] = "<pre id='pwmdg' data-v='" .. esc(dgs) .. "' style='white-space:pre-wrap;word-break:break-all;background:#10141a;color:#9fd0a8;padding:8px;border-radius:4px;font-size:12px'>" .. esc(dgs) .. "</pre>"
	end
	page("操作", table.concat(parts))
end

function page_log()
	local out = luci.util.exec("logread 2>/dev/null | grep ' mihomo\\[' | tail -150") or ""
	if out == "" then out = "（无 mihomo 日志：内核未跑或 logd 已轮转）" end
	page("日志（最近150行）", "<pre>" .. esc(out) .. "</pre><button type='button' onclick='location.reload()'>刷新</button>")
end

function act()
	local http = require "luci.http"
	http.prepare_content("application/json")
	if (http.formvalue("token") or "") ~= token() then
		http.write('{"ok":false,"err":"token 失效，刷新页面重试"}')
		return
	end
	local op = http.formvalue("op") or ""
	-- 写类操作串行锁:并发双开面板时 config 写/热载互斥(mkdir 原子锁,时间戳超 180s 视为持有者已死自动接管)
	local wops = {subadd=true, subdel=true, subtoggle=true, site_add=true,
		site_del=true, slot_add=true, slot_del=true, slot_en=true, updchk=true, upddo=true}
	local wl = wops[op]
	if wl then
		local got = false
		for _ = 1, 30 do
			if os.execute("mkdir /tmp/pwmeta-act.d 2>/dev/null") == 0 then
				got = true
				break
			end
			local ts = tonumber(luci.util.trim(luci.util.exec("cat /tmp/pwmeta-act.d/ts 2>/dev/null") or "")) or 0
			if ts > 0 and os.time() - ts > 180 then
				os.execute("rm -rf /tmp/pwmeta-act.d")
			end
			-- BusyBox sleep 不支持小数
			os.execute("sleep 1")
		end
		if not got then
			http.write('{"ok":false,"err":"另一写操作进行中，请稍候重试"}')
			return
		end
		os.execute("date +%s > /tmp/pwmeta-act.d/ts")
	end
	if op == "select" then
		local g = safe(http.formvalue("group"))
		local nd = tostring(http.formvalue("node") or ""):gsub("[<>&%z]", "")
		local body
		local cj = cjson()
		if cj then
			body = cj.encode({ name = nd })
		else
			body = '{"name":"' .. nd:gsub('["\\]', "") .. '"}'
		end
		local d, raw = api("PUT", "/proxies/" .. g, body, 8)
		-- 不信任 204 空 body（curl 失败/超时同样空 body）：GET 回读 now 事后验
		local q = api("GET", "/proxies/" .. g, nil, 6)
		if q and q.now == nd then
			http.write('{"ok":true,"out":"已切换 ' .. jstr(g) .. " -> " .. jstr(nd) .. '（热切零瞬断）"}')
		else
			http.write('{"ok":false,"err":"' .. jstr((raw or ""):sub(1, 200)) .. ' | now=' .. jstr(q and q.now or "?") .. '"}')
		end
	elseif op == "delay" then
		local g = safe(http.formvalue("group"))
		-- v1.19 注意:/proxies/{组}/delay 只测当前节点且单节点未实例化会 404;
		-- 老接口 GET /group/{组}/delay 才是全组成员并行探测(返回 节点->ms)
		local p = api("GET", "/proxies/" .. g, nil, 6)
		local total = p and type(p.all) == "table" and #p.all or 0
		local d = api("GET", "/group/" .. g .. "/delay?timeout=3000&url=https://www.google.com/generate_204", nil, 60)
		if type(d) == "table" then
			cache_update(p and p.all, d)
		end
		local min, max, sum, ok = nil, nil, 0, 0
		if d then
			for _, v in pairs(d) do
				if type(v) == "number" and v >= 0 then
					sum = sum + v; ok = ok + 1
					if not min or v < min then min = v end
					if not max or v > max then max = v end
				end
			end
		end
		if ok == 0 then
			http.write('{"ok":false,"err":"测速无结果（组名或内核问题）"}')
		else
			http.write('{"ok":true,"out":"' .. jstr(g) .. '：' .. (total > ok and total or ok) ..
				" 节点 最快 " .. min .. "ms / 最慢 " .. max ..
				"ms / 均 " .. math.floor(sum / ok) .. "ms / 失联 " .. ((total > ok and total - ok) or 0) .. '"}')
		end
	elseif op == "sub" then
		local msgs = {}
		for _, p in ipairs(providers()) do
			-- 204 空 body，api 解析必误判 FAIL；写接口一律用状态码
			local code = apic("PUT", "/providers/proxies/" .. safe(p), nil, 60)
			msgs[#msgs+1] = p .. ((code == "204" or code == "200") and " ok" or " FAIL(" .. code .. ")")
		end
		if #msgs == 0 then msgs[1] = "无订阅源" end
		http.write('{"ok":true,"out":"' .. jstr(table.concat(msgs, ", ")) .. '"}')
	elseif op == "subdelay" then
		local msgs = {}
		for _, p in ipairs(providers()) do
			local code = apic("PUT", "/providers/proxies/" .. safe(p), nil, 60)
			msgs[#msgs+1] = p .. ((code == "204" or code == "200") and "已刷新" or "FAIL(" .. code .. ")")
		end
		local which = http.formvalue("v")
		local dd = api("GET", "/proxies", nil, 10)
		local gs = {}
		if dd and dd.proxies then
			for n, v2 in pairs(dd.proxies) do
				if v2.all and (v2.type == "Selector" or v2.type == "URLTest" or v2.type == "Fallback" or v2.type == "LoadBalance") then
					if which == "site" then
						if n:match("^pwsite_%d+$") then gs[#gs+1] = n end
					elseif #gs < 8 then
						gs[#gs+1] = n
					end
				end
			end
		end
		table.sort(gs)
		local okg, failg = 0, 0
		for _, g in ipairs(gs) do
			local p = api("GET", "/proxies/" .. g, nil, 6)
			local d = api("GET", "/group/" .. g .. "/delay?timeout=3000&url=https://www.google.com/generate_204", nil, 45)
			if type(d) == "table" then
				okg = okg + 1
				cache_update(p and p.all, d)
			else
				failg = failg + 1
			end
		end
		http.write('{"ok":true,"out":"' .. jstr(table.concat(msgs, ", ")) .. "；已测 " .. okg .. " 组" ..
			(failg > 0 and "，失败 " .. failg .. " 组" or "") .. '（刷新本页看绿标）"}')
	elseif op == "reload" then
		local code = apic("PUT", "/configs?path=" .. cfgfile, "{}", 15)
		http.write(yesno(code == "204" or code == "200",
			'{"ok":true,"out":"已热加载（12-28 实测零瞬断，rules/组结构变更即时生效）"}',
			'{"ok":false,"err":"PUT /configs 返回 HTTP ' .. jstr(code) .. '"}'))
	elseif op == "restart" then
		luci.util.exec("nohup sh -c 'sleep 1; /etc/init.d/mihomo restart' >/dev/null 2>&1 &")
		http.write('{"ok":true,"out":"重启已排程（2-3s瞬断，procd 拉起）"}')
	elseif op == "takeover" then
		local v = http.formvalue("v") == "on" and "on" or "off"
		local out = luci.util.exec("rm -f /tmp/pwmeta-wd.manual; sh " .. lan .. " " .. v .. " 2>&1; conntrack -F 2>/dev/null") or ""
		http.write('{"ok":true,"out":"' .. jstr(out) .. '"}')
	elseif op == "boot" then
		local v = http.formvalue("v") == "on" and "on" or "off"
		if v == "off" then
			local out = luci.util.exec("echo 1 > /tmp/pwmeta-wd.manual; sh " .. lan .. " off 2>&1; conntrack -F 2>&1; /etc/init.d/mihomo stop 2>&1; /etc/init.d/mihomo disable 2>&1; /etc/init.d/pwmeta-lan disable 2>&1") or ""
			http.write('{"ok":true,"out":"已持久关：纯直连+禁用自启，重启后不恢复。' .. jstr(out) .. '"}')
		else
			luci.util.exec("/etc/init.d/mihomo enable 2>&1; /etc/init.d/pwmeta-lan enable 2>&1; /etc/init.d/mihomo start 2>&1; sleep 3; sh " .. lan .. " on >/dev/null 2>&1; conntrack -F 2>/dev/null; rm -f /tmp/pwmeta-wd.manual")
			http.write('{"ok":true,"out":"已持久开：自启+内核+全屋接管全部恢复"}')
		end
	elseif op == "pause" then
		-- 先立看门狗免战牌，再按铁律 off->stop（否则 wd 会把"应急暂停"判成故障拉活）
		local out = luci.util.exec("echo 1 > /tmp/pwmeta-wd.manual; sh " .. lan .. " off 2>&1; conntrack -F 2>&1; /etc/init.d/mihomo stop 2>&1") or ""
		http.write('{"ok":true,"out":"已回纯直连+内核停（看门狗已挂起）：' .. jstr(out) .. '"}')
	elseif op == "resume" then
		luci.util.exec("/etc/init.d/mihomo start 2>&1; sleep 3; sh " .. lan .. " on >/dev/null 2>&1; conntrack -F 2>/dev/null; rm -f /tmp/pwmeta-wd.manual")
		http.write('{"ok":true,"out":"内核已拉起+接管开启（看门狗恢复）"}')
	elseif op == "logclear" then
		luci.util.exec("logread -c 2>/dev/null")
		http.write('{"ok":true,"out":"logread 已清（全系统，不止 mihomo）"}')
	elseif op == "diag" then
		if nixio.fs.access(diag) then
			local t0 = os.time()
			luci.util.exec("sh " .. diag .. " >" .. diagout .. " 2>&1")
			http.write('{"ok":true,"out":"诊断完成（' .. (os.time() - t0) .. 's），报告见本页下方，可整页截图回传"}')
		else
			http.write('{"ok":false,"err":"诊断脚本缺失（/root/pwmeta-diag.sh）：请先在上方在线更新到 v1.0.6"}')
		end
	elseif op == "diagclean" then
		os.remove(diagout)
		http.write('{"ok":true,"out":"诊断结果已清除"}')
	elseif op == "subtoggle" then
		local p = safe(http.formvalue("p"))
		local uses = read_uses()
		local setA = uses.pwautog or {}
		local setS = site_uses(uses)
		local set = http.formvalue("t") == "A" and setA or setS
		local col = set == setA and "自动组" or "站点组"
		local err = nil
		if http.formvalue("v") == "1" then
			set[p] = true
		elseif not set[p] then
			err = "该源在" .. col .. "本就未启用"
		elseif setcnt(set) <= 1 then
			err = col .. "至少保留一个启用源"
		else
			set[p] = nil
		end
		if err then
			http.write('{"ok":false,"err":"' .. jstr(err) .. '"}')
		else
			local okm, msg = use_apply(setA, setS)
			http.write('{"ok":' .. yesno(okm, "true", "false") .. ',"out":"' .. jstr(msg) .. '"}')
		end
	elseif op == "subadd" then
		local name = tostring(http.formvalue("name") or ""):gsub("[^A-Za-z0-9_%-]", "")
		local url = tostring(http.formvalue("url") or ""):gsub("[^%w%p]", ""):gsub("[\"'\\%z]", "")
		if #name < 2 or #name > 20 then
			http.write('{"ok":false,"err":"名称须2-20位字母数字_-"}')
		elseif not url:match("^https?://[%w%.:%-]+") then
			http.write('{"ok":false,"err":"URL 须 http(s):// 开头"}')
		elseif luci.util.trim(luci.util.exec("grep -c '^  " .. name .. ":$' " .. cfgfile) or "0") ~= "0" then
			http.write('{"ok":false,"err":"名称已存在"}')
		else
			local bak = "/etc/mihomo/backup/cfg.pre-subadd"
			luci.util.exec("mkdir -p /etc/mihomo/backup && cp " .. cfgfile .. " " .. bak)
			-- BusyBox sed 的 a 不支持多行:用 lua 直接写文件插到 proxy-providers: 行后
			local sec = table.concat({
				"  ", name, ":\n",
				"    type: http\n",
				"    url: ", url, "\n",
				"    interval: 21600\n",
				'    exclude-filter: "', "续费|更新订阅|^剩余|^", name, '$"\n',
				"    path: ./providers/", name, ".yaml\n",
				"    health-check:\n",
				"      enable: false\n",
				"      url: https://www.gstatic.com/generate_204\n",
				"      interval: 300\n",
				"      lazy: false\n" })
			local f = io.open(cfgfile, "r")
			local lines = f and f:read("*a") or ""
			if f then f:close() end
			-- 注意取第二返回值(结束索引)：插到"proxy-providers:\n"整行之后。
			-- 历史坑(65731a4 起)：曾误用起始索引，sec 插在 'p' 与 'roxy' 之间，必回滚
			local _, pos = lines:find("proxy-providers:\n", 1, true)
			local chk = ""
			if pos and write_cfg(lines:sub(1, pos) .. sec .. lines:sub(pos + 1)) then
				chk = luci.util.exec("mihomo -d /etc/mihomo -t 2>&1") or ""
			end
			if not chk:match("test is successful") then
				luci.util.exec("cp " .. bak .. " " .. cfgfile)
				http.write('{"ok":false,"err":"写入后校验失败已回滚（检查URL格式）"}')
			else
				local uses = read_uses()
				local setA = uses.pwautog or {}
				local setS = site_uses(uses)
				setA[name] = true
				setS[name] = true
				local okm, msg = use_apply(setA, setS)
				if okm then
					apic("PUT", "/providers/proxies/" .. name, nil, 30)
					http.write('{"ok":true,"out":"已添加 ' .. jstr(name) .. ' 并拉取。' .. jstr(msg) .. '"}')
				else
					http.write('{"ok":true,"out":"源已加入配置，但启用失败: ' .. jstr(msg) .. '"}')
				end
			end
		end
	elseif op == "subdel" then
		local p = safe(http.formvalue("p"))
		if luci.util.trim(luci.util.exec("grep -c '^  " .. p .. ":$' " .. cfgfile) or "0") == "0" then
			http.write('{"ok":false,"err":"源不存在"}')
		else
			local bak = "/etc/mihomo/backup/cfg.pre-subdel"
			luci.util.exec("mkdir -p /etc/mihomo/backup && cp " .. cfgfile .. " " .. bak)
			-- 删 provider 段(key行起,至下一2空格缩进key)
			luci.util.exec("awk -v n='" .. p .. "' '$0==\"  \"n\":\"{skip=1;next} skip && /^  [A-Za-z0-9_%-]+:$/{skip=0} skip && /^proxy-groups:|^rules:/{skip=0} skip{next} {print}' " .. cfgfile .. " > /tmp/cfg.tmp && mv /tmp/cfg.tmp " .. cfgfile)
			local uses = read_uses()
			local setA = uses.pwautog or {}
			local setS = site_uses(uses)
			setA[p] = nil
			setS[p] = nil
			local okm, msg = use_apply(setA, setS)
			if okm then
				luci.util.exec("rm -f /etc/mihomo/providers/" .. p .. ".yaml")
				http.write('{"ok":true,"out":"已删除源 ' .. jstr(p) .. '。' .. jstr(msg) .. '"}')
			else
				luci.util.exec("cp " .. bak .. " " .. cfgfile)
				apic("PUT", "/configs?path=" .. cfgfile, "{}", 20)
				http.write('{"ok":false,"err":"删除后启用失败已整体回滚: ' .. jstr(msg) .. '"}')
			end
		end
	elseif op == "site_add" then
		local i = tonumber(http.formvalue("v")) or 0
		local dom = tostring(http.formvalue("dom") or ""):lower():gsub("[^a-z0-9%.%-]", ""):gsub("^[%.]+", ""):gsub("[%.]+$", "")
		if i < 1 or i > 20 or i ~= math.floor(i) then
			http.write('{"ok":false,"err":"槽位号须1-20整数"}')
		elseif luci.util.trim(luci.util.exec("grep -c '# BEGIN pwsite_" .. i .. "$' " .. cfgfile) or "0") == "0" then
			http.write('{"ok":false,"err":"槽位不存在"}')
		elseif #dom < 4 or not dom:match("^[a-z0-9][a-z0-9%.%-]*%.[a-z][a-z0-9]+$") then
			http.write('{"ok":false,"err":"域名格式不合法(如 example.com)"}')
		elseif tonumber(luci.util.exec("sed -n '/# BEGIN pwsite_" .. i .. "$/,/# END pwsite_" .. i .. "$/p' " .. cfgfile ..
			" 2>/dev/null | grep -c 'DOMAIN-SUFFIX," .. dom .. ",") or 0) ~= 0 then
			http.write('{"ok":false,"err":"该槽位已存在此域名"}')
		else
			local tgt = slot_enabled(i) and ("pwsite_" .. i) or "pwautog"
			luci.util.exec("sed -i '/# END pwsite_" .. i .. "$/i\\  - DOMAIN-SUFFIX," .. dom .. "," .. tgt .. "' " .. cfgfile)
			local code = apic("PUT", "/configs?path=" .. cfgfile, "{}", 15)
			if code == "204" or code == "200" then
				http.write('{"ok":true,"out":"已添加 ' .. jstr(dom) .. ' -> ' .. jstr(tgt) .. '（热载即时生效）"}')
			else
				luci.util.exec("sed -i '/DOMAIN-SUFFIX," .. dom .. "," .. tgt .. "$/d' " .. cfgfile)
				apic("PUT", "/configs?path=" .. cfgfile, "{}", 15)
				http.write('{"ok":false,"err":"热加载失败 HTTP ' .. jstr(code) .. '，已撤销该行"}')
			end
		end
	elseif op == "site_del" then
		local i = tonumber(http.formvalue("v")) or 0
		local dom = tostring(http.formvalue("dom") or ""):lower():gsub("[^a-z0-9%.%-]", "")
		if i < 1 or i > 20 or i ~= math.floor(i) or dom == "" then
			http.write('{"ok":false,"err":"参数不合法"}')
		elseif luci.util.trim(luci.util.exec("grep -c '# BEGIN pwsite_" .. i .. "$' " .. cfgfile) or "0") == "0" then
			http.write('{"ok":false,"err":"槽位不存在"}')
		else
			local tgt = slot_enabled(i) and ("pwsite_" .. i) or "pwautog"
			luci.util.exec("sed -i '/DOMAIN-SUFFIX," .. dom .. "," .. tgt .. "$/d' " .. cfgfile)
			local code = apic("PUT", "/configs?path=" .. cfgfile, "{}", 15)
			http.write(yesno(code == "204" or code == "200",
				'{"ok":true,"out":"已移除 ' .. jstr(dom) .. '"}',
				'{"ok":false,"err":"热加载失败 HTTP ' .. jstr(code) .. '"}'))
		end
	elseif op == "slot_add" then
		local sl = slot_list()
		local n = (#sl > 0 and sl[#sl] or 0) + 1
		if n > 20 then
			http.write('{"ok":false,"err":"槽位已达上限20"}')
		else
			local bak = "/etc/mihomo/backup/cfg.pre-slot"
			luci.util.exec("mkdir -p /etc/mihomo/backup && cp " .. cfgfile .. " " .. bak)
			local setS = site_uses(read_uses())
			if next(setS) == nil then
				setS = {}
				for _, p in ipairs(providers()) do setS[p] = true end
			end
			if not slot_write(n, setS) then
				luci.util.exec("cp " .. bak .. " " .. cfgfile)
				http.write('{"ok":false,"err":"未找到插入点，已回滚"}')
			else
				local chk = luci.util.exec("mihomo -d /etc/mihomo -t 2>&1") or ""
				local code = chk:match("test is successful") and apic("PUT", "/configs?path=" .. cfgfile, "{}", 20) or "test-fail"
				if code == "204" or code == "200" then
					http.write('{"ok":true,"out":"已建槽 pwsite_' .. n .. '（热载零瞬断；选节点绑定、加域名即走该槽出口）"}')
				else
					luci.util.exec("cp " .. bak .. " " .. cfgfile)
					apic("PUT", "/configs?path=" .. cfgfile, "{}", 20)
					http.write('{"ok":false,"err":"校验或热载失败(' .. jstr(code) .. ')，已回滚"}')
				end
			end
		end
	elseif op == "slot_del" then
		local i = tonumber(http.formvalue("v")) or 0
		if i < 1 or i > 20 or i ~= math.floor(i) or
			luci.util.trim(luci.util.exec("grep -c '# BEGIN pwsite_" .. i .. "$' " .. cfgfile) or "0") == "0" then
			http.write('{"ok":false,"err":"槽位不存在"}')
		else
			local bak = "/etc/mihomo/backup/cfg.pre-slot"
			luci.util.exec("mkdir -p /etc/mihomo/backup && cp " .. cfgfile .. " " .. bak)
			if not slot_del_write(i) then
				luci.util.exec("cp " .. bak .. " " .. cfgfile)
				http.write('{"ok":false,"err":"改写失败，已回滚"}')
			else
				local chk = luci.util.exec("mihomo -d /etc/mihomo -t 2>&1") or ""
				local code = chk:match("test is successful") and apic("PUT", "/configs?path=" .. cfgfile, "{}", 20) or "test-fail"
				if code == "204" or code == "200" then
					http.write('{"ok":true,"out":"已删槽 pwsite_' .. i .. ' 及其全部域名（热载零瞬断）"}')
				else
					luci.util.exec("cp " .. bak .. " " .. cfgfile)
					apic("PUT", "/configs?path=" .. cfgfile, "{}", 20)
					http.write('{"ok":false,"err":"校验或热载失败(' .. jstr(code) .. ')，已回滚"}')
				end
			end
		end
	elseif op == "slot_en" then
		local i = tonumber(http.formvalue("v")) or 0
		local ck = http.formvalue("ck") == "1"
		if i < 1 or i > 20 or i ~= math.floor(i) or
			luci.util.trim(luci.util.exec("grep -c '# BEGIN pwsite_" .. i .. "$' " .. cfgfile) or "0") == "0" then
			http.write('{"ok":false,"err":"槽位不存在"}')
		else
			local bak = "/etc/mihomo/backup/cfg.pre-sloten"
			luci.util.exec("mkdir -p /etc/mihomo/backup && cp " .. cfgfile .. " " .. bak)
			local from = ck and "pwautog" or ("pwsite_" .. i)
			local to = ck and ("pwsite_" .. i) or "pwautog"
			luci.util.exec("sed -i '/# BEGIN pwsite_" .. i .. "$/,/# END pwsite_" .. i .. "$/s/," .. from .. "$/," .. to .. "/' " .. cfgfile)
			local chk = luci.util.exec("mihomo -d /etc/mihomo -t 2>&1") or ""
			local code = chk:match("test is successful") and apic("PUT", "/configs?path=" .. cfgfile, "{}", 20) or "test-fail"
			if code == "204" or code == "200" then
				http.write('{"ok":true,"out":"' .. (ck and "已启用：本槽域名恢复走绑定节点" or "已停用：绑定保留，域名改走自动组 pwautog") .. '（热载零瞬断）"}')
			else
				luci.util.exec("cp " .. bak .. " " .. cfgfile)
				apic("PUT", "/configs?path=" .. cfgfile, "{}", 20)
				http.write('{"ok":false,"err":"校验或热载失败(' .. jstr(code) .. ')，已回滚"}')
			end
		end
	elseif op == "updchk" then
		local sha, err = latest_sha()
		if not sha then
			http.write('{"ok":false,"err":"' .. jstr(err) .. '"}')
		else
			-- 快比：清单带 md5 列时只拉清单+本地对拍，不下载文件（检查更新 36s→几秒）
			local names, files, e2, fast, dels = {}, nil, "拉 update.map 失败", false, {}
			if wfetch("https://cdn.jsdelivr.net/gh/" .. repo .. "@" .. sha .. "/update.map", upddir .. "/update.map", 20) then
				files, dels = parse_map(upddir .. "/update.map")
				if files and #files > 0 then
					fast = true
					for _, it in ipairs(files) do
						if not it.md5 then fast = false break end
					end
					if fast then
						for _, it in ipairs(files) do
							if fmd5(it.dest) ~= it.md5 then names[#names+1] = it.src end
						end
					end
				end
			end
			if not fast then
				files, dels = dl_files(sha)
				if files then
					for _, it in ipairs(files) do
						if fmd5(upddir .. "/" .. it.src) ~= fmd5(it.dest) then names[#names+1] = it.src end
					end
				end
			end
			if files then
				for _, d in ipairs(dels or {}) do
					if nixio.fs.access(d) then names[#names+1] = "退役:" .. d end
				end
			end
			if not files then
				luci.util.exec("rm -rf " .. upddir)
				http.write('{"ok":false,"err":"' .. jstr(e2) .. '"}')
			else
				local nver = repo_ver(sha)
				luci.util.exec("rm -rf " .. upddir)
				local cur = luci.util.trim(nixio.fs.readfile(verfile) or "")
				local csha, cver = cur:match("^(%x+)%s+(.+)$")
				local curtxt = cver and (cver .. " " .. csha:sub(1, 12)) or (cur ~= "" and cur:sub(1, 12) or "未记录")
				local head = "最新 " .. (nver ~= "" and nver .. " " or "") .. sha:sub(1, 12) .. "，当前 " .. curtxt .. "："
				if #names == 0 then
					http.write('{"ok":true,"out":"' .. jstr(head .. "线上文件内容一致，无需更新") .. '"}')
				else
					http.write('{"ok":true,"out":"' .. jstr(head .. "变更 " .. #names .. " 个文件: " .. table.concat(names, ", ") .. "。点\"立即更新\"执行") .. '"}')
				end
			end
		end
	elseif op == "upddo" then
		local sha, err = latest_sha()
		local outmsg, errmsg = nil, err
		if sha then
			local files, dels = dl_files(sha)
			local nver = files and repo_ver(sha) or ""
			local vtxt = (nver ~= "" and nver .. " " or "") .. sha:sub(1, 12)
			local vfull = sha .. (nver ~= "" and " " .. nver or "")
			if not files then
				errmsg = "拉取更新包失败"
			else
				local changed = {}
				for _, it in ipairs(files) do
					if fmd5(upddir .. "/" .. it.src) ~= fmd5(it.dest) then changed[#changed+1] = it end
				end
				-- v1.0.5: 退役行清理——仅在成功段执行；本轮不备份删除件（退役即永久移除）
				local dp = {}
				for _, d in ipairs(dels or {}) do
					if nixio.fs.access(d) then dp[#dp+1] = d end
				end
				if #changed == 0 and #dp == 0 then
					nixio.fs.writefile(verfile, vfull)
					outmsg = "线上文件已是最新(" .. vtxt .. ")，仅补记版本号"
				else
					local bad = nil
					for _, it in ipairs(changed) do
						if not check_file(it) then bad = it.src break end
					end
					if bad then
						errmsg = "语法校验未通过：" .. bad .. "，未改动任何线上文件"
					else
						local bk = "/etc/mihomo/backup/upd-" .. os.date("%Y%m%d-%H%M%S")
						luci.util.exec("mkdir -p " .. bk .. " && ls -dt /etc/mihomo/backup/upd-* 2>/dev/null | tail -n +4 | xargs rm -rf 2>/dev/null")
						for _, it in ipairs(changed) do
							if nixio.fs.access(it.dest) then
								luci.util.exec("cp -p '" .. it.dest .. "' '" .. bk .. "/" .. it.src .. "'")
							end
						end
						local installed, failit = {}, nil
						for _, it in ipairs(changed) do
							local src = upddir .. "/" .. it.src
							local tmp = it.dest .. ".pwmupd"
							local got = luci.util.trim(luci.util.exec("mkdir -p $(dirname '" .. it.dest .. "') && cp '" .. src .. "' '" .. tmp .. "' && chmod " .. it.mode .. " '" .. tmp .. "' && mv -f '" .. tmp .. "' '" .. it.dest .. "' && md5sum '" .. it.dest .. "' | cut -d' ' -f1") or "")
							if got == fmd5(src) then
								installed[#installed+1] = it
							else
								failit = it
								break
							end
						end
						if failit then
							-- 整体回滚：有备份还原、新装删除；含失败件本身(若其 mv 已落位则一并还原)
							installed[#installed+1] = failit
							for _, it in ipairs(installed) do
								if nixio.fs.access(bk .. "/" .. it.src) then
									luci.util.exec("cp -f '" .. bk .. "/" .. it.src .. "' '" .. it.dest .. "'")
								else
									luci.util.exec("rm -f '" .. it.dest .. "'")
								end
							end
							luci.util.exec("rm -f '" .. failit.dest .. ".pwmupd'")
							errmsg = "安装失败(" .. failit.src .. ")，已整体恢复更新前状态，可继续使用；备份留存 " .. bk
						else
							local ns = {}
							for _, it in ipairs(changed) do ns[#ns+1] = it.src end
							local cn = 0
							for _, d in ipairs(dp) do
								luci.util.exec("rm -f '" .. d .. "'")
								cn = cn + 1
							end
							nixio.fs.writefile(verfile, vfull)
							luci.util.exec("rm -f /tmp/luci-indexcache*")
							outmsg = #changed > 0 and ("已更新 " .. #changed .. " 个文件 -> " .. vtxt .. "（" .. table.concat(ns, ", ") .. "）") or ("文件已是最新(" .. vtxt .. ")")
							if cn > 0 then outmsg = outmsg .. "；清理退役文件 " .. cn .. " 个" end
							outmsg = outmsg .. "。刷新本页生效，内核无需重启；备份 " .. bk
						end
					end
				end
				luci.util.exec("rm -rf " .. upddir)
			end
		end
		if outmsg then
			http.write('{"ok":true,"out":"' .. jstr(outmsg) .. '"}')
		else
			http.write('{"ok":false,"err":"' .. jstr(errmsg or "更新失败") .. '"}')
		end
	else
		http.write('{"ok":false,"err":"unknown op"}')
	end
	if wl then os.execute("rm -rf /tmp/pwmeta-act.d") end
end
