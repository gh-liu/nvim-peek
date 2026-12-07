local M = {}

---@class peek.Entry
---@field bufnr integer
---@field range lsp.Range
---@field encoding string
---@field label string

---@class peek.Session
---@field entries peek.Entry[]
---@field index integer
---@field title string
---@field winid integer
---@field match_id? integer
---@field timer? uv.uv_timer_t
---@field close_autocmd? integer

---@type table<integer, peek.Session>
local sessions = {}

local HIGHLIGHT_DURATION_MS = 1000
local COMPLETE_ITEMS = { "def", "impl", "ref", "+1", "-1" }

---@param session peek.Session
local function clear_highlight(session)
        if session.timer then
                session.timer:stop()
                if not session.timer:is_closing() then
                        session.timer:close()
                end
                session.timer = nil
        end
        if session.match_id then
                if vim.api.nvim_win_is_valid(session.winid) then
                        pcall(vim.fn.matchdelete, session.match_id, session.winid)
                end
                session.match_id = nil
        end
end

---@param session peek.Session
local function cleanup_session(session)
        clear_highlight(session)
        if session.close_autocmd then
                pcall(vim.api.nvim_del_autocmd, session.close_autocmd)
                session.close_autocmd = nil
        end
end

---@param bufnr integer
---@return integer
local function open_previewwin(bufnr)
        vim.api.nvim_cmd({ cmd = "pbuffer", args = { tostring(bufnr) } }, {})

        for _, winid in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
                if vim.wo[winid].previewwindow then
                        return winid
                end
        end
        error("pbuffer did not open a preview window")
end

---@param loc lsp.Location|lsp.LocationLink
---@param encoding string
---@return peek.Entry?
local function location_entry(loc, encoding)
        local uri = loc.targetUri or loc.uri
        local range = loc.targetSelectionRange or loc.targetRange or loc.range
        if uri == nil or range == nil or range.start == nil then
                return nil
        end

        local bufnr = vim.uri_to_bufnr(uri)
        local line = range.start.line + 1
        local filename = vim.fn.fnamemodify(vim.uri_to_fname(uri), ":t")
        return {
                bufnr = bufnr,
                range = range,
                encoding = encoding,
                label = ("%s:%d"):format(filename, line),
        }
end

