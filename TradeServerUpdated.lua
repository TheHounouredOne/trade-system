local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local remoteEventsFolder = ReplicatedStorage:FindFirstChild("TradeRemotes")
if not remoteEventsFolder then
	remoteEventsFolder = Instance.new("Folder")
	remoteEventsFolder.Name = "TradeRemotes"
	remoteEventsFolder.Parent = ReplicatedStorage
end

local function createRemoteEvent(name)
	local event = remoteEventsFolder:FindFirstChild(name)
	if not event then
		event = Instance.new("RemoteEvent")
		event.Name = name
		event.Parent = remoteEventsFolder
	end
	return event
end

local function createRemoteFunction(name, parent)
	local func = (parent or ReplicatedStorage):FindFirstChild(name)
	if not func then
		func = Instance.new("RemoteFunction")
		func.Name = name
		func.Parent = parent or ReplicatedStorage
	end
	return func
end

local SendTradeRequest = createRemoteEvent("SendTradeRequest")
local ReceiveTradeRequest = createRemoteEvent("ReceiveTradeRequest")
local AcceptTrade = createRemoteEvent("AcceptTrade")
local DeclineTrade = createRemoteEvent("DeclineTrade")
local OpenTradeWindow = createRemoteEvent("OpenTradeWindow")
local UpdateTradeOffer = createRemoteEvent("UpdateTradeOffer")
local TradeOfferUpdated = createRemoteEvent("TradeOfferUpdated")
local TradeAcceptedNotify = createRemoteEvent("TradeAcceptedNotify")
local TradeDeclinedNotify = createRemoteEvent("TradeDeclinedNotify")
local TradeCancelledNotify = createRemoteEvent("TradeCancelledNotify")

local ViewPlayerInventory = createRemoteFunction("ViewPlayerInventory", ReplicatedStorage)
local GetInventory = createRemoteFunction("GetInventory", ReplicatedStorage)

local activeTrades = {}
local activeTradeWindows = {}
local playerCooldowns = {}
local pendingTradeRequests = {}

local playerToTradeSession = {}

local COOLDOWN_TIME = 10
local MAX_PENDING_TRADES_PER_PLAYER = 5
local TRADE_REQUEST_TIMEOUT = 60

local ServerScriptService = game:GetService("ServerScriptService")
local InventoryModule = require(ServerScriptService:WaitForChild("InventoryModule"))

local function getPlayerInventory(player)
	if not player or not player.Parent then
		return nil
	end

	local success, inventory = pcall(function()
		return InventoryModule.Get(player)
	end)

	if success and inventory then
		return inventory
	else
		return {
			Swords = {},
			Equipped = nil
		}
	end
end

GetInventory.OnServerInvoke = function(player)
	if not player or not player.Parent then
		return nil
	end

	return getPlayerInventory(player)
end

ViewPlayerInventory.OnServerInvoke = function(player, targetPlayer)
	if not player or not player.Parent then
		return nil
	end

	if not targetPlayer or not targetPlayer:IsA("Player") or not targetPlayer.Parent then
		return nil
	end

	return getPlayerInventory(targetPlayer)
end

local function isPlayerValid(player)
	return player and player.Parent == Players
end

local function getPlayerCooldown(player)
	if not playerCooldowns[player.UserId] then
		return 0
	end
	local timeRemaining = playerCooldowns[player.UserId] - tick()
	return math.max(0, timeRemaining)
end

local function setPlayerCooldown(player)
	playerCooldowns[player.UserId] = tick() + COOLDOWN_TIME
end

local function clearPlayerCooldown(player)
	playerCooldowns[player.UserId] = nil
end

local function getActiveTrade(senderId, receiverId)
	local tradeKey = senderId .. "_" .. receiverId
	return activeTrades[tradeKey]
end

local function createActiveTrade(senderId, receiverId)
	local tradeKey = senderId .. "_" .. receiverId
	activeTrades[tradeKey] = {
		senderId = senderId,
		receiverId = receiverId,
		timestamp = tick(),
		status = "pending"
	}
	return activeTrades[tradeKey]
end

local function removeActiveTrade(senderId, receiverId)
	local tradeKey = senderId .. "_" .. receiverId
	activeTrades[tradeKey] = nil
end

