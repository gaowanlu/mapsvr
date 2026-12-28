---@class Map3D: Map3DType
local Map3D = require("Map3DData")
local Log = require("Log")
local TimeMgr = require("TimeMgrLogic")
local Map3DOctree = require("Map3DOctreeLogic")
local Map3DBed = require("Map3DBedLogic")
local Map3DBullet = require("Map3DBulletLogic")
local Map3DMapConfig = require("Map3DMapConfig")
local Map3DPhysics = require("Map3DPhysicsLogic")
local NumericBigInt = require("NumericBigIntLogic")
local AlgorithmRandom = require("AlgorithmRandomLogic")

-- 下发给客户端的坐标缩放: 世界坐标×1000 转为整数
local MAP_DATA_SCALE = 1000

-- 下发给客户端的速度缩放: 本地速度(px/s)×1000 转为整数
-- (直接 math.floor 原始速度会把 +0.4→0 / -0.4→-1, 正负量化不对称; 放大后误差 ≤0.001 px/s)
local VEL_DATA_SCALE = 1000

-- 输入向量量化放大倍数 (客户端 moveX/moveZ 为方向×1000, 模长≤1000)
local INPUT_MOVE_SCALE = 1000
-- 朝向角量化放大倍数 (客户端 yaw/pitch 为弧度×1000, 输入与状态同步共用)
local ANGLE_DATA_SCALE = 1000
local TWO_PI = math.pi * 2
local HALF_PI = math.pi / 2
-- 每个玩家待消费输入队列上限 (吸收 1s+ 网络抖动/瞬时卡顿突发; 防恶意客户端无限堆积)
local MAX_INPUT_QUEUE = 32
-- 模拟时间信用上限: 服务器每 tick 只增加 1 tick 的输入消费额度,
-- 队列暂时为空时积累额度, 抖动突发到达时可用积压额度补追(最多一次补追4步),
-- 保证长期平均移动速度不超过服务器 tick 限制 (防加速作弊)
local MAX_INPUT_CREDIT = 4

--- 归一化水平朝向角到 [-π, π)
---@param yaw number
---@return number
local function NormalizeYaw(yaw)
    yaw = yaw % TWO_PI
    if yaw >= math.pi then
        yaw = yaw - TWO_PI
    end
    return yaw
end

--- 限制俯仰角到 [-π/2, π/2]
---@param pitch number
---@return number
local function ClampPitch(pitch)
    if pitch > HALF_PI then
        return HALF_PI
    end
    if pitch < -HALF_PI then
        return -HALF_PI
    end
    return pitch
end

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
        snapshotTimeMS = 0,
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
                    hd = box.d / 2,
                    boundary = box.boundary == true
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
    local t = self:GetMapDbData().snapshotTimeMS
    if t ~= nil and t > 0 then
        return t
    end
    return TimeMgr.GetMS()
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
            collide = b.collide ~= false,
            boundary = b.boundary == true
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
        -- 先扣除本 tick 时间: 追帧时给每个 tick 间隔 50ms 的独立模拟时间戳,
        -- 避免固定步追帧多个 tick 共用同一 serverTime 导致客户端插值时间跨度为 0
        self.MapDbData.durationAccumulator = self.MapDbData.durationAccumulator - self.MapDbData.DT_MS
        local tickTimeMS = math.floor(timeMS - self.MapDbData.durationAccumulator)
        self:FixedUpdate(tickTimeMS)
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
        -- 角色朝向 (弧度): 与移动向量 dir 独立, 静止时也可由输入更新并随状态广播
        yaw = 0,
        pitch = 0,
        -- 输入队列: 按 seq 排队, 每个固定 tick 消费一条 (客户端预测回滚的确认依据)
        inputQueue = {},
        lastQueuedSeq = 0,
        inputCredit = 0,
        jumpRequested = false,
        speedRatio = 1000,
        -- 匹配客户端 7单位/秒
        maxSpeed = 7,
        accel = 1,
        friction = 1.0,
        hp = 200,
        maxHp = 200,
        -- 匹配 Godot 客户端 mapclient 的人物模型外廓;
        -- 服务器与客户端的 PLAYER_RADIUS / bodyRadius 须一致, 保证本地预测确定性
        bodyRadius = 0.8,
        -- 玩家碰撞体高度(脚底到头顶), 与客户端 EYE_HEIGHT 一致
        bodyHeight = 2.0,
        -- 是否站在地面/盒顶上 (允许起跳、自动上台阶; 腾空时为 false)
        onGround = true,
        -- 记录出生地面Y (地图基准地面)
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

