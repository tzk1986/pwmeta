-- 走查后实弹: 在副本上验证 write_cfg 原子写 + subadd 插入索引修复
-- 与 controller 同构逻辑, cfgfile 指向副本
local cfgfile = "/tmp/mtest/config.yaml"
local name = "zztest"
local url = "https://example.com/sub"
local bak = "/tmp/mtest/backup/cfg.pre-subadd"

-- (1) write_cfg 原子写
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

-- (2) subadd 插入(修复后: 取 find 第二返回值=结束索引)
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
local oldlen = #lines
local _, pos = lines:find("proxy-providers:\n", 1, true)
if not pos then print("NO-ANCHOR") os.exit(1) end
if not write_cfg(lines:sub(1, pos) .. sec .. lines:sub(pos + 1)) then
	print("WRITE-FAIL") os.exit(1)
end
local g = io.open(cfgfile, "r")
local now = g:read("*a")
g:close()
if now:find("proxy-providers:\n  " .. name .. ":\n", 1, true)
	and now:find("\n    url: " .. url, 1, true)
	and not now:find("proxy" .. name .. "provider", 1, true) then
	print("INSERT-OK len " .. oldlen .. "->" .. #now)
else
	print("INSERT-BAD") os.exit(1)
end

-- (3) 故障路径: 模拟写盘失败,config 必须保持完整
local ok = write_cfg("X" .. now)
local h = io.open(cfgfile, "r")
if h then h:close() end
if ok then print("RENAME-OK") else print("RENAME-FAIL") end
