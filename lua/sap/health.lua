local M = {}

function M.check()
	vim.health.start("sap.nvim")

	if vim.fn.has("nvim-0.11") == 1 then
		vim.health.ok("Neovim >= 0.11 detected")
	else
		vim.health.warn("Neovim 0.11+ is recommended for sap.nvim")
	end

	-- 検索バックエンド用ファイル列挙ツール
	if vim.fn.executable("fd") == 1 then
		vim.health.ok("`fd` found (fastest file discovery for live search)")
	elseif vim.fn.executable("fdfind") == 1 then
		vim.health.ok("`fdfind` found (fast file discovery for live search)")
	elseif vim.fn.executable("rg") == 1 then
		vim.health.warn("`fd` not found; falling back to `rg --files` (install `fd` for best explorer search speed)")
	elseif vim.fn.executable("find") == 1 then
		vim.health.warn("`fd` / `rg` not found; falling back to `find`")
	else
		vim.health.warn("No external finder (`fd`, `rg`, `find`) found; using built-in libuv scanner")
	end

	-- Git ステータス連携
	if vim.fn.executable("git") == 1 then
		vim.health.ok("`git` found (git status highlighting enabled)")
	else
		vim.health.warn("`git` not found (git status highlighting disabled)")
	end

	-- ゴミ箱ユーティリティ
	if vim.fn.executable("trash") == 1 or vim.fn.executable("gio") == 1 or vim.fn.executable("trash-put") == 1 then
		vim.health.ok("Trash utility found (safe deletion enabled)")
	elseif vim.fn.has("mac") == 1 and vim.fn.isdirectory(vim.fn.expand("~/.Trash")) == 1 then
		vim.health.ok("macOS ~/.Trash fallback available for safe deletion")
	else
		vim.health.warn("No trash utility or ~/.Trash found; delete will remove files directly")
	end

	-- アイコンプラグイン
	if pcall(require, "mini.icons") then
		vim.health.ok("`mini.icons` detected")
	elseif pcall(require, "nvim-web-devicons") then
		vim.health.ok("`nvim-web-devicons` detected")
	else
		vim.health.info("No icon plugin detected; using built-in ASCII/Unicode icons")
	end
end

return M
