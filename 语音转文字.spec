# -*- mode: python ; coding: utf-8 -*-
from PyInstaller.utils.hooks import collect_data_files, collect_dynamic_libs
import version
print("打包版本:", version.write_frozen())   # 版本号 = 代码提交次数，写进 _version.py 一起打包

binaries = []
binaries += collect_dynamic_libs('sherpa_onnx')
binaries += collect_dynamic_libs('sounddevice')
binaries += collect_dynamic_libs('onnxruntime')   # MacBERT 纠错


a = Analysis(
    ['voice2text.py'],
    pathex=[],
    binaries=binaries,
    datas=[('models', 'models'), ('ui.html', '.'), ('icon.ico', '.')] + collect_data_files('pypinyin'),
    hiddenimports=['segno', '_version', 'onnxruntime', 'pypinyin'],  # segno 生成手机扫的二维码；_version 是版本号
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
