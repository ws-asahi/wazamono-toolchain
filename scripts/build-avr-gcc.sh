#!/usr/bin/env bash
# build-avr-gcc.sh — binutils → gcc → avr-libc を所定バージョンでビルドする。
#
# 使い方:
#   scripts/build-avr-gcc.sh native          # 実行ホスト向けネイティブビルド
#   scripts/build-avr-gcc.sh mingw-x64       # Linux上でWindows x64向けカナディアンクロス
#                                            # (事前に native が同一マシンで完了していること)
#   scripts/build-avr-gcc.sh android-arm64   # Linux上でAndroid arm64向けカナディアンクロス
#                                            # (ANDROID_NDK_HOME が必要。native は同上)
#
# native は Linux と macOS (Intel / Apple Silicon) の両方で動く。macOS 固有の
# 配慮(Bash 3.2、libzstd 非依存、デプロイメントターゲット、strip/署名)は
# 下の IS_DARWIN 分岐に集約してあり、Linux/mingw の生成物には影響しない。
# Android 固有の配慮も同様に android-arm64 の分岐に集約してある。
#
# configureフラグは ZakKemble/avr-gcc-build の既知動作構成に準拠。
# 特に --enable-plugin は必須（欠けると liblto_plugin が生成されず、
# -fno-fat-lto-objects が使えない = Arduinoコアのビルドが通らない）。
# 同理由で LDFLAGS=-static は使用禁止（プラグインの動的ロードと非両立）。
set -euo pipefail
cd "$(dirname "$0")/.."
source versions.env

MODE=${1:?usage: build-avr-gcc.sh <native|mingw-x64|android-arm64>}
ROOT=$PWD
DL=$ROOT/build/dl
SRC=$ROOT/build/src
NPROC=$(nproc 2>/dev/null || sysctl -n hw.ncpu)

# ---------- host OS detection ----------
IS_DARWIN=0
[ "$(uname -s)" = Darwin ] && IS_DARWIN=1

if [ "$IS_DARWIN" = 1 ]; then
  # 配布バイナリが「ビルドしたランナーの macOS 以上」でしか起動しなくなるのを
  # 防ぐ。clang は環境変数 MACOSX_DEPLOYMENT_TARGET を全コンパイル/リンクで
  # 尊重する。x86_64 は Rosetta 2 でも使われるので下限を広めに取る。
  case "$(uname -m)" in
    arm64)  : "${MACOSX_DEPLOYMENT_TARGET:=11.0}" ;;
    *)      : "${MACOSX_DEPLOYMENT_TARGET:=10.15}" ;;
  esac
  export MACOSX_DEPLOYMENT_TARGET
  echo ">> Darwin host ($(uname -m)), MACOSX_DEPLOYMENT_TARGET=$MACOSX_DEPLOYMENT_TARGET"
fi

# sha256 検証: Linux は sha256sum、macOS 標準環境は shasum しか無い
sha256_check() { # sha256_check <SHA256> <file>
  if command -v sha256sum >/dev/null 2>&1; then
    echo "$1  $2" | sha256sum -c - >/dev/null
  else
    echo "$1  $2" | shasum -a 256 -c - >/dev/null
  fi
}

