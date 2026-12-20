// ----------------------------------------------------------------------------
//
// PluginAudioGuard.mm — нативная часть plugin.audioguard (только iOS)
//
// ----------------------------------------------------------------------------

#import <AudioToolbox/AudioToolbox.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>

#include <deque>
#include <string>

#include "PluginAudioGuard.h"

#include <CoronaAssert.h>
#include <CoronaLibrary.h>

#if !__has_feature(objc_arc)
#error "PluginAudioGuard.mm собирается с -fobjc-arc"
#endif

// ЧТО ЛЕЧИТСЯ. Возвращаясь на экран, приложение Solar2D поднимает аудиосессию и отдаёт
// OpenAL его контекст; OpenAL при этом запускает вывод (AudioOutputUnitStart). Если iOS
// в этот миг отказала (в журнале «AUIOClient_StartIO failed (2003329396)», чаще всего при
// автоблокировке: система за доли секунды забирает фокус, возвращает и забирает снова),
// OpenAL остаётся без подключённого контекста навсегда: ни останавливать, ни запускать
// вывод он больше не пробует. Звука нет до перезапуска приложения.
//
// КАК. Движок поднимает сессию методом setAudioSessionActive: и, если тот ответил «нет»,
// OpenAL не трогает — остаётся в состоянии прерывания, из которого можно выйти позже. Этот
// метод здесь подменён: после подъёма сессии запускается проба — свой беззвучный вывод.
// Проба не запустилась — отвечаем «нет» и повторяем, пока приложение на экране; OpenAL
// получает контекст только тогда, когда вывод заведомо запускается.

// Методы движка (platform/iphone/Rtt_IPhoneAudioSessionManagerImplementation.mm)
@interface NSObject (AudioGuardEngine)
+ (id)sharedManager;
- (bool)setAudioSessionActive:(BOOL)active;
- (BOOL)audioSessionActive;
- (void)restoreAudioSystemFromMoviePlayback;   // выход из прерывания, если движок в нём
@end

namespace {

const char kVersion[] = "1.0.0";
const OSStatus kSessionRefused = '!ses';        // сессия не поднялась: до пробы не дошло
const double kProbeHoldSeconds = 1.0;           // сколько проба держит вывод после успеха

typedef bool (*SetActiveImp)(id, SEL, BOOL);

struct Event {
	std::string phase;      // "blocked" — звук не запускается, "restored" — запустился
	int attempts;
	double ms;
	std::string error;
};

SetActiveImp g_Original = NULL;                 // прежний метод движка; NULL — не подменён
bool g_Enabled = false;
bool g_SeenActive = false;                      // движок уже поднимал сессию хотя бы раз
bool g_Blocked = false;
bool g_RetryScheduled = false;
int g_Attempts = 0;                             // отказов подряд
int g_Failures = 0;                             // отказов всего
int g_Restored = 0;                             // восстановлений всего
CFTimeInterval g_BlockedAt = 0;
OSStatus g_LastError = noErr;
int g_TestFail = 0;                             // столько следующих проб считать неудачными
AudioUnit g_Probe = NULL;
unsigned g_ProbeToken = 0;
std::deque<Event> g_Events;
CoronaLuaRef g_Listener = NULL;

// Код ошибки Core Audio: четыре печатных знака — как есть, иначе число
std::string ErrorText(OSStatus error) {
	char text[32];
	const char c[4] = { (char)(error >> 24), (char)(error >> 16), (char)(error >> 8), (char)error };
	if (isprint(c[0]) && isprint(c[1]) && isprint(c[2]) && isprint(c[3])) {
		snprintf(text, sizeof text, "%.4s", c);
	} else {
		snprintf(text, sizeof text, "%d", (int)error);
	}
	return text;
}

// --- проба вывода ---

OSStatus RenderSilence(void*, AudioUnitRenderActionFlags* flags, const AudioTimeStamp*, UInt32, UInt32,
                       AudioBufferList* data) {
	for (UInt32 i = 0; i < data->mNumberBuffers; ++i) {
		memset(data->mBuffers[i].mData, 0, data->mBuffers[i].mDataByteSize);
	}
	*flags |= kAudioUnitRenderAction_OutputIsSilence;
	return noErr;
}

void StopProbe() {
	++g_ProbeToken;
	if (g_Probe != NULL) {
		AudioOutputUnitStop(g_Probe);
		AudioUnitUninitialize(g_Probe);
		AudioComponentInstanceDispose(g_Probe);
		g_Probe = NULL;
	}
}

OSStatus StartProbe() {
	StopProbe();
	if (g_TestFail > 0) {
		--g_TestFail;
		return 'test';
	}
	AudioComponentDescription desc = { kAudioUnitType_Output, kAudioUnitSubType_RemoteIO,
	                                   kAudioUnitManufacturer_Apple, 0, 0 };
	AudioComponent component = AudioComponentFindNext(NULL, &desc);
	OSStatus error = component ? AudioComponentInstanceNew(component, &g_Probe) : kAudio_ParamError;
	if (error == noErr) {
		AURenderCallbackStruct callback = { RenderSilence, NULL };
		error = AudioUnitSetProperty(g_Probe, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0,
		                             &callback, sizeof callback);
	}
	if (error == noErr) error = AudioUnitInitialize(g_Probe);
	if (error == noErr) error = AudioOutputUnitStart(g_Probe);
	if (error != noErr) {
		StopProbe();
		return error;
	}
	// Вывод держим, пока не запустится OpenAL: рядом с уже идущим выводом отказа не будет.
	// Останавливаем сами — или раньше, если движок гасит сессию (см. подмену).
	unsigned token = g_ProbeToken;
	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kProbeHoldSeconds * NSEC_PER_SEC)),
	               dispatch_get_main_queue(), ^{ if (token == g_ProbeToken) StopProbe(); });
	return noErr;
}

