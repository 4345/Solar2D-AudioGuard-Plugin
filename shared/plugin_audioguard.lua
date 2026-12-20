-- ----------------------------------------------------------------------------
--
-- plugin_audioguard.lua
--
-- ----------------------------------------------------------------------------

local Library = require "CoronaLibrary"

-- Создаем объект библиотеки для плагина plugin.audioguard
local lib = Library:new{ name='plugin.audioguard', publisherId='ovh.azi' }

-- Функция, вызываемая каждый кадр для автоматического опроса нативных событий
local function onEnterFrame( event )
	if lib._pollEvents then
		lib._pollEvents()
	end
end

-- Регистрируем слушатель кадров в глобальной системе Runtime
Runtime:addEventListener( "enterFrame", onEnterFrame )

-- Возвращаем объект библиотеки
return lib
