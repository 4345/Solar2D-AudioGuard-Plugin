"""Проверка плагина в симуляторе iOS на настоящем движке Solar2D — с подставленным отказом звука.

Использование (Mac, после ios/build.sh):
    python3 tools/zapusk_ios.py [--bez-sborki]

Собирает тестовое приложение (ios/App.xcodeproj, проект test/), ставит его в симулятор и запускает с
подменой AudioOutputUnitStart. Подмена умеет два вида отказа:
  - постоянный: пока есть файл-флаг, запуск вывода отвечает 'what';
  - блокировку экрана, как она идёт на телефоне (снято с iPhone 15 Pro): уход, через 50 мс ложный
    возврат, ещё через 60 мс снова уход. Фоновому приложению iOS запускать звук не даёт, а в фон оно
    попадает прямо во время ложного возврата: до запуска звука (вид «fon») или сразу после первого
    запуска — тогда тот длится полсекунды, а следующий уже отказ (вид «srazu_posle»).
Уход с экрана — запуск «Настроек», возврат — повторный запуск приложения. Сценарий идёт с защитой и
без неё, одновременно в двух симуляторах. Без защиты звук обязан пропасть навсегда — иначе проверка
ничего не доказывает.
"""
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

KOREN = Path(__file__).resolve().parent.parent
PAKET = "com.mycompany.App"
PODMENA = r"""
#import <AudioToolbox/AudioToolbox.h>
#import <UIKit/UIKit.h>
#include <stdlib.h>
#include <unistd.h>
static volatile int v_fone, otkazat_posle_zapuska;
static OSStatus start(AudioUnit u) {
    const char *flag = getenv("OTKAZ_FLAG");
    if (v_fone || (flag && access(flag, F_OK) == 0)) return 'what';
    if (otkazat_posle_zapuska) {   // ушли в фон во время запуска: система держит вызов, пока глушит звук
        otkazat_posle_zapuska = 0;
        OSStatus otvet = AudioOutputUnitStart(u);
        usleep(550000);
        v_fone = 1;
        AudioOutputUnitStop(u);
        return otvet;
    }
    return AudioOutputUnitStart(u);
}
__attribute__((used)) static struct { const void *n, *s; } podmena[]
    __attribute__((section("__DATA,__interpose"))) = { { (const void *)start, (const void *)AudioOutputUnitStart } };

static void posle(double s, dispatch_block_t b) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(s * NSEC_PER_SEC)), dispatch_get_main_queue(), b);
}
static void na_ekrane(BOOL da) {
    UIApplication *a = UIApplication.sharedApplication;
    if (da) [a.delegate applicationDidBecomeActive:a]; else [a.delegate applicationWillResignActive:a];
    [NSNotificationCenter.defaultCenter postNotificationName:da ? UIApplicationDidBecomeActiveNotification
                                                               : UIApplicationWillResignActiveNotification object:a];
}
static void blokirovka(BOOL srazu_posle) {
    na_ekrane(NO);
    posle(0.05, ^{
        if (srazu_posle) otkazat_posle_zapuska = 1; else v_fone = 1;
        posle(0.06, ^{
            na_ekrane(NO);
            otkazat_posle_zapuska = 0;
            v_fone = 1;
            posle(1.2, ^{ v_fone = 0; na_ekrane(YES); });
        });
        na_ekrane(YES);
    });
}
static void sledit(void) {
    NSString *put = @(getenv("BLOK_FLAG") ?: "");
    NSString *vid = [NSString stringWithContentsOfFile:put encoding:NSUTF8StringEncoding error:nil];
    if (vid.length) {
        [NSFileManager.defaultManager removeItemAtPath:put error:nil];
        blokirovka([vid hasPrefix:@"srazu_posle"]);
    }
    posle(0.05, ^{ sledit(); });
}
__attribute__((constructor)) static void nachat(void) { posle(1, ^{ sledit(); }); }
"""


def xcrun(*a, **k):
    return subprocess.run(("xcrun",) + a, capture_output=True, text=True, **k)


class Otchet:
    """Итоги одного сценария: сценарии идут одновременно, печатаются по очереди."""

    def __init__(self, imya):
        self.stroki, self.provalov = ["=== " + imya], 0

    def proverit(self, imya, horosho, dopolnenie=""):
        self.provalov += not horosho
        self.stroki.append("  %s %s%s" % ("ok  " if horosho else "FAIL", imya, "" if horosho else " -- " + str(dopolnenie)))


