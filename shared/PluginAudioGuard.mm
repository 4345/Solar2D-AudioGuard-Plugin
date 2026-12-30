// ----------------------------------------------------------------------------
//
// PluginAudioGuard.mm — нативная часть plugin.audioguard (только iOS)
//
// ----------------------------------------------------------------------------

#import <AudioToolbox/AudioToolbox.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>

#include <atomic>
#include <deque>
#include <string>

#include "PluginAudioGuard.h"

#include <CoronaAssert.h>
#include <CoronaLibrary.h>
#import <CoronaRuntime.h>

#if !__has_feature(objc_arc)
#error "PluginAudioGuard.mm собирается с -fobjc-arc"
#endif

// ЧТО ЛЕЧИТСЯ. Возвращаясь на экран, приложение Solar2D поднимает аудиосессию и отдаёт
// OpenAL его контекст; OpenAL при этом запускает вывод (AudioOutputUnitStart). Когда экран
// гаснет, iOS на 40–115 мс ложно возвращает приложению фокус, а сама уже переводит его в фон.
// Фоновому приложению запускать звук нельзя: в журнале «AUIOClient_StartIO failed (2003329396)»,
// у audiomxd — «insufficient privileges to take control». После отказа OpenAL остаётся без
// подключённого контекста навсегда: ни останавливать, ни запускать вывод он больше не пробует.
// Звука нет до перезапуска приложения.
//
// КАК. Движок поднимает сессию методом setAudioSessionActive: и, если тот ответил «нет»,
// OpenAL не трогает — остаётся в состоянии прерывания, из которого можно выйти позже. Этот
// метод здесь подменён: на возврате он всегда отвечает «нет», а дальше плагин действует сам:
//   1. ждёт, пока приложение пробудет на экране kSettleSeconds, — ложный возврат сюда не доходит;
//   2. поднимает сессию и запускает пробу — свой беззвучный вывод;
//   3. ещё через kCheckSeconds, если приложение на экране и проба звучит, выводит движок из
//      прерывания. Не вышло — сессия гасится, и всё повторяется, пока приложение на экране.
// Ждать после пробы нужно: AudioOutputUnitStart умеет висеть полсекунды, если приложение за это
// время ушло в фон, и возвращает успех. Об уходе главный поток узнаёт только на следующем круге.

// Методы движка (platform/iphone/Rtt_IPhoneAudioSessionManagerImplementation.mm)
@interface NSObject (AudioGuardEngine)
+ (id)sharedManager;
- (bool)setAudioSessionActive:(BOOL)active;
- (BOOL)audioSessionActive;
- (void)restoreAudioSystemFromMoviePlayback;   // выход из прерывания, если движок в нём
- (BOOL)isUpright;                             // CoronaView: приложение сейчас вертикально
@end

namespace {

const char kVersion[] = "1.2.0";
const OSStatus kSessionRefused = '!ses';        // сессия не поднялась: до пробы не дошло
const OSStatus kNotPlaying = 'mute';             // вывод запустился, но данных не просит
const double kSettleSeconds = 0.3;              // столько приложение должно пробыть на экране
const double kCheckSeconds = 0.1;               // от запуска пробы до её проверки
const int kMaxChecks = 20;                      // столько проверок ждём, пока проба зазвучит

typedef bool (*SetActiveImp)(id, SEL, BOOL);

struct Event {
	std::string phase;      // "blocked" — звук не запускается, "restored" — запустился
	int attempts;
	double ms;
	std::string error;
};

enum Phase {
	kIdle,          // плагин не вмешивается: звук идёт или приложение не на экране
	kWaiting,       // движок в прерывании, ждём срока до пробы
	kChecking,      // сессия поднята, проба запущена, движок ещё в прерывании
};

SetActiveImp g_Original = NULL;                 // прежний метод движка; NULL — не подменён
bool g_Enabled = false;
bool g_SeenActive = false;                      // движок уже поднимал сессию хотя бы раз
Phase g_Phase = kIdle;
unsigned g_Token = 0;                           // отменяет отложенные шаги: каждый помнит свой
bool g_HandingOver = false;                     // движок выходит из прерывания по нашей команде
bool g_Blocked = false;
int g_Attempts = 0;                             // отказов подряд
int g_Failures = 0;                             // отказов всего
int g_Restored = 0;                             // восстановлений всего
CFTimeInterval g_BlockedAt = 0;
OSStatus g_LastError = noErr;
int g_TestFail = 0;                             // столько следующих проб считать неудачными
AudioUnit g_Probe = NULL;
std::atomic<unsigned> g_Rendered( 0 );          // сколько раз проба отдала звук (из звукового потока)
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
	++g_Rendered;
	*flags |= kAudioUnitRenderAction_OutputIsSilence;
	return noErr;
}

