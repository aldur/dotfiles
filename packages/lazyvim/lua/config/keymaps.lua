-- Keymaps loaded after LazyVim's defaults (on the `VeryLazy` event).

-- When launched from a tmux popup, nvim runs inside a detached,
-- per-window tmux session, so the popup is persistent:
if vim.env.NVIM_POPUP == "1" then
	vim.keymap.set("n", "q", function()
		-- Detach the client(s) on THIS popup's own session. Resolve the session
		-- live (#S) so it's always right, and target it with -s so we can only
		-- ever detach the popup — never the outer terminal. (A bare
		-- `detach-client` picks the "current client", which inside a nested
		-- popup is the parent terminal, dropping you out of tmux entirely.)
		local session = vim.fn.systemlist({ "tmux", "display-message", "-p", "#S" })[1]
		if session and session ~= "" then
			vim.fn.system({ "tmux", "detach-client", "-s", session })
		end
	end, { desc = "Background (hide tmux popup)", silent = true })
end

vim.keymap.set("n", "<leader>sf", function()
	Snacks.picker.grep({
		cwd = LazyVim.root(),
		title = "Fuzzy Grep",
		icons = { ui = { live = "[literal first word · fuzzy rest]" } },
		regex = false,
		filter = {
			transform = function(_, filter)
				local first, rest = filter.search:match("^(%S+)%s+(.+)$")
				if first then
					filter.search = first
					filter.pattern = vim.trim(rest .. " " .. filter.pattern)
				end
			end,
		},
	})
end, { desc = "Fuzzy Grep (Root Dir)" })

-- Project-wide fuzzy file completion on the native completion chord: the
-- picked path is typed into the buffer where insert mode left off. Exercised
-- end to end by checks/lazyvim-insert-path.lua.
vim.keymap.set("i", "<C-x><C-f>", function()
	local insert = require("util.insert").capture()
	Snacks.picker.files({
		confirm = function(picker, item)
			picker:close()
			if item then
				insert(item.file)
			end
		end,
	})
end, { desc = "Insert file path (fuzzy)" })

vim.keymap.set("i", "<C-x><C-l>", function()
	require("wiki.snacks").links("target")
end, { desc = "Complete wiki link target (contents)" })