// --- подмена ---

id EngineManager() { return [objc_getClass("Rtt_IPhoneAudioSessionManagerImplementation") sharedManager]; }

void ScheduleRetry() {
	if (g_RetryScheduled) {
		return;
	}
	g_RetryScheduled = true;
	// Чаще в начале (отказ при блокировке длится доли секунды), реже — если звук занят надолго
	double delay = g_Attempts <= 4 ? 0.25 : g_Attempts <= 10 ? 1.0 : 5.0;
	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
		g_RetryScheduled = false;
		// Приложение не на экране — не пробуем: при возврате движок сам поднимет сессию
		if (g_Enabled && g_Blocked && UIApplication.sharedApplication.applicationState == UIApplicationStateActive) {
			[EngineManager() restoreAudioSystemFromMoviePlayback];
		}
	});
}

bool SetAudioSessionActive(id self, SEL cmd, BOOL active) {
	if (!active) {
		StopProbe();   // с идущим выводом сессия не гасится
		return g_Original(self, cmd, active);
	}
	// Первый подъём — запуск звука в движке: ответа он не проверяет, вернуться в прерывание
	// ему ещё не из чего. Сессия уже поднята — OpenAL работает, проверять нечего.
	if (!g_Enabled || !g_SeenActive || [self audioSessionActive]) {
		g_SeenActive = true;
		return g_Original(self, cmd, active);
	}

	OSStatus error = g_Original(self, cmd, YES) ? StartProbe() : kSessionRefused;
	if (error == noErr) {
		if (g_Blocked) {
			g_Blocked = false;
			++g_Restored;
			g_Events.push_back(Event{ "restored", g_Attempts, (CACurrentMediaTime() - g_BlockedAt) * 1000, "" });
			// Сессию поднимают и мимо OpenAL: после звонка движок, получив отказ, зовёт этот метод
			// ещё раз сам по себе. Тогда он остался бы в прерывании — выводим его, пока проба
			// держит вывод. Если он уже вышел, вызов ничего не делает.
			dispatch_async(dispatch_get_main_queue(), ^{
				if (g_Enabled && !g_Blocked) [EngineManager() restoreAudioSystemFromMoviePlayback];
			});
		}
		g_Attempts = 0;
		return true;
	}

	// Гасим сессию сразу: движок, оставшись в прерывании, должен считать её опущенной —
	// иначе следующий подъём прошёл бы мимо пробы.
	g_Original(self, cmd, NO);
	++g_Attempts;
	++g_Failures;
	g_LastError = error;
	if (!g_Blocked) {
		g_Blocked = true;
		g_BlockedAt = CACurrentMediaTime();
		g_Events.push_back(Event{ "blocked", g_Attempts, 0, ErrorText(error) });
	}
	ScheduleRetry();
	return false;
}

// Подменяет метод движка один раз; обратно не возвращает — выключение через g_Enabled
const char* Install() {
	if (g_Original != NULL) {
		return NULL;
	}
	Class engine = objc_getClass("Rtt_IPhoneAudioSessionManagerImplementation");
	Method method = class_getInstanceMethod(engine, @selector(setAudioSessionActive:));
	if (method == NULL || class_getClassMethod(engine, @selector(sharedManager)) == NULL ||
	    class_getInstanceMethod(engine, @selector(audioSessionActive)) == NULL ||
	    class_getInstanceMethod(engine, @selector(restoreAudioSystemFromMoviePlayback)) == NULL) {
		return "audio session manager of this Solar2D build is not supported";
	}
	g_SeenActive = [EngineManager() audioSessionActive];
	g_Original = (SetActiveImp)method_setImplementation(method, (IMP)SetAudioSessionActive);
	return NULL;
}

void Disable(lua_State* L) {
	g_Enabled = false;
	g_Blocked = false;
	g_Attempts = 0;
	g_Events.clear();
	StopProbe();
	if (g_Listener != NULL && L != NULL) {
		CoronaLuaDeleteRef(L, g_Listener);
	}
	g_Listener = NULL;
}

// --- Lua API ---

// audioguard.version() -> строка версии нативной части
int l_version(lua_State* L) {
	lua_pushstring(L, kVersion);
	return 1;
}

