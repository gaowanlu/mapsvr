-- Map3D 玩家物理/碰撞子系统 (服务器权威)
--
-- 职责: 玩家移动 (X/Z 平移 + Y 重力)、世界边界夹取、墙体/建筑碰撞解析、
--       玩家间分离碰撞、八叉树节点更新。
--       与 Map3DBed/Map3DBullet 同模式: 独立模块, 函数接收地图对象 map 作为第一参数,
--       内部互调通过 Map3DPhysics 表进行, 不依赖 self。
--
-- 规则:
--   * 所有坐标为绝对坐标 (与 collideBoxes 同基准)
--   * 玩家移动: 输入方向即时驱动速度 (v = dir * maxSpeed, 不做逐 tick 平滑),
--     固定 dt=DT_MS/1000 积分; 与客户端本地预测共用同一套确定性积分顺序,
--     保证客户端按 seq 回滚重放时与服务器逐 tick 一致
--   * 跳跃: jumpRequested 由本 tick 消费的输入命令携带 (起跳初速度 10, 重力 28)
--   * 墙体碰撞: 最小穿透轴完全移出, 防止穿墙/滑穿墙角
--   * 玩家分离: XZ 平面推开一半重叠量, 双方重新夹回世界范围并做一次墙体碰撞
--   * 睡觉玩家由调用方 (FixedUpdate) 通过 sleepBedId 守卫, 本模块不感知睡眠状态

local Map3DOctree = require("Map3DOctreeLogic")

local Map3DPhysics = {}

--- 把玩家位置夹回世界范围: X/Z 夹回地图边界内(留身体半径余量), Y 不低于地面
---@param map Map3D
---@param mapPlayer Map3DPlayerType
function Map3DPhysics.ClampPlayerToWorld(map, mapPlayer)
    local mapSize = map:GetSize()
    local r = mapPlayer.bodyRadius

    if mapPlayer.pos.x < r then mapPlayer.pos.x = r end
    if mapPlayer.pos.z < r then mapPlayer.pos.z = r end
    if mapPlayer.pos.x > mapSize.x - r then mapPlayer.pos.x = mapSize.x - r end
    if mapPlayer.pos.z > mapSize.z - r then mapPlayer.pos.z = mapSize.z - r end
    if mapPlayer.pos.y < mapPlayer.groundY then mapPlayer.pos.y = mapPlayer.groundY end
end

--- 重新插入八叉树 (先移出旧节点再插入新节点)
---@param map Map3D
---@param mapPlayer Map3DPlayerType
function Map3DPhysics.UpdatePlayerOctree(map, mapPlayer)
    if mapPlayer.map3DOctree ~= nil then
        Map3DOctree.RemoveItemFromList(mapPlayer.map3DOctree, mapPlayer.userId)
        mapPlayer.map3DOctree = nil
    end
    Map3DOctree.OcInsert(map.map3DOctree, mapPlayer)
end