local function getPendingTradesForPlayer(playerId)
	if not pendingTradeRequests[playerId] then
		pendingTradeRequests[playerId] = {}
	end
	return pendingTradeRequests[playerId]
end

local function addPendingTrade(senderId, receiverId)
	local receiverPending = getPendingTradesForPlayer(receiverId)
	table.insert(receiverPending, {
		senderId = senderId,
		timestamp = tick()
	})
end

local function removePendingTrade(senderId, receiverId)
	local receiverPending = getPendingTradesForPlayer(receiverId)
	for i = #receiverPending, 1, -1 do
		if receiverPending[i].senderId == senderId then
			table.remove(receiverPending, i)
		end
	end
end

local function canSendTradeRequest(sender, receiver)
	if not isPlayerValid(sender) or not isPlayerValid(receiver) then
		return false, "Invalid player"
	end

	if sender.UserId == receiver.UserId then
		return false, "Cannot send trade to yourself"
	end

	local cooldown = getPlayerCooldown(sender)
	if cooldown > 0 then
		return false, "Cooldown active: " .. string.format("%.1f", cooldown) .. "s remaining"
	end

	local existingTrade = getActiveTrade(sender.UserId, receiver.UserId)
	if existingTrade then
		return false, "Trade already pending with this player"
	end

	local receiverPending = getPendingTradesForPlayer(receiver.UserId)
	if #receiverPending >= MAX_PENDING_TRADES_PER_PLAYER then
		return false, "Receiver has too many pending trades"
	end

	return true, "OK"
end

local function cleanupExpiredTrades()
	local currentTime = tick()

	for tradeKey, trade in pairs(activeTrades) do
		if currentTime - trade.timestamp > TRADE_REQUEST_TIMEOUT then
			removeActiveTrade(trade.senderId, trade.receiverId)
			removePendingTrade(trade.senderId, trade.receiverId)

			local sender = Players:GetPlayerByUserId(trade.senderId)
			if sender then
			end
		end
	end

	for playerId, pending in pairs(pendingTradeRequests) do
		for i = #pending, 1, -1 do
			if currentTime - pending[i].timestamp > TRADE_REQUEST_TIMEOUT then
				table.remove(pending, i)
			end
		end
	end
end

local function closeTradeSession(tradeSessionId, cancellerPlayer, reason)
	local tradeSession = activeTradeWindows[tradeSessionId]
	if not tradeSession or not tradeSession.active then
		return
	end

	tradeSession.active = false

	local player1 = tradeSession.player1
	local player2 = tradeSession.player2

	local cancellerName = cancellerPlayer and cancellerPlayer.Name or "Unknown"
	local notificationMessage = reason or (cancellerName .. " has cancelled the trade.")

	if player1 and isPlayerValid(player1) then
		pcall(function()
			TradeCancelledNotify:FireClient(player1, cancellerName, notificationMessage)
		end)
		playerToTradeSession[player1.UserId] = nil
	end

	if player2 and isPlayerValid(player2) then
		pcall(function()
			TradeCancelledNotify:FireClient(player2, cancellerName, notificationMessage)
		end)
		playerToTradeSession[player2.UserId] = nil
	end

	activeTradeWindows[tradeSessionId] = nil
end

SendTradeRequest.OnServerEvent:Connect(function(sender, targetUserId)
	if not isPlayerValid(sender) then
		return
	end

	if type(targetUserId) ~= "number" then
		return
	end

	local receiver = Players:GetPlayerByUserId(targetUserId)
	if not receiver then
		return
	end

	local canSend, reason = canSendTradeRequest(sender, receiver)
	if not canSend then
		return
	end

	setPlayerCooldown(sender)
	createActiveTrade(sender.UserId, receiver.UserId)
	addPendingTrade(sender.UserId, receiver.UserId)

	ReceiveTradeRequest:FireClient(receiver, sender.Name, sender.UserId)
end)

