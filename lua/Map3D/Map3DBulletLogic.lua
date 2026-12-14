-- Map3D 子弹/弹道系统 (服务器权威)
--
-- 职责: 子弹生成 (PlayerShoot)、逐 tick 子弹更新与碰撞检测 (UpdateBullets/CCD)、
--       命中通知 (NotifyBulletWallHit/NotifyPlayerHit)、子弹配置取值。
--       与 Map3DBed 同模式: 独立模块, 需要地图状态的函数接收地图对象 map 作为第一参数,
--       纯几何/配置工具函数不依赖地图对象 (不收 map)。
--
-- 规则:
--   * 子弹存活由剩余射程 remainingDist 决定 (距离模型, 保证子弹总位移 == shootDist),
--     bullet.lifeTime 仅表示下发给客户端的显示时长, 不作销毁依据
--   * 墙体/环境/玩家三类碰撞各算一个命中比例 t, 取最早者 (minT 仲裁)
--   * 睡觉中的玩家被服务器冻结且免疫子弹, 由调用方 (UpdateBullets) 通过 sleepBedId 守卫
--
-- 子弹数据: 服务器权威, 存于 map.bullets; 位置/方向用本地浮点坐标,
-- 下发给客户端时位置取整、方向×10000 取整、生命/生成时间转字符串。

local TimeMgr = require("TimeMgrLogic")
local Map3DOctree = require("Map3DOctreeLogic")

local Map3DBullet = {}

-- 玩家命中中心高度偏移: 身体中点相对脚底 pos.y 的高度,
-- 命中判定与八叉树查询扩展必须共用同一常量, 防止两处漂移导致漏判
local PLAYER_HIT_CENTER_OFFSET = 1.0

-- ============================================================================
-- 子弹配置取值 (无状态, 返回常量)
-- ============================================================================

--- 获取子弹碰撞半径
---@param _bulletType string | nil
---@return number
function Map3DBullet.GetBulletCollisionRadius(_bulletType)
    return 0.5
end

--- 获取子弹的存活时间（单位：ms）
---@return integer
function Map3DBullet.GetBulletLifeTime()
    return 1000
end

--- 获取子弹速度Ratio: 子弹速度 = speedRatio/1000 单位/ms (即 speedRatio 单位/秒)
--- 定为 1000 (子弹 1000 单位/秒, 约为玩家 7 单位/秒的 143 倍):
--- 每个 tick 位移 = 1000/1000*50 = 50 单位, 最大射程 200 单位需 4 个 tick,
--- 保证子弹存活多 tick, 使逐 tick 位置广播真正生效 (而非一个 tick 飞完全程)
---@return integer
function Map3DBullet.GetBulletSpeedRatio()
    return 1000
end

--- 获取子弹伤害
---@return integer
function Map3DBullet.GetBulletDamage()
    return 100
end

--- 获取单地图存活子弹上限: 达到后拒绝新射击 (兜底, 防止 tick 成本随子弹数无界增长)
---@return integer
function Map3DBullet.GetMaxBulletsPerMap()
    return 200
end

-- ============================================================================
-- 纯几何/碰撞工具 (不依赖地图对象)
-- ============================================================================

