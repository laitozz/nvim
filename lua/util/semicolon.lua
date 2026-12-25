local M = {}

local open_for = { ["{"] = "}", ["["] = "]", ["("] = ")" }
local is_close = { ["}"] = true, ["]"] = true, [")"] = true }

local function cursor_position()
	local row, col = unpack(vim.api.nvim_win_get_cursor(0))
	return row - 1, col
end

local function line_text(row)
	return vim.api.nvim_buf_get_lines(0, row, row + 1, false)[1] or ""
end

local function line_comment_token()
	local commentstring = vim.bo.commentstring or ""
	local prefix, suffix = commentstring:match("^(.-)%%s(.*)$")
	if not prefix or (suffix and not suffix:match("^%s*$")) then
		return nil
	end
	prefix = vim.trim(prefix)
	return prefix ~= "" and prefix or nil
end

local function collect_treesitter_info()
	local ok, parser = pcall(vim.treesitter.get_parser, 0)
	if not ok or not parser then
		return nil
	end

	local parsed, trees = pcall(parser.parse, parser)
	if not parsed or not trees or not trees[1] then
		return nil
	end

	local missing = {}
	local has_error_node = false

	local function visit(node)
		if node:type() == "ERROR" then
			has_error_node = true
		end
		if node:missing() and node:type() == ";" then
			local row, col = node:range()
			-- Comments are extras and the grammar can place a missing
			-- semicolon after them. Put it after the actual expression instead.
			local sibling = node:prev_sibling()
			while sibling do
				local sibling_type = sibling:type():lower()
				if not sibling:missing() and not sibling_type:find("comment", 1, true) then
					local _, _, end_row, end_col = sibling:range()
					row, col = end_row, end_col
					break
				end
				sibling = sibling:prev_sibling()
			end
			table.insert(missing, { row, col })
		end
		for child in node:iter_children() do
			visit(child)
		end
	end

	visit(trees[1]:root())
	return { missing = missing, error = has_error_node }
end

--- Pick the closest missing semicolon to the cursor.
--- Missing semicolons on the current line are always considered. Missing
--- semicolons on later/earlier lines are only considered when allowed, since
--- tree-sitter error recovery can invent them on the wrong line.
local function pick_missing(missing, row, col, allow_later, allow_earlier)
	local same_after, same_before, later, earlier

	for _, position in ipairs(missing) do
		local missing_row, missing_col = position[1], position[2]
		if missing_row == row then
			if missing_col >= col then
				if not same_after or missing_col < same_after[2] then
					same_after = position
				end
			elseif not same_before or missing_col > same_before[2] then
				same_before = position
			end
		elseif allow_later and missing_row > row then
			if
				not later
				or missing_row < later[1]
				or (missing_row == later[1] and missing_col < later[2])
			then
				later = position
			end
		elseif allow_earlier and missing_row < row then
			if
				not earlier
				or missing_row > earlier[1]
				or (missing_row == earlier[1] and missing_col > earlier[2])
			then
				earlier = position
			end
		end
	end

	return same_after or same_before or later or earlier
end