--- 确定性物理单步: 服务器权威与客户端本地预测使用完全一致的积分顺序
---   1. 速度直接取输入向量 × maxSpeed (dir.x/dir.z 已含模拟量模长, 范围 ≤1)
---   2. jumpRequested 且在地面: 起跳
---   3. X/Z 位移
---   4. 重力与 Y 位移, 落地夹取
---   5. 世界边界夹取
---   6. 墙体碰撞解析 (XZ 最小穿透轴)
---@param map Map3D
---@param mapPlayer Map3DPlayerType
function Map3DPhysics.PlayerPhysicsMove(map, mapPlayer)
    -- 转为秒，避免 math.floor 截断导致位移为0
    local dt = map:GetMapDbData().DT_MS / 1000.0

    -- 目标速度: 即时生效 (确定性移动模型, 无速度平滑)
    mapPlayer.v.x = mapPlayer.dir.x * mapPlayer.maxSpeed
    mapPlayer.v.z = mapPlayer.dir.z * mapPlayer.maxSpeed

    -- 保存上一帧位置
    mapPlayer.prevPos.x = mapPlayer.pos.x
    mapPlayer.prevPos.y = mapPlayer.pos.y
    mapPlayer.prevPos.z = mapPlayer.pos.z

    -- 跳跃: 仅在地面且未上升时由本 tick 输入命令触发
    if mapPlayer.jumpRequested and mapPlayer.pos.y <= mapPlayer.groundY + 0.0001 and mapPlayer.v.y <= 0 then
        mapPlayer.v.y = 10 -- 起跳初速度
    end
    mapPlayer.jumpRequested = false

    -- X/Z 位移
    mapPlayer.pos.x = mapPlayer.pos.x + mapPlayer.v.x * dt
    mapPlayer.pos.z = mapPlayer.pos.z + mapPlayer.v.z * dt

    -- Y轴重力积分 (与客户端一致)
    mapPlayer.v.y = mapPlayer.v.y - 28 * dt -- 重力加速度
    mapPlayer.pos.y = mapPlayer.pos.y + mapPlayer.v.y * dt

    if mapPlayer.pos.y <= mapPlayer.groundY then
        mapPlayer.pos.y = mapPlayer.groundY
        mapPlayer.v.y = 0
    end

    -- 地图边界控制
    Map3DPhysics.ClampPlayerToWorld(map, mapPlayer)

    -- 墙体/建筑碰撞 (服务器权威, 防止穿墙)
    Map3DPhysics.PlayerCollide(map, mapPlayer)

    -- 更新八叉树
    Map3DPhysics.UpdatePlayerOctree(map, mapPlayer)
end

--- 玩家与墙体/建筑的碰撞解析 (最小穿透轴, 服务器权威)
--- 每次把重叠按 X/Z 中穿透较浅的一轴完全移出, 保证玩家绝不进入墙体/建筑,
--- 也不会从墙角滑穿到墙外; 贴墙时可平滑滑动。与客户端本地预测使用同一套盒数据。
---@param map Map3D
---@param mapPlayer Map3DPlayerType
function Map3DPhysics.PlayerCollide(map, mapPlayer)
    local pos = mapPlayer.pos
    local r = mapPlayer.bodyRadius

    for i = 1, #map.collideBoxes do
        local b = map.collideBoxes[i]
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
---@param map Map3D
---@param a Map3DPlayerType
---@param b Map3DPlayerType
---@return boolean 是否发生了推开
function Map3DPhysics.SeparatePlayers(map, a, b)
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
    Map3DPhysics.ClampPlayerToWorld(map, a)
    Map3DPhysics.ClampPlayerToWorld(map, b)
    Map3DPhysics.PlayerCollide(map, a)
    Map3DPhysics.PlayerCollide(map, b)

    return true
end

--- 每帧对所有玩家做两两分离 (O(n^2), 地图内玩家数小可接受),
--- 避免玩家穿模重叠; 发生过位置变化的玩家最后统一重插八叉树
---@param map Map3D
function Map3DPhysics.UpdatePlayerSeparation(map)
    ---@type table<integer, string>
    local users = {}
    for userId in pairs(map.players) do
        users[#users + 1] = userId
    end

    local moved = {}
    for i = 1, #users do
        local a = map.players[users[i]]
        if a.sleepBedId ~= nil then
            goto continue_sep_a
        end
        for j = i + 1, #users do
            local b = map.players[users[j]]
            if b.sleepBedId ~= nil then
                goto continue_sep_b
            end
            if Map3DPhysics.SeparatePlayers(map, a, b) then
                moved[a.userId] = true
                moved[b.userId] = true
            end
            ::continue_sep_b::
        end
        ::continue_sep_a::
    end

    for userId in pairs(moved) do
        local mapPlayer = map.players[userId]
        if mapPlayer ~= nil then
            Map3DPhysics.UpdatePlayerOctree(map, mapPlayer)
        end
    end
end

return Map3DPhysics