--- 线段 vs AABB 碰撞检测 (slab法), 盒按 r 向外扩展
---@param ox number              起点X
---@param oy number              起点Y
---@param oz number              起点Z
---@param dx number              位移X
---@param dy number              位移Y
---@param dz number              位移Z
---@param b  Map3DCollideBoxType 目标盒(绝对坐标)
---@param r  number              扩展半径
---@return number | nil 命中比例t(0~1), 未命中返回nil
function Map3DBullet.RayAABB(ox, oy, oz, dx, dy, dz, b, r)
    ---@type number
    local tmin = 0
    ---@type number
    local tmax = 1

    -- X 轴
    if math.abs(dx) < 0.000001 then
        if ox < b.x - b.hw - r or ox > b.x + b.hw + r then return nil end
    else
        local inv = 1 / dx
        local t1 = (b.x - b.hw - r - ox) * inv
        local t2 = (b.x + b.hw + r - ox) * inv
        if t1 > t2 then
            t1, t2 = t2, t1
        end
        if t1 > tmin then tmin = t1 end
        if t2 < tmax then tmax = t2 end
        if tmin > tmax then return nil end
    end

    -- Y 轴
    if math.abs(dy) < 0.000001 then
        if oy < b.y - b.hh - r or oy > b.y + b.hh + r then return nil end
    else
        local inv = 1 / dy
        local t1 = (b.y - b.hh - r - oy) * inv
        local t2 = (b.y + b.hh + r - oy) * inv
        if t1 > t2 then
            t1, t2 = t2, t1
        end
        if t1 > tmin then tmin = t1 end
        if t2 < tmax then tmax = t2 end
        if tmin > tmax then return nil end
    end

    -- Z 轴
    if math.abs(dz) < 0.000001 then
        if oz < b.z - b.hd - r or oz > b.z + b.hd + r then return nil end
    else
        local inv = 1 / dz
        local t1 = (b.z - b.hd - r - oz) * inv
        local t2 = (b.z + b.hd + r - oz) * inv
        if t1 > t2 then
            t1, t2 = t2, t1
        end
        if t1 > tmin then tmin = t1 end
        if t2 < tmax then tmax = t2 end
        if tmin > tmax then return nil end
    end

    if tmin <= 1 then
        return tmin
    end
    return nil
end

--- 子弹与玩家碰撞检测 (CCD): 检测子弹本帧位移线段到玩家身体球心的最近距离
--- 玩家碰撞中心点在身体中部 (与八叉树查询扩展共用 PLAYER_HIT_CENTER_OFFSET)
---@param bullet Map3DBulletType
---@param player Map3DPlayerType
---@return boolean,number 是否命中 命中比例t(0~1)
function Map3DBullet.CheckBulletPlayerCCD(bullet, player)
    local dx = bullet.pos.x - bullet.prevPos.x
    local dy = bullet.pos.y - bullet.prevPos.y
    local dz = bullet.pos.z - bullet.prevPos.z

    local playerCenterY = player.pos.y + PLAYER_HIT_CENTER_OFFSET

    local px = player.pos.x - bullet.prevPos.x
    local py = playerCenterY - bullet.prevPos.y
    local pz = player.pos.z - bullet.prevPos.z

    local dirLenSq = dx * dx + dy * dy + dz * dz
    if dirLenSq < 0.0001 then
        local dist = math.sqrt(px * px + py * py + pz * pz)
        local collisionRadius = bullet.collisionRadius + player.bodyRadius
        return dist <= collisionRadius, 0
    end

    local tRaw = (px * dx + py * dy + pz * dz) / dirLenSq
    -- 球心在枪口后方(tRaw<0)时不判定命中:
    -- 起点位于球内时, 只有目标位于枪口前方才算命中,
    -- 防止同位置玩家朝任意方向开枪都因 t=0 命中
    if tRaw < 0 then
        return false, 0
    end
    ---@type number
    local t = math.min(1, tRaw)

    local closestX = bullet.prevPos.x + t * dx
    local closestY = bullet.prevPos.y + t * dy
    local closestZ = bullet.prevPos.z + t * dz

    local distX = player.pos.x - closestX
    local distY = playerCenterY - closestY
    local distZ = player.pos.z - closestZ
    local distSq = distX * distX + distY * distY + distZ * distZ

    local collisionRadius = bullet.collisionRadius + player.bodyRadius
    if distSq <= collisionRadius * collisionRadius then
        return true, t
    end

    return false, 0
end

-- ============================================================================
-- 需要地图对象的入口函数
-- ============================================================================

