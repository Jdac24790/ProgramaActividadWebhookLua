local HttpService = game:GetService("HttpService")
local Players = game:GetService("Players")
local RunService = game:GetService("RunService")

if not HttpService.HttpEnabled then
	warn("[LeaderboardWebhook] HttpService debe estar habilitado para enviar los datos.")
	return
end

local CONFIG = {
	WEBHOOK_URL = "", 
	MAX_DESCRIPTION_LENGTH = 4096,
	EMPTY_DESCRIPTION = "Sin jugadores activos.",
	PLAYER_LINE_TEMPLATE = "🟢 `%s`\n↳ %s\n",
	UPDATE_INTERVAL = 5, 
	MAX_RETRIES = 3,
	RETRY_DELAY = 2,
	RATE_LIMIT_DELAY = 1, 
}


local state = {
	currentPlayers = {},
	teamConnections = {},
	messageId = nil,
	lastSentDescription = "",
	pendingUpdate = false,
	isUpdating = false,
	lastRequestTime = 0,
	failedAttempts = 0,
}

local function createEmbedTemplate()
	return {
		content = "",
		tts = false,
		embeds = {
			{
				description = CONFIG.EMPTY_DESCRIPTION,
				fields = {},
				author = {
					name = "Jugadores Activos ",
					url = "-"
				},
				thumbnail = {
					url = "-"
				},
				color = 0x00FF00, 
				footer = {
					text = "Server: " .. game.JobId:sub(1, 8), 
					icon_url = "-"
				},
				timestamp = os.date("!%Y-%m-%dT%H:%M:%SZ") 
			}
		},
		username = "Leaderboard",
		avatar_url = "-"
	}
end

local function encodePayload(payload)
	local success, encoded = pcall(function()
		return HttpService:JSONEncode(payload)
	end)

	if not success then
		warn("[LeaderboardWebhook] Error al serializar: " .. tostring(encoded))
		return nil
	end

	return encoded
end

local function enforceRateLimit()
	local now = tick()
	local timeSinceLastRequest = now - state.lastRequestTime

	if timeSinceLastRequest < CONFIG.RATE_LIMIT_DELAY then
		task.wait(CONFIG.RATE_LIMIT_DELAY - timeSinceLastRequest)
	end

	state.lastRequestTime = tick()
end

local function sendWebhookWithRetry(method, urlSuffix, payload, retries)
	retries = retries or CONFIG.MAX_RETRIES

	for attempt = 1, retries do
		enforceRateLimit()

		local url = CONFIG.WEBHOOK_URL .. (urlSuffix or "")
		local request = {
			Url = url,
			Method = method,
			Headers = {
				["Content-Type"] = "application/json"
			}
		}

		if payload then
			local encoded = encodePayload(payload)
			if not encoded then
				return nil, "Failed to encode payload"
			end
			request.Body = encoded
		end

		local success, result = pcall(function()
			return HttpService:RequestAsync(request)
		end)

		if success and result then
			if result.Success then
				state.failedAttempts = 0
				return result, nil
			elseif result.StatusCode == 429 then
				local retryAfter = tonumber(result.Headers["retry-after"]) or 5
				warn("[LeaderboardWebhook] Rate limited. Esperando " .. retryAfter .. " segundos...")
				task.wait(retryAfter)
			elseif result.StatusCode >= 500 then
				warn("[LeaderboardWebhook] Error del servidor (" .. result.StatusCode .. "). Intento " .. attempt .. "/" .. retries)
				if attempt < retries then
					task.wait(CONFIG.RETRY_DELAY * attempt)
				end
			else
				warn("[LeaderboardWebhook] Error del cliente (" .. result.StatusCode .. "): " .. tostring(result.Body))
				return nil, "Client error: " .. result.StatusCode
			end
		else
			warn("[LeaderboardWebhook] Error de red: " .. tostring(result))
			if attempt < retries then
				task.wait(CONFIG.RETRY_DELAY * attempt)
			end
		end
	end

	state.failedAttempts = state.failedAttempts + 1
	return nil, "Max retries exceeded"
end

local function getTeamName(player)
	if not player or not player.Parent then
		return "Desconocido"
	end

	local team = player.Team
	if team then
		return team.Name or "Sin equipo"
	end

	return player.Neutral and "Neutral" or "Sin equipo"
end

