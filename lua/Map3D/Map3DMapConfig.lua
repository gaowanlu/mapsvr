-- Map3D 地图墙体/建筑配置
--
-- 坐标系(地图本地坐标, 与客户端渲染基准一致):
--   x/z : 相对地图中心(即出生点); 本图约定 -Z 为北(天安门方向), +Z 为南(正阳门方向),
--         +X 为东(国家博物馆), -X 为西(人民大会堂)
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
---@field x        number        中心X(相对地图中心)
---@field y        number        中心Y(相对地面)
---@field z        number        中心Z(相对地图中心)
---@field w        number        宽(X方向)
---@field h        number        高(Y方向)
---@field d        number        深(Z方向)
---@field color    integer       颜色(0xRRGGBB)
---@field collide  boolean       是否参与碰撞(默认true; 设为false则纯装饰、可穿过)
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
local C_RED_WALL = 0x9e2f27    -- 城楼红墙 朱红
local C_RED_DARK = 0x7c241f    -- 城门暗部 / 门扇
local C_GOLD_TILE = 0xd9a520   -- 琉璃黄瓦 主色
local C_GOLD_TILE2 = 0xc79218  -- 琉璃黄瓦 次色
local C_GOLD_RIDGE = 0xb07a12  -- 黄色屋脊
local C_MARBLE = 0xe0dcd2      -- 汉白玉 / 白石
local C_STONE = 0xcfc9bd       -- 广场铺装 浅石色
local C_STONE_DARK = 0xb8b2a5  -- 建筑基座 / 石阶 深石色
local C_GRANITE = 0xd5d0c5     -- 纪念堂 / 碑体 灰白花岗岩
local C_GREY_WALL = 0x8f8d86   -- 博物馆 / 大会堂 屋顶灰
local C_GREY_TILE = 0x5b6168   -- 正阳门 青灰瓦
local C_GREY_TILE2 = 0x474d55  -- 青灰瓦 次色
local C_GREY_RIDGE = 0x353a40  -- 青灰屋脊
local C_ASPHALT = 0x464a51     -- 沥青路面
local C_LANE_WHITE = 0xe6e6e0  -- 白色标线
local C_LANE_YELLOW = 0xd8bf4a -- 黄色标线
local C_GRASS = 0x4e7a46       -- 绿化带
local C_TRUNK = 0x5a4632       -- 树干
local C_LEAF = 0x2f6b3a        -- 树冠
local C_WATER = 0x3f7f9e       -- 金水河
local C_COLUMN = 0xd9d2c2      -- 浅色石柱
local C_WINDOW = 0x2b3038      -- 深色门窗
local C_BED = 0x7a5c3e         -- 床 暖棕

