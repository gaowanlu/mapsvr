-- Map3D 玩家物理/碰撞子系统 (服务器权威)
--
-- 职责: 玩家移动 (X/Z 平移 + Y 重力)、世界边界夹取、立体墙体/建筑碰撞解析
--       (含站上盒顶、楼顶落地、楼梯踏步)、玩家间分离碰撞、八叉树节点更新。
--       与 Map3DBed/Map3DBullet 同模式: 独立模块, 函数接收地图对象 map 作为第一参数,
--       内部互调通过 Map3DPhysics 表进行, 不依赖 self。
--
-- 规则:
--   * 所有坐标为绝对坐标 (与 collideBoxes 同基准); pos 为玩家脚底中心
--   * 玩家碰撞体: XZ 平面为半边长 bodyRadius 的方柱, Y 方向从 pos.y 到 pos.y + bodyHeight
--   * 碰撞盒为完整 AABB (含 Y 上下表面):
--       - 只有玩家身体在 Y 方向与盒体相交时, 盒体才阻挡水平移动
--       - 下落时落在盒顶(pos.y == box.top)即获得支撑; 走出盒顶边缘后受重力下落
--       - 上升撞到盒底会被挡住 (不会从平台下方穿到平台内部)
--       - 在地面时遇到高度差 <= MAX_STEP_HEIGHT 的盒顶自动上台阶 (支持楼梯由多级薄盒搭建);
--         向下走台阶时, 高度差 <= MAX_STEP_HEIGHT 自动贴到下一级台阶表面
--   * 玩家移动: 输入方向即时驱动速度 (v = dir * maxSpeed, 不做逐 tick 平滑),
--     固定 dt=DT_MS/1000 积分; 与客户端本地预测共用同一套确定性积分顺序,
--     保证客户端按 seq 回滚重放时与服务器逐 tick 一致
--   * 跳跃: jumpRequested 由本 tick 消费的输入命令携带 (起跳初速度 17, 重力 28),
--     仅在地面/支撑面上且未上升时可起跳
--   * 墙体碰撞: 水平方向按最小穿透轴完全移出, 防止穿墙/滑穿墙角
--   * 边界围墙(boundary): 脚底高于墙顶时仅钳制朝地图中心外侧的一面, 墙顶可站立、
--     内侧可走下, 但中心不得越过外侧面 (堵住跳上墙顶/越过墙顶后落到墙外)
--   * 玩家分离: XZ 平面推开一半重叠量, 双方重新夹回世界范围并做一次墙体碰撞
--   * 睡觉玩家由调用方 (FixedUpdate) 通过 sleepBedId 守卫, 本模块不感知睡眠状态

local Map3DOctree = require("Map3DOctreeLogic")

local Map3DPhysics = {}

-- 物理常量: 必须与客户端本地预测 (testing/html/websocket_pb_3d_shooter.html) 完全一致
local GRAVITY = 28
-- 起跳初速度: 17 可跳上 4.5 高的建筑屋顶 (离散积分最高点 ≈ 4.74),
-- 同时跳不上 7 高的哨塔 (需借助楼梯/台阶)
local JUMP_SPEED = 17
-- 玩家碰撞体高度 (脚底到头顶; 与客户端 EYE_HEIGHT=2.0 一致)
local BODY_HEIGHT = 2.0
-- 自动上下台阶最大高度: 楼梯每级高度 <= 本值即可直接走上去, 无需跳跃
local MAX_STEP_HEIGHT = 0.4
-- 几何容差
local COLLIDE_EPS = 0.0001

local function GetBoxTop(b)
    return b.y + b.hh
end

local function GetBoxBottom(b)
    return b.y - b.hh
end

--- 玩家 XZ 方柱与盒体 XZ 投影是否重叠 (盒体按身体半径向外扩展)
local function OverlapsXZ(x, z, r, b)
    local dx = x - b.x
    local dz = z - b.z
    return dx > -(b.hw + r) and dx < (b.hw + r) and dz > -(b.hd + r) and dz < (b.hd + r)
end

--- 玩家身体 [feetY, feetY+bodyHeight] 与盒体 Y 范围是否相交
local function OverlapsBodyVertical(feetY, bodyHeight, b)
    local top = GetBoxTop(b)
    local bottom = GetBoxBottom(b)
    return feetY < top - COLLIDE_EPS and feetY + bodyHeight > bottom + COLLIDE_EPS
