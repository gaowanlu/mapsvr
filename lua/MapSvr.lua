---@class MapSvrType
---@field safeStop   boolean  安全停服是否已经被触发
---@field IsSafeStop function 返回boolean安全停服是否已经被触发

---@class MapSvr: MapSvrType
MapSvr = MapSvr or { safeStop = false }

require("ProtoLuaImport")
local Log = require("Log")
local TimeMgr = require("TimeMgrLogic")
local CoroutineMgr = require("CoroutineMgrLogic")
local CoroutineMgrTest = require("CoroutineMgrTest")
local MsgHandler = require("MsgHandlerLogic")
local PlayerMgr = require("PlayerMgrLogic")
local MapMgr = require("MapMgrLogic")
local FSRoomMgr = require("FSRoomMgrLogic")
local Map3DMgr = require("Map3DMgrLogic")
local AlgorithmRandom = require("AlgorithmRandomLogic")

--- 线程被启动时只调用一次
---@return nil
function MapSvr.OnInit()
    AlgorithmRandom.RandomSeed(math.floor(TimeMgr.GetS()))
    MapSvr.safeStop = false

    CoroutineMgrTest.Run()
end

--- 线程被终止时触发一次
---@return nil
function MapSvr.OnStop()
    PlayerMgr.OnStop()
    MapMgr.OnStop()
    FSRoomMgr.OnStop()
    Map3DMgr.OnStop()
end

--- 线程Tick频率以配置文件变量epoll_wait_time控制
---@return nil
function MapSvr.OnTick()
    CoroutineMgr.OnTick()
    PlayerMgr.OnTick()
    MapMgr.OnTick()
    FSRoomMgr.OnTick()
    Map3DMgr.OnTick()
end

--- 安全停服，需要在OnStop前被调用，做一些清理工作
---@return nil
function MapSvr.OnSafeStop()
    Log:Error("MapSvr.OnSafeStop()")
    MapSvr.safeStop = true
    PlayerMgr.OnSafeStop()
    MapMgr.OnSafeStop()
    FSRoomMgr.OnSafeStop()
    Map3DMgr.OnSafeStop()
end

--- 是否已经进行了安全停服
---@return boolean
function MapSvr.IsSafeStop()
    return MapSvr.safeStop
end

--- 当服务器进程被kill -SIGUSR1 或 线程Init时被触发
---@return nil
function MapSvr.OnReload()
    -- hot load PlayerLogic scriptss
    local reloadList = {}
    table.insert(reloadList, "ValidatorLogic")
    table.insert(reloadList, "VersionLogic")
    table.insert(reloadList, "PlayerLogic")
    table.insert(reloadList, "PlayerMgrLogic")
    table.insert(reloadList, "PlayerCmptBaseLogic")
    table.insert(reloadList, "PlayerCmptInfoLogic")
    table.insert(reloadList, "PlayerCmptBagLogic")
    table.insert(reloadList, "PlayerCmptMapLogic")
    table.insert(reloadList, "PlayerCmptMap3DLogic")
    table.insert(reloadList, "PlayerCmptFSRoomLogic")
    table.insert(reloadList, "MapLogic")
    table.insert(reloadList, "MapMgrLogic")
    table.insert(reloadList, "FSRoomPlayerLogic")
    table.insert(reloadList, "FSRoomPlayerSkillLogic")
    table.insert(reloadList, "FSRoomSyncLogic")
    table.insert(reloadList, "FSRoomHexMapLogic")
    table.insert(reloadList, "FSRoomHexMapAStarLogic")
    table.insert(reloadList, "FSRoomIsometricMapLogic")
    table.insert(reloadList, "FSRoomIsometricMapAStarLogic")
    table.insert(reloadList, "FSRoomSquareMapLogic")
    table.insert(reloadList, "FSRoomSquareMapAStarLogic")
    table.insert(reloadList, "FSRoomMapFactoryLogic")
    table.insert(reloadList, "FSRoomBattleLogic")
    table.insert(reloadList, "FSRoomLogic")
    table.insert(reloadList, "FSRoomMgrLogic")
    table.insert(reloadList, "MsgHandlerFromUDPLogic")
    table.insert(reloadList, "MsgHandlerFromOtherLogic")
    table.insert(reloadList, "MsgHandlerFromClientLogic")
    table.insert(reloadList, "MsgHandlerLogic")
    table.insert(reloadList, "ConfigTableMgrLogic")
    table.insert(reloadList, "TimeMgrLogic")
    table.insert(reloadList, "CoroutineMgrLogic")
    table.insert(reloadList, "Map3DMapConfig")
    table.insert(reloadList, "Map3DOctreeLogic")
    table.insert(reloadList, "Map3DBulletLogic")
    table.insert(reloadList, "Map3DPhysicsLogic")
    table.insert(reloadList, "Map3DLogic")
    table.insert(reloadList, "Map3DBedLogic")
    table.insert(reloadList, "Map3DMgrLogic")

    for i, name in ipairs(reloadList) do
        package.loaded[name] = nil
    end

    ---@type table<integer, string>
    local reloadErrorList = {}

    for i, name in ipairs(reloadList) do
        local ok, module = pcall(require, name)
        if ok then
            Log:Error("%s.lua Reloaded", name)
        else
            Log:Error("%s.lua Reload Err %s", name, tostring(module))
            table.insert(reloadErrorList, name)
        end
    end

    MsgHandler:OnReload()
    MapMgr.OnReload()
    FSRoomMgr.OnReload()
    Map3DMgr.OnReload()

    local reloadErrorListStr = "MapSvr.OnReload Error List:["
    for i, name in ipairs(reloadErrorList) do
        reloadErrorListStr = reloadErrorListStr .. name
        if i ~= #reloadErrorList then
            reloadErrorListStr = reloadErrorListStr .. ","
        end
    end
    reloadErrorListStr = reloadErrorListStr .. "]"
    Log:Error("%s", reloadErrorListStr)

    Log:Error("MapSvr.OnReload Done")
end

--- 当C++给Lua虚拟机传递新的Protobuf消息
---@param msg_type             integer
---@param cmd                  integer
---@param message              table
---@param uint64_param1_string string
---@param int64_param2_string  string
---@param str_param3           string
---@return nil
function MapSvr.OnLuaVMRecvMessage(msg_type, cmd, message, uint64_param1_string, int64_param2_string, str_param3)
    -- Log:Error("OnLuaVMRecvMessage cmd[%d] uint64_param1_string[%s] int64_param2_string[%s] str_param3[%s]", cmd, uint64_param1_string, int64_param2_string, str_param3)
    if msg_type == ProtoLua_ProtoLuaVMMsgType.PROTO_LUA_VM_MSG_TYPE_CLIENT then -- 客户端
        local clientGID = uint64_param1_string
        local workerIdx = tonumber(int64_param2_string)
        if workerIdx == nil then
            Log:Error("OnLuaVMRecvMessage workerIdx == nil")
            return
        end
        MsgHandler:HandlerMsgFromClient(clientGID, workerIdx, cmd, message)
    elseif msg_type == ProtoLua_ProtoLuaVMMsgType.PROTO_LUA_VM_MSG_TYPE_IPC then -- ipc
        MsgHandler:HandlerMsgFromOther(cmd, message, str_param3)
    elseif msg_type == ProtoLua_ProtoLuaVMMsgType.PROTO_LUA_VM_MSG_TYPE_UDP then -- udp
        MsgHandler:HandlerMsgFromUDP(cmd, message, str_param3, int64_param2_string)
    else
        Log:Error("OnLuaVMRecvMessage Unknown msg_type %d", msg_type)
    end
end

return MapSvr
