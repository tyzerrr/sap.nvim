local MiniTest = require("mini.test")
local expect = MiniTest.expect
local H = require("tests.helpers")

local git_mod = require("sap.status.git")
local watcher_mod = require("sap.tree.watcher")

local T = MiniTest.new_set()

T["git: detects modified, staged, untracked, ignored and bubbles status to parent dirs"] = function()
	local dir = H.create_tmpdir()
	local ok, err = pcall(function()
		H.init_git_repo(dir)
		H.populate(dir, {
			[".gitignore"] = "ignored.log\n",
			src = {
				["tracked.lua"] = "v1\n",
				sub = {
					["clean.lua"] = "ok\n",
				},
			},
		})
		H.git(dir, { "add", "." })
		H.git(dir, { "commit", "-m", "init" })

		-- 変更を作成: tracked.lua -> Modified, added.lua -> Staged Added, new.lua -> Untracked, ignored.log -> Ignored
		H.populate(dir, {
			src = {
				["tracked.lua"] = "v2\n",
				sub = {
					["added.lua"] = "new staged\n",
				},
			},
			extra = {
				["untracked.lua"] = "untracked\n",
			},
			["ignored.log"] = "secret\n",
		})
		H.git(dir, { "add", "src/sub/added.lua" })

		local tracker = git_mod.new(dir)
		local status = nil
		tracker:refresh(function(map)
			status = map
		end)
		H.wait_until(function()
			return status ~= nil
		end, 4000)

		expect.equality(status[dir .. "/src/tracked.lua"], "M")
		expect.equality(status[dir .. "/src/sub/added.lua"], "A")
		expect.equality(status[dir .. "/extra/untracked.lua"], "?")
		expect.equality(status[dir .. "/ignored.log"], "!")

		-- 親ディレクトリ伝播: src は M (A より M が優先), src/sub は A, extra は ?
		expect.equality(status[dir .. "/src"], "M")
		expect.equality(status[dir .. "/src/sub"], "A")
		expect.equality(status[dir .. "/extra"], "?")
		tracker:stop()
	end)
	H.rm_rf(dir)
	if not ok then
		error(err)
	end
end

T["git: parse_porcelain_z handles rename records with NUL separator"] = function()
	local raw = "R  src/new_name.lua\0src/old_name.lua\0?? notes/todo.md\0"
	local map = git_mod.parse_porcelain_z(raw, "/repo")
	expect.equality(map["/repo/src/new_name.lua"], "R")
	expect.equality(map["/repo/src"], "R")
	expect.equality(map["/repo/notes/todo.md"], "?")
	expect.equality(map["/repo/notes"], "?")
	-- 旧パスは誤って別レコードとして解釈されないこと
	expect.equality(map["/repo/src/old_name.lua"], nil)
end

T["watcher: detects external file creation and cleans up on stop"] = function()
	local dir = H.create_tmpdir()
	local ok, err = pcall(function()
		local changed = nil
		local w = watcher_mod.new(function(dirs)
			changed = dirs
		end, { debounce_ms = 50 })
		w:sync({ dir })
		expect.no_equality(w.handles[dir], nil)

		-- macOS の FSEvents は監視開始直後の同一 tick 内の変更を取りこぼすことがあるため、
		-- 最初のイベントループを 1 回回してからファイルを作成する。
		vim.wait(50, function()
			return false
		end, 10)
		H.populate(dir, { ["created_externally.lua"] = "hi" })
		H.wait_until(function()
			return changed ~= nil
		end, 3000)

		expect.equality(#changed >= 1, true)
		-- 存在しないパスはハンドル登録されないこと
		w:sync({ dir, dir .. "/does_not_exist" })
		expect.equality(w.handles[dir .. "/does_not_exist"], nil)

		w:stop()
		expect.equality(next(w.handles), nil)
	end)
	H.rm_rf(dir)
	if not ok then
		error(err)
	end
end

return T
