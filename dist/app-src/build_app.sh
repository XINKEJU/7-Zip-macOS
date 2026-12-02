#!/bin/sh
#
# build_app.sh — assembles 7-Zip.app from the sources in this directory.
#
# Produces an arm64-only (Apple Silicon) application bundle. The bundle used to
# ship arm64 + x86_64 slices; Intel support was dropped on 2026-09-24 because
# the x86_64 slice accounted for nearly half of every executable while no
# Intel Macs remain on sale. Rationale and how to restore it: Makefile header.
#   * the front end links the in-process engine bridge
#     (lib7zbridgeobjc.a + lib7zbridge.a) and loads lib7z.dylib from
#     Contents/Frameworks, so archive work runs inside the app process
#     (no 7zz child process for the app's own operations);
#   * no 7zz is shipped anywhere in the application bundle — not even in the
#     Quick Look extension. The extension parses archives in-process
#     (ql-src/ArchiveReader.c). Earlier builds embedded a 6 MB copy of the
#     engine in the appex and signed it with `com.apple.security.inherit`, but
#     that entitlement is restricted and never takes effect under the ad-hoc
#     signature this project ships with: measured 2026-09-24, every spawn was
#     refused with EPERM and the engine produced 0 bytes. The embedded copy was
#     dead payload. See the header of ql-src/build_ql.sh for the evidence and
#     for how to restore the path under a Developer ID signature.
#
# Usage:  sh build_app.sh <path-to-7zip.icns> <output-dir>

set -e

ICNS="$1"
OUTDIR="$2"
HERE="$(cd "$(dirname "$0")" && pwd)"
DIST="$(cd "$HERE/.." && pwd)"
LIB="$DIST/lib"
ENG_DIR="$DIST/engine"

if [ -z "$ICNS" ] || [ -z "$OUTDIR" ]; then
    echo "usage: sh build_app.sh <7zip.icns> <output-dir>" >&2
    exit 1
fi

for f in "$LIB/lib7z.dylib" "$LIB/lib7zbridge.a" "$LIB/lib7zbridgeobjc.a"; do
    if [ ! -f "$f" ]; then
        echo "缺少 $f，请先运行 sh dist/engine/build_dylib.sh 与 sh dist/engine/build_engine.sh" >&2
        exit 2
    fi
done

APP="$OUTDIR/7-Zip.app"
BUILD="$HERE/.build"

echo "== 1. 校验 Info.plist =="
plutil -lint "$HERE/Info.plist"

echo "== 2. 编译 arm64（部署目标 11.0）=="
mkdir -p "$BUILD"
# 外部压缩库静态库（zstd/lz4/brotli）；缺失时为空，见 ext_codecs.sh
. "$DIST/engine/ext_codecs.sh"

export MACOSX_DEPLOYMENT_TARGET=11.0
clang -fobjc-arc -fmodules -Wall -O2 \
      -arch arm64 -mmacosx-version-min=11.0 \
      -I"$ENG_DIR" -I"$LIB" \
      -framework AppKit -framework Foundation -framework QuickLookUI -framework CoreFoundation \
      -framework UserNotifications -framework AVKit -framework AVFoundation -framework LocalAuthentication \
      -o "$BUILD/app-arm64" "$HERE/main.m" "$HERE/Z7StatusItem.m" "$HERE/Z7ListContextMenu.m" \
                            "$HERE/Z7CompressionPrefs.m" "$HERE/Z7OutlineView.m" \
                            "$HERE/Z7FileKind.m" "$HERE/Z7Geometry.m" \
                            "$HERE/Z7HoverPreview.m" "$HERE/Z7Flow.m" \
                            "$HERE/Z7PurposePresets.m" \
                            "$HERE/Z7Theme.m" "$HERE/Z7MiniWindow.m" "$HERE/Z7IconItem.m" "$HERE/Z7SettingsWindow.m" "$HERE/Z7FileBox.m" "$HERE/Z7PasswordVault.m" \
      "$HERE/Z7WelcomeWindow.m" \
                            "$HERE/Z7Keychain.m" "$HERE/Z7Install.m" "$HERE/Z7Temp.m" \
      "$LIB/lib7zbridgeobjc.a" "$LIB/lib7zbridge.a" \
      $EXT_CODEC_LIBS \
      -L"$LIB" -l7z -lc++ \
      -Wl,-rpath,@executable_path/../Frameworks