void StopProbe() {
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
	return noErr;
}

// --- подмена ---

id EngineManager() { return [objc_getClass("Rtt_IPhoneAudioSessionManagerImplementation") sharedManager]; }

void BeginCheck();

// Отложенный шаг; отменяется сменой g_Token
void After(double seconds, void (^step)(void)) {
	unsigned token = ++g_Token;
	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(seconds * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
		if (token == g_Token) step();
	});
}

bool OnScreen() { return UIApplication.sharedApplication.applicationState == UIApplicationStateActive; }

// Прекращает возврат звука. Движок остаётся в прерывании и попросит снова при следующем возврате.
void Cancel() {
	++g_Token;
	StopProbe();
	if (g_Phase == kChecking) {
		g_Original(EngineManager(), @selector(setAudioSessionActive:), NO);
	}
	g_Phase = kIdle;
}

void Failed(OSStatus error) {
	Cancel();
	++g_Attempts;
	++g_Failures;
	g_LastError = error;
	if (!g_Blocked) {
		g_Blocked = true;
		g_BlockedAt = CACurrentMediaTime();
		g_Events.push_back(Event{ "blocked", g_Attempts, 0, ErrorText(error) });
	}
	// Чаще в начале, реже — если звук занят надолго
	g_Phase = kWaiting;
	After(g_Attempts <= 4 ? 0.25 : g_Attempts <= 10 ? 1.0 : 5.0, ^{ BeginCheck(); });
}

void HandOver() {
	StopProbe();
	g_Phase = kIdle;
	// Движок спросит сессию ещё раз — она поднята, подмена ответит «да»
	g_HandingOver = true;
	[EngineManager() restoreAudioSystemFromMoviePlayback];
	g_HandingOver = false;
	if (g_Blocked) {
		g_Blocked = false;
		++g_Restored;
		g_Events.push_back(Event{ "restored", g_Attempts, (CACurrentMediaTime() - g_BlockedAt) * 1000, "" });
	}
	g_Attempts = 0;
}

void FinishCheck(unsigned rendered, int checks) {
	if (!OnScreen()) {
		Cancel();
	} else if (g_Rendered != rendered) {
		HandOver();
	} else if (checks >= kMaxChecks) {
		Failed(kNotPlaying);
	} else {
		After(kCheckSeconds, ^{ FinishCheck(rendered, checks + 1); });
	}
}

void BeginCheck() {
	if (!OnScreen()) {
		Cancel();
		return;
	}
	g_Phase = kChecking;
	OSStatus error = g_Original(EngineManager(), @selector(setAudioSessionActive:), YES) ? StartProbe() : kSessionRefused;
	if (error != noErr) {
		Failed(error);
		return;
	}
	// Считаем только то, что проба отдаст к проверке: запуск мог провисеть до самого ухода в фон
	unsigned rendered = g_Rendered;
	After(kCheckSeconds, ^{ FinishCheck(rendered, 1); });
}

bool SetAudioSessionActive(id self, SEL cmd, BOOL active) {
	// Пока звук возвращает плагин, движок гасит сессию только в ответ на наше «нет»
	if (!active && g_Phase != kIdle) {
		return true;
	}
	// Первый подъём — запуск звука в движке: ответа он не проверяет, вернуться в прерывание
	// ему ещё не из чего. Сессия уже поднята — OpenAL работает, проверять нечего.
	if (!active || !g_Enabled || !g_SeenActive || g_HandingOver ||
	    (g_Phase == kIdle && [self audioSessionActive])) {
		g_SeenActive = g_SeenActive || active;
		return g_Original(self, cmd, active);
	}
	if (g_Phase == kIdle) {
		g_Phase = kWaiting;
		After(kSettleSeconds, ^{ BeginCheck(); });
	}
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
	// Движок, оставшись в прерывании, об уходе с экрана сессию не гасит — это делаем мы
	[NSNotificationCenter.defaultCenter addObserverForName:UIApplicationWillResignActiveNotification object:nil queue:nil
	                                            usingBlock:^(NSNotification*) { if (g_Phase != kIdle) Cancel(); }];
	return NULL;
}