class Prilozhenie:
    def __init__(self, udid, t, **okruzhenie):
        self.udid, self.flag, self.blok = udid, t / ("otkaz_" + udid), t / ("blok_" + udid)
        self.flag.unlink(missing_ok=True)
        self.env = os.environ | {"SIMCTL_CHILD_DYLD_INSERT_LIBRARIES": str(t / "podmena.dylib"),
                                 "SIMCTL_CHILD_OTKAZ_FLAG": str(self.flag),
                                 "SIMCTL_CHILD_BLOK_FLAG": str(self.blok)}
        self.env |= {"SIMCTL_CHILD_" + k: v for k, v in okruzhenie.items()}
        xcrun("simctl", "terminate", udid, PAKET)
        self.otchet = Path(xcrun("simctl", "get_app_container", udid, PAKET, "data").stdout.strip(),
                           "Documents", "test_report.txt")
        self.otchet.unlink(missing_ok=True)
        self.na_ekran()
        # Только что включённый симулятор первые секунды загружает Mac так, что звук заикается без
        # всяких отказов: сценарий начинаем, когда он пять секунд подряд идёт ровно.
        self.zhdat(lambda s: ["звук=1" in x for x in s if "звук=" in x][-10:] == [True] * 10, 60)

    def na_ekran(self):
        r = xcrun("simctl", "launch", self.udid, PAKET, env=self.env)
        if r.returncode:
            sys.exit(r.stderr)

    def v_fon(self):
        xcrun("simctl", "launch", self.udid, "com.apple.Preferences")
        time.sleep(1.2)

    def blokirovka(self, vid):
        """Погасить экран и через 1,2 с вернуться; ждёт, пока приложение снова на экране."""
        bylo = len(self.stroki())
        novyy = self.blok.with_suffix(".novyy")     # готовый файл — одним действием: подмена его уже ждёт
        novyy.write_text(vid)
        novyy.replace(self.blok)
        self.zhdat(lambda s: sum("applicationResume" in x for x in s[bylo:]) >= 2, 5)
        time.sleep(0.6)

    def stroki(self):
        return self.otchet.read_text(encoding="utf-8").splitlines() if self.otchet.exists() else []

    def zhdat(self, uslovie, sekund):
        do = time.time() + sekund
        while time.time() < do and not uslovie(self.stroki()):
            time.sleep(0.2)
        return uslovie(self.stroki())

    def zvuk(self, sekund=2.6):
        """Последние итоги за это время: 1 — звук доигрывает, 0 — нет."""
        bylo = len(self.stroki())
        time.sleep(sekund)
        novye = [x for x in self.stroki()[bylo:] if "звук=" in x]
        return [int("звук=1" in x) for x in novye[-2:]]


def scenariy(udid, t, zashchita, vid_blokirovki):
    o = Otchet("с защитой" if zashchita else "без защиты (обратная проверка), блокировка «%s»" % vid_blokirovki)
    p = Prilozhenie(udid, t, **({} if zashchita else {"AUDIOGUARD_OFF": "1"}))
    o.proverit("звук есть, неверный слушатель отвергнут",
               p.zvuk(1.4) == [1, 1] and any("отвергнут" in x for x in p.stroki()), p.stroki()[-6:])
    p.v_fon()
    p.na_ekran()
    o.proverit("обычный уход и возврат — звук есть", p.zvuk() == [1, 1], p.stroki()[-4:])
    s = p.stroki()
    o.proverit("звук, загруженный сразу после возврата, — без ошибок Lua и потом доигрывает",
               sum("сразу: загрузка true userdata, проигрывание true" in x for x in s) == sum("Resume" in x for x in s) and
               "загруженный сразу доиграл: true" in s, [x for x in s if "сразу" in x or "позже" in x][-4:])
    if not zashchita:
        p.blokirovka(vid_blokirovki)
        o.proverit("экран погас — звук пропал", p.zvuk() == [0, 0], p.stroki()[-4:])
        p.v_fon()
        p.na_ekran()
        o.proverit("следующий возврат — звука нет: нужен перезапуск", p.zvuk() == [0, 0], p.stroki()[-4:])
        return o
    for vid in ("fon", "srazu_posle", "fon"):
        p.blokirovka(vid)
        o.proverit("экран погас, вид «%s» — звук есть, отказов не было" % vid,
                   p.zvuk(1.6) == [1, 1] and "failures=0" in p.stroki()[-1], p.stroki()[-6:])
    p.v_fon()
    p.flag.touch()
    p.na_ekran()
    o.proverit("iOS отказала — звука нет", p.zvuk() == [0, 0], p.stroki()[-4:])
    p.flag.unlink()
    o.proverit("отказ прошёл — звук вернулся сам", p.zvuk(4) == [1, 1], p.stroki()[-6:])
    p.v_fon()
    p.na_ekran()
    o.proverit("следующий возврат — звук есть", p.zvuk() == [1, 1], p.stroki()[-4:])
    s = p.stroki()
    o.proverit("события: один отказ и одно восстановление",
               sum("blocked attempts=1 error=what" in x for x in s) == 1 and
               sum("событие audioGuard restored" in x for x in s) == 1, [x for x in s if "событие" in x])
    p.v_fon()
    p.flag.touch()
    p.na_ekran()
    time.sleep(0.8)
    p.v_fon()          # отказ, и приложение тут же снова ушло
    p.flag.unlink()
    time.sleep(1)
    p.na_ekran()
    o.proverit("отказ и сразу уход, затем возврат — звук есть", p.zvuk() == [1, 1], p.stroki()[-6:])
    return o