end

--- 在 (x,z,feetY) 处玩家身体是否不与任何碰撞盒相交 (用于台阶上方的净空检查)
local function CanStandAt(map, x, z, feetY, r, bodyHeight)
    for i = 1, #map.collideBoxes do
        local b = map.collideBoxes[i]
        if OverlapsXZ(x, z, r, b) and OverlapsBodyVertical(feetY, bodyHeight, b) then
            return false
        end
    end
    return true
end

--- 边界围墙外侧钳制: 脚底已高于墙顶(站上墙顶或跳跃越过墙顶)时, 把角色中心
--- 夹回墙体实际投影(hw/hd, 不含身体半径扩张), 且只钳制朝地图中心外侧的那一面:
--- 墙顶可站立、向地图内部走下仍不受限, 但向外侧移动/跳跃时中心不得越过外侧面。
--- 仅在按身体半径扩张后仍与墙体 XZ 投影重叠时生效, 不把已在墙外的角色瞬移回墙内。
---@param map Map3D
---@param pos Vec3f
---@param b Map3DCollideBoxType
local function ClampBoundaryOuterSide(map, pos, b)
    local size = map:GetSize()
    local centerX = size.x / 2
    local centerZ = size.z / 2
    if b.x < centerX - COLLIDE_EPS then -- 墙在地图中心西侧, 外侧为 -X
        if pos.x < b.x - b.hw then pos.x = b.x - b.hw end
    elseif b.x > centerX + COLLIDE_EPS then -- 东侧, 外侧为 +X
        if pos.x > b.x + b.hw then pos.x = b.x + b.hw end
    end
    if b.z < centerZ - COLLIDE_EPS then -- 北侧, 外侧为 -Z
        if pos.z < b.z - b.hd then pos.z = b.z - b.hd end
    elseif b.z > centerZ + COLLIDE_EPS then -- 南侧, 外侧为 +Z
        if pos.z > b.z + b.hd then pos.z = b.z + b.hd end
    end
end

--- 水平碰撞解析 (含可选自动上台阶)
--- 每次把重叠按 X/Z 中穿透较浅的一轴完全移出; 若满足上台阶条件则抬升脚底到盒顶,
--- 避免被低矮台阶/楼梯挡住。与客户端本地预测使用同一套顺序与判定。
---@param map Map3D
---@param mapPlayer Map3DPlayerType
---@param allowStepUp boolean 是否允许自动上台阶
local function ResolveHorizontal(map, mapPlayer, allowStepUp)
    local pos = mapPlayer.pos
    local r = mapPlayer.bodyRadius
    local bodyHeight = mapPlayer.bodyHeight or BODY_HEIGHT
    local canStepUp = allowStepUp and mapPlayer.onGround == true and (mapPlayer.v.y or 0) <= 0

    for i = 1, #map.collideBoxes do
        local b = map.collideBoxes[i]
        if OverlapsXZ(pos.x, pos.z, r, b) and OverlapsBodyVertical(pos.y, bodyHeight, b) then
            local top = GetBoxTop(b)
            local stepDelta = top - pos.y
            if canStepUp and stepDelta > COLLIDE_EPS and stepDelta <= MAX_STEP_HEIGHT + COLLIDE_EPS
                and CanStandAt(map, pos.x, pos.z, top, r, bodyHeight) then
                -- 自动上台阶: 抬到盒顶并清除竖直速度
                pos.y = top
                mapPlayer.v.y = 0
            else
                local dx = pos.x - b.x
                local dz = pos.z - b.z
                local hx = b.hw + r
                local hz = b.hd + r
                local px = hx - math.abs(dx)
                local pz = hz - math.abs(dz)
                if px < pz then
                    pos.x = pos.x + (dx > 0 and px or -px)
                else
                    pos.z = pos.z + (dz > 0 and pz or -pz)
                end
            end
        elseif b.boundary == true and OverlapsXZ(pos.x, pos.z, r, b)
            and pos.y >= GetBoxTop(b) - COLLIDE_EPS then
            -- 脚底已高于墙顶(站墙顶/越过墙顶): 仅钳制外侧面, 堵住从墙顶向外走出、
            -- 以及跳跃中脚底越过墙顶后向外漂移落到墙外侧的逃逸通道
            ClampBoundaryOuterSide(map, pos, b)
        end
    end