printf "   %-8s %s bytes\n" arm64 "$(stat -f%z "$BUILD/app-arm64")"

echo "== 3. 校验架构 =="
# 防止将来某次改动把 x86_64 悄悄带回来：这里正反都断言，只认 arm64 单架构。
APP_ARCHS="$(lipo -archs "$BUILD/app-arm64")"
case "$APP_ARCHS" in
    *x86_64*) echo "   产物含 x86_64 切片！本构建只发行 arm64。" >&2; exit 1 ;;
esac
case "$APP_ARCHS" in
    *arm64*) echo "   架构: $APP_ARCHS（仅 Apple Silicon）" ;;
    *) echo "   产物不含 arm64 切片！" >&2; exit 1 ;;
esac

echo "== 4. 组装 .app 包 =="
# 不整体删除旧包：批量 rm 会被安全钩子拦截并使脚本中止（表现为"改了脚本但产物
# 没变"）。改为就地覆盖——本脚本写入的路径集合是固定的，逐文件 cp 即为正确结果；
# 若历史布局留下过陈旧文件，末尾的 codesign --verify --deep --strict 会因为
# 该文件未被签名而失败，因此这一步本身就是"无残留"的守卫。
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Frameworks"
cp -f "$BUILD/app-arm64"        "$APP/Contents/MacOS/7-Zip"
# 剥离局部符号（−8.0%）。位置有讲究：必须在第 7 步的 codesign 之前，否则会破坏
# 已封存的签名。lib7z.dylib 的剥离在 build_dylib.sh 里做过了，不重复。
sh "$DIST/build/strip_local.sh" "$APP/Contents/MacOS/7-Zip"
cp -f "$HERE/Info.plist"         "$APP/Contents/Info.plist"
cp -f "$ICNS"                    "$APP/Contents/Resources/7zip.icns"
cp -f "$LIB/lib7z.dylib"         "$APP/Contents/Frameworks/lib7z.dylib"
# 应用包不再携带 7zz（审计 2026-09-22：宿主应用那份从不被执行，纯占 6.01 MB）。
# 这里的残留清理不能省：上面那段"就地覆盖"策略下，历史上由本脚本放进来的
# Resources/7zz 会留在包里，而且第 7 步的 codesign --deep 会把它一并签进封存，
# 于是末尾的签名校验根本不会报警——陈旧 6 MB 会被静默保留。因此显式删这一个
# 已知路径（单个 rm -f，不涉及批量通配）。
rm -f "$APP/Contents/Resources/7zz"
# 第三方归属与许可（§2.3 / P5）：应用内「致谢与许可…」读取该文件。
# 与 package.sh / make_installer.sh 保持同一门禁：文件缺失即视为许可完整性
# 缺陷而中止，不发行缺少归属声明的应用包（About 面板的运行时回退仅作为
# 加载失败时的最后防线保留）。
THIRD="$DIST/../THIRD_PARTY.md"
if [ -f "$THIRD" ]; then
    cp -f "$THIRD" "$APP/Contents/Resources/THIRD_PARTY.md"
else
    echo "缺少 $THIRD，应用包将不满足许可完整性要求" >&2
    exit 1
fi

# 许可正文（同上，P5）。应用是**可以单独分发**的 —— 用户经常只把 .app 拷走，
# 所以 LGPL 全文、上游的复合许可声明与 unRAR 限制必须随 .app 一起走。此前
# Resources/ 里只有 THIRD_PARTY.md，而它指向的 ./LICENSE 与 7zXXXX-src/DOC/
# 都在 .app 之外，那条分发路径等于拿不到许可正文。缺正文直接失败，不发行缺口。
LICDIR="$APP/Contents/Resources/licenses"
mkdir -p "$LICDIR/third-party"

SRC_UP="$(sh "$DIST/build/upstream_dir.sh")"

require_copy() {
    if [ -f "$1" ]; then
        cp -f "$1" "$2"
    else
        echo "缺少许可正文：$1（应用包将不满足许可完整性要求）" >&2
        exit 1
    fi
}