def main():
    sdk = xcrun("--sdk", "iphonesimulator", "--show-sdk-path").stdout.strip()
    if "--bez-sborki" not in sys.argv:
        # Поверх прежней сборки Xcode пишет Info.plist последним — без ключей из build.settings
        for staroe in ("Debug-iphonesimulator/App.app", "App.build"):
            shutil.rmtree(KOREN / "ios/build" / staroe, ignore_errors=True)
        r = xcrun("xcodebuild", "-project", str(KOREN / "ios/App.xcodeproj"), "-target", "App", "-configuration", "Debug",
                  "-sdk", "iphonesimulator", "ARCHS=arm64", "PRODUCT_BUNDLE_IDENTIFIER=" + PAKET)
        if r.returncode:
            sys.exit("\n".join(x for x in r.stdout.splitlines() if "error" in x)[-3000:] or r.stdout[-3000:])
    # Сценарии повторяют журнал телефона с iOS 26. Уже включённые симуляторы не берём: ими может
    # пользоваться кто-то другой.
    spisok = [u for sistema, s in json.loads(xcrun("simctl", "list", "devices", "available", "-j").stdout)["devices"].items()
              for u in s if int(re.search(r"iOS-(\d+)|$", sistema)[1] or 99) < 27
              and u["name"].startswith("iPhone") and u["state"] == "Shutdown"]
    if len(spisok) < 2:
        sys.exit("нужны два выключенных симулятора iPhone с iOS до 27: сценарии идут одновременно")
    ustroystva = spisok[-2:]
    provalov = 0
    with tempfile.TemporaryDirectory() as t, ThreadPoolExecutor(2) as potoki:
        t = Path(t).resolve()
        (t / "p.m").write_text(PODMENA)
        r = xcrun("clang", "-arch", "arm64", "-target", "arm64-apple-ios15.0-simulator", "-isysroot", sdk,
                  "-Wno-multichar", "-fobjc-arc", "-dynamiclib", "-o", str(t / "podmena.dylib"), str(t / "p.m"),
                  "-framework", "AudioToolbox", "-framework", "UIKit", "-framework", "Foundation")
        if r.returncode:
            sys.exit(r.stderr)

        def na_ustroystve(u, *scenarii):
            try:
                r = xcrun("simctl", "install", u["udid"], str(KOREN / "ios/build/Debug-iphonesimulator/App.app"))
                if r.returncode:
                    raise RuntimeError(r.stderr)
                return [scenariy(u["udid"], t, *s) for s in scenarii]
            finally:
                xcrun("simctl", "shutdown", u["udid"])

        for u in ustroystva:        # сначала загрузить оба: загрузка соседа мешает звуку идущего сценария
            xcrun("simctl", "boot", u["udid"])
        for u in ustroystva:
            xcrun("simctl", "bootstatus", u["udid"])
        for itog in [potoki.submit(na_ustroystve, ustroystva[0], (True, "")),
                     potoki.submit(na_ustroystve, ustroystva[1], (False, "fon"))]:
            for o in itog.result():
                print("\n".join(o.stroki), flush=True)
                provalov += o.provalov
    print("ИТОГ: " + ("все проверки пройдены" if not provalov else "ПРОВАЛОВ: %d" % provalov))
    sys.exit(1 if provalov else 0)


if __name__ == "__main__":
    main()