--- 玩家射击: 生成子弹并广播给周围玩家
---@param map      Map3D
---@param shooterId string 发射子弹的玩家的userId
---@param dirX     number  子弹方向向量X分量
---@param dirY     number  子弹方向向量Y分量
---@param dirZ     number  子弹方向向量Z分量
---@param shootDist number 射击距离
---@return string | nil 返回子弹ID (被限频/超上限拒绝时返回nil)
function Map3DBullet.PlayerShoot(map, shooterId, dirX, dirY, dirZ, shootDist)
    local shooter = map:GetMapPlayerByUserId(shooterId)
    if shooter == nil then return nil end

    -- 睡觉中的玩家被服务器冻结, 不能射击
    if shooter.sleepBedId ~= nil then
        return nil
    end

    -- 开火限频: 同一玩家两次射击至少间隔 GetFireCooldownMS() ms,
    -- 防止恶意客户端按网络速率刷射击消息打满单线程 Other VM (与聊天限频同一模式)
    local now = TimeMgr.GetMS()
    if shooter.lastShootMS ~= nil and now - shooter.lastShootMS < map:GetFireCooldownMS() then
        return nil
    end

    if shootDist <= 0 or shootDist > map:GetMaxShootDist() then
        return nil
    end

    local len = math.sqrt(dirX * dirX + dirY * dirY + dirZ * dirZ)

    if len < 0.0001 then
        return nil
    end
    dirX = dirX / len
    dirY = dirY / len
    dirZ = dirZ / len

    -- 子弹上限: 地图存活子弹数达到 GetMaxBulletsPerMap() 时拒绝新射击
    if map.bulletCount >= Map3DBullet.GetMaxBulletsPerMap() then
        return nil
    end

    map.nextBulletIdSeq = map.nextBulletIdSeq + 1
    local bulletId = tostring(map.nextBulletIdSeq)

    -- 起点加上眼睛高度
    local muzzleOffset = shooter.bodyRadius
    local startPosX = shooter.pos.x + dirX * muzzleOffset
    local startPosY = shooter.pos.y + 2.0 + dirY * muzzleOffset
    local startPosZ = shooter.pos.z + dirZ * muzzleOffset

    local bulletSpeedPerMs = Map3DBullet.GetBulletSpeedRatio() / 1000
    local distLifeTime = math.floor(shootDist / bulletSpeedPerMs)
    -- lifeTime 仅用于下发给客户端的显示时长(>=1 个 tick), 服务器实际射程由 remainingDist 决定
    local lifeTime = math.min(Map3DBullet.GetBulletLifeTime(), distLifeTime)
    lifeTime = math.max(map:GetMapDbData().DT_MS, lifeTime)

    ---@type Map3DBulletType
    local newBullet = {
        bulletId = bulletId,
        shooterId = shooterId,
        pos = { x = startPosX, y = startPosY, z = startPosZ },
        prevPos = { x = startPosX, y = startPosY, z = startPosZ },
        dir = { x = dirX, y = dirY, z = dirZ },
        lifeTime = lifeTime,
        spawnTime = now,
        speedRatio = Map3DBullet.GetBulletSpeedRatio(),
        collisionRadius = Map3DBullet.GetBulletCollisionRadius(),
        isExpired = false,
        -- 剩余射程: 距离模型的权威射程, 保证子弹总位移 == shootDist (而非按 tick 数硬凑)
        remainingDist = shootDist
    }

    map.bullets[bulletId] = newBullet
    map.bulletCount = map.bulletCount + 1
    shooter.lastShootMS = now

    -- 广播给周围玩家
    local MsgHandler = require("MsgHandlerLogic")
    local PlayerMgr = require("PlayerMgrLogic")
    local range = {
        x = newBullet.pos.x - 10000,
        y = newBullet.pos.y - 10000,
        z = newBullet.pos.z - 10000,
        w = 20000,
        h = 20000,
        d = 20000
    }
    local list = {}
    local seen = {}
    Map3DOctree.OcQuery(map.map3DOctree, range, list, seen)

    ---@type ProtoLua_ProtoCSMap3DNotifyBullet
    local bulletPayload = {
        bulletId = bulletId,
        shooterId = shooterId,
        x = math.floor(newBullet.pos.x + 0.5),
        y = math.floor(newBullet.pos.y + 0.5),
        z = math.floor(newBullet.pos.z + 0.5),
        dirX = math.floor(newBullet.dir.x * 10000 + 0.5),
        dirY = math.floor(newBullet.dir.y * 10000 + 0.5),
        dirZ = math.floor(newBullet.dir.z * 10000 + 0.5),
        lifeTime = tostring(newBullet.lifeTime),
        spawnTime = tostring(now)
    }

    for _, pl in pairs(list) do
        local player = PlayerMgr.GetPlayerByUserId(pl.userId)
        if player ~= nil then
            MsgHandler:Send2Client(
                player:GetClientGID(), player:GetWorkerIdx(), ProtoLua_ProtoCmd.PROTO_CMD_CS_MAP3D_NOTIFY_BULLET,
                bulletPayload
            )
        end
    end

    return bulletId
