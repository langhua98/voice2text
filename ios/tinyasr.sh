#!/bin/bash
# 准备手机识别用的 TinyASR（Telegram 出的离线语音识别，Apache 2.0）：
#   固定版本的源码编译成静态库 + 下载中文模型，放进 VoiceRemote/TinyASR/（不进仓库）
# 用法：bash ios/tinyasr.sh iphoneos | iphonesimulator | macosx   （要在 Mac 上，装了 Rust）
set -euo pipefail
COMMIT=c2e03f26442ab2e4b9e14c3919a85eede2f86d84          # 代码版本：升级时改这里，再跑一遍自测
MODEL_REV=0b8ad96c026b90e3d47e20fa2b3d7b0c87a68239       # 模型版本
ZH_SHA=533cd1ccf30fc6f4e0308dfa81f80f0323bacc51a927c1850a24e7a8e176bb59
VAD_SHA=4f4fd094f7d05a852d037c5c190c91fd2c0b87047f4f788da63ad7322e7fbc13

case "${1:-}" in
  iphoneos)        TARGET=aarch64-apple-ios;     export IPHONEOS_DEPLOYMENT_TARGET=16.2 ;;
  iphonesimulator) TARGET=aarch64-apple-ios-sim; export IPHONEOS_DEPLOYMENT_TARGET=16.2 ;;
  macosx)          TARGET=aarch64-apple-darwin ;;
  linux)           TARGET=x86_64-unknown-linux-gnu ;;
  *) echo "用法：tinyasr.sh iphoneos|iphonesimulator|macosx"; exit 1 ;;
esac

OUT="$(cd "$(dirname "$0")/VoiceRemote" && pwd)/TinyASR"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$OUT/include" "$OUT/lib/$1"

# 模型：下载、核对、解压（已经有了就不重复下）
get() {   # 文件名 校验码
  [ -f "$OUT/$1" ] && return
  curl -fsSL --retry 5 --retry-all-errors -m 300 -o "$TMP/$1.gz" \
    "https://huggingface.co/TelegramMessenger/TinyASR/resolve/$MODEL_REV/models/$1.gz"
  echo "$2  $TMP/$1.gz" | shasum -a 256 -c -
  gunzip -c "$TMP/$1.gz" > "$OUT/$1"
}
get zh.tzf $ZH_SHA
get silero_vad.onnx $VAD_SHA

# 源码：只取要用的两个文件夹（整个仓库带着 38 种语言的模型，有 1GB 多）
git init -q "$TMP/src"
cd "$TMP/src"
git remote add origin https://github.com/dkaraush/tinyasr.git
git sparse-checkout set src include
git fetch -q --depth 1 --filter=blob:none origin $COMMIT
git checkout -q FETCH_HEAD
rustup target add $TARGET
cargo build --release --features c-api --target $TARGET
cp include/tinyasr.h "$OUT/include/"
cp target/$TARGET/release/libtinyasr.a "$OUT/lib/$1/"
ls -la "$OUT" "$OUT/lib/$1"