end

--- 下落落地检测: 在 [newY, prevY] 之间寻找玩家 XZ 范围内的最高支撑面 (盒顶或地面)
--- 只承受"上一帧脚底不低于该表面"的顶面, 防止从平台下方/侧面被吸附上去
---@return number | nil 支撑面 Y (nil 表示本帧未落地)
local function FindLandingSupport(map, x, z, r, prevY, newY)
    ---@type number | nil
    local best = nil
    if map.groundY <= prevY + COLLIDE_EPS and map.groundY >= newY - COLLIDE_EPS then
        best = map.groundY
    end
    for i = 1, #map.collideBoxes do
        local b = map.collideBoxes[i]
        if OverlapsXZ(x, z, r, b) then
            local top = GetBoxTop(b)
            if top <= prevY + COLLIDE_EPS and top >= newY - COLLIDE_EPS then
                if best == nil or top > best then
                    best = top
                end
            end
        end
    end
    return best
end

--- 上升头顶碰撞检测: 在 [prevHeadY, newHeadY] 之间寻找最低的盒底
---@return number | nil 盒底 Y (nil 表示未撞头)
local function FindCeilingBottom(map, x, z, r, prevHeadY, newHeadY)
    ---@type number | nil
    local best = nil
    for i = 1, #map.collideBoxes do
        local b = map.collideBoxes[i]
        if OverlapsXZ(x, z, r, b) then
            local bottom = GetBoxBottom(b)
            if bottom >= prevHeadY - COLLIDE_EPS and bottom <= newHeadY + COLLIDE_EPS then
                if best == nil or bottom < best then
                    best = bottom
                end
            end
        end
    end
    return best
end

--- 下台阶吸附检测: 在脚底下方 maxDrop 范围内寻找最高支撑面
--- 仅当上一帧在地面且本帧未跳跃时使用; 走出高台(落差 > maxDrop)不会触发, 正常受重力下落
---@return number | nil 支撑面 Y (nil 表示附近无台阶支撑)
local function FindStepDownTop(map, x, z, r, prevY, maxDrop)
    ---@type number | nil
    local best = nil
    if map.groundY <= prevY + COLLIDE_EPS and prevY - map.groundY <= maxDrop + COLLIDE_EPS then
        best = map.groundY
    end
    for i = 1, #map.collideBoxes do
        local b = map.collideBoxes[i]
        if OverlapsXZ(x, z, r, b) then
            local top = GetBoxTop(b)
            if top <= prevY + COLLIDE_EPS and prevY - top <= maxDrop + COLLIDE_EPS then
                if best == nil or top > best then
                    best = top
                end
            end
        end
    end
    return best