// audioguard.start([listener]) -> true | nil, message
int l_start(lua_State* L) {
	int type = lua_type(L, 1);
	if (type != LUA_TNONE && type != LUA_TNIL && type != LUA_TFUNCTION && type != LUA_TTABLE) {
		return luaL_typerror(L, 1, "listener (function or table)");
	}
	const char* problem = Install();
	if (problem != NULL) {
		lua_pushnil(L);
		lua_pushstring(L, problem);
		return 2;
	}
	if (g_Listener != NULL) {
		CoronaLuaDeleteRef(L, g_Listener);
		g_Listener = NULL;
	}
	if (type == LUA_TFUNCTION || type == LUA_TTABLE) {
		g_Listener = CoronaLuaNewRef(L, 1);
	}
	g_Enabled = true;
	lua_pushboolean(L, 1);
	return 1;
}

// audioguard.stop(): движок снова работает без проверки. Если звук в этот миг не запущен,
// его поднимет сам движок при следующем возврате приложения на экран.
int l_stop(lua_State* L) {
	Disable(L);
	return 0;
}

// audioguard.state() -> таблица
int l_state(lua_State* L) {
	lua_newtable(L);
	lua_pushboolean(L, g_Enabled);
	lua_setfield(L, -2, "enabled");
	lua_pushboolean(L, g_Blocked);
	lua_setfield(L, -2, "blocked");
	lua_pushinteger(L, g_Failures);
	lua_setfield(L, -2, "failures");
	lua_pushinteger(L, g_Restored);
	lua_setfield(L, -2, "restored");
	if (g_LastError != noErr) {
		lua_pushstring(L, ErrorText(g_LastError).c_str());
		lua_setfield(L, -2, "lastError");
	}
	return 1;
}

// Только для проверок: n следующих проб считаются неудачными
int l_test_fail(lua_State* L) {
	g_TestFail = (int)luaL_checkinteger(L, 1);
	return 0;
}

// Зовётся на каждом кадре из plugin_audioguard.lua: передаёт накопленные события слушателю.
// Из подмены в Lua ходить нельзя — движок в этот миг сам посреди возврата на экран.
int l_poll_events(lua_State* L) {
	while (!g_Events.empty()) {
		Event ev = g_Events.front();
		g_Events.pop_front();
		if (g_Listener == NULL) {
			continue;
		}
		CoronaLuaNewEvent(L, "audioGuard");
		lua_pushstring(L, ev.phase.c_str());
		lua_setfield(L, -2, "phase");
		lua_pushinteger(L, ev.attempts);
		lua_setfield(L, -2, "attempts");
		if (ev.phase == "restored") {
			lua_pushnumber(L, ev.ms);
			lua_setfield(L, -2, "ms");
		} else {
			lua_pushstring(L, ev.error.c_str());
			lua_setfield(L, -2, "error");
		}
		CoronaLuaDispatchEvent(L, g_Listener, 0);
	}
	return 0;
}

// Сборка метки состояния: состояние Lua закрывается, слушателя больше нет
int l_state_gc(lua_State*) {
	Disable(NULL);
	return 0;
}

const char kStateKey = 0;

void EnsureState(lua_State* L) {
	lua_pushlightuserdata(L, (void*)&kStateKey);
	lua_rawget(L, LUA_REGISTRYINDEX);
	bool ready = !lua_isnil(L, -1);
	lua_pop(L, 1);
	if (ready) {
		return;
	}
	lua_pushlightuserdata(L, (void*)&kStateKey);
	lua_newuserdata(L, 1);
	lua_newtable(L);
	lua_pushcfunction(L, l_state_gc);
	lua_setfield(L, -2, "__gc");
	lua_setmetatable(L, -2);
	lua_rawset(L, LUA_REGISTRYINDEX);
}

} // namespace

// --- Регистрация плагина ---

// Загрузчик байт-кода Lua-части (CORONA_EXPORT уже включает extern "C")
CORONA_EXPORT int CoronaPluginLuaLoad_plugin_audioguard( lua_State * );

CORONA_EXPORT
int luaopen_plugin_audioguard( lua_State *L )
{
	EnsureState( L );

	// Таблица библиотеки строится из байт-кода Lua-части
	lua_CFunction factory = Corona::Lua::Open< CoronaPluginLuaLoad_plugin_audioguard >;
	int result = CoronaLibraryNewWithFactory( L, factory, NULL, NULL );

	// Нативные функции — в ту же таблицу
	static const luaL_Reg kFunctions[] = {
		{ "version", l_version },
		{ "start", l_start },
		{ "stop", l_stop },
		{ "state", l_state },
		{ "_testFail", l_test_fail },
		{ "_pollEvents", l_poll_events },
		{ NULL, NULL }
	};

	luaL_register( L, NULL, kFunctions );

	return result;
}

// Байт-код Lua-части (plugin_audioguard.c, делает tools/obnovit_baitkod_lua.py). Подключается после
// объявления CoronaPluginLuaLoad_…: так определение получает компоновку C из объявления.
#include "plugin_audioguard.c"