---@param userId  string
---@param message ProtoLua_ProtoCSReqMap3DInput
function Map3D:MapPlayerInput(userId, message)
    local map3DPlayer = self.players[userId]
    if map3DPlayer == nil then return end

    local seq = message.seq
    if seq == nil then return end

    -- 睡觉中玩家被冻结: 丢弃输入(包括上床通知到达客户端前在途的输入),
    -- 醒来后客户端从当前位置重置预测并继续发送更高 seq 的新输入
    if map3DPlayer.sleepBedId ~= nil then
        return
    end

    if seq <= map3DPlayer.lastQueuedSeq then
        -- 重复/过期输入 (WebSocket 可靠有序, 这里防御异常客户端)
        return
    end

    local x = (message.moveX or 0) / INPUT_MOVE_SCALE
    local z = (message.moveZ or 0) / INPUT_MOVE_SCALE
    local len = math.sqrt(x * x + z * z)
    if len > 1 then
        x = x / len
        z = z / len
    end

    local queue = map3DPlayer.inputQueue
    if #queue >= MAX_INPUT_QUEUE then
        -- 队列满: 丢弃最新输入 (后续 seq 仍递增, 客户端回滚平滑修正误差)
        return
    end

    queue[#queue + 1] = {
        seq = seq,
        x = x,
        z = z,
        jump = message.jump == true,
        -- 朝向角随输入命令一起排队, 移动向量为0时仍会更新 (原地转向)
        yaw = NormalizeYaw((message.yaw or 0) / ANGLE_DATA_SCALE),
        pitch = ClampPitch((message.pitch or 0) / ANGLE_DATA_SCALE),
        clientTime = message.clientTime
    }
    map3DPlayer.lastQueuedSeq = seq
end

--- 每个固定 tick 消费一条输入命令 (确定性: 客户端一个预测 tick 对应服务器一个输入命令)
---@param mapPlayer Map3DPlayerType
---@return boolean 本 tick 是否有输入命令被应用
function Map3D:ConsumePlayerInput(mapPlayer)
    local queue = mapPlayer.inputQueue
    if queue == nil or #queue == 0 then
        return false
    end

    local cmd = table.remove(queue, 1)
    mapPlayer.dir.x = cmd.x
    mapPlayer.dir.z = cmd.z
    mapPlayer.dir.y = 0
    -- 朝向独立于移动: 即使本 tick 静止 (dir=0), 也应用并同步客户端最新朝向
    mapPlayer.yaw = cmd.yaw or 0
    mapPlayer.pitch = cmd.pitch or 0
    mapPlayer.jumpRequested = cmd.jump
    mapPlayer.lastSeq = cmd.seq
    mapPlayer.lastClientTime = cmd.clientTime
    return true
end

--- 把玩家位置夹回世界范围: X/Z 夹回地图边界内(留身体半径余量), Y 不低于地面
---@param mapPlayer Map3DPlayerType
function Map3D:ClampPlayerToWorld(mapPlayer)
    Map3DPhysics.ClampPlayerToWorld(self, mapPlayer)
end

--- 重新插入八叉树 (先移出旧节点再插入新节点)
---@param mapPlayer Map3DPlayerType
function Map3D:UpdatePlayerOctree(mapPlayer)
    Map3DPhysics.UpdatePlayerOctree(self, mapPlayer)
end

---@param mapPlayer Map3DPlayerType
function Map3D:PlayerPhysicsMove(mapPlayer)
    Map3DPhysics.PlayerPhysicsMove(self, mapPlayer)
end

--- 玩家与墙体/建筑的碰撞解析 (最小穿透轴, 服务器权威)
--- XZ 与 Y 同时判定: 站上盒顶/楼顶后可从上方越过盒体; 身体与盒体相交时
--- 每次把重叠按 X/Z 中穿透较浅的一轴完全移出, 保证玩家绝不进入墙体/建筑,
--- 也不会从墙角滑穿到墙外; 贴墙时可平滑滑动。与客户端本地预测使用同一套盒数据。
---@param mapPlayer Map3DPlayerType
function Map3D:PlayerCollide(mapPlayer)
    Map3DPhysics.PlayerCollide(self, mapPlayer)
end

--- 玩家间分离碰撞: 把两个在 XZ 平面上重叠的身体沿连线各推开一半
--- (与 PlayerCollide 一致, 只在 XZ 平面处理, 半径取身体球半径 bodyRadius)
--- 分离后双方重新夹回世界范围并做一次墙体碰撞, 防止被推进墙里/地下
---@param a Map3DPlayerType
---@param b Map3DPlayerType
---@return boolean 是否发生了推开
function Map3D:SeparatePlayers(a, b)
    return Map3DPhysics.SeparatePlayers(self, a, b)
end

--- 每帧对所有玩家做两两分离 (O(n^2), 地图内玩家数小可接受),
--- 避免玩家穿模重叠; 发生过位置变化的玩家最后统一重插八叉树
function Map3D:UpdatePlayerSeparation()
    Map3DPhysics.UpdatePlayerSeparation(self)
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

