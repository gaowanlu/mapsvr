VersionLogic = VersionLogic or {}
VersionLogic.__index = VersionLogic

--- 服务器版本号: 客户端上报的版本号必须与该值完全一致才能登录
--- 升级客户端时同步修改此值
VersionLogic.SERVER_VERSION = "1.0.0"

return VersionLogic