void Disable(lua_State* L) {
	g_Enabled = false;
	g_Blocked = false;
	g_Attempts = 0;
	g_Events.clear();
	if (g_Phase != kIdle) Cancel();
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

// --- Два дефекта запуска в движке 2026.3740 ---
//
// Исправляются до main.lua, поэтому подмена стоит в +load: вызывать из Lua ничего не нужно.
//
// 1. iPad с iPadOS 27, приложение собрано с SDK 27 и держит одно положение экрана (только
//    горизонтальное или только вертикальное), а планшет при запуске повёрнут иначе. Окно система
//    уже повернула как надо, а сцена ещё называет положение планшета. Движок верит ей, меняет
//    ширину с высотой местами, и картинка остаётся сплющенной, а касания — мимо
//    (github.com/coronalabs/corona/issues/982). Если форма окна совпала с единственным положением
//    приложения, сцену не спрашиваем. Не совпала — ответ прежний: бывает, что при запуске не
//    повёрнуто ещё и окно, и тогда сцена права. Только при UIRequiresFullScreen: без него окно
//    бывает любой формы, движок считает размеры верно, а подмена их испортила бы.
// 2. Ссылка, открытая при запущенном приложении, не доходит до Lua. Движок зовёт
//    application:openURL:options:, если делегат его знает, а событие applicationOpen шлёт только
//    из старого варианта метода. CoronaAppDelegate знает новый всегда — старый не зовётся никогда.
//    Как и в старом, ссылка, которую обработал делегат проекта (ответ YES), в Lua не идёт.

typedef BOOL (*IsUprightImp)(id, SEL);
typedef BOOL (*OpenUrlImp)(id, SEL, UIApplication*, NSURL*, NSDictionary*);

IsUprightImp g_IsUpright = NULL;
OpenUrlImp g_OpenUrl = NULL;
BOOL g_OnlyUpright = NO;                        // единственное положение приложения — вертикальное

BOOL IsUpright(id self, SEL cmd) {
	CGSize size = ((UIView*)self).bounds.size;
	return size.width != size.height && (size.height > size.width) == g_OnlyUpright ? g_OnlyUpright : g_IsUpright(self, cmd);
}

BOOL OpenUrl(id self, SEL cmd, UIApplication* app, NSURL* url, NSDictionary* options) {
	BOOL result = g_OpenUrl(self, cmd, app, url, options);
	id<CoronaRuntime> runtime = (id<CoronaRuntime>)app.delegate;
	lua_State* L = [(id)runtime respondsToSelector:@selector(L)] ? runtime.L : NULL;
	if (!result && L != NULL && url != nil) {
		CoronaLuaNewEvent(L, "system");
		lua_pushstring(L, "applicationOpen");
		lua_setfield(L, -2, "type");
		lua_pushstring(L, url.absoluteString.UTF8String);
		lua_setfield(L, -2, "url");
		lua_newtable(L);
		lua_setfield(L, -2, "commandLineArgs");
		CoronaLuaDispatchRuntimeEvent(L, 0);
	}
	return result;
}

// Положения из Info.plist: все горизонтальные или все вертикальные. Ключ — тот, по которому
// ограничивает поворот сам движок; для iPad система сама подставит вариант с «~ipad».
bool SingleOrientation(BOOL* upright) {
	NSArray* list = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CoronaViewSupportedInterfaceOrientations"];
	if (![list isKindOfClass:NSArray.class] || list.count == 0) {
		return false;
	}
	NSUInteger landscape = 0;
	for (id value in list) {
		landscape += [value isKindOfClass:NSString.class] && [value hasPrefix:@"UIInterfaceOrientationLandscape"];
	}
	*upright = landscape == 0;
	return landscape == 0 || landscape == list.count;
}

void InstallEngineFixes() {
	Method upright = class_getInstanceMethod(objc_getClass("CoronaView"), @selector(isUpright));
	if (upright != NULL && UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPad &&
	    [[NSBundle.mainBundle objectForInfoDictionaryKey:@"UIRequiresFullScreen"] boolValue] &&
	    SingleOrientation(&g_OnlyUpright)) {
		g_IsUpright = (IsUprightImp)method_setImplementation(upright, (IMP)IsUpright);
	}
	Method open = class_getInstanceMethod(objc_getClass("CoronaAppDelegate"), @selector(application:openURL:options:));
	if (open != NULL) {
		g_OpenUrl = (OpenUrlImp)method_setImplementation(open, (IMP)OpenUrl);
	}
}

} // namespace

@interface AudioGuardEngineFixes : NSObject
@end

@implementation AudioGuardEngineFixes
+ (void)load { InstallEngineFixes(); }
@end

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
