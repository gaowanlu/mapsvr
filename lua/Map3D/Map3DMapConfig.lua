-- Map3D 地图墙体/建筑配置
--
-- 坐标系(地图本地坐标, 与客户端渲染基准一致):
--   x/z : 相对地图中心(即出生点)
--   y   : 相对地面(0 = 地面)
--
-- 修改地图: 直接编辑下方 buildXxx() 内的盒布局, 或新增 mapId 条目。
-- 此配置是服务器权威碰撞(玩家/子弹 vs 墙体)的唯一数据来源,
-- 玩家进入地图时会原样下发给客户端, 客户端用它渲染地图并做本地移动预测。
--
-- 楼房/楼梯设计:
--   * 每个盒都是完整立体 AABB: 玩家可以跳到盒顶/屋顶上并站立、行走 (走出边缘会下落),
--     从下方跳跃会撞到盒底; 屋顶等平台把 collide 保持默认 true 即可站人
--   * 楼梯可用多个逐级抬升的盒顶搭建: 相邻台阶高度差 <= 0.4 时玩家直接走上去,
--     无需跳跃 (物理层自动上/下台阶); 建议踏步深度 >= 0.6 保证下台阶平滑

---@class Map3DBoxConfig
---@field x       number  中心X(相对地图中心)
---@field y       number  中心Y(相对地面)
---@field z       number  中心Z(相对地图中心)
---@field w       number  宽(X方向)
---@field h       number  高(Y方向)
---@field d       number  深(Z方向)
---@field color   integer 颜色(0xRRGGBB)
---@field collide boolean 是否参与碰撞(默认true; 设为false则纯装饰、可穿过)
---@field boundary boolean | nil 是否为地图边界围墙(仅围墙设true: 墙顶可站立, 但脚底高于墙顶时不得越过墙的外侧面)

---@class Map3DBedConfig
---@field x     number  中心X(相对地图中心)
---@field z     number  中心Z(相对地图中心)
---@field w     number  宽(X方向)
---@field d     number  深(Z方向)
---@field rotY  number  Y轴朝向角(弧度, 决定床头方向, 客户端据此摆放枕头)
---@field color integer 颜色(0xRRGGBB)

---@class Map3DMapConfigType
---@field name  string
---@field boxes table<integer, Map3DBoxConfig>
---@field beds  table<integer, Map3DBedConfig> | nil 地图内的床(可上床睡觉, 一床一人)

local Map3DMapConfig = {}

-- 颜色定义
local M_WALL = 0x3b4f68   -- 主墙体 钢蓝
local M_COVER = 0x2e4257  -- 过道掩体 深蓝灰
local M_CRATE = 0x6b5538  -- 木箱 棕
local M_CRATE2 = 0x4f6473 -- 集装箱 灰蓝
local M_TOWER = 0x35455c  -- 哨塔
-- 瓦房配色: 白墙 + 青瓦 + 深脊
local M_HOUSE_WALL = 0xd9d2c0 -- 瓦房白墙 米白
local M_HOUSE_WALL2 = 0xc9c0aa -- 瓦房次白墙 浅米黄
local M_TILE = 0x3e6b6e       -- 青瓦 主坡面
local M_TILE2 = 0x35585a     -- 青瓦 次坡面(逐层略深, 强化叠瓦层次)
local M_RIDGE = 0x2b3a3a     -- 屋脊(顶层) 深青灰
local M_EAVE = 0x8a6f4d      -- 檐口木枋 暖木色

