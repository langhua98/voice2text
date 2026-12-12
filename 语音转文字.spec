# -*- mode: python ; coding: utf-8 -*-
from PyInstaller.utils.hooks import collect_dynamic_libs

binaries = []
binaries += collect_dynamic_libs('sherpa_onnx')
binaries += collect_dynamic_libs('sounddevice')


a = Analysis(
    ['voice2text.py'],
    pathex=[],
    binaries=binaries,
    datas=[('models', 'models'), ('ui.html', '.'), ('overlay.html', '.'), ('icon.ico', '.')],  # overlay.html 是说话时的悬浮条
    hiddenimports=['segno'],  # 生成手机扫的二维码
    hookspath=[],
    hooksconfig={},
    runtime_hooks=[],
    excludes=['tkinter'],
    noarchive=False,
    optimize=0,
)
pyz = PYZ(a.pure)

exe = EXE(
    pyz,
    a.scripts,
    [],
    exclude_binaries=True,
    name='语音转文字',
    debug=False,
    bootloader_ignore_signals=False,
    strip=False,
    upx=True,
    console=False,
    icon='icon.ico',
    disable_windowed_traceback=False,
    argv_emulation=False,
    target_arch=None,
    codesign_identity=None,
    entitlements_file=None,
)
coll = COLLECT(
    exe,
    a.binaries,
    a.datas,
    strip=False,
    upx=True,
    upx_exclude=[],
    name='语音转文字',
)