--- 玩家死亡重生: 位置重置到出生点, HP 回满, 移动速度/输入方向清零 (朝向保留), 重插八叉树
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
    -- 朝向 yaw/pitch 保留: 客户端重生后视角不重置, 下一帧输入会继续同步最新朝向
    mapPlayer.hp = mapPlayer.maxHp
    -- 丢弃死亡前残留的输入队列, 避免重生瞬间执行旧方向输入。
    -- 同时把已入队但被丢弃的 seq 直接 ack 掉, 让客户端回滚时不再重放这些旧输入;
    -- 尚在网络途中(seq > lastQueuedSeq)的输入仍会被服务器接收并让客户端重放, 两端保持一致。
    mapPlayer.inputQueue = {}
    mapPlayer.jumpRequested = false
    mapPlayer.inputCredit = 0
    mapPlayer.lastSeq = math.max(mapPlayer.lastSeq or 0, mapPlayer.lastQueuedSeq or 0)
    mapPlayer.onGround = true

    -- 位置变了, 重插八叉树
    self:UpdatePlayerOctree(mapPlayer)
end

--- 构造高精度状态快照并广播给每个玩家 (20Hz)
---@param snapshotTimeMS integer 本次快照的服务器时间戳 (ms)
---@param MsgHandler table
---@param PlayerMgr table
function Map3D:BroadcastStateSnapshot(snapshotTimeMS, MsgHandler, PlayerMgr)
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
                    -- 绝对坐标×1000 (~0.001 世界单位精度)
                    x = math.floor(pl.pos.x * MAP_DATA_SCALE + 0.5),
                    y = math.floor(pl.pos.y * MAP_DATA_SCALE + 0.5),
                    z = math.floor(pl.pos.z * MAP_DATA_SCALE + 0.5),
                    -- 速度×VEL_DATA_SCALE(1000)后四舍五入: 直接 floor 正负量化不对称, +0.5 取整对称
                    vX = math.floor(pl.v.x * VEL_DATA_SCALE + 0.5),
                    vY = math.floor(pl.v.y * VEL_DATA_SCALE + 0.5),
                    vZ = math.floor(pl.v.z * VEL_DATA_SCALE + 0.5),
                    -- 角色朝向(弧度×1000): 由输入队列驱动, 与位置/速度同快照下发
                    yaw = math.floor((pl.yaw or 0) * ANGLE_DATA_SCALE + 0.5),
                    pitch = math.floor((pl.pitch or 0) * ANGLE_DATA_SCALE + 0.5),
                    -- 已应用的最后一条输入 seq (客户端预测回滚确认号)
                    lastSeq = pl.lastSeq,
                    lastClientTime = pl.lastClientTime,
                    hp = pl.hp,
                    maxHp = pl.maxHp
                }
            end
        end

        ---@type ProtoLua_ProtoCSMap3DNotifyStateData
        local protoCSMap3DNotifyStateData = {
            serverTime = tostring(snapshotTimeMS),
            players = playersPayload
        }

        local loopPlayer = PlayerMgr.GetPlayerByUserId(userId)
        if loopPlayer ~= nil then
            MsgHandler:Send2Client(
                loopPlayer:GetClientGID(), loopPlayer:GetWorkerIdx(),
                ProtoLua_ProtoCmd.PROTO_CMD_CS_MAP3D_NOTIFY_STATE_DATA, protoCSMap3DNotifyStateData
            )
        end
    end
end

---@param timeMS integer 本次固定 tick 的模拟时间戳 (ms)
function Map3D:FixedUpdate(timeMS)
    local MsgHandler = require("MsgHandlerLogic")
    local PlayerMgr = require("PlayerMgrLogic")
    self.MapDbData.snapshotTimeMS = timeMS

    for _, mapPlayer in pairs(self.players) do
        -- 睡觉中的玩家被服务器冻结: 不消费输入、不物理移动 (位置锁定在床上)
        if mapPlayer.sleepBedId == nil then
            -- 信用制消费: 每服务器 tick 获得 1 步额度, 队列抖动突发时可用积累额度补追;
            -- 长期平均最多每 tick 1 步, 防加速作弊 (每 tick 最多补追 MAX_INPUT_CREDIT 步)
            local credit = math.min(MAX_INPUT_CREDIT, (mapPlayer.inputCredit or 0) + 1)
            local applied = 0
            while credit >= 1 and applied < MAX_INPUT_CREDIT do
                if not self:ConsumePlayerInput(mapPlayer) then
                    break
                end
                credit = credit - 1
                self:PlayerPhysicsMove(mapPlayer)
                applied = applied + 1
            end
            mapPlayer.inputCredit = credit
        end
    end

    -- 玩家间分离碰撞, 防止穿模重叠 (在子弹碰撞检测前, 保证用最新位置判定)
    self:UpdatePlayerSeparation()

    self:UpdateBullets()

    self:BroadcastStateSnapshot(timeMS, MsgHandler, PlayerMgr)
end

return Map3D