end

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
    local floorY = map.groundY or mapPlayer.groundY
    if mapPlayer.pos.y < floorY then mapPlayer.pos.y = floorY end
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
---   3. X/Z 位移 + 立体水平碰撞 (低矮台阶自动上台)
---   4. 重力与 Y 位移: 上升撞盒底 / 下落落到盒顶或地面 / 下台阶吸附
---   5. 世界边界夹取
---   6. 墙体碰撞收尾 (处理世界边界夹取后的残余重叠)
---@param map Map3D
---@param mapPlayer Map3DPlayerType
function Map3DPhysics.PlayerPhysicsMove(map, mapPlayer)
    -- 转为秒，避免 math.floor 截断导致位移为0
    local dt = map:GetMapDbData().DT_MS / 1000.0
    local pos = mapPlayer.pos
    local bodyHeight = mapPlayer.bodyHeight or BODY_HEIGHT
    local r = mapPlayer.bodyRadius

    -- 目标速度: 即时生效 (确定性移动模型, 无速度平滑)
    mapPlayer.v.x = mapPlayer.dir.x * mapPlayer.maxSpeed
    mapPlayer.v.z = mapPlayer.dir.z * mapPlayer.maxSpeed

    -- 保存上一帧位置
    mapPlayer.prevPos.x = pos.x
    mapPlayer.prevPos.y = pos.y
    mapPlayer.prevPos.z = pos.z

    -- 跳跃: 仅在地面/支撑面上且未上升时由本 tick 输入命令触发
    local wasOnGround = mapPlayer.onGround == true
    local jumped = false
    if mapPlayer.jumpRequested and wasOnGround and mapPlayer.v.y <= 0 then
        mapPlayer.v.y = JUMP_SPEED
        mapPlayer.onGround = false
        jumped = true
    end
    mapPlayer.jumpRequested = false

    -- X/Z 位移
    pos.x = pos.x + mapPlayer.v.x * dt
    pos.z = pos.z + mapPlayer.v.z * dt

    -- 立体水平碰撞 (含自动上台阶: 需在地面且未起跳)
    ResolveHorizontal(map, mapPlayer, true)

    -- Y 轴重力积分 + 上下表面碰撞 (与客户端一致)
    local prevY = pos.y
    mapPlayer.v.y = mapPlayer.v.y - GRAVITY * dt
    local newY = prevY + mapPlayer.v.y * dt
    local finalY = newY
    local grounded = false

    if mapPlayer.v.y > 0 then
        -- 上升: 检测头顶盒底
        local ceiling = FindCeilingBottom(map, pos.x, pos.z, r, prevY + bodyHeight, newY + bodyHeight)
        if ceiling ~= nil then
            finalY = ceiling - bodyHeight
            mapPlayer.v.y = 0
        end
    else
        -- 下落/静止: 检测落地支撑面
        local support = FindLandingSupport(map, pos.x, pos.z, r, prevY, newY)
        if support ~= nil then
            finalY = support
            mapPlayer.v.y = 0
            grounded = true
        elseif wasOnGround and not jumped then
            -- 下台阶: 落差不超过 MAX_STEP_HEIGHT 时吸附到下一级表面
            local stepTop = FindStepDownTop(map, pos.x, pos.z, r, prevY, MAX_STEP_HEIGHT)
            if stepTop ~= nil then
                finalY = stepTop
                mapPlayer.v.y = 0
                grounded = true
            end
        end
    end
    pos.y = finalY
    mapPlayer.onGround = grounded

    -- 地图边界控制
    Map3DPhysics.ClampPlayerToWorld(map, mapPlayer)

    -- 墙体/建筑碰撞收尾 (服务器权威, 防止世界边界夹取后重叠)
    ResolveHorizontal(map, mapPlayer, false)

    -- 更新八叉树
    Map3DPhysics.UpdatePlayerOctree(map, mapPlayer)
end

--- 玩家与墙体/建筑的碰撞解析 (最小穿透轴, 服务器权威)
--- XZ 与 Y 同时判定: 站在盒顶/从上方越过盒体时不会阻挡, 身体与盒体相交时按 X/Z 中
--- 穿透较浅的一轴完全移出, 保证玩家绝不进入墙体/建筑, 也不会从墙角滑穿到墙外;
--- 贴墙时可平滑滑动。与客户端本地预测使用同一套盒数据。
---@param map Map3D
---@param mapPlayer Map3DPlayerType
function Map3DPhysics.PlayerCollide(map, mapPlayer)
    ResolveHorizontal(map, mapPlayer, false)
end

--- 玩家间分离碰撞: 把两个在 XZ 平面上重叠的身体沿连线各推开一半
--- (与 PlayerCollide 一致, 只在 XZ 平面处理, 半径取身体球半径 bodyRadius;
--- 处于不同高度层、身体不重叠的玩家互不推挤, 例如楼顶与地面玩家)
--- 分离后双方重新夹回世界范围并做一次墙体碰撞, 防止被推进墙里/地下
---@param map Map3D
---@param a Map3DPlayerType
---@param b Map3DPlayerType
---@return boolean 是否发生了推开
function Map3DPhysics.SeparatePlayers(map, a, b)
    -- 不同高度层 (如一个在楼顶一个在地面) 不互相推挤
    local aHeight = a.bodyHeight or BODY_HEIGHT
    local bHeight = b.bodyHeight or BODY_HEIGHT
    if a.pos.y >= b.pos.y + bHeight - COLLIDE_EPS or b.pos.y >= a.pos.y + aHeight - COLLIDE_EPS then
        return false
    end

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
