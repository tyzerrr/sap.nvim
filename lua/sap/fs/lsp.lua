local M = {}

--- LSP サーバへ `workspace/willRenameFiles` を送信し、返却された WorkspaceEdit を適用する。
---@param moves { src_path: string, dst_path: string }[]
function M.will_rename(moves)
	if #moves == 0 then
		return
	end
	local files = {}
	for _, m in ipairs(moves) do
		files[#files + 1] = {
			oldUri = vim.uri_from_fname(m.src_path),
			newUri = vim.uri_from_fname(m.dst_path),
		}
	end

	for _, client in ipairs(vim.lsp.get_clients()) do
		local supports = client.supports_method and client:supports_method("workspace/willRenameFiles")
		if supports then
			local resp = client:request_sync("workspace/willRenameFiles", { files = files }, 1000)
			if resp and resp.result then
				vim.lsp.util.apply_workspace_edit(resp.result, client.offset_encoding or "utf-16")
			end
		end
	end
end

--- LSP サーバへ `workspace/didRenameFiles` を通知する。
---@param moves { src_path: string, dst_path: string }[]
function M.did_rename(moves)
	if #moves == 0 then
		return
	end
	local files = {}
	for _, m in ipairs(moves) do
		files[#files + 1] = {
			oldUri = vim.uri_from_fname(m.src_path),
			newUri = vim.uri_from_fname(m.dst_path),
		}
	end

	for _, client in ipairs(vim.lsp.get_clients()) do
		local supports = client.supports_method and client:supports_method("workspace/didRenameFiles")
		if supports then
			client:notify("workspace/didRenameFiles", { files = files })
		end
	end
end

--- リネーム・移動されたファイル/ディレクトリ配下の開いているバッファ名を追従させる。
---@param moves { src_path: string, dst_path: string, is_dir?: boolean }[]
function M.sync_open_buffers(moves)
	if #moves == 0 then
		return
	end
	for _, buf in ipairs(vim.api.nvim_list_bufs()) do
		if vim.api.nvim_buf_is_loaded(buf) and vim.api.nvim_get_option_value("buftype", { buf = buf }) == "" then
			local bname = vim.api.nvim_buf_get_name(buf)
			if bname ~= "" then
				for _, m in ipairs(moves) do
					if bname == m.src_path then
						pcall(vim.api.nvim_buf_set_name, buf, m.dst_path)
						break
					elseif m.is_dir then
						local prefix = m.src_path .. "/"
						if bname:sub(1, #prefix) == prefix then
							pcall(vim.api.nvim_buf_set_name, buf, m.dst_path .. bname:sub(#m.src_path + 1))
							break
						end
					end
				end
			end
		end
	end
end

return M
