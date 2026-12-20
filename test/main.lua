-- ----------------------------------------------------------------------------
--
-- main.lua — тестовый проект plugin.audioguard.
-- Дважды в секунду играет короткий звук и проверяет, доиграл ли он: у замолчавшего
-- OpenAL звук не доигрывает никогда. Строки пишет в консоль и в test_report.txt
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
timer.performWithDelay( 500, function()
	nomer = nomer + 1
	local doigral = false
	local kanal = audio.play( signal, { onComplete = function( e ) doigral = e.completed end } )
	timer.performWithDelay( 400, function()
		local s = plagin.state()
		say( string.format( "%d звук=%d канал=%s blocked=%s failures=%d restored=%d", nomer, doigral and 1 or 0,
			tostring( kanal ), tostring( s.blocked ), s.failures, s.restored ) )
		if not doigral and kanal and kanal > 0 then audio.stop( kanal ) end
	end )
end, 0 )
Runtime:addEventListener( "system", function( e ) say( "система " .. e.type ) end )
