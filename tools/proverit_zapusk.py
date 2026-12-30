"""Проверка исправлений запуска на настоящем движке: форма экрана на iPad и ссылка в Lua.

Использование (Mac, после ios/build.sh и tools/zapusk_ios.py — он собирает тестовое приложение):
    python3 tools/proverit_zapusk.py

Тестовое приложение только горизонтальное, а симулятор iPad после включения стоит вертикально — это и
есть условие дефекта. Нужен выключенный iPad с iOS 27 или новее. Ссылку подаёт подставленная
библиотека тем же вызовом, что и движок из scene:openURLContexts: (simctl openurl в первый раз
показывает вопрос, на который некому ответить). Дальше — обратная проверка: та же библиотека не даёт
плагину подменить методы, и оба дефекта обязаны проявиться. Третий запуск — без UIRequiresFullScreen:
там система оставляет окно вертикальным, движок прав, и исправление не должно мешать.
"""
import json
import os
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

KOREN = Path(__file__).resolve().parent.parent
PAKET = "com.mycompany.App"
SSYLKA = "audioguard-test:///abc123"
PODMENA = r"""
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#include <stdlib.h>
static IMP podmenit(Method m, IMP f) {
    SEL s = method_getName(m);
    BOOL nasha = s == @selector(application:openURL:options:) || s == NSSelectorFromString(@"isUpright");
    return nasha && getenv("BEZ_ISPRAVLENIY") ? method_getImplementation(m) : method_setImplementation(m, f);
}
__attribute__((used)) static struct { const void *n, *s; } podmena[]
    __attribute__((section("__DATA,__interpose"))) = { { (const void *)podmenit, (const void *)method_setImplementation } };
__attribute__((constructor)) static void nachat(void) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        UIApplication *a = UIApplication.sharedApplication;
        [a.delegate application:a openURL:[NSURL URLWithString:@"%s"] options:@{}];
    });
}
""" % SSYLKA


def xcrun(*a, **k):
    return subprocess.run(("xcrun",) + a, capture_output=True, text=True, **k)


def zapustit(udid, biblioteka, **okruzhenie):
    """Строки отчёта тестового приложения за первые секунды."""
    xcrun("simctl", "terminate", udid, PAKET)
    otchet = Path(xcrun("simctl", "get_app_container", udid, PAKET, "data").stdout.strip(), "Documents", "test_report.txt")
    otchet.unlink(missing_ok=True)
    env = os.environ | {"SIMCTL_CHILD_DYLD_INSERT_LIBRARIES": str(biblioteka)}
    r = xcrun("simctl", "launch", udid, PAKET, env=env | {"SIMCTL_CHILD_" + k: v for k, v in okruzhenie.items()})
    if r.returncode:
        sys.exit(r.stderr)
    do = time.time() + 40
    while time.time() < do and not (otchet.exists() and otchet.read_text(encoding="utf-8").count("звук=") >= 14):
        time.sleep(0.3)
    return otchet.read_text(encoding="utf-8").splitlines() if otchet.exists() else []


def main():
    prilozhenie = KOREN / "ios/build/Debug-iphonesimulator/App.app"
    if not prilozhenie.exists():
        sys.exit("нет тестового приложения: сначала python3 tools/zapusk_ios.py")
    plist = plistlib.loads((prilozhenie / "Info.plist").read_bytes())
    net = [k for k in ("UIApplicationSceneManifest", "CoronaViewSupportedInterfaceOrientations") if k not in plist]
    if net:
        sys.exit("в Info.plist нет ключей из build.settings (%s): соберите заново, python3 tools/zapusk_ios.py" % ", ".join(net))
    spisok = [u["udid"] for sistema, s in json.loads(xcrun("simctl", "list", "devices", "available", "-j").stdout)["devices"].items()
              for u in s if int(re.search(r"iOS-(\d+)|$", sistema)[1] or 0) >= 27
              and u["name"].startswith("iPad") and u["state"] == "Shutdown"]
    if not spisok:
        sys.exit("нужен выключенный симулятор iPad с iOS 27 или новее")
    udid, provalov = spisok[-1], 0
    with tempfile.TemporaryDirectory() as t:
        t = Path(t).resolve()
        (t / "p.m").write_text(PODMENA)
        sdk = xcrun("--sdk", "iphonesimulator", "--show-sdk-path").stdout.strip()
        r = xcrun("clang", "-arch", "arm64", "-target", "arm64-apple-ios15.0-simulator", "-isysroot", sdk, "-fobjc-arc",
                  "-dynamiclib", "-o", str(t / "p.dylib"), str(t / "p.m"), "-framework", "UIKit", "-framework", "Foundation")
        if r.returncode:
            sys.exit(r.stderr)
        xcrun("simctl", "boot", udid)
        try:
            xcrun("simctl", "bootstatus", udid)
            for imya, ves_ekran, ispravleno, okruzhenie in (
                    ("с исправлениями", True, True, {}),
                    ("без них (обратная проверка)", True, False, {"BEZ_ISPRAVLENIY": "1"}),
                    ("с исправлениями, без UIRequiresFullScreen", False, True, {})):
                kopiya = t / "App.app"
                shutil.rmtree(kopiya, ignore_errors=True)
                shutil.copytree(prilozhenie, kopiya, symlinks=True)
                xcrun("plutil", "-replace", "UIRequiresFullScreen", "-bool", "YES" if ves_ekran else "NO", str(kopiya / "Info.plist"))
                xcrun("codesign", "-f", "-s", "-", str(kopiya))
                r = xcrun("simctl", "install", udid, str(kopiya))
                if r.returncode:
                    sys.exit(r.stderr)
                s = zapustit(udid, t / "p.dylib", **okruzhenie)
                ekrany = [tuple(map(int, x.split()[1].split("x"))) for x in s if x.startswith("экран ")]
                ssylok = sum(x == "система applicationOpen " + SSYLKA + " table" for x in s)
                print("=== " + imya)
                # Без отчёта обратная проверка приняла бы упавшее приложение за дефект
                if len(ekrany) < 2 or not any("звук=" in x for x in s):
                    provalov += 1
                    print("  FAIL приложение не отработало, строк отчёта: %d" % len(s))
                    continue
                ekran = ekrany[-1]      # после всей вёрстки, а не только при запуске
                # У настоящего iPad стороны относятся не больше чем 1,6 к 1
                malaya, bolshaya = ekran if not ves_ekran else ekran[::-1]
                for chto, horosho in (("экран %s, пропорции iPad: %dx%d" % (
                                           ("горизонтальный" if ves_ekran else "вертикальный, как окно",) + ekran),
                                       malaya < bolshaya < malaya * 1.6),
                                      ("ссылка дошла до Lua один раз: %d" % ssylok, ssylok == 1)):
                    provalov += horosho != ispravleno
                    print("  %s %s" % ("ok  " if horosho == ispravleno else "FAIL", chto if ispravleno else "дефект виден — " + chto))
        finally:
            xcrun("simctl", "shutdown", udid)
    print("ИТОГ: " + ("все проверки пройдены" if not provalov else "ПРОВАЛОВ: %d" % provalov))
    sys.exit(1 if provalov else 0)


if __name__ == "__main__":
    main()