end

--- 更新子弹: 逐 tick 推进位置, 做墙体/环境/玩家三类 CCD, 处理命中并广播位置
---@param map Map3D
function Map3DBullet.UpdateBullets(map)
    local timeMS = TimeMgr.GetMS()
    local MsgHandler = require("MsgHandlerLogic")
    local PlayerMgr = require("PlayerMgrLogic")
    local toRemove = {}

    for bulletId, bullet in pairs(map.bullets) do
        if bullet.isExpired then
            toRemove[#toRemove + 1] = bulletId
            goto continue
        end

        -- 安全上限检查: 正常销毁由剩余射程耗尽触发,
        -- 这里只用子弹最大生命(GetBulletLifeTime)兜底, 防止异常子弹无限存活
        -- (不能用 bullet.lifeTime 判断: 它现在仅表示下发给客户端的显示时长)
        if timeMS - bullet.spawnTime > Map3DBullet.GetBulletLifeTime() then
            bullet.isExpired = true
            toRemove[#toRemove + 1] = bulletId
            goto continue
        end

        -- 距离模型: 本 tick 位移不超过剩余射程, 保证子弹总位移 == shootDist
        local speed = bullet.speedRatio / 1000 * map:GetMapDbData().DT_MS
        local step = math.min(speed, bullet.remainingDist)
        bullet.prevPos.x = bullet.pos.x
        bullet.prevPos.y = bullet.pos.y
        bullet.prevPos.z = bullet.pos.z
        bullet.pos.x = bullet.pos.x + bullet.dir.x * step
        bullet.pos.y = bullet.pos.y + bullet.dir.y * step
        bullet.pos.z = bullet.pos.z + bullet.dir.z * step
        bullet.remainingDist = bullet.remainingDist - step

        -- 1. Find the earliest collision (wall / env / player)
        ---@type number
        local minT = 2
        local hitType = nil -- "wall" / "env" / "player"
        local hitData = {}

        -- Check walls
        local wallT = Map3DBullet.CheckBulletWallCCD(map, bullet)
        if wallT ~= nil and wallT < minT then
            minT = wallT
            hitType = "wall"
        end

        -- Check environment: ground plane + map boundary
        local envT = Map3DBullet.CheckBulletEnvCCD(map, bullet)
        if envT ~= nil and envT < minT then
            minT = envT
            hitType = "env"
        end

        -- Check players (八叉树范围查询, 把 O(子弹×全图玩家) 降为 O(子弹×附近玩家)):
        -- 命中中心 C = player.pos + (0, PLAYER_HIT_CENTER_OFFSET, 0), 若线段在 Q* 处命中 C,
        -- 则 |Q*-player.pos| ≤ collisionRadius + bodyRadius + PLAYER_HIT_CENTER_OFFSET,
        -- 故把子弹线段AABB按 R = collisionRadius + maxBodyRadius + PLAYER_HIT_CENTER_OFFSET 扩展后,
        -- 所有可能命中的玩家 pos 必落在其中 (maxBodyRadius ≥ 任一玩家的 bodyRadius)
        local expand = bullet.collisionRadius + map.maxBodyRadius + PLAYER_HIT_CENTER_OFFSET
        local rangeMinX = math.min(bullet.prevPos.x, bullet.pos.x) - expand
        local rangeMinY = math.min(bullet.prevPos.y, bullet.pos.y) - expand
        local rangeMinZ = math.min(bullet.prevPos.z, bullet.pos.z) - expand
        local rangeMaxX = math.max(bullet.prevPos.x, bullet.pos.x) + expand
        local rangeMaxY = math.max(bullet.prevPos.y, bullet.pos.y) + expand
        local rangeMaxZ = math.max(bullet.prevPos.z, bullet.pos.z) + expand
        local candidates = {}
        local seen = {}
        Map3DOctree.OcQuery(map.map3DOctree, {
            x = rangeMinX,
            y = rangeMinY,
            z = rangeMinZ,
            w = rangeMaxX - rangeMinX,
            h = rangeMaxY - rangeMinY,
            d = rangeMaxZ - rangeMinZ
        }, candidates, seen
        )

        for _, o in ipairs(candidates) do
            local player = map.players[o.userId]
            -- 睡觉中的玩家免疫子弹 (冻结在床上)
            if player ~= nil and o.userId ~= bullet.shooterId and player.sleepBedId == nil then
                local hit, t = Map3DBullet.CheckBulletPlayerCCD(bullet, player)
                if hit and t < minT then
                    minT = t
                    hitType = "player"
                    hitData.userId = o.userId
                    hitData.hitPos = {
                        x = bullet.prevPos.x + (bullet.pos.x - bullet.prevPos.x) * t,
                        y = bullet.prevPos.y + (bullet.pos.y - bullet.prevPos.y) * t,
                        z = bullet.prevPos.z + (bullet.pos.z - bullet.prevPos.z) * t
                    }
                end
            end
        end

        -- 2. Process the earliest hit
        if hitType == "wall" or hitType == "env" then
            -- 墙体与地面/边界同属环境碰撞, 复用墙体命中的击发效果通知
            local hitPos = {
                x = bullet.prevPos.x + (bullet.pos.x - bullet.prevPos.x) * minT,
                y = bullet.prevPos.y + (bullet.pos.y - bullet.prevPos.y) * minT,
                z = bullet.prevPos.z + (bullet.pos.z - bullet.prevPos.z) * minT
            }
            Map3DBullet.NotifyBulletWallHit(map, bulletId, bullet.shooterId, hitPos)
            bullet.isExpired = true
            toRemove[#toRemove + 1] = bulletId
        elseif hitType == "player" then
            Map3DBullet.NotifyPlayerHit(map, bulletId, hitData.userId, hitData.hitPos)
            bullet.isExpired = true
            toRemove[#toRemove + 1] = bulletId
        end

        -- 剩余射程耗尽: 距离模型的正常销毁条件 (子弹已飞满 shootDist)
        if not bullet.isExpired and bullet.remainingDist <= 0.0001 then
            bullet.isExpired = true
            toRemove[#toRemove + 1] = bulletId
        end

        if bullet.isExpired then
            goto continue
        end

        local range = {
            x = bullet.pos.x - 10000,
            y = bullet.pos.y - 10000,
            z = bullet.pos.z - 10000,
            w = 20000,
            h = 20000,
            d = 20000
        }
        local list = {}
        local seen = {}
        Map3DOctree.OcQuery(map.map3DOctree, range, list, seen)

        if #list ~= 0 then
            ---@type ProtoLua_ProtoCSMap3DNotifyBullet
            local playersPayload = {
                bulletId = bulletId,
                shooterId = bullet.shooterId,
                x = math.floor(bullet.pos.x + 0.5),
                y = math.floor(bullet.pos.y + 0.5),
                z = math.floor(bullet.pos.z + 0.5),
                dirX = math.floor(bullet.dir.x * 10000 + 0.5),
                dirY = math.floor(bullet.dir.y * 10000 + 0.5),
                dirZ = math.floor(bullet.dir.z * 10000 + 0.5),
                lifeTime = tostring(bullet.lifeTime - (timeMS - bullet.spawnTime)),
                spawnTime = tostring(bullet.spawnTime)
            }

            for userId, pl in pairs(list) do
                local player = PlayerMgr.GetPlayerByUserId(pl.userId)
                if player ~= nil then
                    MsgHandler:Send2Client(
                        player:GetClientGID(), player:GetWorkerIdx(), ProtoLua_ProtoCmd.PROTO_CMD_CS_MAP3D_NOTIFY_BULLET,
                        playersPayload
                    )
                end
            end
        end

        ::continue::
    end

    -- 每颗子弹本 tick 至多入队一次 (各分支均 goto continue / isExpired 守卫), 直接按数量扣减
    for _, bulletId in ipairs(toRemove) do
        map.bullets[bulletId] = nil
    end
    if #toRemove > 0 then
        map.bulletCount = map.bulletCount - #toRemove
    end
end

--- 子弹与墙体/建筑碰撞检测 (CCD): 检测子弹本帧位移线段是否穿过任何碰撞盒
---@param map    Map3D
---@param bullet Map3DBulletType
---@return number | nil 最近命中比例t(0~1), 未命中返回nil
function Map3DBullet.CheckBulletWallCCD(map, bullet)
    local dx = bullet.pos.x - bullet.prevPos.x
    local dy = bullet.pos.y - bullet.prevPos.y
    local dz = bullet.pos.z - bullet.prevPos.z

    local r = bullet.collisionRadius
    ---@type number
    local bestT = 2

    for i = 1, #map.collideBoxes do
        local b = map.collideBoxes[i]
        local t = Map3DBullet.RayAABB(bullet.prevPos.x, bullet.prevPos.y, bullet.prevPos.z, dx, dy, dz, b, r)
        if t ~= nil and t < bestT then
            bestT = t
        end
    end

    if bestT <= 1 then
        return bestT
    end
    return nil
end

--- 子弹与环境(地面/地图边界)碰撞检测 (CCD)
--- 检测本帧位移线段是否穿过:
---   1. 地面平面 y = groundY (防止向下射击子弹钻入地下)
---   2. 地图边界盒 [0, size] 的六个面 (防止向上/出界射击子弹飞出地图)
--- 与墙体碰撞一样返回 [0,1] 内的命中比例t, 参与 minT 仲裁
---@param map    Map3D
---@param bullet Map3DBulletType
---@return number | nil 最近命中比例t(0~1), 未命中返回nil
function Map3DBullet.CheckBulletEnvCCD(map, bullet)
    local dx = bullet.pos.x - bullet.prevPos.x
    local dy = bullet.pos.y - bullet.prevPos.y
    local dz = bullet.pos.z - bullet.prevPos.z
    local ox = bullet.prevPos.x
    local oy = bullet.prevPos.y
    local oz = bullet.prevPos.z

    local mapSize = map:GetSize()
    ---@type number
    local bestT = 2

    -- 地面平面: 只有向下运动才可能命中
    if dy < -0.000001 then
        local t = (map.groundY - oy) / dy
        if t > 0 and t <= 1 and t < bestT then
            bestT = t
        end
    end

    -- 地图边界: 各轴离开 [0, size] 的方向上的面
    local function checkAxisExit(o, d, max)
        if math.abs(d) >= 0.000001 then
            local t = d > 0 and (max - o) / d or -o / d
            if t > 0 and t <= 1 and t < bestT then
                bestT = t
            end
        end
    end
    checkAxisExit(ox, dx, mapSize.x)
    checkAxisExit(oy, dy, mapSize.y)
    checkAxisExit(oz, dz, mapSize.z)

    if bestT <= 1 then
        return bestT
    end
    return nil
end

--- 通知周围玩家子弹击中墙体/建筑
---@param map       Map3D
---@param bulletId  string
---@param shooterId string
---@param pos       Vec3f  碰撞点(绝对坐标)
function Map3DBullet.NotifyBulletWallHit(map, bulletId, shooterId, pos)
    local MsgHandler = require("MsgHandlerLogic")
    local PlayerMgr = require("PlayerMgrLogic")

    local range = { x = pos.x - 10000, y = pos.y - 10000, z = pos.z - 10000, w = 20000, h = 20000, d = 20000 }
    local list = {}
    local seen = {}
    Map3DOctree.OcQuery(map.map3DOctree, range, list, seen)

    ---@type ProtoLua_ProtoCSMap3DNotifyBulletWallHit
    local wallHitPayload = {
        bulletId = bulletId,
        shooterId = shooterId,
        x = math.floor(pos.x + 0.5),
        y = math.floor(pos.y + 0.5),
        z = math.floor(pos.z + 0.5)
    }

    for _, pl in pairs(list) do
        local player = PlayerMgr.GetPlayerByUserId(pl.userId)
        if player ~= nil then
            MsgHandler:Send2Client(
                player:GetClientGID(), player:GetWorkerIdx(),
                ProtoLua_ProtoCmd.PROTO_CMD_CS_MAP3D_NOTIFY_BULLET_WALL_HIT, wallHitPayload
            )
        end
    end
end

--- 通知玩家被击中: 应用伤害, 广播真实 hp, 死亡则重生
---@param map      Map3D
---@param bulletId string
---@param targetId string
---@param pos      Vec3f  碰撞点(绝对坐标)
function Map3DBullet.NotifyPlayerHit(map, bulletId, targetId, pos)
    local MsgHandler = require("MsgHandlerLogic")
    local PlayerMgr = require("PlayerMgrLogic")

    local mapPlayer = map:GetMapPlayerByUserId(targetId)
    if mapPlayer == nil then return end
    local targetPlayer = PlayerMgr.GetPlayerByUserId(targetId)
    if targetPlayer == nil then return end

    -- 应用伤害
    local damage = Map3DBullet.GetBulletDamage()
    mapPlayer.hp = mapPlayer.hp - damage
    local died = false
    if mapPlayer.hp <= 0 then
        mapPlayer.hp = 0
        died = true
    end

    ---@type ProtoLua_ProtoCSMap3DNotifyHitPlayer
    local hitProto = {
        bulletId = bulletId,
        targetId = targetId,
        damage = damage,
        targetX = math.floor(pos.x + 0.5),
        targetY = math.floor(pos.y + 0.5),
        targetZ = math.floor(pos.z + 0.5)
    }
    MsgHandler:Send2Client(
        targetPlayer:GetClientGID(), targetPlayer:GetWorkerIdx(), ProtoLua_ProtoCmd.PROTO_CMD_CS_MAP3D_NOTIFY_HIT_PLAYER,
        hitProto
    )

    ---@type ProtoLua_ProtoCSMap3DNotifyPlayerHurt
    local hurtProto = {
        targetId = targetId,
        hp = mapPlayer.hp,
        maxHp = mapPlayer.maxHp,
        damage = damage,
        x = math.floor(pos.x + 0.5),
        y = math.floor(pos.y + 0.5),
        z = math.floor(pos.z + 0.5)
    }
    MsgHandler:Send2Client(
        targetPlayer:GetClientGID(), targetPlayer:GetWorkerIdx(),
        ProtoLua_ProtoCmd.PROTO_CMD_CS_MAP3D_NOTIFY_PLAYER_HURT, hurtProto
    )

    -- 死亡: 重生 (位置重置到出生点, HP 回满), 重生后的真实HP随周期状态同步下发
    if died then
        map:RespawnPlayer(targetId)
    end
end

return Map3DBullet