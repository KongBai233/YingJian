#!/bin/bash
set -euo pipefail
umask 022
cd "$(dirname "$0")"
export COPYFILE_DISABLE=1
: "${YJ_QA_ROOT:?请从项目根使用影简外接编译.py}" "${CLANG_MODULE_CACHE_PATH:?}"
modules="$CLANG_MODULE_CACHE_PATH/wren"
mkdir -p "$modules"
export CLANG_MODULE_CACHE_PATH="$modules" SWIFT_MODULECACHE_PATH="$modules"
[[ $# -eq 0 || ( $# -eq 1 && "$1" == --native-only ) ]] || exit 2
out=../build
target="$out/影简-Stage9B1.app"
[[ ! -L "$out" && ! -L "$target" ]] || exit 1

# Closed input / output sets. Keep this independent of QA fixtures, including when building from source.
audit() {
    /usr/bin/python3 -I -B - "$@" <<'PY'
from pathlib import Path
from html.parser import HTMLParser
import hashlib, os, plistlib, re, stat, subprocess, sys
def require(ok, why):
    if not ok: raise SystemExit("构建校验失败 "+str(why))
def plain(p):
    s=p.lstat()
    require(stat.S_ISREG(s.st_mode) and s.st_nlink==1 and s.st_size>0,p)
def directory(p):
    require(stat.S_ISDIR(p.lstat().st_mode),p)
def checkfiles(name, expected):
    directory(Path(name))
    items=list(Path(name).iterdir())
    require({p.name for p in items}==set(expected),name)
    for p in items: plain(p)
def digest(p):
    return hashlib.sha256(p.read_bytes()).hexdigest()
def plist(p, obj):
    plain(p)
    require(plistlib.dumps(plistlib.loads(p.read_bytes()))==plistlib.dumps(obj),p)
licenseHash='bcad8123a23c4d6eb4b3db1d3229c5accb76d544c021a8889fffb0f8498c0282'
hostID='local.yingjian.editor.stage9b1'
childID=hostID+'.inference'
version=dict(CFBundleShortVersionString='0.9.0',CFBundleVersion='20',LSMinimumSystemVersion='13.0')
host=dict(version,CFBundleDevelopmentRegion='zh_CN',CFBundleDisplayName='影简-Stage9B1',
          CFBundleExecutable='YingJian',CFBundleIdentifier=hostID,CFBundleName='影简-Stage9B1',
          CFBundlePackageType='APPL',NSHighResolutionCapable=True,NSPrincipalClass='NSApplication')
child=dict(version,CFBundleExecutable='YJInference',CFBundleIdentifier=childID,CFBundleName='YJInference',
           CFBundlePackageType='XPC!',XPCService=dict(ServiceType='Application',RunLoopType='dispatch_main'))
ent={'com.apple.security.app-sandbox':True}
native="""AICLI AIGenCodec AIGenImage AIHTTP AIKeychain AIPlanner AIStore AITransport Bridge Color ColorRecipe
Files HighPrecision LayerRender LocalCoordinator LocalRaster LocalResult MainImage MaterialStore ModelStore NativeCubes
NativeExport PSDCodec Photos PortraitRender PortraitVision PrintPDF Pro Project ProjectDisk ProjectPortableState
ResultStore StickerRender TetherCapture TetherStore WatermarkRender main""".split()
scripts=[k+'.js' for k in 'engine presets pro library match portrait layers ai_parser ai_center ai_panel ai_gen style_engine style_panel extend_panel formats watermark tether print_panel assets local_tools stickers ui'.split()]
css=[k+'.css' for k in 'style pro library assets portrait layers formats ai_panel style_panel extend_panel ai_gen workspaces local_tools stickers'.split()]
web=scripts+css+['index.html']
class Page(HTMLParser):
    def __init__(self):
        super().__init__()
        self.js=[]; self.css=[]; self.policy=[]
    def handle_starttag(self,tag,attrs):
        a=dict(attrs)
        require(len(a)==len(attrs),tag)
        if tag=='script':
            require(set(a)=={'src'},tag)
            self.js.append(a['src'])
        if tag=='link':
            require(a.get('rel')=='stylesheet',tag)
            self.css.append(a.get('href'))
        if tag=='meta' and a.get('http-equiv','').lower()=='content-security-policy':
            self.policy.append(a.get('content'))
def page(root,policies):
    p=Page()
    p.feed((root/'index.html').read_text(encoding="utf-8"))
    p.close()
    require((p.js,p.css,p.policy)==(scripts,css,policies),'工作台资源顺序或安全策略')
    require(digest(root/'style.css')=='76449e354576ebdcbbe9966d89b3d5f00eedbc1ac36e21c05b575d0965eef86a','style.css')
    # Compare complete, contiguous lines without relying on the current UI line numbers.
    ui=(root/'ui.js').read_bytes().splitlines(keepends=True)
    offsets=[0]
    for line in ui: offsets.append(offsets[-1]+len(line))
    previous=0
    for lines,size,sha in [
        (101,4733,'b10cecb760c419d421b8d74fe6d3a72fdbfd5ec750ca7ecfdf9d04fdf31903d8'),
        (84,4903,'37f870c3925110783ab928506712067fbe89f996857fae597c94b1c5c655e3dc'),
        (27,1769,'4c062ad65d71dc0e6d0d9b79e77139b9550a78d0a4507e14b5477721b016e12f'),
    ]:
        found=[i for i in range(len(ui)-lines+1) if offsets[i+lines]-offsets[i]==size
               and hashlib.sha256(b''.join(ui[i:i+lines])).hexdigest()==sha]
        require(len(found)==1 and found[0]>=previous,'ui.js 对比线保护段')
        previous=found[0]+lines
def signature(p,identifier,expected):
    info=subprocess.check_output(['codesign','-dv','--verbose=4',p],stderr=subprocess.STDOUT,text=True)
    require('Identifier='+identifier in info.splitlines() and re.search(r'^CDHash=[a-f0-9]{40}$',info,re.M),p)
    print(identifier, next(s for s in info.splitlines() if s.startswith('CDHash=')))
    raw=subprocess.check_output(['codesign','-d','--entitlements','-','--xml',p])
    require(plistlib.dumps(plistlib.loads(raw) if raw else {})==plistlib.dumps(expected),p)
def image(p,worker):
    require(subprocess.check_output(['lipo','-archs',p],text=True).strip()=='arm64',p)
    commands=subprocess.check_output(['otool','-l',p],text=True)
    require(re.search(r'\bminos 13\.0(?:\.0)?\s',commands),p)
    for path in re.findall(r'cmd LC_RPATH\s+cmdsize \d+\s+path (\S+)',commands):
        require(path=='/usr/lib/swift',path)
    framework='Foundation Security CoreFoundation CoreGraphics CryptoKit'.split()
    # AIHTTP's URLSession auto-links CFNetwork on the host only. No worker networking.
    framework+=['CoreML'] if worker else 'AppKit WebKit CFNetwork UniformTypeIdentifiers CoreImage CoreText Vision ImageIO ImageCaptureCore PDFKit LocalAuthentication QuartzCore CoreServices ColorSync CoreVideo CoreMedia ApplicationServices'.split()
    for line in subprocess.check_output(['otool','-L',p],text=True).splitlines()[1:]:
        dep=line.strip().split(' (compatibility')[0]
        print(p.name,dep)
        match=re.fullmatch(r'/System/Library/Frameworks/(\w+)\.framework/(?:Versions/\w+/)?\1',dep)
        system=re.fullmatch(r'/usr/lib/lib(?:System|objc|z|c\+\+|compression|bsm|iconv|swift/[\w.]+)(?:\.[\w]+)*\.dylib',dep)
        swift=re.fullmatch(r'(?:/usr/lib/swift/|@rpath/)libswift\w+\.dylib',dep)
        require((match and match[1] in framework) or system or swift,dep)
mode=sys.argv[1]
if mode in ('source','native'):
    directory(Path('../app'))
    plain(Path('build.sh'))
    plain(Path('../LICENSE'))
    require(digest(Path('../LICENSE'))==licenseHash,'LICENSE')
    checkfiles('native',[n+'.swift' for n in native]+['Info.plist'])
    checkfiles('shared',['InferenceWire.swift','TrustedModels.swift'])
    checkfiles('worker',['main.swift','InferenceService.swift','Inference.plist','Inference.entitlements'])
    plist(Path('native/Info.plist'),host)
    plist(Path('worker/Inference.plist'),child)
    plist(Path('worker/Inference.entitlements'),ent)
    for directoryName in ('native','worker','shared'):
        allowed=set('Foundation Dispatch CryptoKit Darwin Security'.split())
        if directoryName=='native':
            allowed.update('AppKit WebKit UniformTypeIdentifiers CoreFoundation CoreGraphics CoreImage CoreText Vision ImageIO ImageCaptureCore PDFKit zlib'.split())
        if directoryName=='worker': allowed.add('CoreML')
        for p in Path(directoryName).glob('*.swift'):
            for imp in re.findall(r'(?m)^\s*(?:@\w+\s+)*import\s+(\w+)',p.read_text()):
                require(imp in allowed or (p.name=='AIKeychain.swift' and imp=='LocalAuthentication'),p)
    if mode=='source':
        checkfiles('web',web)
        page(Path('web'),[])
elif mode=='images':
    image(Path(sys.argv[2]),False)
    image(Path(sys.argv[3]),True)
elif mode=='inner':
    signature(Path(sys.argv[2]),childID,ent)
elif mode=='signed':
    root=Path(sys.argv[2])
    directory(root)
    x='Contents/XPCServices/YJInference.xpc'
    dirs={'Contents','Contents/MacOS','Contents/Resources','Contents/Resources/web','Contents/_CodeSignature',
          'Contents/XPCServices',x,x+'/Contents',x+'/Contents/MacOS',x+'/Contents/_CodeSignature'}
    programs={'Contents/MacOS/YingJian',x+'/Contents/MacOS/YJInference'}
    files=programs|{'Contents/Info.plist','Contents/Resources/LICENSE','Contents/_CodeSignature/CodeResources',
                    x+'/Contents/Info.plist',x+'/Contents/_CodeSignature/CodeResources'}|{'Contents/Resources/web/'+n for n in web}
    require(len(dirs)==10 and len(files)==44 and stat.S_IMODE(root.stat().st_mode)==0o755,root)
    for p in root.rglob('*'):
        key=p.relative_to(root).as_posix()
        if key in dirs:
            directory(p)
            dirs.remove(key)
            perm=0o755
        else:
            require(key in files,p)
            plain(p)
            files.remove(key)
            perm=0o755 if key in programs else 0o644
        require(stat.S_IMODE(p.stat().st_mode)==perm,p)
    require(not dirs and not files,(dirs,files))
    plist(root/'Contents/Info.plist',host)
    plist(root/x/'Contents/Info.plist',child)
    require(digest(root/'Contents/Resources/LICENSE')==licenseHash,'包内许可')
    page(root/'Contents/Resources/web',[sys.argv[3]])
    signature(root/x,childID,ent)
    signature(root,hostID,{})
else: raise SystemExit('未知校验阶段')
PY
}

compile() {
    xcrun swiftc -O -target arm64-apple-macos13 -module-cache-path "$modules" native/*.swift shared/*.swift -o "$1"
    xcrun swiftc -O -target arm64-apple-macos13 -module-cache-path "$modules" worker/*.swift shared/*.swift -o "$2"
    audit images "$1" "$2"
}
if [[ "${1:-}" == --native-only ]]; then
    audit native
    mkdir -p "$YJ_QA_ROOT/wren"
    tmp=$(mktemp -d "$YJ_QA_ROOT/wren/native.XXXXXX")
    compile "$tmp/YingJian" "$tmp/YJInference"
    echo "仅联编完成 $tmp"
    exit 0
fi
audit source
[[ ! -e "$target" ]] || { echo '已有候选，请先归档。' >&2; exit 1; }
mkdir -p "$out"
stage=$(mktemp -d "$out/.yj-build.XXXXXX")
bundle="$stage/影简-Stage9B1.app"
contents="$bundle/Contents"
xpc="$contents/XPCServices/YJInference.xpc"
mkdir -p "$contents/MacOS" "$contents/Resources/web" "$xpc/Contents/MacOS"
cp ../LICENSE "$contents/Resources/LICENSE"
cmp ../LICENSE "$contents/Resources/LICENSE"
cp native/Info.plist "$contents/Info.plist"
cp worker/Inference.plist "$xpc/Contents/Info.plist"
cp web/* "$contents/Resources/web/"
policy="default-src 'none'; script-src 'self' file:; style-src 'self' file: 'unsafe-inline'; img-src file: data: blob:; font-src file: data:; base-uri 'none'; form-action 'none'; connect-src 'none'"
CSP="$policy" perl -0777 -i -pe '
    s/(<head\b[^>]*>)/$1<meta http-equiv="Content-Security-Policy" content="$ENV{CSP}">/i or die "Missing HTML head";
' "$contents/Resources/web/index.html"
compile "$contents/MacOS/YingJian" "$xpc/Contents/MacOS/YJInference"
find "$bundle" -type d -exec chmod 0755 {} +
find "$bundle" -type f -exec chmod 0644 {} +
chmod 0755 "$contents/MacOS/YingJian" "$xpc/Contents/MacOS/YJInference"
codesign --force --sign - --timestamp=none --entitlements worker/Inference.entitlements "$xpc"
codesign --verify --strict "$xpc"
audit inner "$xpc"
codesign --force --sign - --timestamp=none "$bundle"
codesign --verify --strict "$xpc"
codesign --verify --strict "$bundle"
codesign --verify --deep --strict "$bundle"
audit signed "$bundle" "$policy"
[[ ! -e "$target" && ! -L "$target" ]] || exit 1
mv -n "$bundle" "$target"
[[ ! -e "$bundle" ]] || exit 1
rmdir "$stage"
echo "已构建 $target"
