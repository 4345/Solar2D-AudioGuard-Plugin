"""Проверка плагина в симуляторе iOS на настоящем движке Solar2D — с подставленным отказом звука.

Использование (Mac, после ios/build.sh):
    python3 tools/zapusk_ios.py [--bez-sborki]

Собирает тестовое приложение (ios/App.xcodeproj, проект test/), ставит его в симулятор и запускает с
подменой AudioOutputUnitStart: пока есть файл-флаг, запуск вывода отвечает отказом 'what', как iOS при
неудачной автоблокировке. Уход с экрана — запуск «Настроек», возврат — повторный запуск приложения.
Сценарий идёт дважды: с защитой и без неё. Без защиты звук обязан пропасть навсегда — иначе проверка
ничего не доказывает.
"""
import json
import os
import subprocess
import sys
import tempfile
import time
from pathlib import Path

KOREN = Path(__file__).resolve().parent.parent
PAKET = "com.mycompany.App"
PODMENA = r"""
#include <AudioToolbox/AudioToolbox.h>
#include <stdlib.h>
#include <unistd.h>
static OSStatus start(AudioUnit u) {
    const char *flag = getenv("OTKAZ_FLAG");
    return flag && access(flag, F_OK) == 0 ? 'what' : AudioOutputUnitStart(u);
}
__attribute__((used)) static struct { const void *n, *s; } podmena[]
    __attribute__((section("__DATA,__interpose"))) = { { (const void *)start, (const void *)AudioOutputUnitStart } };
"""
provalov = 0


def xcrun(*a, **k):
    return subprocess.run(("xcrun",) + a, capture_output=True, text=True, **k)


def proverit(imya, horosho, dopolnenie=""):
    global provalov
    provalov += not horosho
    print("  %s %s%s" % ("ok  " if horosho else "FAIL", imya, "" if horosho else " -- " + str(dopolnenie)), flush=True)


class Prilozhenie:
    def __init__(self, udid, t, **okruzhenie):
        self.udid, self.flag = udid, t / "otkaz"
        self.flag.unlink(missing_ok=True)
        self.env = os.environ | {"SIMCTL_CHILD_DYLD_INSERT_LIBRARIES": str(t / "podmena.dylib"),
                                 "SIMCTL_CHILD_OTKAZ_FLAG": str(self.flag)}
        self.env |= {"SIMCTL_CHILD_" + k: v for k, v in okruzhenie.items()}
        xcrun("simctl", "terminate", udid, PAKET)
        self.otchet = Path(xcrun("simctl", "get_app_container", udid, PAKET, "data").stdout.strip(),
                           "Documents", "test_report.txt")
        self.otchet.unlink(missing_ok=True)
        self.na_ekran()
        self.zhdat(lambda s: sum("звук=1" in x for x in s) >= 2, 25)

    def na_ekran(self):
        r = xcrun("simctl", "launch", self.udid, PAKET, env=self.env)
        if r.returncode:
            sys.exit(r.stderr)

    def v_fon(self):
        xcrun("simctl", "launch", self.udid, "com.apple.Preferences")
        time.sleep(1.2)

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


def scenariy(udid, t, zashchita):
    print("=== %s" % ("с защитой" if zashchita else "без защиты (обратная проверка)"), flush=True)
    p = Prilozhenie(udid, t, **({} if zashchita else {"AUDIOGUARD_OFF": "1"}))
    proverit("звук есть, неверный слушатель отвергнут",
             p.zvuk(1.4) == [1, 1] and any("отвергнут" in x for x in p.stroki()), p.stroki()[-6:])
    p.v_fon()
    p.na_ekran()
    proverit("обычный уход и возврат — звук есть", p.zvuk() == [1, 1], p.stroki()[-4:])
    p.v_fon()
    p.flag.touch()
    p.na_ekran()
    proverit("iOS отказала — звука нет", p.zvuk() == [0, 0], p.stroki()[-4:])
    p.flag.unlink()
    zhdyom = [1, 1] if zashchita else [0, 0]
    proverit("отказ прошёл — " + ("звук вернулся сам" if zashchita else "звука всё равно нет"),
             p.zvuk(4) == zhdyom, p.stroki()[-6:])
    p.v_fon()
    p.na_ekran()
    proverit("следующий возврат — " + ("звук есть" if zashchita else "звука нет: нужен перезапуск"),
             p.zvuk() == zhdyom, p.stroki()[-4:])
    if zashchita:
        s = p.stroki()
        proverit("события: один отказ и одно восстановление",
                 sum("blocked attempts=1 error=what" in x for x in s) == 1 and
                 sum("событие audioGuard restored" in x for x in s) == 1, [x for x in s if "событие" in x])
        p.v_fon()
        p.flag.touch()
        p.na_ekran()
        time.sleep(0.4)
        p.v_fon()          # как при автоблокировке: отказ, и приложение тут же снова ушло
        p.flag.unlink()
        time.sleep(1)
        p.na_ekran()
        proverit("отказ и сразу уход, затем возврат — звук есть", p.zvuk() == [1, 1], p.stroki()[-6:])


def main():
    sdk = xcrun("--sdk", "iphonesimulator", "--show-sdk-path").stdout.strip()
    if "--bez-sborki" not in sys.argv:
        r = xcrun("xcodebuild", "-project", str(KOREN / "ios/App.xcodeproj"), "-target", "App", "-configuration", "Debug",
                  "-sdk", "iphonesimulator", "ARCHS=arm64", "PRODUCT_BUNDLE_IDENTIFIER=" + PAKET)
        if r.returncode:
            sys.exit("\n".join(x for x in r.stdout.splitlines() if "error" in x)[-3000:] or r.stdout[-3000:])
    spisok = [u for s in json.loads(xcrun("simctl", "list", "devices", "available", "-j").stdout)["devices"].values()
              for u in s if u["name"].startswith("iPhone")]
    vklyuchyon = [u for u in spisok if u["state"] == "Booted"]
    udid = (vklyuchyon or spisok)[-1]["udid"]
    if not vklyuchyon:
        xcrun("simctl", "boot", udid)
        xcrun("simctl", "bootstatus", udid)
    try:
        with tempfile.TemporaryDirectory() as t:
            t = Path(t).resolve()
            (t / "p.c").write_text(PODMENA)
            r = xcrun("clang", "-arch", "arm64", "-target", "arm64-apple-ios15.0-simulator", "-isysroot", sdk,
                      "-Wno-multichar", "-dynamiclib", "-o", str(t / "podmena.dylib"), str(t / "p.c"),
                      "-framework", "AudioToolbox")
            if r.returncode:
                sys.exit(r.stderr)
            r = xcrun("simctl", "install", udid, str(KOREN / "ios/build/Debug-iphonesimulator/App.app"))
            if r.returncode:
                sys.exit(r.stderr)
            scenariy(udid, t, False)
            scenariy(udid, t, True)
            xcrun("simctl", "terminate", udid, PAKET)
    finally:
        if not vklyuchyon:
            xcrun("simctl", "shutdown", udid)
    print("ИТОГ: " + ("все проверки пройдены" if not provalov else "ПРОВАЛОВ: %d" % provalov))
    sys.exit(1 if provalov else 0)


if __name__ == "__main__":
    main()
