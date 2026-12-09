---@class VersionLogicType
local VersionLogic = require("VersionLogicData")

--- 校验客户端上报的版本号是否与服务器一致
---@param clientVersion string|nil 客户端上报的版本号
---@return boolean true 表示版本一致
function VersionLogic.IsVersionMatch(clientVersion)
    if clientVersion == nil or clientVersion == "" then
        return false
    end
    return clientVersion == VersionLogic.SERVER_VERSION
end

return VersionLogic