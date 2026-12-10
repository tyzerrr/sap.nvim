local MiniTest = require("mini.test")
local expect = MiniTest.expect
local H = require("tests.helpers")

local sap = require("sap")
local render = require("sap.buffer.render")

local T = MiniTest.new_set({
	hooks = {
		pre_case = function()
			sap.close()
			sap.setup({
				fs = {
					delete_to_trash = false,
					confirm = "never",
					lsp_rename = false,
				},
				status = {
					watch = false,
				},
			})
		end,
		post_case = function()
			sap.close()
			sap.setup({})
		end,
	},
})

T["integration: open sidebar, expand dir, edit buffer (create + rename), and :w commits to disk"] = function()
	local dir = H.create_tmpdir()
	local ok, err = pcall(function()
		H.populate(dir, {
			src = {
				["alpha.lua"] = "return 'a'",
			},
			["README.md"] = "# hello",
		})

		local session = sap.open({ path = dir, kind = "sidebar" })
		expect.equality(vim.api.nvim_win_is_valid(session.win), true)
		expect.equality(vim.api.nvim_buf_is_valid(session.buf), true)

		-- src ディレクトリを展開
		local src_node = session.tree.by_path[dir .. "/src"]
		session:toggle_dir(src_node)
		H.wait_until(function()
			return src_node.loaded and #session.rows == 3
		end, 3000)

		-- バッファを直接編集: alpha.lua を beta.lua にリネーム + src 配下に gamma.lua を新規作成
		local lines = vim.api.nvim_buf_get_lines(session.buf, 0, -1, false)
		lines[2] = lines[2]:gsub("alpha%.lua$", "beta.lua")
		table.insert(lines, 3, "  gamma.lua")
		vim.api.nvim_buf_set_lines(session.buf, 0, -1, false, lines)

		-- :w 実行
		session:save()
		H.wait_until(function()
			return H.exists(dir .. "/src/beta.lua") and H.exists(dir .. "/src/gamma.lua")
		end, 3000)

		expect.equality(H.exists(dir .. "/src/alpha.lua"), false)
		expect.equality(H.read_file(dir .. "/src/beta.lua"), "return 'a'")
		expect.equality(H.exists(dir .. "/src/gamma.lua"), true)

		sap.close()
		expect.equality(sap.current(), nil)
	end)
	H.rm_rf(dir)
	if not ok then
		error(err)
	end
end