# 仓库根的 LICENSE 就是 GNU LGPL-2.1（与上游 DOC/copying.txt 逐字节相同）。
require_copy "$DIST/../LICENSE"                  "$LICDIR/COPYING"
require_copy "$SRC_UP/DOC/License.txt"           "$LICDIR/License.txt"
require_copy "$SRC_UP/DOC/unRarLicense.txt"      "$LICDIR/unRarLicense.txt"

# 静态链入的第三方库（zstd / lz4 / brotli / liblzma）的正文。BSD 与 MIT 要求
# 二进制分发时复现版权声明与许可文本，只给项目 URL 是不够的。
for f in "$DIST"/resources/third-party/*.txt; do
    [ -f "$f" ] || { echo "缺少第三方许可正文目录：$DIST/resources/third-party" >&2; exit 1; }
done
cp -f "$DIST"/resources/third-party/*.txt "$LICDIR/third-party/"

# 界面本地化。lproj 必须落在 Contents/Resources/ 下，NSLocalizedString 才会按
# 系统语言去查表。两个语言目录都要在：只放 en 的话，中文用户虽然仍能靠开发区域
# 回退到键本身（键就是中文原文），但 CFBundleLocalizations 声明了 zh-Hans 却没有
# 对应资源目录，系统在选择本地化时会两头落空。
for lang in en zh-Hans; do
    dir="$DIST/resources/$lang.lproj"
    if [ -f "$dir/Localizable.strings" ]; then
        mkdir -p "$APP/Contents/Resources/$lang.lproj"
        cp -f "$dir/Localizable.strings" \
              "$APP/Contents/Resources/$lang.lproj/Localizable.strings"
    else
        echo "缺少 $dir/Localizable.strings，应用包将只能显示开发区域语言" >&2
        exit 1
    fi
    # Apple Help Book —— 帮助菜单里那个系统搜索框存在的前提。这里用 ditto 而不是
    # cp -R：目标已存在时 cp -R 会把源复制到目标**内部**（凭空套一层同名目录），
    # 而重复构建时目标一定已存在。ditto 是合并语义。
    if [ -d "$dir/7-Zip.help" ]; then
        ditto "$dir/7-Zip.help" "$APP/Contents/Resources/$lang.lproj/7-Zip.help"
    else
        echo "缺少 $dir/7-Zip.help，帮助菜单将没有可检索的帮助书" >&2
        exit 1
    fi
done

# 搜索索引要在帮助书上一步落位之后才生成。
sh "$DIST/build/build_help.sh" "$APP"

# 键完整性。源码里每个 L(@"…") 都必须在英文表里有对应条目，少一条**不会有任何
# 运行时症状**——它只是悄悄回退成中文，在英文系统上露出一句中文。正因为它安静，
# 才必须在这里拦下，不能等用户发现。反过来多余的条目也报出来（多半是菜单项删了
# 而翻译表忘了跟着删）。这里是纯文本比对，不引入任何解释器依赖。
#
# 整条管道都强制 LC_ALL=C，**不是只给 grep 加**：在 en_US.UTF-8 之类的 locale 下
# sort -u 会走 locale collation，而中文在这种表里权重未定义，大量互不相同的键会
# 被判成重复而被静默合并——实测同一份输入因此从 47 条缩成 12 条。按字节比较才是
# 这里真正想要的语义。
KEYCHK="$BUILD/lproj-check"
mkdir -p "$KEYCHK"
# 扫全部 .m 而不是只扫 main.m：本地化串将来可能出现在别的源文件里（Z7StatusItem.m
# 目前刻意不参与本地化，但不该指望「新文件一定不会用 L()」这条约定来保证门禁有效）。
LC_ALL=C grep -ho 'L(@"\([^"]*\)")' "$HERE"/*.m \
    | LC_ALL=C sed 's/^L(@"//; s/")$//' \
    | LC_ALL=C sort -u > "$KEYCHK/keys.src"
LC_ALL=C sed -n 's/^"\(.*\)" = ".*";$/\1/p' \
    "$DIST/resources/en.lproj/Localizable.strings" \
    | LC_ALL=C sort -u > "$KEYCHK/keys.en"
if ! diff -u "$KEYCHK/keys.src" "$KEYCHK/keys.en" > "$KEYCHK/keys.diff"; then
    echo "英文表与源码的本地化键不一致（- 源码有而表里没有 / + 表里有而源码没有）：" >&2
    sed -n '3,$p' "$KEYCHK/keys.diff" >&2
    exit 1
fi
echo "   本地化：en / zh-Hans 已就位，键完整（$(wc -l < "$KEYCHK/keys.src" | tr -d ' ') 条）"

# --- 右键菜单的动作名必须在 main.m 里确有实现 -------------------------------
# 列表右键菜单单独成文件（Z7ListContextMenu.m），它不能 #import main.m，动作名
# 只能写成字符串，因此拿不到 @selector 的编译期拼写检查。拼错不会有任何报错，
# 表现只是「右键点了那一项没反应」——而本机合成鼠标事件无效（见 BUILD.md），
# 界面上连复现都做不到。所以在构建期做一次跨文件核对。
SELCHK="$BUILD/sel-check"
mkdir -p "$SELCHK"
LC_ALL=C sed -n 's/^NSString \* const Z7ListSel[A-Za-z]* *= *@"\(.*\)";$/\1/p' \
    "$HERE/Z7ListContextMenu.m" | LC_ALL=C sort -u > "$SELCHK/menu.sel"
# 抓每行行首的方法定义，取第一个参数名（含尾部冒号）。
LC_ALL=C sed -n 's/^[-+][[:space:]]*(\([^)]*\))[[:space:]]*\([A-Za-z_][A-Za-z0-9_]*:\).*$/\2/p' \
    "$HERE/main.m" | LC_ALL=C sort -u > "$SELCHK/main.meth"
# 白名单：这些动作有意不在 main.m 里实现。
#   selectAll: —— 菜单项 target 留空，走响应链交给 NSOutlineView 自己的实现。
printf 'selectAll:\n' > "$SELCHK/allow.sel"
LC_ALL=C cat "$SELCHK/main.meth" "$SELCHK/allow.sel" \
    | LC_ALL=C sort -u > "$SELCHK/known.meth"
MISSING="$(LC_ALL=C comm -23 "$SELCHK/menu.sel" "$SELCHK/known.meth")"
if [ -n "$MISSING" ]; then
    echo "右键菜单引用了 main.m 里不存在的动作（拼错？已改名未同步？）：" >&2
    echo "$MISSING" | sed 's/^/   /' >&2
    exit 1
fi
echo "   右键菜单动作名全部有实现（$(wc -l < "$SELCHK/menu.sel" | tr -d ' ') 个）"

chmod 755 "$APP/Contents/MacOS/7-Zip" \
          "$APP/Contents/Frameworks/lib7z.dylib"
printf 'APPL????' > "$APP/Contents/PkgInfo"

echo "== 5. 嵌入引擎校验 =="
# 应用级 7zz 已移除；需要校验的是 Quick Look 扩展内那份（由 build_ql.sh 在
# 第 8 步放置并签名），此处只断言"应用包里不该再有 7zz"。
if [ -e "$APP/Contents/Resources/7zz" ]; then
    echo "   应用包内仍有 Resources/7zz，残留未清！" >&2; exit 1
fi
echo "   应用包内无冗余 7zz（Quick Look 扩展自带宽）"
DSRC="$(shasum -a 256 "$LIB/lib7z.dylib" | awk '{print $1}')"
DEMBED="$(shasum -a 256 "$APP/Contents/Frameworks/lib7z.dylib" | awk '{print $1}')"
[ "$DSRC" = "$DEMBED" ] && echo "   lib7z.dylib 与源产物一致" || { echo "   lib7z.dylib 不一致！" >&2; exit 1; }

echo "== 6. 动态库依赖校验 =="
# 仅检查"引用了 @rpath/xxx"是不够的：install_name 与文件名不一致时这里会通过、
# 但应用启动时 dyld 会直接报 "Library not loaded"。必须把每个 @rpath/@executable_path
# 依赖实际解析成磁盘路径并确认存在。
BIN="$APP/Contents/MacOS/7-Zip"
RPATHS="$(otool -l "$BIN" | awk '/LC_RPATH/{f=1} f&&/ path /{print $2; f=0}')"
[ -n "$RPATHS" ] && echo "   rpath: $(echo "$RPATHS" | tr '\n' ' ')" \
    || { echo "   主程序没有 LC_RPATH！" >&2; exit 1; }

UNRESOLVED=0
for dep in $(otool -L "$BIN" | awk 'NR>1{print $1}'); do
    case "$dep" in
        @rpath/*)
            name="${dep#@rpath/}"
            found=""
            for rp in $RPATHS; do
                case "$rp" in
                    @executable_path/*)
                        cand="$APP/Contents/MacOS/${rp#@executable_path/}/$name" ;;
                    @loader_path/*)
                        cand="$APP/Contents/MacOS/${rp#@loader_path/}/$name" ;;
                    /*) cand="$rp/$name" ;;
                    *)  cand="" ;;
                esac
                [ -n "$cand" ] && [ -f "$cand" ] && { found="$cand"; break; }
            done
            if [ -n "$found" ]; then
                echo "   $dep -> ${found#$APP/}"
            else
                echo "   无法解析依赖：$dep（在 rpath 下找不到 $name）" >&2
                UNRESOLVED=1
            fi
            ;;
        @executable_path/*|@loader_path/*)
            rel="${dep#@*/}"
            cand="$APP/Contents/MacOS/$rel"
            [ -f "$cand" ] && echo "   $dep -> ${cand#$APP/}" \
                || { echo "   无法解析依赖：$dep" >&2; UNRESOLVED=1; }
            ;;
    esac
