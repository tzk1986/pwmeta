-- 干跑:对 /tmp/cfg.slot-test 验证 slot_write/slot_del_write(与 controller 同逻辑)
local cfgfile = "/tmp/cfg.slot-test"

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
	local f = io.open(cfgfile, "w")
	f:write(table.concat(out, "\n") .. "\n")
	f:close()
	return true
end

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
	local f = io.open(cfgfile, "w")
	f:write(table.concat(out, "\n") .. "\n")
	f:close()
	return true
end

print("add4=", slot_write(4, { yundun = true, trojan = true }))
print("del2=", slot_del_write(2))
-- 回读确认:应有 pwsite_4 组+块、无 pwsite_2、组数与槽块配对
local g, b = 0, 0
for l in io.lines(cfgfile) do
	if l:match("^  %-% name: pwsite_") then g = g + 1 end
	if l:match("^  # BEGIN pwsite_") then b = b + 1 end
end
print("groups=", g, "blocks=", b)
