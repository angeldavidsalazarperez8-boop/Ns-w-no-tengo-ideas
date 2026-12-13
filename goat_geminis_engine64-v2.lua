--!strict
-- Goat Geminis Chess Assistant v2 (Local Engine64 + Piece Values & SEE Guard + 2D/3D Arrows)

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local UserInputService = game:GetService("UserInputService")

local LocalPlayer = Players.LocalPlayer
local PlayerGui = LocalPlayer:WaitForChild("PlayerGui", 10)

local env = (type(getgenv) == "function" and getgenv()) or _G
local getConnections = env.getconnections or getconnections
local getUpvalues = env.getupvalues or getupvalues or (type(debug) == "table" and debug.getupvalues) or nil

local Config = {
	PollInterval = 0.35,
	TraceCooldown = 0.2,
	MaxSearchDepth = 3,
	TimeBudget = 0.22,
	Show2DHints = true,
	Show3DHints = true,
	AutoRefreshOnTurn = true,
	FromColor = Color3.fromRGB(52, 211, 153),
	ToColor = Color3.fromRGB(255, 145, 0),
	ArrowColor = Color3.fromRGB(0, 220, 140),
}

local State = {
	ActiveTable = nil :: any,
	ActiveTableId = nil :: any,
	MySide = nil :: number?, -- 1 = White, -1 = Black
	Turn = nil :: number?, -- 1 = White, -1 = Black
	IsMyTurn = false,
	LastHintText = "Listo",
	LastTraceTime = 0,
	LastBoardHash = "",
	Running = true,
	Minimized = false,
	Hint3DFolder = nil :: Folder?,
	Hint2DGui = nil :: Frame?,
	Hint2DResizeConn = nil :: RBXScriptConnection?,
}

local PIECE_NAMES = {
	[1] = "Peon",
	[2] = "Caballo",
	[3] = "Alfil",
	[4] = "Torre",
	[5] = "Dama",
	[6] = "Rey",
}

-- Escala solicitada: Caballo (2) y Alfil (3) iguales, Torre (4) segunda mas valiosa,
-- Dama (5) la mas valiosa, y Rey (6) sin valor capturable (regido por jaque/mate).
local PIECE_VALUES = {
	[1] = 100, -- Peon
	[2] = 320, -- Caballo
	[3] = 320, -- Alfil (igual al Caballo)
	[4] = 500, -- Torre (segunda mas valiosa)
	[5] = 900, -- Dama (la mas valiosa)
	[6] = 0,   -- Rey sin valor de pieza capturable
}

local PST_KNIGHT = {
	-50,-40,-30,-30,-30,-30,-40,-50,
	-40,-20,  0,  0,  0,  0,-20,-40,
	-30,  0, 10, 15, 15, 10,  0,-30,
	-30,  5, 15, 20, 20, 15,  5,-30,
	-30,  0, 15, 20, 20, 15,  0,-30,
	-30,  5, 10, 15, 15, 10,  5,-30,
	-40,-20,  0,  5,  5,  0,-20,-40,
	-50,-40,-30,-30,-30,-30,-40,-50,
}

local PST_PAWN = {
	 0,  0,  0,  0,  0,  0,  0,  0,
	50, 50, 50, 50, 50, 50, 50, 50,
	10, 10, 20, 30, 30, 20, 10, 10,
	 5,  5, 10, 25, 25, 10,  5,  5,
	 0,  0,  0, 20, 20,  0,  0,  0,
	 5, -5,-10,  0,  0,-10, -5,  5,
	 5, 10, 10,-20,-20, 10, 10,  5,
	 0,  0,  0,  0,  0,  0,  0,  0,
}

local FILES = { "a", "b", "c", "d", "e", "f", "g", "h" }

