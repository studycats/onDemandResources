local Library = require "CoronaLibrary"

local lib = Library:new{ name='plugin.onDemandResources', publisherId='com.studycat.onDemandResources' }

local function defaultFunction()
	print( "WARNING: The '" .. lib.name .. "' library is not available on this platform." )
end

lib.setEventListener = defaultFunction
lib.request = defaultFunction
lib.release = defaultFunction
lib.progress = defaultFunction
lib.pause = defaultFunction
lib.resume = defaultFunction
lib.cancel = defaultFunction
lib.getDownloadPriority = defaultFunction
lib.setDownloadPriority = defaultFunction
lib.getPreservationPriority = defaultFunction
lib.setPreservationPriority = defaultFunction
lib.path = defaultFunction
lib.verify = defaultFunction

return lib
