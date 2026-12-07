-- Run with:
--   XDG_STATE_HOME=/tmp/nvim-state XDG_DATA_HOME=/tmp/nvim-data nvim --headless -u NONE -i NONE -l tests/peek_spec.lua

vim.opt.rtp:prepend(vim.fn.getcwd())

local peek = require("peek")

local notifications = {}
local orig_notify = vim.notify
vim.notify = function(msg, level)
        table.insert(notifications, { msg = msg, level = level })
end

local orig_buf_request_all = vim.lsp.buf_request_all
local orig_get_client_by_id = vim.lsp.get_client_by_id

local passed = 0
local failed = 0

local function reset_state()
        notifications = {}
        vim.o.previewpopup = ""
        vim.o.winborder = ""
        pcall(vim.cmd, "pclose!")
        vim.lsp.buf_request_all = orig_buf_request_all
        vim.lsp.get_client_by_id = orig_get_client_by_id
end

local function make_temp_file(lines)
        local path = vim.fn.tempname() .. ".lua"
        vim.fn.writefile(lines, path)
        return path
end

local function find_preview_win()
        for _, winid in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
                if vim.wo[winid].previewwindow then
                        return winid
                end
        end
        return nil
end

local function test(name, fn)
        reset_state()
        local ok, err = pcall(fn)
        reset_state()
        if ok then
                passed = passed + 1
                print("PASS: " .. name)
        else
                failed = failed + 1
                print("FAIL: " .. name .. "\n  " .. tostring(err))
        end
end

local function assert_eq(actual, expected, msg)
        if not vim.deep_equal(actual, expected) then
                error(
                        ("%s\n  expected: %s\n  actual:   %s"):format(
                                msg or "assertion failed",
                                vim.inspect(expected),
                                vim.inspect(actual)
                        ),
                        2
                )
        end
end