AcceptTrade.OnServerEvent:Connect(function(receiver, senderName)
	if not isPlayerValid(receiver) then
		return
	end

	if type(senderName) ~= "string" then
		return
	end

	local sender = Players:FindFirstChild(senderName)
	if not sender then
		return
	end

	local trade = getActiveTrade(sender.UserId, receiver.UserId)
	if not trade then
		return
	end

	trade.status = "accepted"

	local tradeSessionId = sender.UserId .. "_" .. receiver.UserId .. "_" .. tick()
	activeTradeWindows[tradeSessionId] = {
		player1 = sender,
		player2 = receiver,
		player1UserId = sender.UserId,
		player2UserId = receiver.UserId,
		player1Tokens = 0,
		player2Tokens = 0,
		timestamp = tick(),
		active = true
	}

	playerToTradeSession[sender.UserId] = tradeSessionId
	playerToTradeSession[receiver.UserId] = tradeSessionId

	OpenTradeWindow:FireClient(sender, receiver.Name, receiver.UserId, tradeSessionId)
	OpenTradeWindow:FireClient(receiver, sender.Name, sender.UserId, tradeSessionId)

	removeActiveTrade(sender.UserId, receiver.UserId)
	removePendingTrade(sender.UserId, receiver.UserId)
end)

DeclineTrade.OnServerEvent:Connect(function(receiver, senderName)
	if not isPlayerValid(receiver) then
		return
	end

	if type(senderName) ~= "string" then
		return
	end

	local sender = Players:FindFirstChild(senderName)
	if not sender then
		return
	end

	local trade = getActiveTrade(sender.UserId, receiver.UserId)
	if not trade then
		return
	end

	trade.status = "declined"

	TradeDeclinedNotify:FireClient(sender, receiver.Name)

	removeActiveTrade(sender.UserId, receiver.UserId)
	removePendingTrade(sender.UserId, receiver.UserId)
end)

UpdateTradeOffer.OnServerEvent:Connect(function(player, tradeSessionId, tokenAmount)
	if not isPlayerValid(player) then
		return
	end

	if type(tokenAmount) ~= "number" then
		return
	end

	local tradeSession = activeTradeWindows[tradeSessionId]
	if not tradeSession or not tradeSession.active then
		return
	end

	local leaderstats = player:FindFirstChild("leaderstats")
	if not leaderstats then
		return
	end

	local tokens = leaderstats:FindFirstChild("Tokens")
	if not tokens then
		return
	end

	if tokenAmount < 0 then
		return
	end

	if tokenAmount > tokens.Value then
		TradeOfferUpdated:FireClient(player, tradeSessionId, nil, nil, "Not enough Kill Tokens")
		return
	end

	local otherPlayer = nil
	if player.UserId == tradeSession.player1UserId then
		tradeSession.player1Tokens = tokenAmount
		otherPlayer = tradeSession.player2
	elseif player.UserId == tradeSession.player2UserId then
		tradeSession.player2Tokens = tokenAmount
		otherPlayer = tradeSession.player1
	else
		return
	end

	if otherPlayer and isPlayerValid(otherPlayer) then
		TradeOfferUpdated:FireClient(otherPlayer, tradeSessionId, tokenAmount, player.UserId, nil)
	end

	TradeOfferUpdated:FireClient(player, tradeSessionId, tokenAmount, player.UserId, nil)
end)

local cancelTradeEvent = createRemoteEvent("CancelTrade")
cancelTradeEvent.OnServerEvent:Connect(function(player, tradeSessionId)
	if not isPlayerValid(player) then
		return
	end

	local tradeSession = activeTradeWindows[tradeSessionId]
	if not tradeSession or not tradeSession.active then
		return
	end

	if player.UserId ~= tradeSession.player1UserId and player.UserId ~= tradeSession.player2UserId then
		return
	end

	closeTradeSession(tradeSessionId, player, player.Name .. " has declined the trade!")
end)

Players.PlayerRemoving:Connect(function(player)
	clearPlayerCooldown(player)

	for tradeKey, trade in pairs(activeTrades) do
		if trade.senderId == player.UserId or trade.receiverId == player.UserId then
			removeActiveTrade(trade.senderId, trade.receiverId)
			removePendingTrade(trade.senderId, trade.receiverId)
		end
	end

	pendingTradeRequests[player.UserId] = nil

	local tradeSessionId = playerToTradeSession[player.UserId]
	if tradeSessionId then
		closeTradeSession(tradeSessionId, player, player.Name .. " has left the game!")
	end
end)

task.spawn(function()
	while true do
		task.wait(30)
		cleanupExpiredTrades()
	end
end)
