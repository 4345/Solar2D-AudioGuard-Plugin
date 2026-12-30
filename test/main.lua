-- ----------------------------------------------------------------------------
--
-- main.lua — тестовый проект plugin.audioguard.
-- Дважды в секунду играет короткий звук и пишет, доиграл ли хоть один за последнюю
-- секунду: у замолчавшего OpenAL звук не доигрывает никогда, а на загруженном Mac
-- симулятор доигрывает его с опозданием. Строки пишет в консоль и в test_report.txt
-- (DocumentsDirectory); их разбирает tools/zapusk_ios.py, он же устраивает отказы.
-- Переменная окружения AUDIOGUARD_OFF=1 — без защиты (обратная проверка).
--
-- ----------------------------------------------------------------------------

local plagin = require( "plugin.audioguard" )
local bez_zashchity = os.getenv( "AUDIOGUARD_OFF" ) == "1"

local put = system.pathForFile( "test_report.txt", system.DocumentsDirectory )
os.remove( put )
local nadpis = display.newText( "", display.contentCenterX, display.contentCenterY, native.systemFont, 16 )

local function say( text )
	print( text )
	nadpis.text = text
	local f = io.open( put, "a" )
	if f then
		f:write( text, "\n" )
		f:close()
	end
end

say( "версия " .. plagin.version() )
local function ekran()
	say( string.format( "экран %dx%d", display.actualContentWidth, display.actualContentHeight ) )
end
ekran()
timer.performWithDelay( 2500, ekran ) -- вёрстка после запуска могла пересчитать размеры ещё раз
Runtime:addEventListener( "resize", ekran )
local ok, oshibka = pcall( plagin.start, 5 )
say( "неверный слушатель: " .. ( ok and "ПРИНЯТ" or "отвергнут" ) )
if bez_zashchity then
	say( "защита выключена" )
else
	say( "защита: " .. tostring( plagin.start( function( e )
		say( string.format( "событие %s %s attempts=%s error=%s", e.name, e.phase, tostring( e.attempts ), tostring( e.error ) ) )
	end ) ) )
end
local proby = tonumber( os.getenv( "AUDIOGUARD_TESTFAIL" ) or "0" )
if proby > 0 then plagin._testFail( proby ) end

local signal = audio.loadSound( "signal.wav" )
local nomer = 0
local doigral_v = -math.huge
timer.performWithDelay( 500, function()
	nomer = nomer + 1
	local zakonchen = false
	local kanal = audio.play( signal, { onComplete = function( e )
		zakonchen = true
		if e.completed then doigral_v = system.getTimer() end
	end } )
	if kanal and kanal > 0 then
		timer.performWithDelay( 2000, function() if not zakonchen then audio.stop( kanal ) end end )
	end
	local s = plagin.state()
	say( string.format( "%d звук=%d канал=%s blocked=%s failures=%d restored=%d", nomer,
		system.getTimer() - doigral_v < 1000 and 1 or 0, tostring( kanal ), tostring( s.blocked ), s.failures, s.restored ) )
end, 0 )
-- Сразу после возврата на экран звука ещё нет: загрузка и проигрывание обязаны вернуть
-- управление без ошибки Lua, а загруженный в это время звук — доиграть, когда звук вернётся.
Runtime:addEventListener( "system", function( e )
	say( "система " .. e.type .. ( e.url and " " .. e.url .. " " .. type( e.commandLineArgs ) or "" ) )
	if e.type ~= "applicationResume" then return end
	local ok, zvuk = pcall( audio.loadSound, "signal.wav" )
	local ok2, kanal = pcall( audio.play, ok and zvuk or nil )
	say( string.format( "сразу: загрузка %s %s, проигрывание %s %s", tostring( ok ), type( zvuk ), tostring( ok2 ), tostring( kanal ) ) )
	timer.performWithDelay( 800, function()
		local ok3, kanal3 = pcall( audio.play, zvuk, { onComplete = function( ev )
			say( "загруженный сразу доиграл: " .. tostring( ev.completed ) )
		end } )
		say( string.format( "позже: проигрывание %s %s", tostring( ok3 ), tostring( kanal3 ) ) )
	end )
end )