test("LSP error notifies without crashing on nil config", function()
        vim.lsp.buf_request_all = function(_, _, _, callback)
                callback({
                        [1] = { err = { code = -32603, message = "internal error" } },
                })
                return function() end
        end

        peek.peek_definition()
        assert_eq(#notifications, 1, "should emit one notification")
        assert_eq(notifications[1].level, vim.log.levels.ERROR)
        assert(
                notifications[1].msg:find("textDocument/definition", 1, true),
                "error message should include LSP method: " .. notifications[1].msg
        )
        assert(
                notifications[1].msg:find("internal error", 1, true),
                "error message should include server error message: " .. notifications[1].msg
        )
end)

test("multi-client responses merge valid locations and ignore empty client", function()
        local file1 = make_temp_file({ "local alpha = 1", "local beta = 2" })
        local file2 = make_temp_file({ "local gamma = 3", "local delta = 4" })
        local src_buf = vim.api.nvim_create_buf(true, true)
        vim.api.nvim_set_current_buf(src_buf)
        peek.on_attach(nil, src_buf)

        vim.lsp.get_client_by_id = function(id)
                return { id = id, offset_encoding = "utf-16" }
        end
        vim.lsp.buf_request_all = function(_, _, _, callback)
                callback({
                        [1] = { result = {} },
                        [2] = {
                                result = {
                                        uri = vim.uri_from_fname(file1),
                                        range = {
                                                start = { line = 1, character = 6 },
                                                ["end"] = { line = 1, character = 10 },
                                        },
                                },
                        },
                        [3] = {
                                result = {
                                        {
                                                targetUri = vim.uri_from_fname(file2),
                                                targetRange = {
                                                        start = { line = 0, character = 0 },
                                                        ["end"] = { line = 1, character = 15 },
                                                },
                                                targetSelectionRange = {
                                                        start = { line = 1, character = 6 },
                                                        ["end"] = { line = 1, character = 11 },
                                                },
                                        },
                                },
                        },
                })
                return function() end
        end

        peek.peek_definition()
        assert_eq(#notifications, 0, "empty client should not trigger warning when another client succeeded")

        local pvwin = find_preview_win()
        assert(pvwin, "preview window should be open")
        assert_eq(vim.api.nvim_win_get_cursor(pvwin), { 2, 6 }, "should jump to first location")
        assert(vim.wo[pvwin].winbar:find("Definition 1 / 2", 1, true), "split winbar should show footer")

        vim.cmd("Peek +1")
        assert_eq(vim.api.nvim_win_get_cursor(pvwin), { 2, 6 }, "should prefer targetSelectionRange on LocationLink")
        assert(vim.wo[pvwin].winbar:find("Definition 2 / 2", 1, true), "winbar should update index")

        vim.cmd("Peek -1")
        assert(vim.wo[pvwin].winbar:find("Definition 1 / 2", 1, true), "winbar should wrap back to 1 / 2")
end)

test("UTF-16 column conversion, multiline range, and out-of-bounds line clamp", function()
        local file = make_temp_file({
                "你好 foo bar",
                "second line",
        })

        vim.lsp.get_client_by_id = function(id)
                return { id = id, offset_encoding = "utf-16" }
        end
        vim.lsp.buf_request_all = function(_, _, _, callback)
                callback({
                        [1] = {
                                result = {
                                        -- "你好 " is 3 UTF-16 code units, 7 bytes in UTF-8.
                                        -- "foo" is UTF-16 [3, 6) -> bytes [7, 10), length 3.
                                        {
                                                uri = vim.uri_from_fname(file),
                                                range = {
                                                        start = { line = 0, character = 3 },
                                                        ["end"] = { line = 0, character = 6 },
                                                },
                                        },
                                        -- Multiline range starting at col 3 ("foo bar" = 7 bytes)
                                        {
                                                uri = vim.uri_from_fname(file),
                                                range = {
                                                        start = { line = 0, character = 3 },
                                                        ["end"] = { line = 1, character = 2 },
                                                },
                                        },
                                        -- Out-of-bounds line number should clamp to last line (line 2)
                                        {
                                                uri = vim.uri_from_fname(file),
                                                range = {
                                                        start = { line = 99, character = 0 },
                                                        ["end"] = { line = 99, character = 6 },
                                                },
                                        },
                                },
                        },
                })
                return function() end
        end

        local src_buf = vim.api.nvim_create_buf(true, true)
        vim.api.nvim_set_current_buf(src_buf)
        peek.on_attach(nil, src_buf)

        peek.peek_references()
        local pvwin = find_preview_win()
        assert(pvwin, "preview window should open")
        assert_eq(vim.api.nvim_win_get_cursor(pvwin), { 1, 7 }, "UTF-16 col 3 should map to UTF-8 byte 7")
        local matches = vim.fn.getmatches(pvwin)
        assert_eq(matches[1].pos1, { 1, 8, 3 }, "highlight should be 1-based byte col 8 with length 3")

        vim.cmd("Peek +1")
        matches = vim.fn.getmatches(pvwin)
        assert_eq(matches[1].pos1, { 1, 8, 7 }, "multiline range should highlight to end of start line")

        vim.cmd("Peek +1")
        assert_eq(vim.api.nvim_win_get_cursor(pvwin), { 2, 0 }, "out-of-bounds line should clamp to buffer end")
end)

test("borderless float falls back to winbar footer while bordered float uses float footer", function()
        local file = make_temp_file({ "local x = 1" })

        vim.lsp.get_client_by_id = function(id)
                return { id = id, offset_encoding = "utf-16" }
        end
        vim.lsp.buf_request_all = function(_, _, _, callback)
                callback({
                        [1] = {
                                result = {
                                        uri = vim.uri_from_fname(file),
                                        range = {
                                                start = { line = 0, character = 6 },
                                                ["end"] = { line = 0, character = 7 },
                                        },
                                },
                        },
                })
                return function() end
        end

        vim.o.previewpopup = "height:5,width:40,border:none"
        peek.peek_definition()
        local pvwin = find_preview_win()
        assert(pvwin, "borderless float preview should open")
        assert(
                vim.wo[pvwin].winbar:find("Definition 1 / 1", 1, true),
                "borderless float should show footer in winbar"
        )
        pcall(vim.cmd, "pclose!")

        vim.o.previewpopup = "height:5,width:40,border:rounded"
        peek.peek_definition()
        pvwin = find_preview_win()
        assert(pvwin, "bordered float preview should open")
        assert_eq(vim.wo[pvwin].winbar, "", "bordered single-entry float should keep winbar empty")
        local cfg = vim.api.nvim_win_get_config(pvwin)
        assert(cfg.footer ~= nil, "bordered float should set window footer")
end)

test("Peek command completion filters by prefix and validates non-integer offset", function()
        local src_buf = vim.api.nvim_create_buf(true, true)
        vim.api.nvim_set_current_buf(src_buf)
        peek.on_attach(nil, src_buf)

        local all = vim.fn.getcompletion("Peek ", "cmdline")
        assert_eq(all, { "def", "impl", "ref", "+1", "-1" })
        local filtered = vim.fn.getcompletion("Peek d", "cmdline")
        assert_eq(filtered, { "def" })

        vim.cmd("Peek 1.5")
        assert_eq(#notifications, 1)
        assert_eq(notifications[1].level, vim.log.levels.ERROR)
        assert(notifications[1].msg:find("integer", 1, true), "should report integer error")
end)

test("non-focused preview closes on CursorMoved and focused preview moves cursor into window", function()
        local file = make_temp_file({ "local target = 42" })
        local src_buf = vim.api.nvim_create_buf(true, true)
        vim.api.nvim_buf_set_lines(src_buf, 0, -1, false, { "line 1", "line 2" })
        vim.api.nvim_set_current_buf(src_buf)
        local src_win = vim.api.nvim_get_current_win()

        vim.lsp.get_client_by_id = function(id)
                return { id = id, offset_encoding = "utf-16" }
        end
        vim.lsp.buf_request_all = function(_, _, _, callback)
                callback({
                        [1] = {
                                result = {
                                        uri = vim.uri_from_fname(file),
                                        range = {
                                                start = { line = 0, character = 6 },
                                                ["end"] = { line = 0, character = 12 },
                                        },
                                },
                        },
                })
                return function() end
        end

        peek.peek_definition(false)
        local pvwin = find_preview_win()
        assert(pvwin, "preview window should open")
        assert_eq(vim.api.nvim_get_current_win(), src_win, "non-focused peek should stay in source window")

        vim.api.nvim_exec_autocmds("CursorMoved", { buffer = src_buf })
        assert_eq(find_preview_win(), nil, "CursorMoved in source buffer should close preview window")

        peek.peek_definition(true)
        pvwin = find_preview_win()
        assert(pvwin, "focused preview window should open")
        assert_eq(vim.api.nvim_get_current_win(), pvwin, "focused peek should switch to preview window")
end)

vim.notify = orig_notify
print(("Summary: %d passed, %d failed"):format(passed, failed))
if failed > 0 then
        vim.cmd("cquit 1")
end