case $MODE in
  native)
    HOST_TRIPLET=""                               # configureに--hostを渡さない
    PREFIX=$ROOT/build/prefix-native
    ;;
  mingw-x64)
    HOST_TRIPLET=x86_64-w64-mingw32
    PREFIX=$ROOT/build/prefix-mingw-x64
    NATIVE_PREFIX=$ROOT/build/prefix-native
    [ -x "$NATIVE_PREFIX/bin/avr-gcc" ] || { echo "ERROR: run 'native' first (needs same-version avr-gcc on build host)"; exit 1; }
    export PATH=$NATIVE_PREFIX/bin:$PATH
    ;;
  android-arm64)
    HOST_TRIPLET=aarch64-linux-android
    PREFIX=$ROOT/build/prefix-android-arm64
    NATIVE_PREFIX=$ROOT/build/prefix-native
    [ -x "$NATIVE_PREFIX/bin/avr-gcc" ] || { echo "ERROR: run 'native' first (needs same-version avr-gcc on build host)"; exit 1; }
    export PATH=$NATIVE_PREFIX/bin:$PATH
    : "${ANDROID_API:=24}"                        # 対応下限: Android 7.0
    NDK_BIN=${ANDROID_NDK_HOME:?android-arm64 needs ANDROID_NDK_HOME}/toolchains/llvm/prebuilt/linux-x86_64/bin
    export CC=$NDK_BIN/${HOST_TRIPLET}${ANDROID_API}-clang
    export CXX=$CC++
    [ -x "$CC" ] || { echo "ERROR: $CC not found"; exit 1; }
    export AR=$NDK_BIN/llvm-ar RANLIB=$NDK_BIN/llvm-ranlib NM=$NDK_BIN/llvm-nm
    export LD=$NDK_BIN/ld.lld STRIP=$NDK_BIN/llvm-strip
    export OBJDUMP=$NDK_BIN/llvm-objdump OBJCOPY=$NDK_BIN/llvm-objcopy READELF=$NDK_BIN/llvm-readelf
    # bionic は pthread / rt を libc に含み、単独のライブラリを持たない。
    # -lpthread / -lrt を渡す configure・Makefile のために空のアーカイブを置く。
    ANDROID_STUBS=$ROOT/build/android-stubs
    mkdir -p "$ANDROID_STUBS"
    for l in pthread rt; do rm -f "$ANDROID_STUBS/lib$l.a"; "$AR" rcs "$ANDROID_STUBS/lib$l.a"; done
    # libc++ は静的リンク(libc++_shared.so の同梱を不要にする)。
    # max-page-size は 16KB ページの端末(Android 15 以降)で必須。
    export LDFLAGS="-static-libstdc++ -Wl,-z,max-page-size=16384 -L$ANDROID_STUBS"
    # ビルドマシンのライブラリ(libzstd など)を pkg-config が拾うのを防ぐ
    export PKG_CONFIG_LIBDIR=/nonexistent
    ;;
  *) echo "unknown mode: $MODE"; exit 1;;
esac
mkdir -p "$DL" "$SRC" "$PREFIX"

# ---------- fetch & verify ----------
fetch() { # fetch <URL> <SHA256>
  local url=$1 sum=$2 f=$DL/$(basename "$1")
  [ -f "$f" ] || curl -fL --retry 3 -o "$f" "$url"
  if [ -n "$sum" ]; then
    sha256_check "$sum" "$f" || { echo "CHECKSUM MISMATCH: $url"; exit 1; }
  else
    echo "WARNING: no pinned checksum for $url (run scripts/update-pins.sh)"
  fi
}
fetch "$BINUTILS_URL" "$BINUTILS_SHA256"
fetch "$GCC_URL"      "$GCC_SHA256"
fetch "$AVR_LIBC_URL" "$AVR_LIBC_SHA256"

extract_once() { # extract_once <tarball> <dirname>
  [ -d "$SRC/$2" ] || tar -xf "$DL/$1" -C "$SRC"
}
extract_once "binutils-${BINUTILS_VERSION}.tar.xz"  "binutils-${BINUTILS_VERSION}"
extract_once "gcc-${GCC_VERSION}.tar.xz"            "gcc-${GCC_VERSION}"
extract_once "avr-libc-${AVR_LIBC_VERSION}.tar.bz2" "avr-libc-${AVR_LIBC_VERSION}"

# gmp/mpfr/mpc をgccソースツリー内に取得（in-treeビルド、カナディアンクロスでも
# host向けに自動でビルドされる）
if [ ! -d "$SRC/gcc-${GCC_VERSION}/gmp" ]; then
  ( cd "$SRC/gcc-${GCC_VERSION}" && ./contrib/download_prerequisites )
fi

