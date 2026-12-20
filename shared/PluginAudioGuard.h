// ----------------------------------------------------------------------------
//
// PluginAudioGuard.h
//
// ----------------------------------------------------------------------------

#ifndef _PluginAudioGuard_H__
#define _PluginAudioGuard_H__

#include <CoronaLua.h>
#include <CoronaMacros.h>

// Экспортируемая функция инициализации библиотеки Lua для Corona/Solar2D.
// Имя соответствует вызову require "plugin.audioguard"
CORONA_EXPORT int luaopen_plugin_audioguard( lua_State *L );

#endif // _PluginAudioGuard_H__
