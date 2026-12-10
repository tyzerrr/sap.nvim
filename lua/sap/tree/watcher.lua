local M = {}

local uv = vim.uv or vim.loop

---@class SapWatcher
---@field handles table<string, uv.uv_fs_event_t>
---@field pending_dirs table<string, boolean>
---@field timer? uv.uv_timer_t
---@field debounce_ms integer
---@field on_change fun(dirs: string[])
---@field stopped boolean
local Watcher = {}
Watcher.__index = Watcher

---@param on_change fun(dirs: string[])
---@param opts? { debounce_ms?: integer }
---@return SapWatcher
function M.new(on_change, opts)
	return setmetatable({
		handles = {},
		pending_dirs = {},
		timer = uv.new_timer(),
		debounce_ms = opts and opts.debounce_ms or 120,
		on_change = on_change,
		stopped = false,
	}, Watcher)
end

---@param dir string
function Watcher:_schedule_notify(dir)
	if self.stopped or not self.timer then
		return
	end
	self.pending_dirs[dir] = true
	self.timer:stop()
	self.timer:start(self.debounce_ms, 0, function()
		if self.stopped then
			return
		end
		local dirs = {}
		for d in pairs(self.pending_dirs) do
			dirs[#dirs + 1] = d
		end
		self.pending_dirs = {}
		vim.schedule(function()
			if not self.stopped and #dirs > 0 then
				self.on_change(dirs)
			end
		end)
	end)
end

--- 展開中ディレクトリの集合に fs_event 監視対象を同期させる。
--- macOS/Linux 間で recursive 対応が異なるため、展開中ディレクトリ単位で非再帰監視を行う。
---@param dir_paths string[]
function Watcher:sync(dir_paths)
	if self.stopped then
		return
	end
	local wanted = {}
	for _, p in ipairs(dir_paths) do
		wanted[p] = true
	end

	-- 閉じたディレクトリの監視を解除
	for p, handle in pairs(self.handles) do
		if not wanted[p] then
			pcall(function()
				handle:stop()
				if not handle:is_closing() then
					handle:close()
				end
			end)
			self.handles[p] = nil
		end
	end

	-- 新たに開かれたディレクトリを監視開始
	for p in pairs(wanted) do
		if not self.handles[p] then
			local handle = uv.new_fs_event()
			if handle then
				local ok, start_res = pcall(handle.start, handle, p, {}, function(err)
					if err or self.stopped then
						return
					end
					self:_schedule_notify(p)
				end)
				if ok and start_res ~= nil then
					self.handles[p] = handle
				else
					pcall(function()
						if not handle:is_closing() then
							handle:close()
						end
					end)
				end
			end
		end
	end
end

--- すべての fs_event とデバウンスタイマーを確実に解放する。
function Watcher:stop()
	self.stopped = true
	self.pending_dirs = {}
	if self.timer then
		pcall(function()
			self.timer:stop()
			if not self.timer:is_closing() then
				self.timer:close()
			end
		end)
		self.timer = nil
	end
	for p, handle in pairs(self.handles) do
		pcall(function()
			handle:stop()
			if not handle:is_closing() then
				handle:close()
			end
		end)
		self.handles[p] = nil
	end
end

return M
