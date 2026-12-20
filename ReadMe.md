# Плагин Solar2D `plugin.audioguard`

Плагин для [Solar2D](https://solar2d.com), только iOS. Не даёт звуку приложения пропасть
до перезапуска, если iOS один раз отказала в его запуске.

## Что лечится

Когда приложение возвращается на экран, Solar2D отдаёт OpenAL его контекст, и OpenAL
запускает вывод звука. Изредка iOS в этот миг отказывает. Чаще всего так бывает при
автоблокировке: система за доли секунды забирает у приложения фокус, возвращает и снова
забирает. В журнале устройства остаётся строка:

```
AURemoteIO.cpp:1681  AUIOClient_StartIO failed (2003329396)
```

После такого отказа OpenAL больше не пробует запустить вывод: звука нет, пока приложение не
перезапустят. Следующие уходы и возвраты не помогают.

С плагином OpenAL получает контекст только после пробы — короткого беззвучного вывода. Проба
не удалась — плагин повторяет её, пока приложение на экране, и звук возвращается сам.

## 🛠 Подключение

В `build.settings`:

```lua
plugins =
{
	["plugin.audioguard"] =
	{
		publisherId = "ovh.azi",
		supportedPlatforms =
		{
			iphone = { url = "https://raw.githubusercontent.com/4345/Solar2D-AudioGuard-Plugin/main/plugins/iphone/data.tgz" },
			["iphone-sim"] = { url = "https://raw.githubusercontent.com/4345/Solar2D-AudioGuard-Plugin/main/plugins/iphone-sim/data.tgz" },
		},
	},
},
```

В `main.lua`, до первого ухода приложения с экрана:

```lua
if system.getInfo( "platformName" ) == "iPhone OS" then
	local audioguard = require( "plugin.audioguard" )
	audioguard.start()
end
```

Больше ничего не нужно. На других платформах плагина нет — `require` только на iOS.

## 💻 Lua API

| функция | что делает |
| :--- | :--- |
| `start( [listener] )` | включает защиту; `true` либо `nil, сообщение`, если движок устроен иначе |
| `stop()` | выключает защиту |
| `state()` | таблица: `enabled`, `blocked` (звук сейчас не запускается), `failures` (отказов всего), `restored` (восстановлений), `lastError` |
| `version()` | версия нативной части |

Слушатель получает событие `audioGuard`:

| поле | значение |
| :--- | :--- |
| `phase` | `"blocked"` — iOS отказала, идут повторы; `"restored"` — звук запустился |
| `attempts` | сколько было отказов подряд |
| `error` | код отказа, например `"what"` (только у `blocked`) |
| `ms` | сколько миллисекунд звука не было (только у `restored`) |

## Ограничения

- Плагин опирается на внутренний класс движка `Rtt_IPhoneAudioSessionManagerImplementation`.
  Проверен на Solar2D 2026.3740. Если в другой версии класса или его методов нет, `start`
  вернёт `nil` и сообщение, а звук будет работать как без плагина.
- Защита действует при возврате приложения на экран и после прерывания (звонок). Отказ при
  самом первом запуске звука она не исправляет.

## Сборка и проверка (Mac, Xcode)

```bash
cd ios && ./build.sh && cd ..
python3 tools/zapusk_ios.py
python3 tools/sobrat_arhivy.py
python3 tools/proverit_binarniki.py
```

`zapusk_ios.py` запускает тестовое приложение на настоящем движке в симуляторе и подставляет
отказ запуска звука. Сценарий идёт с защитой и без неё: без защиты звук обязан пропасть
насовсем.

После правки `shared/plugin_audioguard.lua` — `python3 tools/obnovit_baitkod_lua.py`.

## Лицензия

MIT, см. [LICENSE](LICENSE).