# binutilsパッチ適用（patches/binutils/*.patch があれば）
# 0001: bfdio.c マルチバイトパスのセパレータ変換バグ修正（日本語prefix対応に必須）
if compgen -G "patches/binutils/*.patch" > /dev/null; then
  for p in patches/binutils/*.patch; do
    echo ">> applying $p"
    patch -d "$SRC/binutils-${BINUTILS_VERSION}" -p1 -N < "$p" || true
  done
fi

# avr-libcパッチ適用（patches/avr-libc/*.patch があれば。現在は空）
if compgen -G "patches/avr-libc/*.patch" > /dev/null; then
  for p in patches/avr-libc/*.patch; do
    echo ">> applying $p"
    patch -d "$SRC/avr-libc-${AVR_LIBC_VERSION}" -p1 -N < "$p" || true
  done
fi

# ---------- configure args (ZakKemble準拠) ----------
HOST_ARG=()
[ -n "$HOST_TRIPLET" ] && HOST_ARG=(--host="$HOST_TRIPLET")

OPTS_BINUTILS=(
  --target=avr
  --disable-nls
  --disable-werror
)
# macOS: binutils は pkg-config 経由で Homebrew の libzstd を自動検出し、
# avr-as/avr-ld が /opt/homebrew (or /usr/local) の libzstd.1.dylib に動的
# 依存してしまう。Homebrew の無い Mac で起動不能になるので明示的に切る。
# (gcc 側は元々 --without-zstd 指定済み)
[ "$IS_DARWIN" = 1 ] && OPTS_BINUTILS+=(--without-zstd)

OPTS_GCC=(
  --target=avr
  --enable-languages=c,c++
  --disable-nls
  --disable-libssp
  --disable-libada
  --with-dwarf2
  --disable-shared
  --enable-static
  --enable-mingw-wildcard
  --enable-plugin
  --with-gnu-as
  --with-gnu-ld
  --without-zstd
  # UTF-8マニフェスト(GCC 13+/PR108865の既定)は有効のまま使う。
  # wazamono1では --disable-win32-utf8-manifest で全ツールをANSI(CP932)に
  # 統一していたが、その理由は「binutils 2.45のbfdio.c多バイトパスバグ +
  # コードページ混在でリンクが壊れる」ことへの回避策だった。現在ピンして
  # いる binutils 2.46.1 で当該バグは上流修正済みのため前提が消滅している。
  # ANSI動作には実害もある: 日本語名フォルダ配下で診断メッセージのパスが
  # CP932バイトで出力され、Arduino IDE⇔arduino-cliのgRPC(UTF-8必須)が
  # "invalid UTF-8" で失敗する。UTF-8マニフェストにより argv/診断とも
  # UTF-8 になりこの問題が根治する。binutils側には同等のconfigure
  # オプションが無いため、下のbinutilsステップでリソースを自前注入して
  # 全ツールのコードページを UTF-8 に統一する。
)
# macOS: GCC ソース同梱の zlib(1.1.4 相当の古い版)は zutil.h が macOS 向けに
# fdopen を NULL へ置き換えるマクロを定義しており、Xcode 16 SDK の stdio.h
# にある fdopen 宣言と衝突してコンパイル不能(実測: libz_a-zutil.o で
# "expected identifier or '('")。macOS 標準の /usr/lib/libz.1.dylib を使う
# (Homebrew の avr-gcc も同じ指定)。システムライブラリなので可搬性チェック
# (d) の対象外であり、どの Mac にも存在する。
[ "$IS_DARWIN" = 1 ] && OPTS_GCC+=(--with-system-zlib)

# Android: PIE 以外の実行ファイルは起動を拒否される。GCC は既定で自身を
# -no-pie でリンクするため、明示的に PIE にする。
if [ "$MODE" = android-arm64 ]; then
  OPTS_BINUTILS+=(--without-zstd --disable-gprofng)
  OPTS_GCC+=(--enable-host-pie)
fi

# ---------- 1. binutils ----------
# mingwホスト: binutilsには --enable-win32-utf8-manifest 相当が無いので、
# GCCソース同梱の winnt-utf8.manifest(GCC実行ファイルに入るものと同一)を
# windresでRT_MANIFESTリソースにコンパイルし、LDFLAGS経由で全ホスト実行
# ファイルのリンクに混ぜる。自前のRT_MANIFESTが存在するリンクでは、mingw
# ターゲットのldは default-manifest.o を自動リンクしない(置き換え動作)。
# 埋め込みの成否はスモークテスト(a0)で全数検証する。
# 注意: LDFLAGSへは必ず -Wl, 経由で渡すこと。生の .o を置くと、実行
# ファイルのリンクには効く一方で、binutils同梱libtoolのライブラリ
# (.la)リンクがそのオブジェクトを入力として扱い libsframe.la で
# ビルドが壊れる(実測)。-Wl, 形式なら gcc がldへ入力として素通し
# するため実行ファイルには埋め込まれ、libtoolの静的アーカイブ作成
# ではリンカフラグとして無視される(両方向とも検証済み)。
BINUTILS_LDFLAGS_ARG=()
if [ "$MODE" = mingw-x64 ]; then
  MANIFEST_SRC="$SRC/gcc-${GCC_VERSION}/gcc/config/i386/winnt-utf8.manifest"
  [ -f "$MANIFEST_SRC" ] || { echo "FAIL: $MANIFEST_SRC not found"; exit 1; }
  MANIFEST_OBJ="$ROOT/build/utf8-manifest-$MODE.o"
  mkdir -p "$ROOT/build"
  cp "$MANIFEST_SRC" "$ROOT/build/utf8.manifest"
  # 1 = CREATEPROCESS_MANIFEST_RESOURCE_ID, 24 = RT_MANIFEST
  printf '1 24 "utf8.manifest"\n' > "$ROOT/build/utf8-manifest.rc"
  ${HOST_TRIPLET}-windres -I "$ROOT/build" \
    "$ROOT/build/utf8-manifest.rc" "$MANIFEST_OBJ"
  BINUTILS_LDFLAGS_ARG=(LDFLAGS="-Wl,$MANIFEST_OBJ")
fi

# 注意: HOST_ARG / BINUTILS_LDFLAGS_ARG は native では空配列。macOS 標準の
# Bash 3.2 では set -u 下で空配列を "${a[@]}" 展開すると unbound variable に
# なるため、"${a[@]+"${a[@]}"}" 形式で展開する(Bash 4+ でも同じ結果)。
mkdir -p build/obj-binutils-$MODE && cd build/obj-binutils-$MODE
"$SRC/binutils-${BINUTILS_VERSION}/configure" \
  --prefix="$PREFIX" "${HOST_ARG[@]+"${HOST_ARG[@]}"}" "${OPTS_BINUTILS[@]}" \
  "${BINUTILS_LDFLAGS_ARG[@]+"${BINUTILS_LDFLAGS_ARG[@]}"}"
make -j"$NPROC"
make install
cd "$ROOT"

# nativeビルドでは以降のステップで今作ったbinutilsを使う
[ -z "$HOST_TRIPLET" ] && export PATH=$PREFIX/bin:$PATH

# ---------- 2. gcc (c, c++) ----------
mkdir -p build/obj-gcc-$MODE && cd build/obj-gcc-$MODE
"$SRC/gcc-${GCC_VERSION}/configure" \
  --prefix="$PREFIX" "${HOST_ARG[@]+"${HOST_ARG[@]}"}" "${OPTS_GCC[@]}"
make -j"$NPROC"
make install
cd "$ROOT"

# ---------- 3. avr-libc ----------
if [ -z "$HOST_TRIPLET" ]; then
  # ネイティブ: 今ビルドしたavr-gccでtargetライブラリを構築
  mkdir -p build/obj-avr-libc && cd build/obj-avr-libc
  "$SRC/avr-libc-${AVR_LIBC_VERSION}/configure" \
    --host=avr --prefix="$PREFIX" \
    --build="$("$SRC/avr-libc-${AVR_LIBC_VERSION}/config.guess")"
  make -j"$NPROC"
  make install
  cd "$ROOT"
else
  # カナディアンクロス: avr-libcの成果物(avr/include, avr/lib)はホスト非依存の
  # AVRターゲットバイナリなので、nativeプレフィックスからコピーする
  cp -a "$NATIVE_PREFIX/avr/include" "$PREFIX/avr/"
  cp -a "$NATIVE_PREFIX/avr/lib"     "$PREFIX/avr/"
fi

# ---------- 4. strip host binaries ----------
# 変数名は STRIP にしない(android-arm64 で export 済みの STRIP と衝突する)
STRIP_CMD=(strip)
[ -n "$HOST_TRIPLET" ] && STRIP_CMD=("${HOST_TRIPLET}-strip")
[ "$MODE" = android-arm64 ] && STRIP_CMD=("$NDK_BIN/llvm-strip")
if [ "$IS_DARWIN" = 1 ]; then
  # macOS の strip は引数なしだと全シンボル削除を試み、liblto_plugin 等の
  # 動的ライブラリでは失敗する(|| true で握り潰されて未 strip のまま残る)。
  # -x (ローカルシンボルのみ削除) なら実行ファイル/ライブラリ両方に安全。
  STRIP_CMD=(strip -x)
fi
find "$PREFIX/bin" "$PREFIX/libexec" -type f \
  \( -perm -u+x -o -name '*.exe' -o -name '*.dll' \) 2>/dev/null | while read -r f; do
  "${STRIP_CMD[@]}" "$f" 2>/dev/null || true
  if [ "$IS_DARWIN" = 1 ]; then
    # Apple Silicon では未署名の Mach-O は起動を拒否される(SIGKILL)。strip で
    # リンカ付与の ad-hoc 署名が無効化され得るため、Mach-O だけ再署名する。
    # ad-hoc 署名(-s -)は配布先マシンを問わず有効で、証明書も不要。
    # シェルスクリプト等の非 Mach-O は file(1) で除外する。
    if file -b "$f" | grep -q 'Mach-O'; then
      codesign --force --sign - "$f" 2>/dev/null \
        || { echo "FAIL: codesign failed for $f"; exit 1; }
    fi
  fi
done

# ---------- 5. smoke test ----------
# (a0) mingwホスト: ホットパスの全実行ファイルにUTF-8マニフェストが
#      入っていること（コードページ混在=wazamono1問題系の再発検知）。
#      gcc系はconfigure既定(PR108865)、binutils系は上の自前注入による。
if [ "$MODE" = mingw-x64 ]; then
  for exe in "$PREFIX"/bin/avr-gcc.exe \
             "$PREFIX"/bin/avr-g++.exe \
             "$PREFIX"/libexec/gcc/avr/${GCC_VERSION}/cc1.exe \
             "$PREFIX"/libexec/gcc/avr/${GCC_VERSION}/cc1plus.exe \
             "$PREFIX"/bin/avr-as.exe \
             "$PREFIX"/bin/avr-ld.exe \
             "$PREFIX"/bin/avr-objcopy.exe \
             "$PREFIX"/bin/avr-size.exe \
             "$PREFIX"/bin/avr-nm.exe; do
    [ -f "$exe" ] || { echo "FAIL: $exe missing"; exit 1; }
    if ! grep -q activeCodePage "$exe"; then
      echo "FAIL: UTF-8 manifest missing in $(basename "$exe")"
      exit 1
    fi
  done
  echo "OK: UTF-8 manifest present in all hot-path host executables"
fi

# (a) LTOリンカプラグインの存在（欠けると -fno-fat-lto-objects が使えない）
PLUGIN=$(find "$PREFIX/libexec/gcc/avr/${GCC_VERSION}" -name 'liblto_plugin*' | head -1)
[ -n "$PLUGIN" ] || { echo "FAIL: liblto_plugin not found (LTO linker plugin missing)"; exit 1; }
echo "OK: LTO plugin ($PLUGIN)"

# (b) DU対応の核心確認: device-specs / crt / libdevice が揃っているか
for mcu in avr64du32 avr32du20; do
  specs=$(find "$PREFIX" -name "specs-$mcu" | head -1)
  [ -n "$specs" ] || { echo "FAIL: device-specs specs-$mcu not found"; exit 1; }
  crt=$(find "$PREFIX/avr/lib" -name "crt$mcu.o" | head -1)
  [ -n "$crt" ]   || { echo "FAIL: crt$mcu.o not found (avr-libc DU support missing)"; exit 1; }
  echo "OK: $mcu ($specs / $crt)"
done

if [ -z "$HOST_TRIPLET" ]; then
  # (c) 実リンクテスト + LTO/プラグイン経路の実動作確認
  T=$(mktemp -d)
  echo 'int main(void){return 0;}' > "$T/t.c"
  for mcu in avr64du32 avr32du20; do
    "$PREFIX/bin/avr-gcc" -mmcu=$mcu -Os "$T/t.c" -o "$T/t-$mcu.elf"
    "$PREFIX/bin/avr-gcc" -mmcu=$mcu -Os -flto -fno-fat-lto-objects \
      "$T/t.c" -o "$T/t-$mcu-lto.elf"
    "$PREFIX/bin/avr-size" "$T/t-$mcu.elf"
    echo "OK: link test $mcu (plain + LTO slim)"
  done
  rm -rf "$T"
  "$PREFIX/bin/avr-gcc" --version | head -1
fi

# (d) macOS: 配布可搬性の全数検証
#     - Homebrew / MacPorts のライブラリに動的依存していないこと
#       (ランナーにだけ存在する dylib に依存すると、一般ユーザーの Mac で
#       dyld がロードに失敗する = wazamono2 Linux/Windows 版では起きない事故)
#     - 全 Mach-O の署名が有効であること(strip 後の再署名漏れ検知)
#     - 最小 macOS バージョンが MACOSX_DEPLOYMENT_TARGET に一致すること
if [ "$IS_DARWIN" = 1 ]; then
  find "$PREFIX/bin" "$PREFIX/libexec" -type f -perm -u+x | while read -r f; do
    file -b "$f" | grep -q 'Mach-O' || continue
    if otool -L "$f" | grep -qE '/(opt/homebrew|usr/local|opt/local)/'; then
      echo "FAIL: $f depends on a non-system library:"; otool -L "$f"; exit 1
    fi
    codesign --verify "$f" 2>/dev/null \
      || { echo "FAIL: invalid code signature: $f"; exit 1; }
  done
  minos=$(otool -l "$PREFIX/bin/avr-gcc" | awk '/LC_BUILD_VERSION/{f=1} f&&/minos/{print $2; exit}')
  [ "$minos" = "$MACOSX_DEPLOYMENT_TARGET" ] \
    || { echo "FAIL: avr-gcc minos=$minos, expected $MACOSX_DEPLOYMENT_TARGET"; exit 1; }
  echo "OK: Darwin portability (no Homebrew deps, signed, minos=$minos)"
fi

# (e) Android: 全 ELF の検証
#     - AArch64 の PIE / 共有オブジェクトであること
#     - 依存が Android 標準の libc / libm / libdl だけであること
#     - LOAD セグメントが 16KB 境界に揃っていること
if [ "$MODE" = android-arm64 ]; then
  n=0
  while read -r f; do
    [ "$(head -c4 "$f" | tail -c3)" = ELF ] || continue
    h=$("$READELF" -hdlW "$f")
    grep -q 'Machine:.*AArch64' <<< "$h" || { echo "FAIL: $f is not AArch64"; exit 1; }
    grep -q 'Type:.*DYN' <<< "$h" || { echo "FAIL: $f is not PIE"; exit 1; }
    bad=$(grep NEEDED <<< "$h" | grep -vE '\[lib(c|m|dl)\.so\]' || true)
    [ -z "$bad" ] || { echo "FAIL: $f has non-system dependencies: $bad"; exit 1; }
    if awk '$1=="LOAD" && $NF!="0x4000"{e=1} END{exit !e}' <<< "$h"; then
      echo "FAIL: $f is not 16KB page aligned"; exit 1
    fi
    n=$((n+1))
  done < <(find "$PREFIX/bin" "$PREFIX/avr/bin" "$PREFIX/libexec" -type f -perm -u+x)
  [ "$n" -gt 20 ] || { echo "FAIL: only $n ELF files checked"; exit 1; }
  echo "OK: Android portability ($n ELF files, API $ANDROID_API)"
fi

echo "DONE: $MODE -> $PREFIX"
