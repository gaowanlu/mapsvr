---@class Map3D: Map3DType
local Map3D = require("Map3DData")
local Log = require("Log")
local TimeMgr = require("TimeMgrLogic")
local Map3DOctree = require("Map3DOctreeLogic")
local Map3DBed = require("Map3DBedLogic")
local Map3DBullet = require("Map3DBulletLogic")
local Map3DMapConfig = require("Map3DMapConfig")
local NumericBigInt = require("NumericBigIntLogic")
local AlgorithmRandom = require("AlgorithmRandomLogic")

-- 下发给客户端的坐标缩放: 本地坐标×1000 转为整数
local MAP_DATA_SCALE = 1000

-- 下发给客户端的速度缩放: 本地速度(px/s)×1000 转为整数
-- (直接 math.floor 原始速度会把 +0.4→0 / -0.4→-1, 正负量化不对称; 放大后误差 ≤0.001 px/s)
local VEL_DATA_SCALE = 1000

-- 构造新的3DMap对象
---@param mapId integer 地图ID
---@return Map3D 新的地图对象
function Map3D.new(mapId)
    ---@type Map3D
    local self = setmetatable({}, Map3D)

    self.MapDbData = {
        id = mapId,
        TICK_RATE = 20,
        DT_MS = 50,
        lastTickTimeMS = 0,
        durationAccumulator = 0,
        size = { x = 1000000, y = 1000000, z = 1000000 }
    }

    -- 地图内的player
    ---@type table<string, Map3DPlayerType>
    self.players = {}

    -- 子弹管理
    ---@type table<string, Map3DBulletType>
    self.bullets = {}

    -- 八叉树
    self.map3DOctree = Map3DOctree.new(0, 0, 0, self:GetSize().x, self:GetSize().y, self:GetSize().z, 0)

    self.nextBulletIdSeq = 0
    self.bulletCount = 0
    self.maxBodyRadius = 0

    -- 加载地图墙体/建筑配置 (服务器权威碰撞数据)
    local size = self:GetSize()
    local centerX = math.floor(size.x / 2)
    local centerZ = math.floor(size.z / 2)
    local groundY = math.floor(size.y / 2)

    self.groundY = groundY
    self.mapName = "MAP" .. tostring(mapId)

    -- 参与玩家/子弹碰撞的AABB盒 (绝对坐标)
    ---@type table<integer, Map3DCollideBoxType>
    self.collideBoxes = {}
    -- 下发给客户端渲染的盒 (地图本地坐标)
    ---@type table<integer, Map3DBoxConfig>
    self.renderBoxes = {}

    local mapConfig = Map3DMapConfig.GetMapConfig(mapId)
    if mapConfig ~= nil then
        self.mapName = mapConfig.name
        for _, box in ipairs(mapConfig.boxes) do
            self.renderBoxes[#self.renderBoxes + 1] = box
            if box.collide ~= false then
                self.collideBoxes[#self.collideBoxes + 1] = {
                    x = box.x + centerX,
                    y = box.y + groundY,
                    z = box.z + centerZ,
                    hw = box.w / 2,
                    hh = box.h / 2,
                    hd = box.d / 2
                }
            end
        end
        Log:Error(
            "Map3D[%d] loaded map config[%s] boxes[%d] collideBoxes[%d]", mapId, mapConfig.name, #self.renderBoxes,
            #self.collideBoxes
        )
    else
        Log:Error("Map3D[%d] no map config found, map has no wall/building collision", mapId)
    end

    -- 创建地图内的床 (服务器权威占用, 可上床睡觉)
    Map3DBed.InitBeds(self)

    return self
end

-- 获取最大射击距离（单位：px）
---@return integer
function Map3D:GetMaxShootDist()
    return 200
end

-- 获取开火冷却（单位：ms）: 同一玩家两次射击的最小间隔,
-- 防止客户端高频刷射击消息打满单线程 Other VM (每发子弹 = 广播 + 每 tick 全量 CCD)
---@return integer
function Map3D:GetFireCooldownMS()
    return 150
end

-- 获取输入限频（单位：ms）: 同一玩家两条输入的最小间隔,
-- 防止恶意客户端按网络速率刷输入消息打满单线程 Other VM
-- (服务器每 tick 只用最新 dir, 丢弃过快输入不影响移动)
---@return integer
function Map3D:GetInputRateLimitMS()
    return 20
end

-- 获取单地图玩家数上限: 达到后拒绝新玩家进入
-- (分离碰撞与状态广播均为 O(n²), 限制人数防止单地图资源耗尽)
---@return integer
function Map3D:GetMaxPlayersPerMap()
    return 32
end

-- 获取子弹伤害 (详见 Map3DBulletLogic.lua)
---@return integer
function Map3D:GetBulletDamage()
    return Map3DBullet.GetBulletDamage()
end

---@return Map3DDbDataType
function Map3D:GetMapDbData()
    return self.MapDbData
end

---@return integer
function Map3D:GetLastTickTimeMS()
    return self:GetMapDbData().lastTickTimeMS
end

---@return Vec3i
function Map3D:GetSize()
    return self:GetMapDbData().size
end

---@return integer 地图ID
function Map3D:GetMapId()
    return self.MapDbData.id
end

---@param userId string
---@return Map3DPlayerType | nil
function Map3D:GetMapPlayerByUserId(userId)
    return self.players[userId]
end

--- 构造地图墙体/建筑配置下发数据 (地图本地坐标×1000 整数, 玩家进入地图时发送)
---@return ProtoLua_ProtoCSMap3DNotifyMapData
function Map3D:GetMapDataPayload()
    ---@type table<integer, ProtoLua_ProtoMap3DBoxData>
    local boxesPayload = {}
    for i = 1, #self.renderBoxes do
        local b = self.renderBoxes[i]
        boxesPayload[#boxesPayload + 1] = {
            x = math.floor(b.x * MAP_DATA_SCALE + 0.5),
            y = math.floor(b.y * MAP_DATA_SCALE + 0.5),
            z = math.floor(b.z * MAP_DATA_SCALE + 0.5),
            w = math.floor(b.w * MAP_DATA_SCALE + 0.5),
            h = math.floor(b.h * MAP_DATA_SCALE + 0.5),
            d = math.floor(b.d * MAP_DATA_SCALE + 0.5),
            color = b.color,
            collide = b.collide ~= false
        }
    end

    local size = self:GetSize()
    return {
        mapId = self:GetMapId(),
        name = self.mapName,
        groundY = math.floor(self.groundY),
        boxes = boxesPayload,
        -- 地图中心绝对坐标: 玩家可能出生在环状偏移点上, 客户端需要用地图中心校准本地原点
        centerX = math.floor(size.x / 2),
        centerZ = math.floor(size.z / 2),
        beds = Map3DBed.GetBedsPayload(self)
    }
end

function Map3D:OnTick()
    local timeMS = TimeMgr.GetMS()

    if self.MapDbData.lastTickTimeMS <= 0 then
        self.MapDbData.lastTickTimeMS = timeMS
    end

    local frameTime = timeMS - self.MapDbData.lastTickTimeMS
    if frameTime > 250 then
        frameTime = 250
    end

    self.MapDbData.lastTickTimeMS = timeMS
    self.MapDbData.durationAccumulator = self.MapDbData.durationAccumulator + frameTime

    while self.MapDbData.durationAccumulator >= self.MapDbData.DT_MS do
        self:FixedUpdate(timeMS)
        self.MapDbData.durationAccumulator = self.MapDbData.durationAccumulator - self.MapDbData.DT_MS
    end
end

-- 出生点环形错开参数
local SPAWN_RING_RADIUS = 14 -- 出生环半径(本地坐标), 落在地图中心无掩体的开阔区
local SPAWN_RING_SLOTS = 20  -- 环上的出生槽位数
-- 出生槽位最小间隔距离: 有其他玩家在该距离内则此槽位视为"已占用"
-- (略小于相邻槽位间的弧长距离 2*pi*14/20 ≈ 4.4, 保证相邻槽位互不排斥)
local SPAWN_MIN_SEPARATION = 3

--- 计算出生点 (绝对坐标)
--- 首个玩家出生在地图中心, 后续玩家按序号在中心周围环形错开,
--- 避免所有玩家同点出生 (同点出生 + 无玩家间碰撞会触发 t=0 任意方向误伤)
---@param index integer 当前地图内已有玩家数(0-based 序号)
---@return Vec3f
function Map3D:FindSpawnPoint(index)
    local x = math.floor(self.MapDbData.size.x / 2)
    local y = math.floor(self.MapDbData.size.y / 2)
    local z = math.floor(self.MapDbData.size.z / 2)

    if index <= 0 then
        return { x = x, y = y, z = z }
    end

    local slot = index % SPAWN_RING_SLOTS
    local angle = slot * (math.pi * 2 / SPAWN_RING_SLOTS)
    return { x = x + SPAWN_RING_RADIUS * math.cos(angle), y = y, z = z + SPAWN_RING_RADIUS * math.sin(angle) }
end

--- 找一个可用的出生点: 从"其他玩家数"对应的环槽开始顺序扫描,
--- 取第一个无其他玩家进入 SPAWN_MIN_SEPARATION 范围内的槽位;
--- 槽位全被占用(玩家数>槽位数)时退化为取距其他玩家最远的槽位。
--- 加入与重生共用本函数, 保证两处槽位语义一致 (避免"已有玩家数"与
--- "含自己玩家数"相差1导致两人同槽出生)
---@param userId string 要排除的玩家userId (加入/重生者自己)
---@return Vec3f
function Map3D:FindFreeSpawnPoint(userId)
    local otherCount = 0
    for _, other in pairs(self.players) do
        if other.userId ~= userId then
            otherCount = otherCount + 1
        end
    end

    -- 空地图: 直接在地图中心出生 (与原 FindSpawnPoint(0) 语义一致)
    if otherCount == 0 then
        return self:FindSpawnPoint(0)
    end

    -- 默认取首个候选槽位的点位, 避免 bestPoint 为 nil
    local bestPoint = self:FindSpawnPoint(otherCount % SPAWN_RING_SLOTS)
    ---@type number
    local bestMinDist = -1
    for i = 0, SPAWN_RING_SLOTS - 1 do
        local slot = (otherCount + i) % SPAWN_RING_SLOTS
        local point = self:FindSpawnPoint(slot)

        local occupied = false
        local minDist = math.huge
        for _, other in pairs(self.players) do
            if other.userId ~= userId then
                local dx = other.pos.x - point.x
                local dz = other.pos.z - point.z
                local d2 = dx * dx + dz * dz
                if d2 < minDist then
                    minDist = d2
                end
                if d2 < SPAWN_MIN_SEPARATION * SPAWN_MIN_SEPARATION then
                    occupied = true
                end
            end
        end

        if not occupied then
            return point
        end
        if minDist > bestMinDist then
            bestMinDist = minDist
            bestPoint = point
        end
    end

    return bestPoint
end

-- 新玩家加入地图
---@param userId string
---@return integer 错误码 (ProtoLua_ProtoErrCode.OK 表示成功)
function Map3D:PlayerJoinMap(userId)
    if self:GetMapPlayerByUserId(userId) ~= nil then
        Log:Error("Map3D PlayerJoinMap id %s userId %s already in map", tostring(self.MapDbData.id), tostring(userId))
        return ProtoLua_ProtoErrCode.ERR_UNKNOW
    end

    -- 玩家数上限: 达到后拒绝进入
    local playerCount = 0
    for _ in pairs(self.players) do
        playerCount = playerCount + 1
    end
    if playerCount >= self:GetMaxPlayersPerMap() then
        Log:Error("Map3D[%d] player cap reached, cannot join", tostring(self.MapDbData.id))
        return ProtoLua_ProtoErrCode.ERR_MAP_FULL
    end

    local spawnPoint = self:FindFreeSpawnPoint(userId)

    ---@type Map3DPlayerType
    local newMap3DPlayer = {
        userId = userId,
        pos = { x = spawnPoint.x, y = spawnPoint.y, z = spawnPoint.z },
        prevPos = { x = spawnPoint.x, y = spawnPoint.y, z = spawnPoint.z },
        v = { x = 0, y = 0, z = 0 },
        gravity = 1,
        weight = 1,
        lastSeq = 0,
        lastClientTime = "0",
        dir = { x = 0, y = 0, z = 0 },
        speedRatio = 1000,
        -- 匹配客户端 7单位/秒
        maxSpeed = 7,
        accel = 1,
        friction = 1.0,
        hp = 200,
        maxHp = 200,
        -- 匹配客户端人物模型宽度
        bodyRadius = 1.0,
        -- 记录地面Y，用于服务器的重力模拟
        groundY = spawnPoint.y
    }

    self.players[userId] = newMap3DPlayer
    if newMap3DPlayer.bodyRadius > self.maxBodyRadius then
        self.maxBodyRadius = newMap3DPlayer.bodyRadius
    end
    Map3DOctree.OcInsert(self.map3DOctree, newMap3DPlayer)

    return ProtoLua_ProtoErrCode.OK
end

-- 玩家离开地图
---@param userId string
---@return boolean
function Map3D:PlayerExitMap(userId)
    ---@type Map3DPlayerType
    local targetPlayer = self.players[userId]
    if targetPlayer ~= nil then
        -- 若玩家正在睡觉, 先释放床 (清空 bed.sleeper / player.sleepBedId 并广播), 防止床被永久占用
        if targetPlayer.sleepBedId ~= nil then
            Map3DBed.WakePlayer(self, userId)
        end
        if targetPlayer.map3DOctree ~= nil then
            Map3DOctree.RemoveItemFromList(targetPlayer.map3DOctree, targetPlayer.userId)
            targetPlayer.map3DOctree = nil
        end
        self.players[userId] = nil
        return true
    end
    return false
end

---@param userId     string  用户ID
---@param dirX       number  x方向
---@param dirY       number  y方向
---@param dirZ       number  z方向
---@param seq        integer 序列号
---@param clientTime string  客户端时间戳
function Map3D:MapPlayerInput(userId, dirX, dirY, dirZ, seq, clientTime)
    local map3DPlayer = self.players[userId]
    if map3DPlayer == nil then return end

    -- 输入限频: 同一玩家两条输入至少间隔 GetInputRateLimitMS() ms, 防止恶意客户端按网络速率刷输入消息
    local now = TimeMgr.GetMS()
    if map3DPlayer.lastInputMS ~= nil and now - map3DPlayer.lastInputMS < self:GetInputRateLimitMS() then
        return
    end
    map3DPlayer.lastInputMS = now

    -- seq 接近 uint32 上限时回绕重置, 留出余量避免客户端用 max-1 永久冻结移动
    if map3DPlayer.lastSeq >= avant.UINT32_MAX - 1024 then
        map3DPlayer.lastSeq = 0
    end

    -- 允许跳跃的 seq 或者积压的 seq，防止丢包导致一直卡住
    if seq <= map3DPlayer.lastSeq then
        return
    end
    map3DPlayer.lastSeq = seq

    local len = math.sqrt(dirX * dirX + dirY * dirY + dirZ * dirZ)
    if len > 0.0001 then
        dirX = dirX / len
        dirY = dirY / len
        dirZ = dirZ / len
    else
        dirX = 0
        dirY = 0
        dirZ = 0
    end

    map3DPlayer.dir.x = dirX
    map3DPlayer.dir.y = dirY
    map3DPlayer.dir.z = dirZ
    map3DPlayer.lastClientTime = clientTime
end

--- 把玩家位置夹回世界范围: X/Z 夹回地图边界内(留身体半径余量), Y 不低于地面
---@param mapPlayer Map3DPlayerType
function Map3D:ClampPlayerToWorld(mapPlayer)
    local mapSize = self:GetSize()
    local r = mapPlayer.bodyRadius

    if mapPlayer.pos.x < r then mapPlayer.pos.x = r end
    if mapPlayer.pos.z < r then mapPlayer.pos.z = r end
    if mapPlayer.pos.x > mapSize.x - r then mapPlayer.pos.x = mapSize.x - r end
    if mapPlayer.pos.z > mapSize.z - r then mapPlayer.pos.z = mapSize.z - r end
    if mapPlayer.pos.y < mapPlayer.groundY then mapPlayer.pos.y = mapPlayer.groundY end
end

--- 重新插入八叉树 (先移出旧节点再插入新节点)
---@param mapPlayer Map3DPlayerType
function Map3D:UpdatePlayerOctree(mapPlayer)
    if mapPlayer.map3DOctree ~= nil then
        Map3DOctree.RemoveItemFromList(mapPlayer.map3DOctree, mapPlayer.userId)
        mapPlayer.map3DOctree = nil
    end
    Map3DOctree.OcInsert(self.map3DOctree, mapPlayer)
end

---@param mapPlayer Map3DPlayerType
function Map3D:PlayerPhysicsMove(mapPlayer)
    -- 转为秒，避免 math.floor 截断导致位移为0
    local dt = self:GetMapDbData().DT_MS / 1000.0

    -- 目标速度
    local targetVx = mapPlayer.dir.x * mapPlayer.maxSpeed
    local targetVz = mapPlayer.dir.z * mapPlayer.maxSpeed

    -- X/Z 轴速度平滑插值
    local smoothFactor = 0.25
    mapPlayer.v.x = mapPlayer.v.x + (targetVx - mapPlayer.v.x) * smoothFactor
    mapPlayer.v.z = mapPlayer.v.z + (targetVz - mapPlayer.v.z) * smoothFactor

    -- 保存上一帧位置
    mapPlayer.prevPos.x = mapPlayer.pos.x
    mapPlayer.prevPos.y = mapPlayer.pos.y
    mapPlayer.prevPos.z = mapPlayer.pos.z

    -- 更新位置 (不进行 floor 截断，保留精度)
    mapPlayer.pos.x = mapPlayer.pos.x + mapPlayer.v.x * dt
    mapPlayer.pos.z = mapPlayer.pos.z + mapPlayer.v.z * dt

    -- Y轴物理模拟 (与客户端重力一致)
    if mapPlayer.dir.y > 0 and mapPlayer.v.y == 0 and mapPlayer.pos.y <= mapPlayer.groundY then
        mapPlayer.v.y = 10 -- 起跳初速度
    end

    mapPlayer.v.y = mapPlayer.v.y - 28 * dt -- 重力加速度
    mapPlayer.pos.y = mapPlayer.pos.y + mapPlayer.v.y * dt

    if mapPlayer.pos.y <= mapPlayer.groundY then
        mapPlayer.pos.y = mapPlayer.groundY
        mapPlayer.v.y = 0
    end

    -- 地图边界控制
    self:ClampPlayerToWorld(mapPlayer)

    -- 墙体/建筑碰撞 (服务器权威, 防止穿墙)
    self:PlayerCollide(mapPlayer)

    -- 更新八叉树
    self:UpdatePlayerOctree(mapPlayer)
end

--- 玩家与墙体/建筑的碰撞解析 (最小穿透轴, 服务器权威)
--- 每次把重叠按 X/Z 中穿透较浅的一轴完全移出, 保证玩家绝不进入墙体/建筑,
--- 也不会从墙角滑穿到墙外; 贴墙时可平滑滑动。与客户端本地预测使用同一套盒数据。
---@param mapPlayer Map3DPlayerType
function Map3D:PlayerCollide(mapPlayer)
    local pos = mapPlayer.pos
    local r = mapPlayer.bodyRadius

    for i = 1, #self.collideBoxes do
        local b = self.collideBoxes[i]
        local dx = pos.x - b.x
        local dz = pos.z - b.z
        local hx = b.hw + r
        local hz = b.hd + r

        if dx > -hx and dx < hx and dz > -hz and dz < hz then
            local px = hx - math.abs(dx)
            local pz = hz - math.abs(dz)
            if px < pz then
                pos.x = pos.x + (dx > 0 and px or -px)
            else
                pos.z = pos.z + (dz > 0 and pz or -pz)
            end
        end
    end
end

--- 玩家间分离碰撞: 把两个在 XZ 平面上重叠的身体沿连线各推开一半
--- (与 PlayerCollide 一致, 只在 XZ 平面处理, 半径取身体球半径 bodyRadius)
--- 分离后双方重新夹回世界范围并做一次墙体碰撞, 防止被推进墙里/地下
---@param a Map3DPlayerType
---@param b Map3DPlayerType
---@return boolean 是否发生了推开
function Map3D:SeparatePlayers(a, b)
    local ax, az = a.pos.x, a.pos.z
    local bx, bz = b.pos.x, b.pos.z

    local dx = bx - ax
    local dz = bz - az
    local minDist = a.bodyRadius + b.bodyRadius
    local distSq = dx * dx + dz * dz
    if distSq >= minDist * minDist then
        return false
    end

    local dist = math.sqrt(distSq)
    local ux, uz
    if dist <= 0.0001 then
        -- 完全重合: 单位向量无定义, 用固定方向兜底
        ux, uz = 1, 0
        dist = 0
    else
        ux, uz = dx / dist, dz / dist
    end

    -- 各推开一半重叠量
    local push = (minDist - dist) * 0.5
    a.pos.x = a.pos.x - ux * push
    a.pos.z = a.pos.z - uz * push
    b.pos.x = b.pos.x + ux * push
    b.pos.z = b.pos.z + uz * push

    -- 防止分离把玩家推进边界外/地下/墙里
    self:ClampPlayerToWorld(a)
    self:ClampPlayerToWorld(b)
    self:PlayerCollide(a)
    self:PlayerCollide(b)

    return true
end

--- 每帧对所有玩家做两两分离 (O(n^2), 地图内玩家数小可接受),
--- 避免玩家穿模重叠; 发生过位置变化的玩家最后统一重插八叉树
function Map3D:UpdatePlayerSeparation()
    ---@type table<integer, string>
    local users = {}
    for userId in pairs(self.players) do
        users[#users + 1] = userId
    end

    local moved = {}
    for i = 1, #users do
        local a = self.players[users[i]]
        if a.sleepBedId ~= nil then
            goto continue_sep_a
        end
        for j = i + 1, #users do
            local b = self.players[users[j]]
            if b.sleepBedId ~= nil then
                goto continue_sep_b
            end
            if self:SeparatePlayers(a, b) then
                moved[a.userId] = true
                moved[b.userId] = true
            end
            ::continue_sep_b::
        end
        ::continue_sep_a::
    end

    for userId in pairs(moved) do
        local mapPlayer = self.players[userId]
        if mapPlayer ~= nil then
            self:UpdatePlayerOctree(mapPlayer)
        end
    end
end

-- 玩家射击 (详见 Map3DBulletLogic.lua)
---@param shooterId string 发射子弹的玩家的userId
---@param dirX      number 子弹方向向量X分量
---@param dirY      number 子弹方向向量Y分量
---@param dirZ      number 子弹方向向量Z分量
---@param shootDist number 射击距离
---@return string | nil 返回子弹ID (被限频/超上限拒绝时返回nil)
function Map3D:PlayerShoot(shooterId, dirX, dirY, dirZ, shootDist)
    return Map3DBullet.PlayerShoot(self, shooterId, dirX, dirY, dirZ, shootDist)
end

-- 房间文字聊天: 广播给当前地图(房间)内的所有玩家
---@param senderId string 发送者userId
---@param message  string 聊天内容
function Map3D:SendChat(senderId, message)
    local mapPlayer = self:GetMapPlayerByUserId(senderId)
    if mapPlayer == nil then return end

    -- 简单限频: 同一玩家至少间隔300ms才能再发, 防止刷屏
    local now = TimeMgr.GetMS()
    if mapPlayer.lastChatMS ~= nil and now - mapPlayer.lastChatMS < 300 then
        return
    end
    mapPlayer.lastChatMS = now

    local MsgHandler = require("MsgHandlerLogic")
    local PlayerMgr = require("PlayerMgrLogic")

    ---@type ProtoLua_ProtoCSMap3DNotifyChat
    local chatPayload = { senderId = senderId, msg = message }

    for userId in pairs(self.players) do
        local player = PlayerMgr.GetPlayerByUserId(userId)
        if player ~= nil then
            MsgHandler:Send2Client(
                player:GetClientGID(), player:GetWorkerIdx(), ProtoLua_ProtoCmd.PROTO_CMD_CS_MAP3D_NOTIFY_CHAT,
                chatPayload
            )
        end
    end
end

-- 上下床请求 (服务器权威: 校验占用/距离, 冻结睡觉玩家)
--- 详见 Map3DBedLogic.lua
---@param userId    string  请求者userId (取自会话, 不信任客户端)
---@param bedId     string  目标床ID
---@param wantSleep boolean true=上床睡觉 false=下床起床
function Map3D:PlayerSleepReq(userId, bedId, wantSleep)
    Map3DBed.PlayerSleepReq(self, userId, bedId, wantSleep)
end

-- 更新子弹 (详见 Map3DBulletLogic.lua)
function Map3D:UpdateBullets()
    Map3DBullet.UpdateBullets(self)
end

--- 玩家死亡重生: 位置重置到出生点, HP 回满, 速度/方向清零, 重插八叉树
---@param userId string
function Map3D:RespawnPlayer(userId)
    local mapPlayer = self:GetMapPlayerByUserId(userId)
    if mapPlayer == nil then return end

    -- 防御: 若玩家仍处于睡眠状态则先释放床 (睡觉玩家免疫子弹, 理论不可达),
    -- 防止重生后床被永久占用
    if mapPlayer.sleepBedId ~= nil then
        Map3DBed.WakePlayer(self, userId)
    end

    -- 出生点: 与加入共用同一槽位语义 (按占用情况选槽, 避免两人同槽出生)
    local spawnPoint = self:FindFreeSpawnPoint(userId)

    mapPlayer.pos.x = spawnPoint.x
    mapPlayer.pos.y = spawnPoint.y
    mapPlayer.pos.z = spawnPoint.z
    mapPlayer.prevPos.x = spawnPoint.x
    mapPlayer.prevPos.y = spawnPoint.y
    mapPlayer.prevPos.z = spawnPoint.z
    mapPlayer.v.x = 0
    mapPlayer.v.y = 0
    mapPlayer.v.z = 0
    mapPlayer.dir.x = 0
    mapPlayer.dir.y = 0
    mapPlayer.dir.z = 0
    mapPlayer.hp = mapPlayer.maxHp

    -- 位置变了, 重插八叉树
    self:UpdatePlayerOctree(mapPlayer)
end

---@param timeMS integer
function Map3D:FixedUpdate(timeMS)
    local MsgHandler = require("MsgHandlerLogic")
    local PlayerMgr = require("PlayerMgrLogic")

    for userId, mapPlayer in pairs(self.players) do
        -- 睡觉中的玩家被服务器冻结: 不物理移动 (位置锁定在床上)
        if mapPlayer.sleepBedId == nil then
            self:PlayerPhysicsMove(mapPlayer)
        end
    end

    -- 玩家间分离碰撞, 防止穿模重叠 (在子弹碰撞检测前, 保证用最新位置判定)
    self:UpdatePlayerSeparation()

    self:UpdateBullets()

    for userId, mapPlayer in pairs(self.players) do
        local range = {
            x = mapPlayer.pos.x - 600,
            y = mapPlayer.pos.y - 600,
            z = mapPlayer.pos.z - 600,
            w = 1200,
            h = 1200,
            d = 1200
        }
        local list = {}
        local seen = {}
        Map3DOctree.OcQuery(self.map3DOctree, range, list, seen)

        ---@type table<integer, ProtoLua_ProtoMap3DPlayerPayload>
        local playersPayload = {}
        for _, o in ipairs(list) do
            ---@type Map3DPlayerType
            local pl = self.players[o.userId]
            if pl ~= nil then
                playersPayload[#playersPayload + 1] = {
                    userId = pl.userId,
                    x = math.floor(pl.pos.x + 0.5),
                    y = math.floor(pl.pos.y + 0.5),
                    z = math.floor(pl.pos.z + 0.5),
                    -- 速度×VEL_DATA_SCALE(1000)后四舍五入: 直接 floor 正负量化不对称, +0.5 取整对称
                    vX = math.floor(pl.v.x * VEL_DATA_SCALE + 0.5),
                    vY = math.floor(pl.v.y * VEL_DATA_SCALE + 0.5),
                    vZ = math.floor(pl.v.z * VEL_DATA_SCALE + 0.5),
                    lastSeq = pl.lastSeq,
                    lastClientTime = pl.lastClientTime,
                    hp = pl.hp,
                    maxHp = pl.maxHp
                }
            end
        end

        ---@type ProtoLua_ProtoCSMap3DNotifyStateData
        local protoCSMap3DNotifyStateData = { serverTime = tostring(timeMS), players = playersPayload }

        local loopPlayer = PlayerMgr.GetPlayerByUserId(userId)
        if loopPlayer ~= nil then
            MsgHandler:Send2Client(
                loopPlayer:GetClientGID(), loopPlayer:GetWorkerIdx(),
                ProtoLua_ProtoCmd.PROTO_CMD_CS_MAP3D_NOTIFY_STATE_DATA, protoCSMap3DNotifyStateData
            )
        end
    end
end

return Map3D