-- ============================================================
-- 地图4: 天安门广场复刻（固定布局，出生点(0,0)位于广场中央开阔区）
-- 布局(北 -> 南): 天安门城楼/金水桥/华表 -> 长安街 -> 国旗杆 ->
--   人民英雄纪念碑 -> 毛主席纪念堂 -> 正阳门城楼/箭楼
-- 两侧: 西侧人民大会堂, 东侧中国国家博物馆, 中间为广场铺装与绿化带
-- ============================================================
local function buildTiananmenSquare()
    ---@type table<integer, Map3DBoxConfig>
    local boxes = {}

    ---@param x        number        中心X
    ---@param yRel     number        中心Y(相对地面)
    ---@param z        number        中心Z
    ---@param w        number        宽
    ---@param h        number        高
    ---@param d        number        深
    ---@param color    integer       颜色
    ---@param collide  boolean | nil 是否参与碰撞(默认true)
    ---@param boundary boolean | nil 是否边界围墙
    local function addBox(x, yRel, z, w, h, d, color, collide, boundary)
        boxes[#boxes + 1] = {
            x = x,
            y = yRel,
            z = z,
            w = w,
            h = h,
            d = d,
            color = color,
            collide = collide ~= false,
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

    -- 带窗洞/门洞的墙: openings = { {c=中心(沿墙轴), w=宽, y1=洞底高, y2=洞顶高}, ... }
    --   洞之间的墙段整高; 窗洞上下补窗台(y1以下)/窗楣(y2以上), 门洞 y1=0 且 y2=h 故全通
    local function wallHOpen(x1, x2, z, h, t, color, openings)
        table.sort(openings, function (a, b) return a.c < b.c end)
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
        table.sort(openings, function (a, b) return a.c < b.c end)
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

    -- 沿 Z 方向楼梯: 最高级贴近 platformEdgeZ, dir=-1 向 -Z 延伸 / dir=+1 向 +Z 延伸
    local function stairsZ(cx, width, platformEdgeZ, dir, steps, rise, tread, color)
        for i = 1, steps do
            local top = i * rise
            local dist = (steps - i + 0.5) * tread
            addBox(cx, top / 2, platformEdgeZ + dir * dist, width, top, tread, color)
        end
    end
    -- 沿 X 方向楼梯: 最高级贴近 platformEdgeX, dir=-1 向 -X 延伸 / dir=+1 向 +X 延伸
    local function stairsX(cz, width, platformEdgeX, dir, steps, rise, tread, color)
        for i = 1, steps do
            local top = i * rise
            local dist = (steps - i + 0.5) * tread
            addBox(platformEdgeX + dir * dist, top / 2, cz, tread, top, width, color)
        end
    end

    -- 地面薄层(纯装饰, 不参与碰撞, y=0 地面仍由物理地面支撑)
    local function groundPatch(x, z, w, d, yTop, color)
        addBox(x, yTop / 2, z, w, yTop, d, color, false)
    end
    -- 地面/路面标线薄片
    local function decal(x, z, w, d, yCenter, color)
        addBox(x, yCenter, z, w, 0.01, d, color, false)
    end

    -- 行道树 / 路灯(树冠与灯头为装饰)
    local function tree(x, z)
        addBox(x, 1.6, z, 0.6, 3.2, 0.6, C_TRUNK)
        addBox(x, 4.6, z, 2.8, 2.8, 2.8, C_LEAF, false)
    end
    local function lamp(x, z)
        addBox(x, 2.2, z, 0.35, 4.4, 0.35, 0x3a3f46, false)
        addBox(x, 4.55, z, 0.9, 0.35, 0.9, 0xe8d27a, false)
    end

    -- ---- 1. 地面铺装与道路 (薄片装饰, 不参与碰撞, 物理地面仍为 y=0) ----
    groundPatch(0, 8, 236, 262, 0.02, 0xa8a49c) -- 全图基础地面
    groundPatch(0, -91, 104, 26, 0.04, 0xc8c2b5) -- 天安门前广场
    groundPatch(0, 13.5, 102, 153, 0.05, C_STONE) -- 天安门广场铺装(南起 z=-63, 北至 z=90)
    groundPatch(0, 13.5, 12, 151, 0.065, 0xc0b7a5) -- 广场中轴仪式铺装带

    -- 道路: 长安街(东西向) + 广场东西两侧路 + 南侧正阳门大街(东西向)
    groundPatch(0, -71, 234, 14, 0.06, C_ASPHALT) -- 长安街
    groundPatch(-57, 13, 8, 154, 0.06, C_ASPHALT) -- 广场西侧路
    groundPatch(57, 13, 8, 154, 0.06, C_ASPHALT) -- 广场东侧路
    groundPatch(0, 96, 234, 12, 0.06, C_ASPHALT) -- 正阳门大街

    -- 道路标线: 黄色中心线 + 白色虚线
    decal(0, -71, 232, 0.3, 0.071, C_LANE_YELLOW)
    for x = -108, 108, 12 do
        decal(x, -74.5, 4.5, 0.18, 0.071, C_LANE_WHITE)
        decal(x, -67.5, 4.5, 0.18, 0.071, C_LANE_WHITE)
    end
    decal(-57, 13, 0.3, 152, 0.071, C_LANE_YELLOW)
    decal(57, 13, 0.3, 152, 0.071, C_LANE_YELLOW)
    decal(0, 96, 232, 0.3, 0.071, C_LANE_YELLOW)
    for x = -108, 108, 12 do
        decal(x, 93.5, 4.5, 0.18, 0.071, C_LANE_WHITE)
        decal(x, 98.5, 4.5, 0.18, 0.071, C_LANE_WHITE)
    end

    -- 广场东西两侧绿化带 + 行道树 + 路灯
    groundPatch(-46.5, 25, 7, 114, 0.08, C_GRASS)
    groundPatch(46.5, 25, 7, 114, 0.08, C_GRASS)
    for z = -28, 80, 12 do
        tree(-46.5, z)
        tree(46.5, z)
    end
    for z = -8, 82, 18 do
        lamp(-41.5, z)
        lamp(41.5, z)
    end

    -- ---- 2. 天安门城台/城楼 (北侧, z -104 ~ -88) ----
    local GATE_Z = -96
    local gateOpenings = {
        { c = -26, w = 4.2, y1 = 0, y2 = 5.4 }, { c = -13, w = 4.6, y1 = 0, y2 = 5.4 },
        { c = 0, w = 5.4, y1 = 0, y2 = 6.0 }, { c = 13, w = 4.6, y1 = 0, y2 = 5.4 },
        { c = 26, w = 4.2, y1 = 0, y2 = 5.4 }
    }
    -- 城台四面红墙(南北面开五个门洞), 墙高 8.8, 上铺 1.0 厚城台板至 9.8
    wallHOpen(-36, 36, -88.6, 8.8, 1.2, C_RED_WALL, gateOpenings) -- 南面(正面)
    wallHOpen(-36, 36, -103.4, 8.8, 1.2, C_RED_WALL, gateOpenings) -- 北面(背面)
    wallV(-104, -88, -35.4, 8.8, 1.2, C_RED_WALL)
    wallV(-104, -88, 35.4, 8.8, 1.2, C_RED_WALL)
    -- 门洞之间的实心墩台(分隔五条门洞)与两侧实心段
    addBox(-19.6, 4.4, GATE_Z, 8.6, 8.8, 13.6, C_RED_DARK)
    addBox(-6.7, 4.4, GATE_Z, 8.0, 8.8, 13.6, C_RED_DARK)
    addBox(6.7, 4.4, GATE_Z, 8.0, 8.8, 13.6, C_RED_DARK)
    addBox(19.6, 4.4, GATE_Z, 8.6, 8.8, 13.6, C_RED_DARK)
    addBox(-31.45, 4.4, GATE_Z, 6.7, 8.8, 13.6, C_RED_WALL)
    addBox(31.45, 4.4, GATE_Z, 6.7, 8.8, 13.6, C_RED_WALL)
    -- 城台顶板(可站立, 宽 72 x 深 16, 顶面 y=9.8)
    addBox(0, 9.3, GATE_Z, 72, 1.0, 16, C_MARBLE)
    -- 城台边缘汉白玉栏杆(装饰, 北侧中央留楼梯口)
    addBox(0, 10.25, -88.15, 72, 0.9, 0.25, C_MARBLE, false)
    addBox(-35.85, 10.25, GATE_Z, 0.25, 0.9, 15.7, C_MARBLE, false)
    addBox(35.85, 10.25, GATE_Z, 0.25, 0.9, 15.7, C_MARBLE, false)
    addBox(-19.5, 10.25, -103.85, 33, 0.9, 0.25, C_MARBLE, false)
    addBox(19.5, 10.25, -103.85, 33, 0.9, 0.25, C_MARBLE, false)
    -- 城台北侧登城石阶: 28 级, 每级高 0.35 (顶层 9.8 与城台齐平), 宽 6
    stairsZ(0, 6, -104, -1, 28, 0.35, 0.6, C_MARBLE)

    -- 城楼主体(红墙) + 前廊柱 + 门窗/匾额
    addBox(0, 13.4, -95, 42, 7.2, 10, C_RED_WALL) -- 城楼主体 y 9.8 ~ 17.0
    for _, cx in ipairs({ -18, -13, -8, -3, 3, 8, 13, 18 }) do
        addBox(cx, 13.4, -89.0, 1.0, 7.2, 1.0, 0xb23a2c) -- 前廊红柱
    end
    addBox(0, 12.0, -89.95, 5.0, 4.4, 0.12, 0x5a1c19, false) -- 中央大门
    addBox(-11, 13.2, -89.95, 7.0, 2.8, 0.12, C_GOLD_TILE2, false) -- 两侧窗
    addBox(11, 13.2, -89.95, 7.0, 2.8, 0.12, C_GOLD_TILE2, false)
    addBox(0, 15.5, -89.90, 11.0, 2.2, 0.10, 0xd4af37, false) -- 匾额金框
    addBox(0, 15.5, -89.86, 10.0, 1.6, 0.10, 0x2b3f6b, false) -- 匾额蓝底

    -- 城楼重檐黄琉璃瓦屋顶
    addBox(0, 17.25, -95, 50, 0.5, 18, C_GOLD_RIDGE) -- 下层檐口
    addBox(0, 17.70, -95, 48, 0.4, 16, C_GOLD_TILE)
    addBox(0, 18.15, -95, 44, 0.5, 14, C_GOLD_TILE2)
    addBox(0, 19.50, -95, 38, 2.2, 10, C_RED_WALL) -- 重檐间红墙
    addBox(0, 20.85, -95, 44, 0.5, 14, C_GOLD_RIDGE) -- 上层檐口
    addBox(0, 21.30, -95, 40, 0.4, 12, C_GOLD_TILE)
    addBox(0, 21.75, -95, 34, 0.5, 9, C_GOLD_TILE2)
    addBox(0, 22.20, -95, 28, 0.4, 6, C_GOLD_TILE)
    addBox(0, 22.70, -95, 20, 0.6, 1.6, C_GOLD_RIDGE) -- 正脊

    -- ---- 3. 金水河/金水桥/华表/石狮 ----
    addBox(0, 0.04, -82.5, 88, 0.08, 5, C_WATER, false) -- 金水河水面
    addBox(0, 0.15, -85.2, 90, 0.3, 0.5, C_MARBLE) -- 北岸
    addBox(0, 0.15, -79.8, 90, 0.3, 0.5, C_MARBLE) -- 南岸
    addBox(-44.25, 0.15, -82.5, 0.5, 0.3, 5.4, C_MARBLE)
    addBox(44.25, 0.15, -82.5, 0.5, 0.3, 5.4, C_MARBLE)
    for _, br in ipairs({ { 0, 6.4 }, { -12, 5.0 }, { 12, 5.0 }, { -24, 4.2 }, { 24, 4.2 } }) do
        local cx, bw = br[1], br[2]
        addBox(cx, 0.18, -82.5, bw, 0.36, 6.6, C_MARBLE) -- 桥面
        local rx = bw / 2 - 0.15
        addBox(cx - rx, 0.755, -82.5, 0.25, 0.79, 6.3, C_MARBLE) -- 桥栏
        addBox(cx + rx, 0.755, -82.5, 0.25, 0.79, 6.3, C_MARBLE)
    end
    for _, hx in ipairs({ -17, 17 }) do -- 华表一对
        addBox(hx, 0.5, -86.6, 2.2, 1.0, 2.2, C_MARBLE)
        addBox(hx, 4.0, -86.6, 0.8, 6.0, 0.8, C_MARBLE)
        addBox(hx, 6.4, -86.6, 2.6, 0.45, 0.7, C_MARBLE)
        addBox(hx, 7.35, -86.6, 1.0, 0.7, 1.0, C_MARBLE)
    end
    for _, lx in ipairs({ -30, 30 }) do -- 石狮一对
        addBox(lx, 0.4, -86.6, 2.2, 0.8, 2.0, 0xb9b4a8)
        addBox(lx, 1.4, -86.6, 1.4, 1.2, 1.6, 0x8e897e)
        addBox(lx, 2.25, -86.6, 1.0, 0.9, 1.0, 0x8e897e)
    end

    -- ---- 4. 国旗杆与升旗台 (广场北部 z=-52) ----
    addBox(0, 0.18, -52, 10, 0.36, 10, C_MARBLE) -- 下层台
    addBox(0, 0.54, -52, 7, 0.36, 7, C_MARBLE) -- 上层台
    addBox(0, 1.02, -52, 2.2, 0.6, 2.2, C_STONE_DARK) -- 旗杆座
    addBox(0, 14.32, -52, 0.36, 26.0, 0.36, 0xd8d8d2) -- 旗杆 y 1.32~27.32
    addBox(2.5, 24.8, -52, 5.0, 3.0, 0.08, 0xd82b1e, false) -- 红旗(装饰)

    -- ---- 5. 人民英雄纪念碑 (广场中央偏北, 中心 z=-28) ----
    addBox(0, 0.6, -28, 14, 1.2, 14, C_GRANITE) -- 一层台座 顶 1.2
    stairsZ(0, 6, -35, -1, 4, 0.3, 0.8, C_STONE_DARK) -- 北侧台阶
    stairsZ(0, 6, -21, 1, 4, 0.3, 0.8, C_STONE_DARK) -- 南侧台阶(朝向出生点)
    addBox(0, 1.6, -28, 10, 0.8, 10, C_MARBLE) -- 二层台座 顶 2.0
    addBox(0, 2.3, -28, 5.4, 0.6, 5.4, C_GRANITE) -- 碑座 顶 2.6
    addBox(0, 14.3, -28, 3.8, 23.4, 3.8, C_MARBLE) -- 碑身 y 2.6~26.0
    addBox(0, 26.25, -28, 4.6, 0.5, 4.6, C_MARBLE) -- 碑顶檐
    addBox(0, 26.9, -28, 2.6, 0.8, 2.6, C_MARBLE) -- 碑顶
    addBox(0, 13.0, -26.05, 1.8, 8.0, 0.1, 0xd4af37, false) -- 正面碑文(装饰)
    addBox(0, 13.0, -29.95, 1.8, 8.0, 0.1, 0xd4af37, false) -- 背面碑文(装饰)

    -- ---- 6. 西侧: 人民大会堂 (中空可进入, x -114 ~ -66, z -58 ~ 64) ----
    local facadeOpenings = {
        { c = -45, w = 4.5, y1 = 4, y2 = 12 }, { c = -25, w = 7.0, y1 = 0, y2 = 8 },
        { c = -12, w = 4.5, y1 = 4, y2 = 12 }, { c = 3, w = 12.0, y1 = 0, y2 = 10 },
        { c = 15, w = 4.5, y1 = 4, y2 = 12 }, { c = 31, w = 7.0, y1 = 0, y2 = 8 }, { c = 45, w = 4.5, y1 = 4, y2 = 12 }
    }
    local backOpenings = {
        { c = -45, w = 5.0, y1 = 4, y2 = 12 }, { c = -27, w = 5.0, y1 = 4, y2 = 12 },
        { c = -9, w = 5.0, y1 = 4, y2 = 12 }, { c = 0, w = 6.0, y1 = 0, y2 = 8 }, { c = 9, w = 5.0, y1 = 4, y2 = 12 },
        { c = 27, w = 5.0, y1 = 4, y2 = 12 }, { c = 45, w = 5.0, y1 = 4, y2 = 12 }
    }
    local sideOpeningsHall = {
        { c = -106, w = 5.0, y1 = 4, y2 = 12 }, { c = -90, w = 6.0, y1 = 0, y2 = 8 },
        { c = -74, w = 5.0, y1 = 4, y2 = 12 }
    }
    wallVOpen(-58, 64, -66, 18, 1.4, 0xd8ceb9, facadeOpenings) -- 东立面(朝向广场)
    wallVOpen(-58, 64, -114, 18, 1.4, 0xd8ceb9, backOpenings) -- 西立面
    wallHOpen(-114, -66, -58, 18, 1.4, 0xd8ceb9, sideOpeningsHall) -- 北立面
    wallHOpen(-114, -66, 64, 18, 1.4, 0xd8ceb9, sideOpeningsHall) -- 南立面
    for _, iz in ipairs({ -42, -14, 14, 42 }) do -- 室内红柱
        addBox(-90, 9.0, iz, 1.6, 18, 1.6, 0xb23a2c)
    end
    -- 东侧柱廊(12 根巨柱) + 门廊檐部
    for i = 0, 11 do
        addBox(-63, 7.6, -48 + i * 9, 1.6, 15.2, 1.6, C_COLUMN)
    end
    addBox(-64.5, 16.6, 3, 7.0, 2.8, 114, 0xd4ccb8)
    -- 屋顶(两层)
    addBox(-88.5, 18.9, 3, 54, 1.8, 128, C_GREY_WALL)
    addBox(-90, 20.6, 3, 36, 1.6, 86, 0x817f79)
    addBox(-90, 21.8, 3, 24, 0.8, 50, 0x8e8c85)

    -- ---- 7. 东侧: 中国国家博物馆 (中空可进入, x 66 ~ 114, z -58 ~ 64) ----
    wallVOpen(-58, 64, 66, 18, 1.4, 0xd0c8b6, facadeOpenings) -- 西立面(朝向广场)
    wallVOpen(-58, 64, 114, 18, 1.4, 0xd0c8b6, backOpenings) -- 东立面
    wallHOpen(66, 114, -58, 18, 1.4, 0xd0c8b6, sideOpeningsHall) -- 北立面
    wallHOpen(66, 114, 64, 18, 1.4, 0xd0c8b6, sideOpeningsHall) -- 南立面
    for _, iz in ipairs({ -42, -14, 14, 42 }) do -- 室内石柱
        addBox(90, 9.0, iz, 1.6, 18, 1.6, C_COLUMN)
    end
    -- 西侧柱廊(12 根巨柱) + 门廊檐部
    for i = 0, 11 do
        addBox(63, 7.6, -48 + i * 9, 1.6, 15.2, 1.6, C_COLUMN)
    end
    addBox(64.5, 16.6, 3, 7.0, 2.8, 114, 0xd4ccb8)
    -- 屋顶(两层)
    addBox(88.5, 18.9, 3, 54, 1.8, 128, C_GREY_WALL)
    addBox(90, 20.6, 3, 36, 1.6, 86, 0x817f79)
    addBox(90, 21.8, 3, 24, 0.8, 50, 0x8e8c85)

    -- ---- 8. 毛主席纪念堂 (广场南部, 中心 z=38) ----
    addBox(0, 0.6, 38, 38, 1.2, 30, C_GRANITE) -- 台基 38x30 顶 1.2
    stairsZ(0, 14, 23, -1, 4, 0.3, 0.8, C_STONE_DARK) -- 北侧台阶(朝向广场)
    stairsZ(0, 14, 53, 1, 4, 0.3, 0.8, C_STONE_DARK) -- 南侧台阶
    addBox(0, 6.2, 38, 30, 10, 22, C_GRANITE) -- 主体 y 1.2~11.2
    -- 四周柱廊(22 根方柱)
    for _, cz in ipairs({ 27.5, 31.5, 35.5, 39.5, 43.5, 47.5 }) do
        addBox(-17, 5.3, cz, 1.2, 8.2, 1.2, C_COLUMN)
        addBox(17, 5.3, cz, 1.2, 8.2, 1.2, C_COLUMN)
    end
    for _, cx in ipairs({ -13, -6.5, 0, 6.5, 13 }) do
        addBox(cx, 5.3, 26.5, 1.2, 8.2, 1.2, C_COLUMN)
        addBox(cx, 5.3, 49.5, 1.2, 8.2, 1.2, C_COLUMN)
    end
    -- 檐部与三层台顶屋面
    addBox(0, 10.1, 38, 36, 1.4, 28, 0xc9c3b6)
    addBox(0, 11.4, 38, 34, 1.2, 26, 0xc2bcaf)
    addBox(0, 12.6, 38, 28, 1.2, 18, 0xb5afa2)
    addBox(0, 13.6, 38, 20, 0.8, 12, 0xa8a295)
    -- 南北门扇(装饰)与红色徽记
    for _, zFace in ipairs({ 26.95, 49.05 }) do
        addBox(-8, 4.2, zFace, 4.5, 6.0, 0.1, 0x40352a, false)
        addBox(0, 4.2, zFace, 4.5, 6.0, 0.1, 0x40352a, false)
        addBox(8, 4.2, zFace, 4.5, 6.0, 0.1, 0x40352a, false)
    end
    addBox(0, 9.0, 26.93, 3.0, 1.4, 0.12, 0xc62b22, false)
    addBox(0, 9.0, 49.07, 3.0, 1.4, 0.12, 0xc62b22, false)

    -- ---- 9. 正阳门城楼 (南侧, 中心 z=113) ----
    local QM_Z = 113
    local qmOpenings = {
        { c = -8, w = 4.2, y1 = 0, y2 = 5.2 }, { c = 0, w = 5.2, y1 = 0, y2 = 5.8 },
        { c = 8, w = 4.2, y1 = 0, y2 = 5.2 }
    }
    wallHOpen(-24, 24, 106.6, 8.8, 1.2, C_RED_WALL, qmOpenings) -- 北面(朝广场)
    wallHOpen(-24, 24, 119.4, 8.8, 1.2, C_RED_WALL, qmOpenings) -- 南面
    wallV(106, 120, -23.4, 8.8, 1.2, C_RED_WALL)
    wallV(106, 120, 23.4, 8.8, 1.2, C_RED_WALL)
    addBox(-4.25, 4.4, QM_Z, 3.3, 8.8, 11.6, C_RED_DARK)
    addBox(4.25, 4.4, QM_Z, 3.3, 8.8, 11.6, C_RED_DARK)
    addBox(-16.45, 4.4, QM_Z, 12.7, 8.8, 11.6, C_RED_WALL)
    addBox(16.45, 4.4, QM_Z, 12.7, 8.8, 11.6, C_RED_WALL)
    addBox(0, 9.3, QM_Z, 50, 1.0, 16, C_MARBLE) -- 城台顶 9.8
    addBox(0, 13.1, QM_Z, 34, 6.6, 9, C_RED_WALL) -- 城楼主体 y 9.8~16.4
    for _, cx in ipairs({ -13, -8, -3, 3, 8, 13 }) do
        addBox(cx, 13.1, 108.0, 0.9, 6.6, 0.9, 0xb23a2c) -- 前廊红柱
    end
    addBox(0, 12.0, 108.45, 4.2, 3.8, 0.1, 0x5a1c19, false) -- 门扇
    -- 城楼重檐青灰瓦屋顶
    addBox(0, 16.65, QM_Z, 42, 0.5, 16, C_GREY_RIDGE)
    addBox(0, 17.10, QM_Z, 40, 0.4, 14, C_GREY_TILE)
    addBox(0, 17.55, QM_Z, 36, 0.5, 12, C_GREY_TILE2)
    addBox(0, 18.70, QM_Z, 30, 1.8, 8, C_RED_WALL)
    addBox(0, 19.85, QM_Z, 36, 0.5, 12, C_GREY_RIDGE)
    addBox(0, 20.30, QM_Z, 32, 0.4, 10, C_GREY_TILE)
    addBox(0, 20.75, QM_Z, 26, 0.5, 7, C_GREY_TILE2)
    addBox(0, 21.20, QM_Z, 20, 0.4, 4.5, C_GREY_TILE)
    addBox(0, 21.70, QM_Z, 14, 0.6, 1.4, C_GREY_RIDGE)

    -- ---- 10. 正阳门箭楼 (最南端, 中心 z=131) ----
    addBox(0, 4.5, 131, 40, 9.0, 10, 0x8c8f92) -- 箭楼台基
    addBox(0, 9.3, 131, 42, 0.6, 11.5, 0x9ea1a3) -- 台顶 9.6
    addBox(0, 14.4, 131, 34, 9.6, 7, 0x9a9d9e) -- 箭楼主体 y 9.6~19.2
    for _, rx in ipairs({ -12, -6, 0, 6, 12 }) do
        for _, ry in ipairs({ 12.0, 14.5, 17.0 }) do
            addBox(rx, ry, 127.45, 1.4, 1.8, 0.08, C_WINDOW, false) -- 箭窗
            addBox(rx, ry, 134.55, 1.4, 1.8, 0.08, C_WINDOW, false)
        end
    end
    -- 箭楼青灰瓦攒尖顶
    addBox(0, 19.5, 131, 40, 0.6, 11, C_GREY_RIDGE)
    addBox(0, 20.05, 131, 38, 0.5, 10, C_GREY_TILE)
    addBox(0, 20.55, 131, 34, 0.5, 8, C_GREY_TILE2)
    addBox(0, 21.05, 131, 28, 0.5, 6, C_GREY_TILE)
    addBox(0, 21.6, 131, 22, 0.6, 1.4, C_GREY_RIDGE)

    -- ---- 11. 地图边界围墙(可打, 不可翻越) ----
    local WALL_H = 6.0
    local WALL_T = 1.2
    local C_BOUNDARY = 0x6d7178
    wallH(-118, 118, -123, WALL_H, WALL_T, C_BOUNDARY, true) -- 北
    wallH(-118, 118, 139, WALL_H, WALL_T, C_BOUNDARY, true) -- 南
    wallV(-123, 139, -118, WALL_H, WALL_T, C_BOUNDARY, true) -- 西
    wallV(-123, 139, 118, WALL_H, WALL_T, C_BOUNDARY, true) -- 东

    -- ---- 12. 床(可上床睡觉, 一床一人; 放在大会堂/博物馆室内, 从广场侧门进入) ----
    ---@type table<integer, Map3DBedConfig>
    local beds = {}
    beds[#beds + 1] = { x = -103, z = -30, w = 2.2, d = 3.6, rotY = math.pi / 2, color = C_BED }
    beds[#beds + 1] = { x = -103, z = 30, w = 2.2, d = 3.6, rotY = math.pi / 2, color = C_BED }
    beds[#beds + 1] = { x = 103, z = -30, w = 2.2, d = 3.6, rotY = -math.pi / 2, color = C_BED }
    beds[#beds + 1] = { x = 103, z = 30, w = 2.2, d = 3.6, rotY = -math.pi / 2, color = C_BED }

    return { name = "TIANANMEN-SQUARE", boxes = boxes, beds = beds }
end

Map3DMapConfig[4] = buildTiananmenSquare()

--- 获取指定地图的墙体/建筑配置 (没有配置返回nil, 该地图无墙体碰撞)
---@param mapId integer
---@return Map3DMapConfigType | nil
function Map3DMapConfig.GetMapConfig(mapId)
    return Map3DMapConfig[mapId]
end

return Map3DMapConfig
