#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
out=../build
target="$out/影简-Stage7B2.app"
if [[ -L "$out" || -L "$target" ]]; then
    echo '阶段 7 构建目录或应用包不能是符号链接。' >&2
    exit 1
fi
if [[ -n "$(find web -type l -print -quit)" ]]; then
    echo '工作台目录不能包含符号链接。' >&2
    exit 1
fi
for file in ColorRecipe.swift MaterialStore.swift; do
    [[ -f "native/$file" && -s "native/$file" && ! -L "native/$file" ]] || { echo "原生模块缺失或不安全 $file" >&2; exit 1; }
done
licenseHash=bcad8123a23c4d6eb4b3db1d3229c5accb76d544c021a8889fffb0f8498c0282
[[ -f ../LICENSE && ! -L ../LICENSE && "$(shasum -a 256 ../LICENSE)" == "$licenseHash  ../LICENSE" ]] || {
    echo '非商用许可文件缺失或内容不符。' >&2; exit 1;
}
if [[ "${1:-}" != --native-only ]]; then
    for file in presets.js assets.js assets.css; do
        [[ -f "web/$file" && -s "web/$file" && ! -L "web/$file" ]] || { echo "工作台模块缺失或不安全 $file" >&2; exit 1; }
    done
    perl -0777 -ne '
        s/<!--.*?-->//gs;
        my %pos;
        while (m{<(script|link)\b([^>]*)>}gi) {
            my ($tag,$attrs,$at) = (lc($1),$2,pos);
            my $key = $tag eq "script" ? "src" : "href";
            next if $tag eq "link" && $attrs !~ /\srel\s*=\s*(["\x27])stylesheet\1/i;
            next unless $attrs =~ /\s$key\s*=\s*(["\x27])(?:\.\/)?([^"\x27]+)\1/i;
            my $name = $2;
            next unless $name =~ /^(?:(?:engine|presets|library|assets|ui)\.js|assets\.css)$/;
            die "Wrong tag or duplicate resource: $name\n" if exists $pos{$name} || (($name =~ /\.js$/) != ($tag eq "script"));
            $pos{$name} = $at;
        }
        die "Missing modules or invalid load order\n" unless keys(%pos) == 6 &&
            $pos{"engine.js"} < $pos{"presets.js"} && $pos{"presets.js"} < $pos{"library.js"} &&
            $pos{"library.js"} < $pos{"assets.js"} && $pos{"assets.js"} < $pos{"ui.js"};
    ' web/index.html
    if [[ ! -s web/formats.js || ! -s web/formats.css ]] || ! grep -Fq 'src="formats.js"' web/index.html || ! grep -Fq 'href="formats.css"' web/index.html; then
        echo '工作台未加载照片格式与色彩管理模块。' >&2
        exit 1
    fi
    if [[ ! -s web/watermark.js ]] || ! grep -Fq 'src="watermark.js"' web/index.html; then
        echo '工作台未加载水印模块。' >&2
        exit 1
    fi
    for file in tether.js print_panel.js ai_center.js; do
        [[ -s "web/$file" ]] && grep -Fq "src=\"$file\"" web/index.html || { echo "工作台未加载 $file" >&2; exit 1; }
    done
    [[ -s web/workspaces.css ]] && grep -Fq 'href="workspaces.css"' web/index.html || { echo '工作台未加载联机与印刷样式。' >&2; exit 1; }
    [[ -s web/ai_gen.js && -s web/ai_gen.css ]] && grep -Fq 'src="ai_gen.js"' web/index.html && grep -Fq 'href="ai_gen.css"' web/index.html || { echo '工作台未加载生成式修图模块。' >&2; exit 1; }
    for file in index.html engine.js ui.js style.css pro.js pro.css library.js library.css match.js portrait.js portrait.css layers.js layers.css ai_parser.js ai_panel.js ai_panel.css ai_gen.js ai_gen.css style_engine.js style_panel.js style_panel.css extend_panel.js extend_panel.css; do
        [[ -s "web/$file" ]] || { echo "缺少 web/$file" >&2; exit 1; }
    done
fi
mkdir -p "$out"
stage=$(mktemp -d "$out/.yj-build.XXXXXX")
bundle="$stage/影简-Stage7B2.app"
contents="$bundle/Contents"
mkdir -p "$contents/MacOS" "$contents/Resources"
cp ../LICENSE "$contents/Resources/LICENSE"
cmp ../LICENSE "$contents/Resources/LICENSE"
cp native/Info.plist "$contents/"
plutil -lint "$contents/Info.plist"
xcrun swiftc -O -target arm64-apple-macos13 native/*.swift -o "$contents/MacOS/YingJian"
if [[ "${1:-}" == --native-only ]]; then
    [[ ! -e "$target" ]] || { echo '已有应用，不能用验证版替换。' >&2; exit 1; }
    mkdir "$contents/Resources/web"
    cp web/engine.js ../qa/native/standby.js "$contents/Resources/web/"
    cp ../qa/native/standby.html "$contents/Resources/web/index.html"
else
    cp -R web "$contents/Resources/"
fi
# Apply offline restrictions in the packaged copy before the first resource can load.
policy="default-src 'none'; script-src 'self' file:; style-src 'self' file: 'unsafe-inline'; img-src file: data: blob:; font-src file: data:; base-uri 'none'; form-action 'none'; connect-src 'none'"
CSP="$policy" perl -0777 -i -pe '
    s/(<head\b[^>]*>)/$1<meta http-equiv="Content-Security-Policy" content="$ENV{CSP}">/i or die "Missing HTML head";
' "$contents/Resources/web/index.html"
codesign --force --sign - --timestamp=none "$bundle"
codesign --verify --deep --strict "$bundle"
# Keep the previous bundle outside the new one until verification has succeeded.
if [[ -e "$target" ]]; then
    [[ ! -L "$target" && -f "$target/Contents/MacOS/YingJian" ]] || exit 1
    mv "$target" "$stage/previous.app"
fi
if ! mv "$bundle" "$target"; then
    if [[ -d "$stage/previous.app" ]]; then mv "$stage/previous.app" "$target"; fi
    exit 1
fi
if [[ -d "$stage/previous.app" ]]; then
    echo "上一构建保留在 $stage/previous.app"
else
    rmdir "$stage"
fi
echo "已构建 $target"
