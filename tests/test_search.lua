local MiniTest = require("mini.test")
local expect = MiniTest.expect
local H = require("tests.helpers")

local score_mod = require("sap.search.score")
local matcher = require("sap.search.matcher")
local search = require("sap.search")
local prompt_mod = require("sap.search.prompt")

local T = MiniTest.new_set()

T["score: prioritizes filename match over deep directory match"] = function()
	local pat = score_mod.to_bytes("init", false)
	local s_file, pos_file = score_mod.fuzzy_match(pat, "lua/sap/init.lua", { filename_bonus = true })
	local s_dir, _ = score_mod.fuzzy_match(pat, "init/very/deep/other.lua", { filename_bonus = true })

	expect.no_equality(s_file, nil)
	expect.no_equality(s_dir, nil)
	expect.equality(s_file > s_dir, true)
	-- "lua/sap/" は 8 bytes -> "init" は 9,10,11,12
	expect.equality(pos_file, { 9, 10, 11, 12 })
end

T["score: returns nil quickly on non-match"] = function()
	local pat = score_mod.to_bytes("xyz", false)
	local s, pos = score_mod.fuzzy_match(pat, "lua/sap/search/matcher.lua")
	expect.equality(s, nil)
	expect.equality(pos, nil)
end

T["matcher: supports fzf syntax (AND, exact, prefix, suffix, negate, smartcase)"] = function()
	local q_and = matcher.compile("lua mat")
	expect.no_equality(matcher.match(q_and, "lua/sap/search/matcher.lua"), nil)
	expect.equality(matcher.match(q_and, "src/index.ts"), nil)

	local q_exact = matcher.compile("'match")
	expect.no_equality(matcher.match(q_exact, "matcher.lua"), nil)
	expect.equality(matcher.match(q_exact, "m_a_t_c_h.lua"), nil)

	local q_prefix = matcher.compile("^lua/")
	expect.no_equality(matcher.match(q_prefix, "lua/sap/init.lua"), nil)
	expect.equality(matcher.match(q_prefix, "tests/lua/init.lua"), nil)

	local q_suffix = matcher.compile(".lua$")
	expect.no_equality(matcher.match(q_suffix, "lua/sap/init.lua"), nil)
	expect.equality(matcher.match(q_suffix, "lua/sap/init.lua.bak"), nil)

	local q_neg = matcher.compile("lua !test")
	expect.no_equality(matcher.match(q_neg, "lua/sap/init.lua"), nil)
	expect.equality(matcher.match(q_neg, "tests/test_init.lua"), nil)

	local q_smart = matcher.compile("README")
	expect.no_equality(matcher.match(q_smart, "README.md"), nil)
	expect.equality(matcher.match(q_smart, "readme.md"), nil)
end

T["backend_lua: streams real directory via fd and filters incrementally"] = function()
	local dir = H.create_tmpdir()
	local ok, err = pcall(function()
		H.populate(dir, {
			lua = {
				sap = {
					["init.lua"] = "",
					search = {
						["matcher.lua"] = "",
						["score.lua"] = "",
					},
				},
			},
			tests = {
				["test_matcher.lua"] = "",
			},
			["README.md"] = "",
		})

		local backend = search.create(dir)
		local got = nil
		backend:query("mat", function(results, meta)
			if not meta.indexing then
				got = results
			end
		end)
		H.wait_until(function()
			return got ~= nil
		end, 4000)

		expect.equality(#got >= 2, true)
		-- 増分絞り込み: 除外トークンで test を弾く
		local got2 = nil
		backend:query("mat !test", function(results)
			got2 = results
		end)
		H.wait_until(function()
			return got2 ~= nil
		end, 2000)

		expect.equality(#got2, 1)
		expect.equality(got2[1].rel_path, "lua/sap/search/matcher.lua")
		backend:stop()
	end)
	H.rm_rf(dir)
	if not ok then
		error(err)
	end
end

T["backend_lua: handles 10k paths swiftly with time-slicing"] = function()
	local backend = search.create("/tmp")
	backend.index_ready = true
	backend.candidates = {}
	for i = 1, 10000 do
		backend.candidates[i] = {
			rel_path = string.format("packages/mod_%03d/src/components/item_%05d.lua", i % 50, i),
			is_dir = false,
		}
	end
	backend.candidates[5432] = {
		rel_path = "lua/sap/search/matcher.lua",
		is_dir = false,
	}

	local got, got_meta = nil, nil
	backend:query("sap mat", function(results, meta)
		got = results
		got_meta = meta
	end)
	H.wait_until(function()
		return got ~= nil
	end, 3000)

	expect.equality(#got >= 1, true)
	expect.equality(got[1].rel_path, "lua/sap/search/matcher.lua")
	-- 10,000 件でも LuaJIT なら十分高速に完了する
	expect.equality(got_meta.elapsed_ms < 500, true)
	backend:stop()
end

T["backend_lua: operator transitions (^ -> ^a) do not drop matches via stale incremental pool"] = function()
	local backend = search.create("/tmp")
	backend.index_ready = true
	backend.candidates = {
		{ rel_path = "apple.lua", is_dir = false },
		{ rel_path = "banana.lua", is_dir = false },
	}

	local got1 = nil
	backend:query("^", function(results)
		got1 = results
	end)
	H.wait_until(function()
		return got1 ~= nil
	end)
	expect.equality(#got1, 0)

	local got2 = nil
	backend:query("^a", function(results)
		got2 = results
	end)
	H.wait_until(function()
		return got2 ~= nil
	end)
	expect.equality(#got2, 1)
	expect.equality(got2[1].rel_path, "apple.lua")
	backend:stop()
end

T["prompt: opens bordered float above split with spacer and cleans up both windows on close"] = function()
	local tree_buf = vim.api.nvim_create_buf(false, true)
	vim.cmd("topleft 40vsplit")
	local tree_win = vim.api.nvim_get_current_win()
	vim.api.nvim_win_set_buf(tree_win, tree_buf)

	local prompt = prompt_mod.open(tree_win, {
		on_change = function() end,
		on_focus_tree = function() end,
		on_clear = function() end,
	})
	vim.cmd("stopinsert")

	expect.equality(vim.api.nvim_win_is_valid(prompt.win), true)
	expect.equality(vim.api.nvim_win_is_valid(prompt.spacer_win), true)
	local wcfg = vim.api.nvim_win_get_config(prompt.win)
	expect.equality(wcfg.relative, "win")
	expect.equality(wcfg.win, prompt.spacer_win)
	expect.no_equality(wcfg.border, nil)

	local pwin, swin = prompt.win, prompt.spacer_win
	prompt:close()
	expect.equality(vim.api.nvim_win_is_valid(pwin), false)
	expect.equality(vim.api.nvim_win_is_valid(swin), false)

	if vim.api.nvim_win_is_valid(tree_win) then
		vim.api.nvim_win_close(tree_win, true)
	end
	if vim.api.nvim_buf_is_valid(tree_buf) then
		vim.api.nvim_buf_delete(tree_buf, { force = true })
	end
end

return T
