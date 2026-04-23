local Players = game:GetService("Players")
local Inv = require(game.ServerStorage.InventoryModule)
local Trade = require(game.ServerStorage.TradeModule)

-- { remotes }
local remotes = game.ReplicatedStorage.Remotes
local tradeAction = remotes.TradeAction
local tradeUpdate = remotes.TradeUpdate
local invUpdate = remotes.InvUpdate
local notify = remotes.Notify
local getPlayers = remotes.GetPlayers

-- { variables }
local lastReq = {}
local equippedItems = {} -- [userId] = {uid = toolInstance}
local itemsFolder = game.ServerStorage:FindFirstChild("Items")
local ItemData = require(game.ReplicatedStorage.ItemData)

-- { helpers }
local function PushInv(p)
	local equipped = {}
	if equippedItems[p.UserId] then
		for uid, tool in pairs(equippedItems[p.UserId]) do
			if tool and tool.Parent then
				equipped[uid] = true
			end
		end
	end
	invUpdate:FireClient(p, Inv.GetSnapshot(p), equipped)
end

local function PushTrade(p)
	local data = Trade.GetData(p)
	if data then tradeUpdate:FireClient(p, "update", data) end
end

local function PushBoth(p1, p2)
	PushTrade(p1)
	PushTrade(p2)
end

local function Other(p)
	local id = Trade.OtherId(p)
	return id and Players:GetPlayerByUserId(id)
end

-- { lifecycle }
Players.PlayerAdded:Connect(function(p)
	Inv.InitPlayer(p)

	-- wait for profile to load then push inventory
	task.spawn(function()
		while not Inv.GetProfile(p) do
			if p.Parent ~= Players then return end
			task.wait(0.1)
		end
		PushInv(p)
	end)
end)

Players.PlayerRemoving:Connect(function(p)
	local other = Other(p)
	if other then
		Trade.Cancel(p)
		tradeUpdate:FireClient(other, "cancelled", "Other player left")
		PushInv(other)
	end
	equippedItems[p.UserId] = nil
	lastReq[p.UserId] = nil
	Inv.CleanupPlayer(p)
end)

-- { player list }
getPlayers.OnServerInvoke = function(p)
	local list = {}
	for _, other in ipairs(Players:GetPlayers()) do
		if other ~= p then
			table.insert(list, {
				id = other.UserId,
				name = other.Name,
				display = other.DisplayName,
			})
		end
	end
	return list
end