local function sq64ToAlg(sq: number): string
	if sq < 1 or sq > 64 then return "?" end
	local f = ((sq - 1) % 8) + 1
	local r = ((sq - 1) // 8) + 1
	return (FILES[f] or "?") .. tostring(r)
end

local function algToSq64(sqStr: string): number?
	if #sqStr ~= 2 then return nil end
	local f = string.byte(string.lower(string.sub(sqStr, 1, 1))) - 97
	local r = tonumber(string.sub(sqStr, 2, 2))
	if not r or f < 0 or f > 7 or r < 1 or r > 8 then return nil end
	return (r - 1) * 8 + f + 1
end

local function normalizeSide(val: any): number?
	if type(val) == "number" then
		if val == 1 or val == -1 then return val end
	elseif type(val) == "boolean" then
		return val and 1 or -1
	elseif type(val) == "string" then
		local low = string.lower(val)
		if low == "white" or low == "w" then return 1 end
		if low == "black" or low == "b" then return -1 end
	end
	return nil
end

local function isPlayerSide(entry: any, lp: Player): boolean
	if type(entry) == "table" then
		if lp.UserId and entry.userId == lp.UserId then return true end
		if lp.UserId and entry.UserId == lp.UserId then return true end
		if type(entry.name) == "string" and entry.name == lp.Name then return true end
		if type(entry.Name) == "string" and entry.Name == lp.Name then return true end
	elseif type(entry) == "number" and lp.UserId and entry == lp.UserId then
		return true
	elseif type(entry) == "string" and entry == lp.Name then
		return true
	end
	return false
end

local function normalizeBoard64(rawBoard: any): { number }?
	if type(rawBoard) ~= "table" then return nil end
	local b = table.create(64, 0)
	local count = 0
	for i = 1, 64 do
		local v = tonumber(rawBoard[i]) or 0
		b[i] = v
		if v ~= 0 then count += 1 end
	end
	return count > 0 and b or nil
end

local function boardSignature(b: { number }?, turn: number?): string
	if not b then return "" end
	local parts = table.create(65, "")
	for i = 1, 64 do
		parts[i] = tostring(b[i] or 0)
	end
	parts[65] = "t:" .. tostring(turn or 0)
	return table.concat(parts, ",")
end

local function getActiveTable(): (any, any)
	local remotes = ReplicatedStorage:FindFirstChild("ChessRemotes")
	local tableStateRemote = remotes and remotes:FindFirstChild("TableState")
	if not (tableStateRemote and tableStateRemote:IsA("RemoteEvent")) then
		return nil, nil
	end
	if type(getConnections) ~= "function" or type(getUpvalues) ~= "function" then
		return nil, nil
	end

	local okConns, conns = pcall(getConnections, tableStateRemote.OnClientEvent)
	if not okConns or type(conns) ~= "table" then
		return nil, nil
	end

	local selectedTableId: any = nil
	for _, conn in ipairs(conns) do
		if type(conn.Function) == "function" then
			local okU, ups = pcall(getUpvalues, conn.Function)
			if okU and type(ups) == "table" then
				if type(ups[2]) == "table" and ups[2].tableId ~= nil and selectedTableId == nil then
					selectedTableId = ups[2].tableId
				end
				if type(ups[1]) == "table" then
					local tablesMap = ups[1]
					if selectedTableId ~= nil and type(tablesMap[selectedTableId]) == "table" then
						return tablesMap[selectedTableId], selectedTableId
					end
					for id, tbl in pairs(tablesMap) do
						if type(tbl) == "table" and (rawget(tbl, "board") ~= nil or (type(tbl.data) == "table" and rawget(tbl.data, "board") ~= nil)) then
							local d = (type(tbl.data) == "table") and tbl.data or tbl
							local onBlack = (tbl.seatedBlackId == LocalPlayer.UserId) or (d.seatedBlackId == LocalPlayer.UserId)
								or isPlayerSide(tbl.black, LocalPlayer) or isPlayerSide(d.black, LocalPlayer)
							local onWhite = (tbl.seatedWhiteId == LocalPlayer.UserId) or (d.seatedWhiteId == LocalPlayer.UserId)
								or isPlayerSide(tbl.white, LocalPlayer) or isPlayerSide(d.white, LocalPlayer)
							if onBlack or onWhite then
								return tbl, id
							end
						end
					end
				end
			end
		end
	end

	return nil, selectedTableId
end

local function getMySide(tbl: any): number?
	if type(tbl) ~= "table" then return nil end
	local d = (type(tbl.data) == "table") and tbl.data or tbl

	if (tbl.seatedBlackId == LocalPlayer.UserId) or (d.seatedBlackId == LocalPlayer.UserId)
		or isPlayerSide(tbl.black, LocalPlayer) or isPlayerSide(d.black, LocalPlayer)
	then
		return -1
	end

	if (tbl.seatedWhiteId == LocalPlayer.UserId) or (d.seatedWhiteId == LocalPlayer.UserId)
		or isPlayerSide(tbl.white, LocalPlayer) or isPlayerSide(d.white, LocalPlayer)
	then
		return 1
	end

	return normalizeSide(tbl.color) or normalizeSide(d.color)
end

local function refreshMatchState(): boolean
	local tbl, tid = getActiveTable()
	if tid ~= State.ActiveTableId then
		State.LastBoardHash = ""
	end
	State.ActiveTable = tbl
	State.ActiveTableId = tid

	if type(tbl) ~= "table" then
		State.MySide = nil
		State.Turn = nil
		State.IsMyTurn = false
		return false
	end

	local d = (type(tbl.data) == "table") and tbl.data or tbl
	local b64 = normalizeBoard64(d.board or tbl.board)
	local side = getMySide(tbl)
	local turn = normalizeSide(d.turn) or normalizeSide(tbl.turn)

	State.MySide = side
	State.Turn = turn
	State.IsMyTurn = (side ~= nil and turn ~= nil and side == turn and b64 ~= nil)

	local sig = boardSignature(b64, turn)
	local boardChanged = (sig ~= "" and sig ~= State.LastBoardHash)
	if boardChanged then
		State.LastBoardHash = sig
	end
	return boardChanged
end

-- Motor Local Engine64
local Engine64 = (function()
	local KNIGHT_OFFS = { { -2, -1 }, { -2, 1 }, { -1, -2 }, { -1, 2 }, { 1, -2 }, { 1, 2 }, { 2, -1 }, { 2, 1 } }
	local KING_OFFS = { { -1, -1 }, { 0, -1 }, { 1, -1 }, { -1, 0 }, { 1, 0 }, { -1, 1 }, { 0, 1 }, { 1, 1 } }
	local ORTHO_DIRS = { { 1, 0 }, { -1, 0 }, { 0, 1 }, { 0, -1 } }
	local DIAG_DIRS = { { 1, 1 }, { 1, -1 }, { -1, 1 }, { -1, -1 } }
	local ALL_DIRS = { { 1, 0 }, { -1, 0 }, { 0, 1 }, { 0, -1 }, { 1, 1 }, { 1, -1 }, { -1, 1 }, { -1, -1 } }

	local function detectCastling(b: { number }): number
		local castle = 0
		if b[5] == 6 then
			if b[8] == 4 then castle += 1 end
			if b[1] == 4 then castle += 2 end
		end
		if b[61] == -6 then
			if b[64] == -4 then castle += 4 end
			if b[57] == -4 then castle += 8 end
		end
		return castle
	end

	local function findKing(b: { number }, side: number): number
		local target = side * 6
		for i = 1, 64 do
			if b[i] == target then return i end
		end
		return 0
	end

	local function isAttacked(b: { number }, sq: number, bySide: number): boolean
		if sq < 1 or sq > 64 then return false end
		local f, r = (sq - 1) % 8, (sq - 1) // 8
		local pRank = r - bySide
		if pRank >= 0 and pRank <= 7 then
			local pawn = bySide
			if f > 0 and b[pRank * 8 + f] == pawn then return true end
			if f < 7 and b[pRank * 8 + f + 2] == pawn then return true end
		end
		local kn = bySide * 2
		for _, d in ipairs(KNIGHT_OFFS) do
			local nf, nr = f + d[1], r + d[2]
			if nf >= 0 and nf <= 7 and nr >= 0 and nr <= 7 and b[nr * 8 + nf + 1] == kn then return true end
		end
		local kg = bySide * 6
		for _, d in ipairs(KING_OFFS) do
			local nf, nr = f + d[1], r + d[2]
			if nf >= 0 and nf <= 7 and nr >= 0 and nr <= 7 and b[nr * 8 + nf + 1] == kg then return true end
		end
		local rk, qn = bySide * 4, bySide * 5
		for _, d in ipairs(ORTHO_DIRS) do
			local nf, nr = f + d[1], r + d[2]
			while nf >= 0 and nf <= 7 and nr >= 0 and nr <= 7 do
				local p = b[nr * 8 + nf + 1]
				if p ~= 0 then
					if p == rk or p == qn then return true end
					break
				end
				nf += d[1]; nr += d[2]
			end
		end
		local bs = bySide * 3
		for _, d in ipairs(DIAG_DIRS) do
			local nf, nr = f + d[1], r + d[2]
			while nf >= 0 and nf <= 7 and nr >= 0 and nr <= 7 do
				local p = b[nr * 8 + nf + 1]
				if p ~= 0 then
					if p == bs or p == qn then return true end
					break
				end
				nf += d[1]; nr += d[2]
			end
		end
		return false
	end

	local function makeMove(b: { number }, castle: number, epSq: number, mv: any)
		local f, t, promo = mv.from64, mv.to64, mv.promo or 0
		local moved = b[f] or 0
		local captured = b[t] or 0
		local epCapSq, rookFrom, rookTo, oldRook = 0, 0, 0, 0
		local turn = moved > 0 and 1 or -1

		if math.abs(moved) == 1 and t == epSq and captured == 0 then
			epCapSq = t - 8 * turn
			captured = b[epCapSq] or 0
			b[epCapSq] = 0
		elseif math.abs(moved) == 6 and math.abs(t - f) == 2 then
			if t > f then rookFrom, rookTo = t + 1, t - 1 else rookFrom, rookTo = t - 2, t + 1 end
			oldRook = b[rookFrom] or 0
			b[rookTo] = oldRook
			b[rookFrom] = 0
		end

		b[f] = 0
		b[t] = (promo ~= 0) and (turn * promo) or moved

		local newCastle = castle
		if newCastle ~= 0 then
			if f == 5 then newCastle = bit32.band(newCastle, 12)
			elseif f == 8 or t == 8 then newCastle = bit32.band(newCastle, 14)
			elseif f == 1 or t == 1 then newCastle = bit32.band(newCastle, 13) end
			if f == 61 then newCastle = bit32.band(newCastle, 3)
			elseif f == 64 or t == 64 then newCastle = bit32.band(newCastle, 11)
			elseif f == 57 or t == 57 then newCastle = bit32.band(newCastle, 7) end
		end
		local newEp = (math.abs(moved) == 1 and math.abs(t - f) == 16) and ((f + t) // 2) or 0
		return { f = f, t = t, m = moved, c = captured, ep = epCapSq, rf = rookFrom, rt = rookTo, rk = oldRook }, newCastle, newEp
	end

	local function unmakeMove(b: { number }, u: any)
		b[u.f] = u.m
		b[u.t] = (u.ep == 0) and u.c or 0
		if u.ep ~= 0 then b[u.ep] = u.c end
		if u.rf ~= 0 then b[u.rf] = u.rk; b[u.rt] = 0 end
	end

	local function legalMoves(b: { number }, turn: number, castle: number, epSq: number)
		local pseudo = {}
		local opp = -turn
		local promoRanks = { 5, 4, 3, 2 }

		local function addPseudo(f: number, t: number, pr: number)
			table.insert(pseudo, { from64 = f, to64 = t, promo = pr })
		end

		for sq = 1, 64 do
			local p = b[sq] or 0
			if p ~= 0 and (p > 0) == (turn > 0) then
				local ap = math.abs(p)
				local f, r = (sq - 1) % 8, (sq - 1) // 8
				if ap == 1 then
					local nr = r + turn
					if nr >= 0 and nr <= 7 then
						local fwd = nr * 8 + f + 1
						local isPromo = (nr == 7 or nr == 0)
						if b[fwd] == 0 then
							if isPromo then
								for _, pr in ipairs(promoRanks) do addPseudo(sq, fwd, pr) end
							else
								addPseudo(sq, fwd, 0)
								if (turn == 1 and r == 1) or (turn == -1 and r == 6) then
									local fwd2 = (nr + turn) * 8 + f + 1
									if b[fwd2] == 0 then addPseudo(sq, fwd2, 0) end
								end
							end
						end
						for _, df in ipairs({ -1, 1 }) do
							local nf = f + df
							if nf >= 0 and nf <= 7 then
								local capSq = nr * 8 + nf + 1
								local target = b[capSq] or 0
								if (target ~= 0 and (target > 0) ~= (turn > 0)) or (epSq ~= 0 and capSq == epSq) then
									if isPromo then
										for _, pr in ipairs(promoRanks) do addPseudo(sq, capSq, pr) end
									else
										addPseudo(sq, capSq, 0)
									end
								end
							end
						end
					end
				elseif ap == 2 or ap == 6 then
					for _, d in ipairs(ap == 2 and KNIGHT_OFFS or KING_OFFS) do
						local nf, nr = f + d[1], r + d[2]
						if nf >= 0 and nf <= 7 and nr >= 0 and nr <= 7 then
							local tSq = nr * 8 + nf + 1
							local target = b[tSq] or 0
							if target == 0 or (target > 0) ~= (turn > 0) then
								addPseudo(sq, tSq, 0)
							end
						end
					end
					if ap == 6 then
						if turn == 1 and sq == 5 then
							if bit32.band(castle, 1) ~= 0 and b[6] == 0 and b[7] == 0 and b[8] == 4
								and not isAttacked(b, 5, opp) and not isAttacked(b, 6, opp) and not isAttacked(b, 7, opp) then
								addPseudo(5, 7, 0)
							end
							if bit32.band(castle, 2) ~= 0 and b[4] == 0 and b[3] == 0 and b[2] == 0 and b[1] == 4
								and not isAttacked(b, 5, opp) and not isAttacked(b, 4, opp) and not isAttacked(b, 3, opp) then
								addPseudo(5, 3, 0)
							end
						elseif turn == -1 and sq == 61 then
							if bit32.band(castle, 4) ~= 0 and b[62] == 0 and b[63] == 0 and b[64] == -4
								and not isAttacked(b, 61, opp) and not isAttacked(b, 62, opp) and not isAttacked(b, 63, opp) then
								addPseudo(61, 63, 0)
							end
							if bit32.band(castle, 8) ~= 0 and b[60] == 0 and b[59] == 0 and b[58] == 0 and b[57] == -4
								and not isAttacked(b, 61, opp) and not isAttacked(b, 60, opp) and not isAttacked(b, 59, opp) then
								addPseudo(61, 59, 0)
							end
						end
					end
				else
					local dirs = (ap == 3 and DIAG_DIRS) or (ap == 4 and ORTHO_DIRS) or ALL_DIRS
					for _, d in ipairs(dirs) do
						local nf, nr = f + d[1], r + d[2]
						while nf >= 0 and nf <= 7 and nr >= 0 and nr <= 7 do
							local tSq = nr * 8 + nf + 1
							local target = b[tSq] or 0
							if target == 0 then
								addPseudo(sq, tSq, 0)
							else
								if (target > 0) ~= (turn > 0) then addPseudo(sq, tSq, 0) end
								break
							end
							nf += d[1]; nr += d[2]
						end
					end
				end
			end
		end

		local out = {}
		for _, mv in ipairs(pseudo) do
			local u = makeMove(b, castle, epSq, mv)
			local kSq = findKing(b, turn)
			local safe = (kSq == 0) or not isAttacked(b, kSq, opp)
			unmakeMove(b, u)
			if safe then table.insert(out, mv) end
		end
		return out
	end

	local function seeMove(b: { number }, fromSq: number, toSq: number, promo: number?): number
		local mover = b[fromSq] or 0
		if mover == 0 then return 0 end
		local side = mover > 0 and 1 or -1
		local pr = promo or 0
		local victimType = math.abs(b[toSq] or 0)
		local epCap = 0
		if victimType == 0 and math.abs(mover) == 1 and ((fromSq - toSq) % 8 ~= 0) then
			victimType = 1
			local cand = toSq - 8 * side
			if cand >= 1 and cand <= 64 and b[cand] ~= 0 then epCap = cand end
		end
		local onSqType = (pr ~= 0) and pr or math.abs(mover)
		local gain = table.create(16, 0)
		local cSq = table.create(16, 0)
		local cVal = table.create(16, 0)
		local cN = 0

		local function clearSq(sq: number)
			cN += 1
			cSq[cN] = sq
			cVal[cN] = b[sq]
			b[sq] = 0
		end

		local d = 1
		gain[1] = (PIECE_VALUES[victimType] or 0) + ((pr ~= 0) and ((PIECE_VALUES[pr] or 900) - 100) or 0)
		clearSq(fromSq)
		if epCap ~= 0 then clearSq(epCap) end

		local f0, r0 = (toSq - 1) % 8, (toSq - 1) // 8
		local curSide = -side
		local curVal = PIECE_VALUES[onSqType] or 100

		local function leastAttacker(attSide: number): (number, number)
			local pRank = r0 - attSide
			if pRank >= 0 and pRank <= 7 then
				for _, df in ipairs({ -1, 1 }) do
					local nf = f0 + df
					if nf >= 0 and nf <= 7 then
						local sq = pRank * 8 + nf + 1
						if b[sq] == attSide then return sq, 1 end
					end
				end
			end
			for _, off in ipairs(KNIGHT_OFFS) do
				local nf, nr = f0 + off[1], r0 + off[2]
				if nf >= 0 and nf <= 7 and nr >= 0 and nr <= 7 then
					local sq = nr * 8 + nf + 1
					if b[sq] == attSide * 2 then return sq, 2 end
				end
			end
			local bestSq, bestType = 0, 99
			for _, off in ipairs(DIAG_DIRS) do
				local nf, nr = f0 + off[1], r0 + off[2]
				while nf >= 0 and nf <= 7 and nr >= 0 and nr <= 7 do
					local sq = nr * 8 + nf + 1
					local p = b[sq] or 0
					if p ~= 0 then
						if (p == attSide * 3 or p == attSide * 5) and math.abs(p) < bestType then
							bestSq, bestType = sq, math.abs(p)
						end
						break
					end
					nf += off[1]; nr += off[2]
				end
			end
			for _, off in ipairs(ORTHO_DIRS) do
				local nf, nr = f0 + off[1], r0 + off[2]
				while nf >= 0 and nf <= 7 and nr >= 0 and nr <= 7 do
					local sq = nr * 8 + nf + 1
					local p = b[sq] or 0
					if p ~= 0 then
						if (p == attSide * 4 or p == attSide * 5) and math.abs(p) < bestType then
							bestSq, bestType = sq, math.abs(p)
						end
						break
					end
					nf += off[1]; nr += off[2]
				end
			end
			if bestSq ~= 0 then return bestSq, bestType end
			return 0, 0
		end

		while d < 14 do
			local attSq, attType = leastAttacker(curSide)
			if attSq == 0 then break end
			d += 1
			gain[d] = curVal - gain[d - 1]
			if math.max(-gain[d - 1], gain[d]) < 0 then break end
			clearSq(attSq)
			curVal = PIECE_VALUES[attType] or 0
			curSide = -curSide
		end
		for i = cN, 1, -1 do
			b[cSq[i]] = cVal[i]
		end
		for i = d - 1, 1, -1 do
			gain[i] = -math.max(-gain[i], gain[i + 1])
		end
		return gain[1]
	end

	local function evalStatic(b: { number }, sideToMove: number): number
		local score = 0
		for sq = 1, 64 do
			local p = b[sq] or 0
			if p ~= 0 then
				local absP = math.abs(p)
				local val = PIECE_VALUES[absP] or 0
				local f = (sq - 1) % 8
				local r = (sq - 1) // 8
				local pstIdx = (p > 0) and ((7 - r) * 8 + f + 1) or (r * 8 + f + 1)
				if absP == 1 then
					val += PST_PAWN[pstIdx] or 0
				elseif absP == 2 then
					val += PST_KNIGHT[pstIdx] or 0
				elseif absP == 3 or absP == 5 then
					val += ((3.5 - math.abs(f - 3.5)) + (3.5 - math.abs(r - 3.5))) * 3
				end
				score += (p > 0) and val or -val
			end
		end
		return score * sideToMove
	end

	local function hasLegalMove(b: { number }, turn: number, castle: number, epSq: number): boolean
		return #legalMoves(b, turn, castle, epSq) > 0
	end

	local function findMateInOne(b: { number }, turn: number, castle: number, epSq: number, legals: { any })
		local opp = -turn
		local oppK = findKing(b, opp)
		if oppK == 0 then return nil end
		for _, mv in ipairs(legals) do
			local u, nc, nep = makeMove(b, castle, epSq, mv)
			local isMate = isAttacked(b, oppK, turn) and not hasLegalMove(b, opp, nc, nep)
			unmakeMove(b, u)
			if isMate then return mv end
		end
		return nil
	end

	local function search(boardIn: { number }, turn: number, maxDepth: number, timeBudgetSec: number)
		local castle = detectCastling(boardIn)
		local epSq = 0
		local b = table.clone(boardIn)
		local rootLegals = legalMoves(b, turn, castle, epSq)
		if #rootLegals == 0 then return nil, 0 end

		local mate1 = findMateInOne(b, turn, castle, epSq, rootLegals)
		if mate1 then
			return mate1, 99999
		end

		local deadline = os.clock() + math.clamp(timeBudgetSec, 0.04, 0.45)
		local sliceStart = os.clock()
		local nodes = 0
		local aborted = false

		local function checkBudget(): boolean
			nodes += 1
			local now = os.clock()
			if now > deadline then aborted = true; return true end
			if nodes % 6 == 0 and (now - sliceStart) >= 0.002 then
				task.wait()
				sliceStart = os.clock()
				if os.clock() > deadline or not State.Running then aborted = true; return true end
			end
			return false
		end

		local function orderMoves(mvs: { any }, onlyTactical: boolean, ply: number?)
			local scored = {}
			local isRoot = (ply == 0)
			for _, m in ipairs(mvs) do
				local cap = math.abs(b[m.to64] or 0)
				local promo = m.promo or 0
				if not onlyTactical or cap > 0 or promo > 0 then
					local att = math.abs(b[m.from64] or 0)
					local capVal = PIECE_VALUES[cap] or 0
					local attVal = PIECE_VALUES[att] or 0
					local sc = (cap > 0 and (10000 + capVal * 4 - attVal) or 0) + (promo * 500)
					local see = (cap > 0 or isRoot) and seeMove(b, m.from64, m.to64, promo) or 0
					if cap > 0 or isRoot then
						sc += (see >= 0) and (2500 + see) or (see * 3 - 20000)
					end
					-- Evitar colgar piezas valiosas en jugadas no tacticas de raiz o ramas
					if cap == 0 and att >= 2 and not isAttacked(b, m.from64, -turn) and isAttacked(b, m.to64, -turn) then
						sc -= attVal * 2
					end
					table.insert(scored, { m = m, s = sc, see = see })
				end
			end
			table.sort(scored, function(x, y) return x.s > y.s end)
			local out = table.create(#scored)
			for i, e in ipairs(scored) do out[i] = e.m end
			return out
		end

		local function quiesce(cSide: number, cCastle: number, cEp: number, alpha: number, beta: number, qply: number): number
			if checkBudget() then return alpha end
			local stand = evalStatic(b, cSide)
			if stand >= beta then return beta end
			if stand > alpha then alpha = stand end
			if qply >= 5 then return alpha end

			local tacs = orderMoves(legalMoves(b, cSide, cCastle, cEp), true, 1)
			for i = 1, math.min(12, #tacs) do
				local m = tacs[i]
				if seeMove(b, m.from64, m.to64, m.promo) >= 0 then
					local u, nc, nep = makeMove(b, cCastle, cEp, m)
					local sc = -quiesce(-cSide, nc, nep, -beta, -alpha, qply + 1)
					unmakeMove(b, u)
					if aborted then return alpha end
					if sc >= beta then return beta end
					if sc > alpha then alpha = sc end
				end
			end
			return alpha
		end

		local function ab(cSide: number, cCastle: number, cEp: number, depth: number, alpha: number, beta: number, ply: number, preLegals: { any }?): (number, any)
			if checkBudget() then return alpha, nil end
			local mvs = preLegals or legalMoves(b, cSide, cCastle, cEp)
			if #mvs == 0 then
				local kSq = findKing(b, cSide)
				return (kSq ~= 0 and isAttacked(b, kSq, -cSide)) and (-90000 + ply) or 0, nil
			end
			if depth <= 0 then
				return quiesce(cSide, cCastle, cEp, alpha, beta, 0), nil
			end
			local bestMv: any = nil
			local ordered = orderMoves(mvs, false, ply)
			local branchCap = (ply == 0) and #ordered or math.min(28, #ordered)
			for i = 1, branchCap do
				local m = ordered[i]
				local cap = math.abs(b[m.to64] or 0)
				if cap > 0 and seeMove(b, m.from64, m.to64, m.promo) < -50 and #ordered > 1 then
					continue
				end
				local u, nc, nep = makeMove(b, cCastle, cEp, m)
				local sc = -ab(-cSide, nc, nep, depth - 1, -beta, -alpha, ply + 1, nil)
				unmakeMove(b, u)
				if aborted then return alpha, bestMv end
				if sc > alpha then alpha = sc; bestMv = m end
				if alpha >= beta then break end
			end
			return alpha, bestMv
		end

		local bestMv: any = rootLegals[1]
		local bestScore = 0
		for d = 1, maxDepth do
			aborted = false
			local sc, mv = ab(turn, castle, epSq, d, -100000, 100000, 0, rootLegals)
			if aborted then break end
			if mv then bestMv = mv; bestScore = sc end
		end
		return bestMv, bestScore
	end

	return {
		search = search,
		seeMove = seeMove,
	}
end)()

-- Limpieza y Dibujo de Flechas 2D y 3D
local function clear2DHints()
	if State.Hint2DResizeConn then
		State.Hint2DResizeConn:Disconnect()
		State.Hint2DResizeConn = nil
	end
	if State.Hint2DGui then
		State.Hint2DGui:Destroy()
		State.Hint2DGui = nil
	end
end

local function clear3DHints()
	if State.Hint3DFolder and State.Hint3DFolder.Parent then
		State.Hint3DFolder:Destroy()
	end
	State.Hint3DFolder = nil
end

local function clearVisualHints()
	clear2DHints()
	clear3DHints()
end

local function isBoardFlipped(tbl: any, mySide: number?): boolean
	if type(tbl) == "table" then
		if type(tbl.flipped) == "boolean" then return tbl.flipped end
		if type(tbl.data) == "table" and type(tbl.data.flipped) == "boolean" then return tbl.data.flipped end
	end
	return mySide == -1
end

local function squareToCellCoords(sq: number, flipped: boolean): (number, number)
	local f = (sq - 1) % 8
	local r = (sq - 1) // 8
	return flipped and (7 - f) or f, flipped and r or (7 - r)
end

local function drawArrowSegment2D(parent: Instance, p1: Vector2, p2: Vector2, thickness: number, color: Color3, zIndex: number)
	local diff = p2 - p1
	local len = diff.Magnitude
	if len < 1 then return end
	local mid = (p1 + p2) * 0.5
	local line = Instance.new("Frame")
	line.Name = "ArrowSeg"
	line.BorderSizePixel = 0
	line.BackgroundColor3 = color
	line.BackgroundTransparency = 0.12
	line.AnchorPoint = Vector2.new(0.5, 0.5)
	line.Position = UDim2.fromOffset(mid.X, mid.Y)
	line.Size = UDim2.fromOffset(len + thickness * 0.4, thickness)
	line.Rotation = math.deg(math.atan2(diff.Y, diff.X))
	line.ZIndex = zIndex
	line.Parent = parent

	local corner = Instance.new("UICorner")
	corner.CornerRadius = UDim.new(1, 0)
	corner.Parent = line
end

local function createSquareBox2D(parent: Instance, sq: number, flipped: boolean, color: Color3, badgeText: string, zIndex: number)
	local fx, fy = squareToCellCoords(sq, flipped)
	local box = Instance.new("Frame")
	box.Name = "HintSq_" .. tostring(sq)
	box.BackgroundColor3 = color
	box.BackgroundTransparency = 0.68
	box.BorderSizePixel = 0
	box.Position = UDim2.fromScale(fx / 8, fy / 8)
	box.Size = UDim2.fromScale(0.125, 0.125)
	box.ZIndex = zIndex
	box.Parent = parent

	local corner = Instance.new("UICorner")
	corner.CornerRadius = UDim.new(0.12, 0)
	corner.Parent = box

	local stroke = Instance.new("UIStroke")
	stroke.Color = color
	stroke.Thickness = 2
	stroke.Transparency = 0.15
	stroke.Parent = box

	local lbl = Instance.new("TextLabel")
	lbl.BackgroundColor3 = color
	lbl.BackgroundTransparency = 0.15
	lbl.BorderSizePixel = 0
	lbl.AnchorPoint = Vector2.new(1, 0)
	lbl.Position = UDim2.fromScale(0.96, 0.04)
	lbl.Size = UDim2.fromScale(0.56, 0.22)
	lbl.Font = Enum.Font.GothamBold
	lbl.Text = badgeText
	lbl.TextColor3 = Color3.fromRGB(15, 20, 28)
	lbl.TextScaled = true
	lbl.ZIndex = zIndex + 2
	lbl.Parent = box

	local lCorner = Instance.new("UICorner")
	lCorner.CornerRadius = UDim.new(0.3, 0)
	lCorner.Parent = lbl
end

local function findBoardFrame2D(): GuiObject?
	if not PlayerGui then return nil end
	local b2d = PlayerGui:FindFirstChild("Board2D")
	if b2d and b2d:IsA("ScreenGui") and b2d.Enabled then
		local b = b2d:FindFirstChild("Board")
		if b and b:IsA("GuiObject") and b.Visible then
			local sqContainer = b:FindFirstChild("Squares")
			if sqContainer and sqContainer:IsA("GuiObject") and sqContainer.Visible then
				return sqContainer
			end
			return b
		end
	end
	for _, desc in ipairs(PlayerGui:GetDescendants()) do
		if desc.Name == "Board" and desc:IsA("GuiObject") and desc.Visible then
			return desc
		end
	end
	return nil
end

local function drawHint2D(fromSq: number, toSq: number, isCapture: boolean, flipped: boolean): boolean
	clear2DHints()
	if not Config.Show2DHints then return false end
	local frame = findBoardFrame2D()
	if not frame then return false end

	local absSize = frame.AbsoluteSize
	if absSize.X < 40 or absSize.Y < 40 then
		absSize = Vector2.new(480, 480)
	end

	local container = Instance.new("Frame")
	container.Name = "GoatGeminisHint2D"
	container.BackgroundTransparency = 1
	container.Size = UDim2.fromScale(1, 1)
	container.ZIndex = 50
	container.Parent = frame
	State.Hint2DGui = container

	createSquareBox2D(container, fromSq, flipped, Config.FromColor, sq64ToAlg(fromSq), 51)
	createSquareBox2D(container, toSq, flipped, Config.ToColor, (isCapture and "x" or ">") .. sq64ToAlg(toSq), 51)

	local cellW, cellH = absSize.X / 8, absSize.Y / 8
	local cellMin = math.min(cellW, cellH)
	local fx1, fy1 = squareToCellCoords(fromSq, flipped)
	local fx2, fy2 = squareToCellCoords(toSq, flipped)
	local pFrom = Vector2.new((fx1 + 0.5) * cellW, (fy1 + 0.5) * cellH)
	local pTo = Vector2.new((fx2 + 0.5) * cellW, (fy2 + 0.5) * cellH)
	if (pTo - pFrom).Magnitude < 1 then return true end

	local df = math.abs((fromSq - 1) % 8 - (toSq - 1) % 8)
	local dr = math.abs((fromSq - 1) // 8 - (toSq - 1) // 8)
	local isKnight = (df == 1 and dr == 2) or (df == 2 and dr == 1)

	local thickness = math.max(4, math.round(cellMin * 0.11))
	local startOffset = cellMin * 0.16
	local tipBack = cellMin * 0.18
	local headLen = cellMin * 0.34
	local lastDir: Vector2
	local tipPoint: Vector2

	if isKnight then
		local delta = pTo - pFrom
		local elbow = math.abs(delta.X) > math.abs(delta.Y) and Vector2.new(pTo.X, pFrom.Y) or Vector2.new(pFrom.X, pTo.Y)
		local dir1 = (elbow - pFrom).Unit
		local dir2 = (pTo - elbow).Unit
		lastDir = dir2
		tipPoint = pTo - dir2 * tipBack
		drawArrowSegment2D(container, pFrom + dir1 * startOffset, elbow, thickness, Config.ArrowColor, 52)
		drawArrowSegment2D(container, elbow, tipPoint, thickness, Config.ArrowColor, 52)
	else
		local dir = (pTo - pFrom).Unit
		lastDir = dir
		tipPoint = pTo - dir * tipBack
		drawArrowSegment2D(container, pFrom + dir * startOffset, tipPoint, thickness, Config.ArrowColor, 52)
	end

	local wingAngle = math.rad(38)
	for _, sign in ipairs({ 1, -1 }) do
		local a = wingAngle * sign
		local cosA, sinA = math.cos(a), math.sin(a)
		local rot = Vector2.new(lastDir.X * cosA - lastDir.Y * sinA, lastDir.X * sinA + lastDir.Y * cosA)
		drawArrowSegment2D(container, tipPoint, tipPoint - rot * headLen, thickness, Config.ArrowColor, 53)
	end

	State.Hint2DResizeConn = frame:GetPropertyChangedSignal("AbsoluteSize"):Connect(function()
		if State.Running and State.IsMyTurn then
			task.defer(drawHint2D, fromSq, toSq, isCapture, flipped)
		end
	end)
	return true
end

local function resolveSqPart3D(tbl: any, sq64: number): BasePart?
	local alg = string.lower(sq64ToAlg(sq64))
	if type(tbl) == "table" and typeof(tbl.squares) == "Instance" then
		local p = tbl.squares:FindFirstChild(tostring(sq64)) or tbl.squares:FindFirstChild(alg)
		if p and p:IsA("BasePart") then return p end
	end
	local boardRoot = workspace:FindFirstChild("Board", true) or workspace:FindFirstChild("ChessBoard", true) or workspace:FindFirstChild("ChessTables", true)
	if not boardRoot then return nil end
	for _, desc in ipairs(boardRoot:GetDescendants()) do
		if desc:IsA("BasePart") then
			local n = string.lower(desc.Name)
			if n == alg or n == tostring(sq64) then
				return desc
			end
		end
	end
	return nil
end

local function drawHint3D(tbl: any, fromSq: number, toSq: number): boolean
	clear3DHints()
	if not Config.Show3DHints then return false end
	local fromPart = resolveSqPart3D(tbl, fromSq)
	local toPart = resolveSqPart3D(tbl, toSq)
	if not fromPart or not toPart then return false end

	local folder = Instance.new("Folder")
	folder.Name = "GoatGeminisHint3D"
	folder.Parent = workspace.CurrentCamera or workspace
	State.Hint3DFolder = folder

	local function makePad(sqPart: BasePart, color: Color3)
		local pad = Instance.new("Part")
		pad.Anchored = true
		pad.CanCollide = false
		pad.CanQuery = false
		pad.CanTouch = false
		pad.CastShadow = false
		pad.Material = Enum.Material.SmoothPlastic
		pad.Color = color
		pad.Transparency = 0.68
		pad.Size = Vector3.new(sqPart.Size.X * 0.88, 0.015, sqPart.Size.Z * 0.88)
		pad.CFrame = sqPart.CFrame * CFrame.new(0, sqPart.Size.Y * 0.5 + 0.01, 0)
		pad.Parent = folder
	end

	local function makeBar(p1: Vector3, p2: Vector3, color: Color3, width: number)
		local diff = p2 - p1
		local len = diff.Magnitude
		if len < 0.04 then return end
		local bar = Instance.new("Part")
		bar.Anchored = true
		bar.CanCollide = false
		bar.CanQuery = false
		bar.CanTouch = false
		bar.CastShadow = false
		bar.Material = Enum.Material.Neon
		bar.Color = color
		bar.Transparency = 0.15
		bar.Size = Vector3.new(width, 0.02, len)
		bar.CFrame = CFrame.lookAt((p1 + p2) * 0.5, p2)
		bar.Parent = folder
	end

	makePad(fromPart, Config.FromColor)
	makePad(toPart, Config.ToColor)

	local lift = math.max(fromPart.Size.Y, toPart.Size.Y) * 0.5 + 0.04
	local pA = fromPart.Position + Vector3.new(0, lift, 0)
	local pB = toPart.Position + Vector3.new(0, lift, 0)
	local width = math.max(0.08, math.min(fromPart.Size.X, fromPart.Size.Z) * 0.14)

	local df = math.abs((fromSq - 1) % 8 - (toSq - 1) % 8)
	local dr = math.abs((fromSq - 1) // 8 - (toSq - 1) // 8)
	local dir: Vector3
	local tipPoint: Vector3

	if (df == 1 and dr == 2) or (df == 2 and dr == 1) then
		local cSq = (dr == 2) and (((toSq - 1) // 8) * 8 + ((fromSq - 1) % 8) + 1) or (((fromSq - 1) // 8) * 8 + ((toSq - 1) % 8) + 1)
		local cPart = resolveSqPart3D(tbl, cSq)
		if cPart then
			local pC = cPart.Position + Vector3.new(0, lift, 0)
			makeBar(pA, pC, Config.ArrowColor, width)
			dir = (pB - pC).Unit
			tipPoint = pB - dir * (width * 0.8)
			makeBar(pC, tipPoint, Config.ArrowColor, width)
		else
			dir = (pB - pA).Unit
			tipPoint = pB - dir * (width * 0.8)
			makeBar(pA, tipPoint, Config.ArrowColor, width)
		end
	else
		dir = (pB - pA).Unit
		tipPoint = pB - dir * (width * 0.8)
		makeBar(pA, tipPoint, Config.ArrowColor, width)
	end

	local headLen = width * 2.6
	local perp = Vector3.new(-dir.Z, 0, dir.X)
	makeBar(pB, tipPoint - dir * (headLen * 0.4) + perp * (headLen * 0.55), Config.ArrowColor, width * 0.9)
	makeBar(pB, tipPoint - dir * (headLen * 0.4) - perp * (headLen * 0.55), Config.ArrowColor, width * 0.9)
	return true
end

local function computeCandidateMove(tbl: any)
	if type(tbl) ~= "table" then
		return nil, "Sin tablero activo"
	end
	local d = (type(tbl.data) == "table") and tbl.data or tbl
	local b64 = normalizeBoard64(d.board or tbl.board)
	if not b64 then
		return nil, "Tablero vacio o invalido"
	end

	local mySide = State.MySide
	if not mySide then
		return nil, "Color no detectado"
	end

	local bestMv, bestScore = Engine64.search(b64, mySide, Config.MaxSearchDepth, Config.TimeBudget)
	if not bestMv then
		return nil, "Sin jugadas legales"
	end

	local pieceVal = tonumber(b64[bestMv.from64]) or 0
	local pType = math.abs(pieceVal)
	local fromAlg = sq64ToAlg(bestMv.from64)
	local toAlg = sq64ToAlg(bestMv.to64)
	local pName = PIECE_NAMES[pType] or "Pieza"
	local isCapture = (tonumber(b64[bestMv.to64]) or 0) ~= 0
	local evalStr = (bestScore >= 90000) and "Mate" or string.format("%+.2f", (bestScore or 0) / 100)

	return {
		fromIndex = bestMv.from64,
		toIndex = bestMv.to64,
		fromAlg = fromAlg,
		toAlg = toAlg,
		isCapture = isCapture,
		label = string.format("%s: %s -> %s (%s)", pName, fromAlg, toAlg, evalStr),
	}, nil
end

local function traceSuggestedMove(force: boolean?)
	local now = os.clock()
	if not force and (now - State.LastTraceTime < Config.TraceCooldown) then
		return
	end
	State.LastTraceTime = now

	refreshMatchState()
	if not State.IsMyTurn then
		State.LastHintText = "No es tu turno"
		clearVisualHints()
		return
	end

	local moveInfo, errMsg = computeCandidateMove(State.ActiveTable)
	if not moveInfo then
		State.LastHintText = errMsg or "Sin jugada"
		clearVisualHints()
		return
	end

	State.LastHintText = moveInfo.label
	clearVisualHints()

	local flipped = isBoardFlipped(State.ActiveTable, State.MySide)
	drawHint2D(moveInfo.fromIndex, moveInfo.toIndex, moveInfo.isCapture, flipped)
	drawHint3D(State.ActiveTable, moveInfo.fromIndex, moveInfo.toIndex)
end

-- Interfaz UI
local function createUi()
	local oldGui = PlayerGui:FindFirstChild("ChessAssistantLiteUI")
	if oldGui then
		oldGui:Destroy()
	end

	local screenGui = Instance.new("ScreenGui")
	screenGui.Name = "ChessAssistantLiteUI"
	screenGui.ResetOnSpawn = false
	screenGui.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
	screenGui.Parent = PlayerGui

	local mainFrame = Instance.new("Frame")
	mainFrame.Name = "MainPanel"
	mainFrame.Size = UDim2.new(0, 268, 0, 152)
	mainFrame.Position = UDim2.new(0, 20, 0.35, 0)
	mainFrame.BackgroundColor3 = Color3.fromRGB(22, 24, 30)
	mainFrame.BorderSizePixel = 0
	mainFrame.Active = true
	mainFrame.Draggable = true
	mainFrame.Parent = screenGui

	local corner = Instance.new("UICorner")
	corner.CornerRadius = UDim.new(0, 10)
	corner.Parent = mainFrame

	local stroke = Instance.new("UIStroke")
	stroke.Color = Color3.fromRGB(65, 72, 92)
	stroke.Thickness = 1
	stroke.Parent = mainFrame

	local titleLabel = Instance.new("TextLabel")
	titleLabel.Size = UDim2.new(1, -66, 0, 28)
	titleLabel.Position = UDim2.new(0, 10, 0, 4)
	titleLabel.BackgroundTransparency = 1
	titleLabel.Text = "Goat Geminis Engine64 v2"
	titleLabel.TextColor3 = Color3.fromRGB(240, 244, 255)
	titleLabel.TextXAlignment = Enum.TextXAlignment.Left
	titleLabel.Font = Enum.Font.GothamBold
	titleLabel.TextSize = 13
	titleLabel.Parent = mainFrame

	local minBtn = Instance.new("TextButton")
	minBtn.Size = UDim2.new(0, 24, 0, 22)
	minBtn.Position = UDim2.new(1, -56, 0, 7)
	minBtn.BackgroundColor3 = Color3.fromRGB(40, 44, 56)
	minBtn.Text = "-"
	minBtn.TextColor3 = Color3.fromRGB(230, 235, 245)
	minBtn.Font = Enum.Font.GothamBold
	minBtn.TextSize = 14
	minBtn.Parent = mainFrame

	local minCorner = Instance.new("UICorner")
	minCorner.CornerRadius = UDim.new(0, 6)
	minCorner.Parent = minBtn

	local closeBtn = Instance.new("TextButton")
	closeBtn.Size = UDim2.new(0, 24, 0, 22)
	closeBtn.Position = UDim2.new(1, -28, 0, 7)
	closeBtn.BackgroundColor3 = Color3.fromRGB(130, 38, 46)
	closeBtn.Text = "X"
	closeBtn.TextColor3 = Color3.fromRGB(255, 240, 240)
	closeBtn.Font = Enum.Font.GothamBold
	closeBtn.TextSize = 12
	closeBtn.Parent = mainFrame

	local closeCorner = Instance.new("UICorner")
	closeCorner.CornerRadius = UDim.new(0, 6)
	closeCorner.Parent = closeBtn

	local bodyFrame = Instance.new("Frame")
	bodyFrame.Name = "Body"
	bodyFrame.Size = UDim2.new(1, -16, 1, -38)
	bodyFrame.Position = UDim2.new(0, 8, 0, 34)
	bodyFrame.BackgroundTransparency = 1
	bodyFrame.Parent = mainFrame

	local turnLabel = Instance.new("TextLabel")
	turnLabel.Size = UDim2.new(1, 0, 0, 22)
	turnLabel.Position = UDim2.new(0, 0, 0, 0)
	turnLabel.BackgroundTransparency = 1
	turnLabel.Text = "Estado: Esperando partida..."
	turnLabel.TextColor3 = Color3.fromRGB(190, 198, 214)
	turnLabel.TextXAlignment = Enum.TextXAlignment.Left
	turnLabel.Font = Enum.Font.GothamMedium
	turnLabel.TextSize = 12
	turnLabel.Parent = bodyFrame

	local hintLabel = Instance.new("TextLabel")
	hintLabel.Size = UDim2.new(1, 0, 0, 24)
	hintLabel.Position = UDim2.new(0, 0, 0, 24)
	hintLabel.BackgroundTransparency = 1
	hintLabel.Text = "Sugerencia: -"
	hintLabel.TextColor3 = Color3.fromRGB(115, 235, 175)
	hintLabel.TextXAlignment = Enum.TextXAlignment.Left
	hintLabel.Font = Enum.Font.GothamBold
	hintLabel.TextSize = 12
	hintLabel.Parent = bodyFrame

	local traceBtn = Instance.new("TextButton")
	traceBtn.Size = UDim2.new(0.64, -4, 0, 34)
	traceBtn.Position = UDim2.new(0, 0, 1, -34)
	traceBtn.BackgroundColor3 = Color3.fromRGB(36, 128, 92)
	traceBtn.Text = "Trazar Flecha (G)"
	traceBtn.TextColor3 = Color3.fromRGB(255, 255, 255)
	traceBtn.Font = Enum.Font.GothamBold
	traceBtn.TextSize = 12
	traceBtn.Parent = bodyFrame

	local traceCorner = Instance.new("UICorner")
	traceCorner.CornerRadius = UDim.new(0, 7)
	traceCorner.Parent = traceBtn

	local clearBtn = Instance.new("TextButton")
	clearBtn.Size = UDim2.new(0.36, -4, 0, 34)
	clearBtn.Position = UDim2.new(0.64, 4, 1, -34)
	clearBtn.BackgroundColor3 = Color3.fromRGB(52, 58, 74)
	clearBtn.Text = "Limpiar"
	clearBtn.TextColor3 = Color3.fromRGB(235, 240, 250)
	clearBtn.Font = Enum.Font.GothamMedium
	clearBtn.TextSize = 12
	clearBtn.Parent = bodyFrame

	local clearCorner = Instance.new("UICorner")
	clearCorner.CornerRadius = UDim.new(0, 7)
	clearCorner.Parent = clearBtn

	minBtn.MouseButton1Click:Connect(function()
		State.Minimized = not State.Minimized
		bodyFrame.Visible = not State.Minimized
		mainFrame.Size = State.Minimized and UDim2.new(0, 268, 0, 36) or UDim2.new(0, 268, 0, 152)
		minBtn.Text = State.Minimized and "+" or "-"
	end)

	closeBtn.MouseButton1Click:Connect(function()
		State.Running = false
		clearVisualHints()
		screenGui:Destroy()
	end)

	traceBtn.MouseButton1Click:Connect(function()
		traceSuggestedMove(true)
	end)

	clearBtn.MouseButton1Click:Connect(function()
		clearVisualHints()
		State.LastHintText = "Flechas limpias"
	end)

	return {
		gui = screenGui,
		turnLabel = turnLabel,
		hintLabel = hintLabel,
	}
end

local ui = createUi()

local function updateUiText()
	if not ui or not ui.gui.Parent then return end
	local sideText = (State.MySide == -1 and "Negras") or (State.MySide == 1 and "Blancas") or "?"
	local tidText = State.ActiveTableId and tostring(State.ActiveTableId) or "-"

	if State.IsMyTurn then
		ui.turnLabel.Text = string.format("TU TURNO (%s | Mesa %s)", sideText, tidText)
		ui.turnLabel.TextColor3 = Color3.fromRGB(120, 245, 165)
	elseif State.MySide ~= nil then
		ui.turnLabel.Text = string.format("Esperando rival (%s | Mesa %s)", sideText, tidText)
		ui.turnLabel.TextColor3 = Color3.fromRGB(245, 195, 95)
	else
		ui.turnLabel.Text = "Estado: Fuera de partida"
		ui.turnLabel.TextColor3 = Color3.fromRGB(185, 192, 208)
	end

	ui.hintLabel.Text = "Sugerencia: " .. tostring(State.LastHintText)
end

task.spawn(function()
	while State.Running do
		local changed = false
		pcall(function()
			changed = refreshMatchState()
		end)
		if State.IsMyTurn and Config.AutoRefreshOnTurn and changed then
			pcall(traceSuggestedMove, true)
		elseif not State.IsMyTurn then
			clearVisualHints()
		end
		pcall(updateUiText)
		task.wait(Config.PollInterval)
	end
end)

UserInputService.InputBegan:Connect(function(input, gameProcessed)
	if not State.Running or gameProcessed then return end
	if input.KeyCode == Enum.KeyCode.G then
		traceSuggestedMove(true)
		updateUiText()
	end
end)
