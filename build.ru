# -*- coding: utf-8 -*-
"""На GitHub Actions: python build.py  ->  dist/Нумератор изображений.exe"""
import os, sys, shutil, subprocess

try:
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")
except Exception:
    pass

os.chdir(os.path.dirname(os.path.abspath(__file__)))
print("1/3  pyinstaller + pillow ...")
subprocess.check_call([sys.executable, "-m", "pip", "install", "-q",
                       "--disable-pip-version-check", "--upgrade",
                       "pyinstaller>=6", "pillow>=10"])
print("2/3  Сборка ...")
subprocess.check_call([sys.executable, "-m", "PyInstaller",
                       "--onefile", "--windowed", "--clean", "--noconfirm",
                       "--name", "Numerator", "photo_renamer.py"])
src = os.path.join("dist", "Numerator.exe")
dst = os.path.join("dist", "Нумератор изображений.exe")
if os.path.exists(dst):
    os.remove(dst)
shutil.move(src, dst)
print("3/3  ГОТОВО:", os.path.abspath(dst))