-- ============================================================
-- 地图4: 工业战区 ARENA-4（固定布局，出生点(0,0)保持开阔）
-- 构成: 边界围墙 + 四个象限瓦房(白墙青瓦、带门洞) + 过道掩体墙
--       + 四角哨塔 + 中央广场掩体 + 散落集装箱
-- ============================================================
local function buildArena4()
    ---@type table<integer, Map3DBoxConfig>
    local boxes = {}

    ---@param x       number        中心X
    ---@param yRel    number        中心Y(相对地面)
    ---@param z       number        中心Z
    ---@param w       number        宽
    ---@param h       number        高
    ---@param d       number        深
    ---@param color   integer       颜色
    ---@param collide boolean | nil 是否参与碰撞(默认true)
    local function addBox(x, yRel, z, w, h, d, color, collide, boundary)
        boxes[#boxes + 1] = {
            x = x, y = yRel, z = z, w = w, h = h, d = d, color = color, collide = collide ~= false,
            boundary = boundary == true
        }
    end

    -- 水平墙(沿X) / 垂直墙(沿Z)，t 为厚度; boundary=true 仅用于地图边界围墙
    local function wallH(x1, x2, z, h, t, color, boundary)
        addBox((x1 + x2) / 2, h / 2, z, math.abs(x2 - x1), h, t, color, true, boundary)
    end
    local function wallV(z1, z2, x, h, t, color, boundary)
        addBox(x, h / 2, (z1 + z2) / 2, t, h, math.abs(z2 - z1), color, true, boundary)
    end

    -- 带门洞的垂直墙：以 gz 为中心留 gap 宽的门洞
    local function wallVGap(z1, z2, x, gz, gap, h, t, color)
        local a, b = gz - gap / 2, gz + gap / 2
        if z1 < a then wallV(z1, a, x, h, t, color) end
        if b < z2 then wallV(b, z2, x, h, t, color) end
    end

    -- 带窗洞/门洞的墙: openings = { {c=中心(沿墙轴), w=宽, y1=洞底高, y2=洞顶高}, ... }
    --   洞之间的墙段整高; 窗洞上下补窗台(y1以下)/窗楣(y2以上), 门洞 y1=0 且 y2=h 故全通
    local function wallHOpen(x1, x2, z, h, t, color, openings)
        table.sort(openings, function(a, b) return a.c < b.c end)
        local cursor = x1
        for _, op in ipairs(openings) do
            local a, b = op.c - op.w / 2, op.c + op.w / 2
            if cursor < a then wallH(cursor, a, z, h, t, color) end
            if op.y1 > 0 then addBox((a + b) / 2, op.y1 / 2, z, b - a, op.y1, t, color) end
            if op.y2 < h then addBox((a + b) / 2, (h + op.y2) / 2, z, b - a, h - op.y2, t, color) end
            cursor = b
        end
        if cursor < x2 then wallH(cursor, x2, z, h, t, color) end
    end
    local function wallVOpen(z1, z2, x, h, t, color, openings)
        table.sort(openings, function(a, b) return a.c < b.c end)
        local cursor = z1
        for _, op in ipairs(openings) do
            local a, b = op.c - op.w / 2, op.c + op.w / 2
            if cursor < a then wallV(cursor, a, x, h, t, color) end
            if op.y1 > 0 then addBox(x, op.y1 / 2, (a + b) / 2, t, op.y1, b - a, color) end
            if op.y2 < h then addBox(x, (h + op.y2) / 2, (a + b) / 2, t, h - op.y2, b - a, color) end
            cursor = b
        end
        if cursor < z2 then wallV(cursor, z2, x, h, t, color) end
    end

    -- 在 [x1,x2]×[z1,z2] 矩形内挖井: 把水平盒按井的边界拆成周围的条带盒
    -- (与 wallHOpen 同思路: 盒是实心 AABB, 无减法, 井口只能靠分段拼出)
    --   * 盒底/高/颜色不变, 仅 XZ 按 x1,x2,z1,z2 切分; 井外部分原样保留
    local function addBoxWithWell(cx, cy, cz, bw, bh, bd, color, well)
        local function seg(xa, xb, za, zb)
            if xb - xa > 0 and zb - za > 0 then
                addBox((xa + xb) / 2, cy, (za + zb) / 2, xb - xa, bh, zb - za, color)
            end
        end
        local X0, X1 = cx - bw / 2, cx + bw / 2
        local Z0, Z1 = cz - bd / 2, cz + bd / 2
        if well == nil then
            seg(X0, X1, Z0, Z1)
            return
        end
        -- 井与盒不相交则整盒保留
        if well.x2 <= X0 or well.x1 >= X1 or well.z2 <= Z0 or well.z1 >= Z1 then
            seg(X0, X1, Z0, Z1)
            return
        end
        local wx1 = math.max(well.x1, X0)
        local wx2 = math.min(well.x2, X1)
        local wz1 = math.max(well.z1, Z0)
        local wz2 = math.min(well.z2, Z1)
        seg(X0, wx1, Z0, Z1) -- 井以西
        seg(wx2, X1, Z0, Z1) -- 井以东
        seg(wx1, wx2, Z0, wz1) -- 井以北
        seg(wx1, wx2, wz2, Z1) -- 井以南
    end

    -- 瓦房屋顶: 青瓦坡顶用逐级收缩的台阶盒叠出四坡顶(庑殿式)
    --   * 墙顶先铺悬挑檐口木枋(外扩1.2), 再逐层收缩4.0叠瓦, 步高0.35(<=0.4可直接走上坡面)
    --   * 每层参与碰撞: 可站立/行走上坡面, 顶层为屋脊; 底层盖住墙顶, 屋内不漏顶
    --   * 底层外扩到 w+2.4/d+2.4, 呈屋檐出挑; 逐层交替青瓦色, 顶层深色屋脊
    --   * well(楼梯井, 可选): 挖穿檐口与所有瓦层(每层收缩每侧仅 2.0, 边带窄于玩家
    --     方柱直径 2.0, 沿墙的梯在高位必与上层瓦重叠, 故井须贯穿全部层),
    --     否则玩家头顶会被实心屋顶挡住; 井口尺寸须含身体半径余量(见 houseStairs)
    --   * 上层井逐层向东/向南扩大 2.0(方柱直径): 出井先站上底层顶(4.85), 再向南
    --     跨上第二层(5.2)...; 若各层井边齐平, 出井/南上瞬间同时触及上下两层,
    --     CanStandAt 拒绝抬升; 扩大后各层东/南段错开 2.0, 逐级触发上台阶
    local function tiledRoof(x, z, w, d, h, well)
        addBoxWithWell(x, h + 0.15, z, w + 2.4, 0.3, d + 2.4, M_EAVE, well) -- 檐口木枋
        local bw, bd = w + 2.4, d + 2.4
        local layer = 0
        while true do
            layer = layer + 1
            local isTop = bw <= 8.4 and bd <= 6.4
            local color = isTop and M_RIDGE or ((layer % 2 == 0) and M_TILE2 or M_TILE)
            -- 底层贴檐口顶(h+0.3), 之后每层抬升0.35
            local layerWell = well
            if layer > 1 and well ~= nil then
                layerWell = { x1 = well.x1, x2 = well.x2 + (layer - 1) * 2.0, z1 = well.z1, z2 = well.z2 + (layer - 1) * 2.0 }
            end
            addBoxWithWell(x, h + 0.3 + 0.175 + (layer - 1) * 0.35, z, bw, 0.35, bd, color, layerWell)
            if isTop then break end
            bw, bd = bw - 4.0, bd - 4.0
        end
    end

    -- 房内楼梯: 沿北墙(T)内侧由西向东拾级而上, 通往屋顶底层顶面
    --   * 台阶为自地面实心盒(顶高逐级 +0.35, 13 级至 4.55), 最后一跃 +0.30 至屋顶底层顶 4.85
    --     均 <= MAX_STEP_HEIGHT(0.4), 全程可直接走上去; 踏步深 0.8, 宽 2.6
    --   * 梯宽/走向约束: 玩家碰撞体为半径 1.0 的方柱, 中心须距北墙 >=1.35;
    --     每层收缩每侧仅 2.0, 底层/第二层间 2.0 宽北带被北墙挤占、方柱放不下,
    --     故中心取 T+2.2(距北墙 2.2, 行走时身体投影 T+1.2~T+3.2 不触墙),
    --     高位靠贯穿全部瓦层的井(见 tiledRoof)获得净空; 顶级向东出井时
    --     各层东段齐平于井边, 身体投影先触各层东段、不会先撞上层瓦
    --   * 西端留白: 上台阶的 CanStandAt 会拒绝"后级台阶仍在身体投影内"的抬升,
    --     故梯体西端距西墙内面 2.4, 使首次接触首级时身体投影尚未触及次级
    --   * 楼梯井 = 梯体 XZ 向外扩 1.0(身体半径) 的矩形; 井内挖檐口+底层, 顶级
    --     (4.55) 经井口直接走上相邻屋顶底层顶(4.85), 再沿 0.35 坡面走到屋脊
    --   * 井东端预留 1.0 余量给身体投影, 梯体东端距井边 1.0, 不会从井口横向掉出
    --@return table 楼梯井 {x1,x2,z1,z2} (供 tiledRoof 挖井)
    local function houseStairs(x, z, w, d, h)
        local T = z - d / 2
        local tread, rise = 0.8, 0.35
        local steps = 13 -- 顶级高 4.55; 再走上屋顶底层顶 4.85 (差 0.30)
        local flightLen = steps * tread -- 10.4
        -- 梯体西端: 离西墙内面 2.4, 梯宽 2.6 居中于 T+2.2
        local x0 = (x - w / 2) + 0.35 + 2.4
        local zc = T + 2.2
        for i = 1, steps do
            local top = i * rise
            -- 实心盒: 底 0, 顶 top, 中心 x 沿梯轴递进, z 居中
            addBox(x0 + (i - 0.5) * tread, top / 2, zc, tread, top, 2.6, M_EAVE)
        end
        return {
            x1 = x0 - 1.0, x2 = x0 + flightLen + 1.0,
            z1 = zc - 1.0 - 1.3, z2 = zc + 1.0 + 1.3,
        }
    end

    -- 瓦房: 白墙四墙 + 青瓦坡顶; 只留一个门(doorDir: "n"/"s"/"e"/"w", 朝向中心广场),
    --   每面墙开两个大窗(宽3.4, 高1.1~3.5, 窗台高1.1), 门墙的窗分布在门两侧
    local function building(x, z, w, d, h, color, doorDir)
        local t, gap = 0.7, 3.0
        local WIN_W, WIN_Y1, WIN_Y2 = 3.4, 1.1, 3.5
        local L, R = x - w / 2, x + w / 2
        local T, B = z - d / 2, z + d / 2
        -- 沿墙轴放置两个窗: 中心 ±(墙长/4), 门墙再在中心加全高门洞
        local function openingsAlong(center, len, withDoor)
            local off = len / 4
            local ops = {
                { c = center - off, w = WIN_W, y1 = WIN_Y1, y2 = WIN_Y2 },
                { c = center + off, w = WIN_W, y1 = WIN_Y1, y2 = WIN_Y2 },
            }
            if withDoor then ops[#ops + 1] = { c = center, w = gap, y1 = 0, y2 = h } end
            return ops
        end
        wallHOpen(L, R, T, h, t, color, openingsAlong(x, w, doorDir == "n"))
        wallHOpen(L, R, B, h, t, color, openingsAlong(x, w, doorDir == "s"))
        wallVOpen(T, B, L, h, t, color, openingsAlong(z, d, doorDir == "w"))
        wallVOpen(T, B, R, h, t, color, openingsAlong(z, d, doorDir == "e"))
        -- 房内楼梯(北墙内侧)先建, 再以其楼梯井挖屋顶檐口/底层
        local well = houseStairs(x, z, w, d, h)
        tiledRoof(x, z, w, d, h, well)
    end

    -- ---- 1. 边界围墙(可打，不可翻越) ----
    local WALL_H = 4.5
    wallH(-58, 58, -58, WALL_H, 1.0, M_WALL, true) -- 北
    wallH(-58, 58, 58, WALL_H, 1.0, M_WALL, true) -- 南
    wallV(-58, 58, -58, WALL_H, 1.0, M_WALL, true) -- 西
    wallV(-58, 58, 58, WALL_H, 1.0, M_WALL, true) -- 东

    -- ---- 2. 四个象限瓦房(白墙青瓦, 每房只留一个门朝向中心广场, 每面墙开两个大窗) ----
    building(-32, -30, 26, 24, 4.2, M_HOUSE_WALL, "e") -- A 西北(东墙开门)
    building(32, -30, 26, 24, 4.2, M_HOUSE_WALL2, "w") -- B 东北(西墙开门)
    building(-32, 30, 26, 24, 4.2, M_HOUSE_WALL2, "e") -- C 西南(东墙开门)
    building(32, 30, 26, 24, 4.2, M_HOUSE_WALL, "w") -- D 东南(西墙开门)

    -- ---- 3. 四角哨塔(地标+掩体) ----
    addBox(-51, 3.5, -51, 3.5, 7, 3.5, M_TOWER)
    addBox(51, 3.5, -51, 3.5, 7, 3.5, M_TOWER)
    addBox(-51, 3.5, 51, 3.5, 7, 3.5, M_TOWER)
    addBox(51, 3.5, 51, 3.5, 7, 3.5, M_TOWER)

    -- ---- 4. 中央广场掩体(出生点(0,0)保持开阔) ----
    for _, cz in ipairs({ 5, -5 }) do
        for _, cx in ipairs({ 5, -5 }) do
            addBox(cx, 1.2, cz, 2.4, 2.4, 2.4, M_CRATE) -- 木箱四角
        end
    end
    for _, cz in ipairs({ 13, -13 }) do
        for _, cx in ipairs({ 13, -13 }) do
            addBox(cx, 1.75, cz, 1.8, 3.5, 1.8, M_CRATE2) -- 立柱外围
        end
    end

    -- ---- 5. 建筑间过道掩体墙(中央留缺口通行) ----
    local ALLEY_H, ALLEY_T, ALLEY_GAP = 3.0, 0.7, 5.0
    -- 东西向墙(z=±30)原先沿门线(x=±19)直压门前, 出门即撞墙:
    --   改为门前留 8.0 宽空地(门墙外 4.0 米转向空间), 墙实际只剩 -15~-2.5 与 2.5~15 两段
    local function alleyH(z)
        wallHOpen(-19, 19, z, ALLEY_H, ALLEY_T, M_COVER, {
            { c = -19, w = 8.0, y1 = 0, y2 = ALLEY_H }, -- A/C 东门门前空地
            { c = 0, w = ALLEY_GAP, y1 = 0, y2 = ALLEY_H }, -- 中央缺口
            { c = 19, w = 8.0, y1 = 0, y2 = ALLEY_H }, -- B/D 西门门前空地
        })
    end
    alleyH(-30) -- A-B 之间(东西向)
    alleyH(30) -- C-D 之间
    wallVGap(-19, 19, -30, 0, ALLEY_GAP, ALLEY_H, ALLEY_T, M_COVER) -- A-C 之间(南北向, 不挡门)
    wallVGap(-19, 19, 30, 0, ALLEY_GAP, ALLEY_H, ALLEY_T, M_COVER) -- B-D 之间

    -- ---- 6. 散落集装箱/木箱掩体 ----
    addBox(-24, 1.25, -12, 5, 2.5, 2.5, M_CRATE2) -- A 东南侧
    addBox(24, 1.25, -12, 5, 2.5, 2.5, M_CRATE2) -- B 西南侧
    addBox(-24, 1.25, 12, 5, 2.5, 2.5, M_CRATE2) -- C 东北侧
    addBox(24, 1.25, 12, 5, 2.5, 2.5, M_CRATE2) -- D 西北侧
    addBox(-40, 0.9, -8, 2.4, 1.8, 2.4, M_CRATE) -- 西侧过道
    addBox(40, 0.9, -8, 2.4, 1.8, 2.4, M_CRATE) -- 东侧过道
    addBox(-40, 0.9, 8, 2.4, 1.8, 2.4, M_CRATE)
    addBox(40, 0.9, 8, 2.4, 1.8, 2.4, M_CRATE)

    -- ---- 7. 床(可上床睡觉, 一床一人; 不阻挡移动, 服务器权威占用) ----
    -- 放在四个象限建筑内, 远离中央出生点
    -- 注意: 四房楼梯都在北墙内侧(梯体 z = 房心-11.1~-8.5, 井 z = 房心-12.1~-7.5),
    -- 故床一律避开北墙: A/B 床放南墙内侧(z = 房心+9.7, 床边距南墙内面 0.15),
    -- C/D 床同理放南墙内侧; 这样床与楼梯井在 z 方向间隔约 17 米, 不重叠不贴近
    ---@type table<integer, Map3DBedConfig>
    local beds = {}
    local M_BED = 0x7a5c3e                                                                     -- 床 暖棕
    beds[#beds + 1] = { x = -32, z = -20.3, w = 2.2, d = 3.6, rotY = 0, color = M_BED }       -- A 西北建筑(靠南墙)
    beds[#beds + 1] = { x = 32, z = -20.3, w = 2.2, d = 3.6, rotY = math.pi, color = M_BED }  -- B 东北建筑(靠南墙)
    beds[#beds + 1] = { x = -32, z = 38, w = 2.2, d = 3.6, rotY = math.pi / 2, color = M_BED } -- C 西南建筑(床头朝南)
    beds[#beds + 1] = { x = 32, z = 38, w = 2.2, d = 3.6, rotY = -math.pi / 2, color = M_BED } -- D 东南建筑(床头朝北)

    return { name = "ARENA-4", boxes = boxes, beds = beds }
end

Map3DMapConfig[4] = buildArena4()

--- 获取指定地图的墙体/建筑配置 (没有配置返回nil, 该地图无墙体碰撞)
---@param mapId integer
---@return Map3DMapConfigType | nil
function Map3DMapConfig.GetMapConfig(mapId)
    return Map3DMapConfig[mapId]
end

return Map3DMapConfig