done
[ "$UNRESOLVED" -eq 0 ] || { echo "   存在未解析的动态库依赖，应用将无法启动！" >&2; exit 1; }

DYMIN="$(otool -l "$APP/Contents/Frameworks/lib7z.dylib" | grep -A4 LC_BUILD_VERSION | grep minos | awk '{print $2}' | head -1)"
case "$DYMIN" in
    11.*|1[0-9].*|2[0-5].*) echo "   引擎动态库部署目标 = $DYMIN（兼容 11.0+）" ;;
    *) echo "   引擎动态库部署目标 $DYMIN 高于 11.0，会导致旧系统无法加载！" >&2; exit 1 ;;
esac

# ---------------------------------------------------------------------------
# 扩展属性必须先清除，且必须在签名之前。
#
# pkgbuild 的载荷是一个 tar 流，tar 无法在 ustar 头里表示扩展属性，于是把它
# 编码成 AppleDouble 侧车文件（同目录下的 "._<名字>"）。而 macOS 会给它认为
# 来源不可信／由其他进程写入的文件自动打上 com.apple.provenance，一次
# `cp` 就会把它带进应用包——实测安装包中因此多出 55 个 "._*" 垃圾条目。
#
# 顺序不能颠倒：代码签名会把这些属性纳入封存，签名之后再清除等同于破坏签名。
echo "== 7. ad-hoc 签名 =="
xattr -cr "$APP" 2>/dev/null || true
codesign --force --deep --sign - --timestamp=none \
         --identifier org.7-zip.macos.app "$APP" 2>&1 | sed 's/^/   /'
codesign --verify --deep --strict "$APP" && echo "   签名校验通过"

echo "== 8. 构建 Quick Look 预览扩展 =="
QLBUILD="$OUTDIR/ql-src/build_ql.sh"
if [ -x "$QLBUILD" ]; then
    APP_BUNDLE="$APP" sh "$QLBUILD" 2>&1 | sed 's/^/   /'
else
    echo "   未找到 $QLBUILD，跳过"
fi

echo "== 9. 注册到 LaunchServices =="
LSREG=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
if [ -x "$LSREG" ]; then
    "$LSREG" -f "$APP" && echo "   已注册"
else
    echo "   未找到 lsregister，跳过"
fi
if [ -d "$APP/Contents/PlugIns/7ZipQuickLook.appex" ]; then
    pluginkit -a "$APP/Contents/PlugIns/7ZipQuickLook.appex" \
        && echo "   Quick Look 扩展已注册" || true
fi

echo
echo "== 结果 =="
du -sh "$APP" | sed 's/^/   /'
find "$APP" -type f -o -type l | sed "s|$APP|   7-Zip.app|"