T["integration: live search filter + in-place buffer rename protects hidden files"] = function()
	local dir = H.create_tmpdir()
	local ok, err = pcall(function()
		H.populate(dir, {
			lua = {
				["matcher.lua"] = "match_code",
				["other.lua"] = "must_not_be_deleted",
			},
			["untouched.txt"] = "safe_file",
		})

		local session = sap.open({ path = dir, kind = "float" })
		session.search_query = "matcher"
		local done = false
		session.search_backend:query("matcher", function(matches, meta)
			if not meta.indexing then
				session.search_matches = matches
				session:redraw()
				done = true
			end
		end)
		H.wait_until(function()
			return done
		end, 4000)

		-- スリムツリーには lua/ と matcher.lua の 2 行だけが表示される
		expect.equality(#session.rows, 2)
		expect.equality(session.rows[2].node.name, "matcher.lua")

		-- フィルタ表示のまま matcher.lua を fast_matcher.lua へリネームして保存
		local lines = vim.api.nvim_buf_get_lines(session.buf, 0, -1, false)
		lines[2] = lines[2]:gsub("matcher%.lua$", "fast_matcher.lua")
		vim.api.nvim_buf_set_lines(session.buf, 0, -1, false, lines)
		session:save()

		H.wait_until(function()
			return H.exists(dir .. "/lua/fast_matcher.lua")
		end, 3000)

		expect.equality(H.exists(dir .. "/lua/matcher.lua"), false)
		expect.equality(H.read_file(dir .. "/lua/fast_matcher.lua"), "match_code")
		-- フィルタで非表示だったファイルが一切消えていないことを検証
		expect.equality(H.read_file(dir .. "/lua/other.lua"), "must_not_be_deleted")
		expect.equality(H.read_file(dir .. "/untouched.txt"), "safe_file")
	end)
	H.rm_rf(dir)
	if not ok then
		error(err)
	end
end

T["integration: git status colors and modified buffer badge render in tree"] = function()
	local dir = H.create_tmpdir()
	local file_buf = nil
	local ok, err = pcall(function()
		H.init_git_repo(dir)
		H.populate(dir, {
			["tracked.lua"] = "v1\n",
		})
		H.git(dir, { "add", "." })
		H.git(dir, { "commit", "-m", "init" })
		H.populate(dir, {
			["tracked.lua"] = "v2\n",
		})

		-- tracked.lua を Neovim バッファとして開き未保存状態にする
		vim.cmd("edit " .. vim.fn.fnameescape(dir .. "/tracked.lua"))
		file_buf = vim.api.nvim_get_current_buf()
		vim.api.nvim_buf_set_lines(file_buf, 0, 1, false, { "unsaved_change" })

		local session = sap.open({ path = dir, kind = "sidebar" })
		H.wait_until(function()
			return session.git_status[dir .. "/tracked.lua"] == "M"
		end, 4000)

		local marks = vim.api.nvim_buf_get_extmarks(session.buf, render.NS, 0, -1, { details = true })
		local has_git_modified = false
		local has_buf_modified = false
		for _, m in ipairs(marks) do
			local d = m[4]
			if d.hl_group == "SapGitModified" then
				has_git_modified = true
			end
			if d.virt_text_pos == "eol" then
				for _, chunk in ipairs(d.virt_text or {}) do
					if chunk[2] == "SapBufModified" then
						has_buf_modified = true
					end
				end
			end
		end

		expect.equality(has_git_modified, true)
		expect.equality(has_buf_modified, true)

		sap.close()
	end)
	if file_buf and vim.api.nvim_buf_is_valid(file_buf) then
		vim.api.nvim_buf_delete(file_buf, { force = true })
	end
	H.rm_rf(dir)
	if not ok then
		error(err)
	end
end

T["integration: destructive confirm float cancels on n and applies on y"] = function()
	local dir = H.create_tmpdir()
	local ok, err = pcall(function()
		sap.setup({
			fs = { delete_to_trash = false, confirm = "destructive", lsp_rename = false },
			status = { watch = false, git = false },
		})
		H.populate(dir, {
			["a.lua"] = "a",
			["b.lua"] = "b",
		})

		local session = sap.open({ path = dir, kind = "sidebar" })
		-- a.lua 行を削除して保存 -> Confirm Float が開く
		local lines = vim.api.nvim_buf_get_lines(session.buf, 0, -1, false)
		vim.api.nvim_buf_set_lines(session.buf, 0, -1, false, { lines[2] })
		session:save()

		-- Confirm Float がカレントウィンドウになっているので 'n' でキャンセル
		local confirm_win = vim.api.nvim_get_current_win()
		expect.no_equality(confirm_win, session.win)
		vim.api.nvim_feedkeys("n", "x", false)
		expect.equality(H.exists(dir .. "/a.lua"), true)

		-- 再度保存して 'y' で承認すると実ファイルが削除される
		session:save()
		vim.api.nvim_feedkeys("y", "x", false)
		H.wait_until(function()
			return not H.exists(dir .. "/a.lua")
		end, 3000)
		expect.equality(H.exists(dir .. "/b.lua"), true)
	end)
	H.rm_rf(dir)
	if not ok then
		error(err)
	end
end

T["integration: realtime pending diff highlights appear before :w and replace/toggle work"] = function()
	local dir = H.create_tmpdir()
	local ok, err = pcall(function()
		H.populate(dir, {
			sub = { ["child.lua"] = "c" },
			["orig.lua"] = "o",
		})

		local session = sap.open({ path = dir, kind = "replace" })
		local lines = vim.api.nvim_buf_get_lines(session.buf, 0, -1, false)
		lines[2] = lines[2]:gsub("orig%.lua$", "renamed.lua")
		lines[3] = "brand_new.lua"
		vim.api.nvim_buf_set_lines(session.buf, 0, -1, false, lines)
		session:schedule_pending_diff()

		H.wait_until(function()
			return session.pending_diff ~= nil and #session.pending_diff.ops == 2
		end, 2000)

		local marks = vim.api.nvim_buf_get_extmarks(session.buf, render.NS, 0, -1, { details = true })
		local has_rename_hl, has_create_hl = false, false
		for _, m in ipairs(marks) do
			if m[4].hl_group == "SapPendingRename" then
				has_rename_hl = true
			elseif m[4].hl_group == "SapPendingCreate" then
				has_create_hl = true
			end
		end
		expect.equality(has_rename_hl, true)
		expect.equality(has_create_hl, true)

		-- toggle で閉じられる
		expect.equality(sap.toggle(), nil)
		expect.equality(sap.current(), nil)
	end)
	H.rm_rf(dir)
	if not ok then
		error(err)
	end
end

T["integration: escapes statusline %, cancels confirm on close, restores replace buf, and rejects missing dir"] = function()
	local base = H.create_tmpdir()
	local dir = base .. "/100%safe"
	vim.fn.mkdir(dir, "p")
	local ok, err = pcall(function()
		H.populate(dir, { ["a.lua"] = "a" })

		-- 1. 存在しないディレクトリは nil を返しセッションを作らない
		expect.equality(sap.open({ path = base .. "/no_such_dir" }), nil)
		expect.equality(sap.current(), nil)

		-- 2. replace モードで開いて閉じると元バッファ・ウィンドウが復元される
		local orig_win = vim.api.nvim_get_current_win()
		local orig_buf = vim.api.nvim_get_current_buf()
		local session = sap.open({ path = dir, kind = "replace" })
		local stl = vim.api.nvim_get_option_value("statusline", { win = session.win, scope = "local" })
		expect.equality(stl:find("100%%safe", 1, true) ~= nil, true)
		sap.close()
		expect.equality(vim.api.nvim_win_is_valid(orig_win), true)
		expect.equality(vim.api.nvim_win_get_buf(orig_win), orig_buf)

		-- 3. 確認フロート表示中に sap.close() すると確認フロートも閉じられ削除されない
		sap.setup({
			fs = { delete_to_trash = false, confirm = "destructive", lsp_rename = false },
			status = { watch = false, git = false },
		})
		local s2 = sap.open({ path = dir, kind = "sidebar" })
		vim.api.nvim_buf_set_lines(s2.buf, 0, -1, false, {})
		s2:save()
		local confirm_win = vim.api.nvim_get_current_win()
		expect.no_equality(confirm_win, s2.win)
		sap.close()
		expect.equality(vim.api.nvim_win_is_valid(confirm_win), false)
		expect.equality(H.exists(dir .. "/a.lua"), true)
	end)
	H.rm_rf(base)
	if not ok then
		error(err)
	end
end

T["integration: sidebar position supports left (default), right, per-call switch, and right fallback split"] = function()
	local dir = H.create_tmpdir()
	local ok, err = pcall(function()
		H.populate(dir, { ["hello.lua"] = "return 1" })

		-- 1. デフォルトは左側 ("left")
		expect.equality(require("sap.config").get().view.position, "left")
		local edit_win = vim.api.nvim_get_current_win()
		local s_left = sap.open({ path = dir })
		expect.equality(s_left.position, "left")
		local left_col = vim.api.nvim_win_get_position(s_left.win)[2]
		local edit_col = vim.api.nvim_win_get_position(edit_win)[2]
		expect.equality(left_col < edit_col, true)

		-- 2. 開いたまま position = "right" で右側へ切り替えられる（root_path を維持）
		local s_right = sap.open({ position = "right" })
		expect.equality(s_right.position, "right")
		expect.equality(s_right.root_path, s_left.root_path)
		local right_col = vim.api.nvim_win_get_position(s_right.win)[2]
		local edit_col_after = vim.api.nvim_win_get_position(edit_win)[2]
		expect.equality(right_col > edit_col_after, true)

		-- 3. 未保存編集があるときはレイアウト切替をブロックして編集を守る
		vim.api.nvim_buf_set_lines(s_right.buf, 0, -1, false, { "unsaved.lua" })
		local kept = sap.open({ position = "left" })
		expect.equality(kept.id, s_right.id)
		expect.equality(kept.position, "right")
		sap.close()

		-- 4. setup({ view = { position = "right" } }) が既定配置になり、不正値は "left" へフォールバック
		sap.setup({
			view = { position = "invalid_side" },
			fs = { delete_to_trash = false, confirm = "never", lsp_rename = false },
			status = { watch = false, git = false },
		})
		expect.equality(require("sap.config").get().view.position, "left")

		sap.setup({
			view = { position = "right" },
			fs = { delete_to_trash = false, confirm = "never", lsp_rename = false },
			status = { watch = false, git = false },
		})
		local s_cfg_right = sap.open({ path = dir })
		expect.equality(s_cfg_right.position, "right")
		local cfg_right_col = vim.api.nvim_win_get_position(s_cfg_right.win)[2]
		local cfg_edit_col = vim.api.nvim_win_get_position(edit_win)[2]
		expect.equality(cfg_right_col > cfg_edit_col, true)

		-- 右サイドバー上で検索プロンプトを開いても右サイドバーと同じ列に揃う
		s_cfg_right:open_search()
		expect.equality(vim.api.nvim_win_get_position(s_cfg_right.prompt.spacer_win)[2], cfg_right_col)
		s_cfg_right:clear_search()

		-- 5. 右サイドバーのみ残った状態でファイルを開くと、サイドバーの左側へスプリットされる
		vim.api.nvim_win_close(edit_win, true)
		local file_node = s_cfg_right.tree.by_path[dir .. "/hello.lua"]
		s_cfg_right:open_file(file_node)
		local opened_win = vim.api.nvim_get_current_win()
		expect.no_equality(opened_win, s_cfg_right.win)
		expect.equality(
			vim.api.nvim_win_get_position(opened_win)[2] < vim.api.nvim_win_get_position(s_cfg_right.win)[2],
			true
		)
		sap.close()

		-- 6. :Sap --right / :Sap --left コマンドで位置を指定できる
		if vim.fn.exists(":Sap") == 0 then
			vim.cmd("runtime plugin/sap.lua")
		end
		vim.cmd("Sap --right " .. vim.fn.fnameescape(dir))
		expect.equality(sap.current().position, "right")
		vim.cmd("Sap --left")
		expect.equality(sap.current().position, "left")
		sap.close()
	end)
	H.rm_rf(dir)
	if not ok then
		error(err)
	end
end

return T