local function buildDescription()
	local entries = {}

	for userId, data in pairs(state.currentPlayers) do
		if data and data.name and data.team then
			table.insert(entries, {
				name = data.name,
				team = data.team,
				userId = userId
			})
		end
	end

	if #entries == 0 then
		return CONFIG.EMPTY_DESCRIPTION
	end

	table.sort(entries, function(a, b)
		if a.team == b.team then
			return a.name:lower() < b.name:lower()
		end
		return a.team:lower() < b.team:lower()
	end)

	local lines = {}
	local currentLength = 0

	for _, entry in ipairs(entries) do
		local line = CONFIG.PLAYER_LINE_TEMPLATE:format(entry.name, entry.team)
		local lineLength = #line

		if currentLength + lineLength > CONFIG.MAX_DESCRIPTION_LENGTH - 3 then
			table.insert(lines, "...")
			break
		end

		table.insert(lines, line)
		currentLength = currentLength + lineLength
	end

	return table.concat(lines)
end

local function updateEmbed()
	if state.isUpdating or not state.messageId then
		state.pendingUpdate = true
		return
	end

	state.isUpdating = true
	state.pendingUpdate = false

	local description = buildDescription()

	if description == state.lastSentDescription then
		state.isUpdating = false
		return
	end

	local embed = createEmbedTemplate()
	embed.embeds[1].description = description

	local playerCount = 0
	for _ in pairs(state.currentPlayers) do
		playerCount = playerCount + 1
	end
	embed.embeds[1].footer.text = string.format("Server: %s | Jugadores: %d", 
		game.JobId:sub(1, 8), playerCount)

	local response, error = sendWebhookWithRetry("PATCH", "/messages/" .. state.messageId, embed)

	if response then
		state.lastSentDescription = description
	else
		warn("[LeaderboardWebhook] Error al actualizar: " .. tostring(error))
		if state.failedAttempts >= 3 then
			state.messageId = nil
			createInitialMessage()
		end
	end

	state.isUpdating = false

	if state.pendingUpdate then
		task.defer(updateEmbed)
	end
end

local function scheduleUpdate()
	state.pendingUpdate = true
end

local function updatePlayerEntry(player)
	if not player or not player.Parent then
		return
	end

	state.currentPlayers[player.UserId] = {
		name = player.Name,
		team = getTeamName(player),
		lastUpdated = tick()
	}

	scheduleUpdate()
end

local function removePlayerEntry(player)
	if not player then
		return
	end

	state.currentPlayers[player.UserId] = nil

	local connection = state.teamConnections[player]
	if connection then
		connection:Disconnect()
		state.teamConnections[player] = nil
	end

	scheduleUpdate()
end

local function trackTeamChanges(player)
	local oldConnection = state.teamConnections[player]
	if oldConnection then
		oldConnection:Disconnect()
	end

	local connection
	connection = player:GetPropertyChangedSignal("Team"):Connect(function()
		if player.Parent then
			updatePlayerEntry(player)
		else
			if connection then
				connection:Disconnect()
			end
			state.teamConnections[player] = nil
		end
	end)

	state.teamConnections[player] = connection
end

local function registerPlayer(player)
	if not player or not player.Parent then
		return
	end

	updatePlayerEntry(player)
	trackTeamChanges(player)
end

local function createInitialMessage()
	if state.messageId then
		return
	end

	local embed = createEmbedTemplate()
	embed.embeds[1].description = buildDescription()

	local response, error = sendWebhookWithRetry("POST", "?wait=true", embed)

	if response then
		local success, body = pcall(function()
			return HttpService:JSONDecode(response.Body)
		end)

		if success and body and body.id then
			state.messageId = body.id
			state.lastSentDescription = embed.embeds[1].description
			print("[LeaderboardWebhook] Mensaje creado con ID:", state.messageId)
		else
			warn("[LeaderboardWebhook] No se pudo decodificar la respuesta del webhook")
		end
	else
		warn("[LeaderboardWebhook] Error al crear mensaje inicial: " .. tostring(error))
	end
end

local function deleteMessage()
	if not state.messageId then
		return
	end

	pcall(function()
		sendWebhookWithRetry("DELETE", "/messages/" .. state.messageId, nil, 1)
	end)

	print("[LeaderboardWebhook] Mensaje eliminado")
end

local function cleanup()
	for player, connection in pairs(state.teamConnections) do
		if connection then
			connection:Disconnect()
		end
	end
	state.teamConnections = {}

	deleteMessage()
end

local function startUpdateLoop()
	task.spawn(function()
		while true do
			task.wait(CONFIG.UPDATE_INTERVAL)
			if state.pendingUpdate and not state.isUpdating then
				updateEmbed()
			end
		end
	end)
end

local function initialize()
	for _, player in ipairs(Players:GetPlayers()) do
		registerPlayer(player)
	end

	Players.PlayerAdded:Connect(registerPlayer)
	Players.PlayerRemoving:Connect(removePlayerEntry)

	createInitialMessage()

	startUpdateLoop()

	game:BindToClose(cleanup)

	print("[LeaderboardWebhook] Sistema inicializado")
end

initialize()