--- Last code character on the line, ignoring comments and trailing whitespace.
local function code_end_col(line, comment_token)
	local block_comment = false
	local quote = nil
	local last_code = 0
	local i = 1

	while i <= #line do
		local char = line:sub(i, i)
		local pair = line:sub(i, i + 1)

		if block_comment then
			if pair == "*/" then
				block_comment = false
				i = i + 2
			else
				i = i + 1
			end
		elseif quote then
			last_code = i
			if char == "\\" then
				if i + 1 <= #line then
					last_code = i + 1
				end
				i = i + 2
			elseif char == quote then
				quote = nil
				i = i + 1
			else
				i = i + 1
			end
		elseif pair == "/*" then
			block_comment = true
			i = i + 2
		elseif comment_token and line:sub(i, i + #comment_token - 1) == comment_token then
			break
		elseif char == '"' then
			quote = char
			last_code = i
			i = i + 1
		elseif char == " " or char == "\t" then
			i = i + 1
		else
			last_code = i
			i = i + 1
		end
	end

	return last_code
end

--- End of the current line, before any trailing comment/whitespace.
local function line_end_target(row)
	local line = line_text(row)
	local end_col = code_end_col(line, line_comment_token())
	if end_col == 0 or line:sub(end_col, end_col) == ";" then
		return nil
	end
	return { row, end_col }
end

--- If a delimiter is still open on the cursor's line, find the position just
--- after its closing counterpart. Returns nil and `false` when there is no
--- such open delimiter, and nil and `true` when the span was found but is
--- already terminated (or never closes).
local function bracket_target(row, col)
	local lines = vim.api.nvim_buf_get_lines(0, row, -1, false)
	if #lines == 0 then
		return nil, false
	end

	local comment_token = line_comment_token()
	local stack = {}
	local state = { block_comment = false, quote = nil, line_comment = false }

	local function scan(line, from, to, scan_row, stop_when_empty)
		if state.line_comment then
			return nil
		end

		local i = from
		while i <= to do
			local char = line:sub(i, i)
			local pair = line:sub(i, i + 1)

			if state.block_comment then
				if pair == "*/" then
					state.block_comment = false
					i = i + 2
				else
					i = i + 1
				end
			elseif state.quote then
				if char == "\\" then
					i = i + 2
				elseif char == state.quote then
					state.quote = nil
					i = i + 1
				else
					i = i + 1
				end
			elseif pair == "/*" then
				state.block_comment = true
				i = i + 2
			elseif comment_token and line:sub(i, i + #comment_token - 1) == comment_token then
				state.line_comment = true
				return nil
			elseif char == '"' then
				state.quote = char
				i = i + 1
			elseif open_for[char] then
				table.insert(stack, open_for[char])
				i = i + 1
			elseif is_close[char] then
				if #stack > 0 then
					table.remove(stack)
					if stop_when_empty and #stack == 0 then
						return { scan_row, i }
					end
				end
				i = i + 1
			else
				i = i + 1
			end
		end

		return nil
	end

	local function finish(target)
		local target_line = vim.api.nvim_buf_get_lines(0, target[1], target[1] + 1, false)[1] or ""
		if target_line:sub(target[2] + 1):match("^%s*;") then
			return nil, true
		end
		return target, true
	end

	scan(lines[1], 1, math.min(col, #lines[1]), row, false)
	if #stack == 0 then
		return nil, false
	end

	local target = scan(lines[1], col + 1, #lines[1], row, true)
	if target then
		return finish(target)
	end

	state.quote = nil
	state.line_comment = false
	for offset = 2, #lines do
		local line = lines[offset]
		target = scan(line, 1, #line, row + offset - 1, true)
		if target then
			return finish(target)
		end
		state.quote = nil
		state.line_comment = false
	end

	return nil, true
end

--- Insert a semicolon at the next logical position without moving the cursor.
function M.insert()
	local row, col = cursor_position()
	local info = collect_treesitter_info()
	local target

	if info then
		if info.error then
			target = pick_missing(info.missing, row, col, false, false)

			if not target then
				local bracket, spanned = bracket_target(row, col)
				target = bracket
				if not target and spanned then
					-- The current span is already terminated (or never closes),
					-- so only fix an earlier missing semicolon, if there is one.
					target = pick_missing(info.missing, row, col, false, true)
					if not target then
						return
					end
				end
			end

			if not target then
				target = pick_missing(info.missing, row, col, false, true)
			end
			if not target then
				target = line_end_target(row)
			end
		else
			-- A missing-only tree (no ERROR nodes) recovers cleanly, so its
			-- missing semicolons describe real logical statement ends.
			target = pick_missing(info.missing, row, col, true, true)
		end
	else
		local bracket, spanned = bracket_target(row, col)
		target = bracket
		if not target and spanned then
			return
		end
		if not target then
			target = line_end_target(row)
		end
	end

	if not target then
		return
	end

	local target_row, target_col = target[1], target[2]
	vim.api.nvim_buf_set_text(0, target_row, target_col, target_row, target_col, { ";" })

	-- Keep the cursor at the same text position, even when the semicolon was
	-- inserted before it.
	if target_row < row or (target_row == row and target_col <= col) then
		local new_col = col
		if target_row == row then
			new_col = new_col + 1
		end
		vim.api.nvim_win_set_cursor(0, { row + 1, new_col })
	end
end

return M