---@param entry peek.Entry
---@return integer row 1-based line number
---@return integer col 0-based byte column
---@return integer length highlight byte length
local function resolve_entry_position(entry)
        local line_count = vim.api.nvim_buf_line_count(entry.bufnr)
        local start_line = entry.range.start.line + 1
        local row = math.max(1, math.min(start_line, line_count))
        local line = vim.api.nvim_buf_get_lines(entry.bufnr, row - 1, row, false)[1] or ""

        local start_col = vim.str_byteindex(line, entry.encoding, entry.range.start.character, false)
        local range_end = entry.range["end"]
        local length = 1
        if range_end then
                if range_end.line + 1 == row then
                        local end_col = vim.str_byteindex(line, entry.encoding, range_end.character, false)
                        length = math.max(1, end_col - start_col)
                elseif range_end.line + 1 > row then
                        length = math.max(1, #line - start_col)
                end
        end

        return row, start_col, length
end

---@param session peek.Session
---@param footer? string
---@return string
local function winbar_for_session(session, footer)
        local labels = {}
        local widths = {}
        for i, entry in ipairs(session.entries) do
                labels[i] = entry.label
                widths[i] = vim.fn.strdisplaywidth(entry.label)
        end

        local footer_width = footer and vim.fn.strdisplaywidth(footer) or 0
        local max_width = math.max(20, vim.api.nvim_win_get_width(session.winid) - footer_width - 4)
        local start_index, end_index = session.index, session.index

        local function display_width(first, last)
                local width = (first > 1 and 4 or 0) + (last < #labels and 4 or 0)
                for index = first, last do
                        width = width + widths[index]
                        if index == session.index then
                                width = width + 2
                        end
                        if index < last then
                                width = width + 3
                        end
                end
                return width
        end

        while true do
                local changed = false
                if start_index > 1 and display_width(start_index - 1, end_index) <= max_width then
                        start_index = start_index - 1
                        changed = true
                end
                if end_index < #labels and display_width(start_index, end_index + 1) <= max_width then
                        end_index = end_index + 1
                        changed = true
                end
                if not changed then
                        break
                end
        end

        local parts = { "%#WinBar# " }
        if start_index > 1 then
                table.insert(parts, "… │ ")
        end
        for index = start_index, end_index do
                if index > start_index then
                        table.insert(parts, " │ ")
                end
                local label = labels[index]:gsub("%%", "%%%%")
                if index == session.index then
                        table.insert(parts, "%#PmenuSel# " .. label .. " %#WinBar#")
                else
                        table.insert(parts, label)
                end
        end
        if end_index < #labels then
                table.insert(parts, " │ …")
        end
        if footer then
                table.insert(parts, "%=" .. footer:gsub("%%", "%%%%"))
        end
        return table.concat(parts)
end

---@param session peek.Session
local function show_location(session)
        if not vim.api.nvim_win_is_valid(session.winid) then
                return
        end

        local entry = session.entries[session.index]
        if not vim.api.nvim_buf_is_loaded(entry.bufnr) then
                vim.fn.bufload(entry.bufnr)
        end
        clear_highlight(session)

        -- Keep `:hide noautocmd buffer` so switching buffers in a preview window
        -- does not trigger BufHidden side effects.
        vim.api.nvim_win_call(session.winid, function()
                vim.api.nvim_cmd({
                        cmd = "buffer",
                        args = { tostring(entry.bufnr) },
                        mods = { hide = true, noautocmd = true },
                }, {})
        end)

        local row, col, length = resolve_entry_position(entry)
        vim.api.nvim_win_set_cursor(session.winid, { row, col })

        local config = vim.api.nvim_win_get_config(session.winid)
        local is_float = config.relative ~= ""
        local has_float_footer = is_float and config.border ~= nil and config.border ~= "none"
        local footer = (" %s %d / %d "):format(session.title, session.index, #session.entries)

        if #session.entries > 1 then
                vim.wo[session.winid].winbar = winbar_for_session(session, not has_float_footer and footer or nil)
        elseif has_float_footer then
                vim.wo[session.winid].winbar = ""
        else
                vim.wo[session.winid].winbar = "%#WinBar#%=" .. footer:gsub("%%", "%%%%")
        end
        if has_float_footer then
                vim.api.nvim_win_set_config(session.winid, {
                        footer = footer,
                        footer_pos = "right",
                })
        end

        vim.api.nvim_win_call(session.winid, function()
                vim.cmd.normal({ "zz", bang = true })
                local match_id = vim.fn.matchaddpos("Cursor", { { row, col + 1, length } })
                session.match_id = match_id

                local timer = vim.uv.new_timer()
                if not timer then
                        return
                end
                session.timer = timer
                timer:start(HIGHLIGHT_DURATION_MS, 0, function()
                        vim.schedule(function()
                                if session.timer == timer then
                                        clear_highlight(session)
                                end
                        end)
                end)
        end)
end

---@param entries peek.Entry[]
---@param title string
---@param focus? boolean
---@param source_bufnr integer
local function preview_locations(entries, title, focus, source_bufnr)
        local pvwinid = open_previewwin(entries[1].bufnr)
        local previous_session = sessions[pvwinid]
        if previous_session then
                cleanup_session(previous_session)
        end

        ---@type peek.Session
        local session = {
                entries = entries,
                index = 1,
                title = title,
                winid = pvwinid,
        }
        sessions[pvwinid] = session
        show_location(session)

        if focus then
                vim.api.nvim_set_current_win(pvwinid)
        elseif vim.api.nvim_buf_is_valid(source_bufnr) then
                session.close_autocmd = vim.api.nvim_create_autocmd("CursorMoved", {
                        once = true,
                        buffer = source_bufnr,
                        callback = function()
                                session.close_autocmd = nil
                                if sessions[pvwinid] == session and vim.api.nvim_win_is_valid(pvwinid) then
                                        vim.api.nvim_win_close(pvwinid, true)
                                end
                        end,
                })
        end

        vim.api.nvim_create_autocmd("WinClosed", {
                once = true,
                pattern = tostring(pvwinid),
                callback = function()
                        if sessions[pvwinid] == session then
                                cleanup_session(session)
                                sessions[pvwinid] = nil
                        end
                end,
        })
end

---@param results table<integer, { err?: lsp.ResponseError, result?: any, context?: lsp.HandlerContext }>
---@return peek.Entry[] entries
---@return lsp.ResponseError? first_err
local function collect_locations(results)
        local client_ids = vim.tbl_keys(results)
        table.sort(client_ids)

        local entries = {}
        local first_err
        for _, client_id in ipairs(client_ids) do
                local response = results[client_id]
                if response.err then
                        first_err = first_err or response.err
                elseif response.result ~= nil and not vim.tbl_isempty(response.result) then
                        local client = vim.lsp.get_client_by_id(client_id)
                        local encoding = client and client.offset_encoding or "utf-16"
                        local locations = vim.islist(response.result) and response.result or { response.result }
                        for _, location in ipairs(locations) do
                                local entry = location_entry(location, encoding)
                                if entry then
                                        table.insert(entries, entry)
                                end
                        end
                end
        end

        return entries, first_err
end

---@param method string
---@param title string
---@param focus? boolean
---@param source_bufnr integer
local function preview_locations_callback(method, title, focus, source_bufnr)
        return function(results)
                local entries, first_err = collect_locations(results)
                if not vim.tbl_isempty(entries) then
                        preview_locations(entries, title, focus, source_bufnr)
                        return
                end
                if first_err then
                        local message = first_err.message and (": " .. first_err.message) or ""
                        vim.notify(("Error running LSP query '%s'%s"):format(method, message), vim.log.levels.ERROR)
                        return
                end
                vim.notify("Unable to find code location.", vim.log.levels.WARN)
        end
end

---@param offset integer
local function change_location(offset)
        for _, winid in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
                local session = sessions[winid]
                if session then
                        session.index = (session.index - 1 + offset) % #session.entries + 1
                        show_location(session)
                        return
                end
        end
        vim.notify("No active peek preview.", vim.log.levels.WARN)
end

---@param win integer? Window handle
---@param extra table? Extra fields in params
---@return fun(client: vim.lsp.Client, bufnr: integer): table
local function client_position_params(win, extra)
        win = win or vim.api.nvim_get_current_win()
        return function(client, _)
                local params = vim.lsp.util.make_position_params(win, client.offset_encoding)
                if extra then
                        params = vim.tbl_extend("force", params, extra)
                end
                return params
        end
end

local methods = {
        def = {
                method = "textDocument/definition",
                title = "Definition",
        },
        impl = {
                method = "textDocument/implementation",
                title = "Implementation",
        },
        ref = {
                extra = { context = { includeDeclaration = true } },
                method = "textDocument/references",
                title = "References",
        },
}

local methods_by_name = {}
for _, spec in pairs(methods) do
        methods_by_name[spec.method] = spec
end

---@param method string?
---@param opts? { title?: string, focus?: boolean }
function M.peek(method, opts)
        method = method or methods.ref.method
        opts = opts or {}
        local request = methods_by_name[method] or { method = method, title = method }
        local bufnr = vim.api.nvim_get_current_buf()
        local params = client_position_params(nil, request.extra)
        local callback = preview_locations_callback(request.method, opts.title or request.title, opts.focus, bufnr)
        return vim.lsp.buf_request_all(bufnr, request.method, params, callback)
end

---@param focus? boolean
function M.peek_definition(focus)
        return M.peek(methods.def.method, { focus = focus })
end

---@param focus? boolean
function M.peek_implementation(focus)
        return M.peek(methods.impl.method, { focus = focus })
end

---@param focus? boolean
function M.peek_references(focus)
        return M.peek(methods.ref.method, { focus = focus })
end

---@param _client vim.lsp.Client?
---@param buf integer
function M.on_attach(_client, buf)
        vim.api.nvim_buf_create_user_command(buf, "Peek", function(opts)
                local arg = opts.args ~= "" and opts.args or "def"
                local offset = tonumber(arg)
                if offset then
                        if offset % 1 ~= 0 then
                                vim.notify("Peek offset must be an integer.", vim.log.levels.ERROR)
                                return
                        end
                        change_location(offset)
                        return
                end
                M.peek(methods[arg] and methods[arg].method or arg, { focus = opts.bang })
        end, {
                nargs = "?",
                bang = true,
                complete = function(arglead)
                        return vim.tbl_filter(function(item)
                                return vim.startswith(item, arglead)
                        end, COMPLETE_ITEMS)
                end,
        })
end

return M