-- { all actions }
tradeAction.OnServerEvent:Connect(function(player, action, data)
	if typeof(action) ~= "string" then return end

	if action == "request" then
		if typeof(data) ~= "number" then return end
		local now = tick()
		if lastReq[player.UserId] and now - lastReq[player.UserId] < 2 then
			notify:FireClient(player, "Wait a moment")
			return
		end
		lastReq[player.UserId] = now

		local target = Players:GetPlayerByUserId(data)
		if not target then notify:FireClient(player, "Player not found"); return end

		local ok, err = Trade.Request(player, target)
		if not ok then notify:FireClient(player, err); return end

		tradeUpdate:FireClient(target, "request", {
			id = player.UserId,
			name = player.Name,
			display = player.DisplayName,
		})
		notify:FireClient(player, "Request sent to " .. target.DisplayName)

	elseif action == "accept" then
		if typeof(data) ~= "number" then return end
		local sender = Players:GetPlayerByUserId(data)
		if not sender then notify:FireClient(player, "Player left"); return end

		local ok, err = Trade.Accept(player, sender)
		if not ok then notify:FireClient(player, err or "Failed"); return end

		PushInv(sender)
		PushInv(player)
		PushBoth(sender, player)

	elseif action == "decline" then
		if typeof(data) ~= "number" then return end
		Trade.Decline(player, data)
		local sender = Players:GetPlayerByUserId(data)
		if sender then notify:FireClient(sender, player.DisplayName .. " declined") end

	elseif action == "cancel" then
		local other = Other(player)
		Trade.Cancel(player)
		tradeUpdate:FireClient(player, "cancelled", "Trade cancelled")
		PushInv(player)
		if other then
			tradeUpdate:FireClient(other, "cancelled", "Other player cancelled")
			PushInv(other)
		end

	elseif action == "addItem" then
		if typeof(data) ~= "string" then return end
		local ok, err = Trade.AddItem(player, data)
		if not ok then notify:FireClient(player, err or "Can't add"); return end
		local other = Other(player)
		if other then PushBoth(player, other) end

	elseif action == "removeItem" then
		if typeof(data) ~= "string" then return end
		Trade.RemoveItem(player, data)
		local other = Other(player)
		if other then PushBoth(player, other) end

	elseif action == "confirm" then
		local other = Other(player)
		if not other then return end

		local ok, bothReady = Trade.Confirm(player)
		if not ok then return end

		if bothReady then
			local trade = Trade.Get(player)
			if not trade then return end -- already executed by other thread

			local p1 = Players:GetPlayerByUserId(trade.p1)
			local p2 = Players:GetPlayerByUserId(trade.p2)
			if not p1 or not p2 then
				Trade.Cancel(player)
				tradeUpdate:FireClient(player, "cancelled", "Player disconnected")
				if other then tradeUpdate:FireClient(other, "cancelled", "Player disconnected") end
				return
			end

			local success, err = Trade.Execute(p1, p2)
			if success then
				print("Trade Completed: " .. p1.Name .. " <-> " .. p2.Name)
				tradeUpdate:FireClient(p1, "completed", nil)
				tradeUpdate:FireClient(p2, "completed", nil)
				PushInv(p1)
				PushInv(p2)
				task.spawn(Inv.Save, p1)
				task.spawn(Inv.Save, p2)
			elseif err == "Already processing" then
				-- other confirm thread is handling it do nothing
				return
			else
				tradeUpdate:FireClient(p1, "cancelled", err or "Trade failed")
				tradeUpdate:FireClient(p2, "cancelled", err or "Trade failed")
				PushInv(p1)
				PushInv(p2)
			end
		else
			PushBoth(player, other)
			notify:FireClient(other, player.DisplayName .. " confirmed")
		end

	elseif action == "unconfirm" then
		Trade.Unconfirm(player)
		local other = Other(player)
		if other then PushBoth(player, other) end

	elseif action == "equip" then
		if typeof(data) ~= "string" then return end
		if not Inv.HasItem(player, data) then return end

		local item = Inv.GetItem(player, data)
		if not item then return end

		local itemInfo = ItemData.Get(item.id)
		if not itemInfo or not itemInfo.equippable then
			notify:FireClient(player, "This item can't be equipped")
			return
		end

		-- init tracking table
		if not equippedItems[player.UserId] then
			equippedItems[player.UserId] = {}
		end

		-- already equipped?
		if equippedItems[player.UserId][data] then
			notify:FireClient(player, "Already equipped")
			return
		end

		-- find tool in items folder by toolName
		if not itemsFolder then return end
		local toolName = ItemData.GetToolName(item.id)
		local toolTemplate = itemsFolder:FindFirstChild(toolName)

		if not toolTemplate then
			notify:FireClient(player, "Item model not found")
			return
		end

		local clone = toolTemplate:Clone()
		clone.Name = item.name
		clone:SetAttribute("UID", data)
		clone.Parent = player.Backpack

		equippedItems[player.UserId][data] = clone
		notify:FireClient(player, item.name .. " equipped")
		PushInv(player)

	elseif action == "unequip" then
		if typeof(data) ~= "string" then return end

		if not equippedItems[player.UserId] or not equippedItems[player.UserId][data] then
			-- check backpack/character for it anyway
			local found = false
			local function CheckAndRemove(parent)
				for _, child in ipairs(parent:GetChildren()) do
					if child:IsA("Tool") and child:GetAttribute("UID") == data then
						child:Destroy()
						found = true
						return
					end
				end
			end
			CheckAndRemove(player.Backpack)
			if not found and player.Character then
				CheckAndRemove(player.Character)
			end
		else
			local tool = equippedItems[player.UserId][data]
			if tool and tool.Parent then
				tool:Destroy()
			end
			equippedItems[player.UserId][data] = nil
		end

		notify:FireClient(player, "Item unequipped")
		PushInv(player)
	end
end)
