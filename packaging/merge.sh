#!/bin/sh
# 把三个包合并成一个全量 deb：com.kun.akunbackup
# 用法: sh packaging/merge.sh <tweak.deb> <helper.deb> <app.deb> [输出目录]
set -e
TWEAK="$1"; HELPER="$2"; APP="$3"; OUT="${4:-packaging/out}"
[ -f "$TWEAK" ] || { echo "缺 tweak deb"; exit 1; }
[ -f "$HELPER" ] || { echo "缺 helper deb"; exit 1; }
[ -f "$APP" ] || { echo "缺 app deb"; exit 1; }

W=$(pwd)/.merge_work
rm -rf "$W"; mkdir -p "$W"/x/twe "$W"/x/helper "$W"/x/app "$W"/m/DEBIAN "$W"/m/var
dpkg-deb -R "$TWEAK"  "$W"/x/twe
dpkg-deb -R "$HELPER" "$W"/x/helper
dpkg-deb -R "$APP"    "$W"/x/app

# payload 合并
cp -a "$W"/x/twe/var/.    "$W"/m/var/
cp -a "$W"/x/helper/var/. "$W"/m/var/
cp -a "$W"/x/app/var/.    "$W"/m/var/

chmod 755 "$W"/m/var/jb/usr/bin/SwitchHelper
chmod 755 "$W"/m/var/jb/Library/MobileSubstrate/DynamicLibraries/SessionSwitchTweak.dylib
chmod 644 "$W"/m/var/jb/Library/MobileSubstrate/DynamicLibraries/SessionSwitchTweak.plist
chmod 644 "$W"/m/var/jb/Library/LaunchDaemons/com.kun.switchhelper.plist
chmod 755 "$W"/m/var/jb/Applications/SwitchPad.app/SwitchPad
find "$W"/m/var/jb/Applications/SwitchPad.app -type d -exec chmod 755 {} \;
find "$W"/m/var/jb/Applications/SwitchPad.app -type f ! -name SwitchPad -exec chmod 644 {} \;

cat > "$W"/m/DEBIAN/control <<'EOF'
Package: com.kun.akunbackup
Name: AKUN备份
Version: 1.0.1
Architecture: iphoneos-arm64
Section: Applications
Depends: ellekit
Maintainer: kun <kun@local>
Description: AKUN备份全量包：控制台 App + 特权助手（备份/还原/导入导出）+ 参数注入 dylib，一个包装完。
EOF

cat > "$W"/m/DEBIAN/postinst <<'EOF'
#!/bin/sh
PLIST=/var/jb/Library/LaunchDaemons/com.kun.switchhelper.plist
if [ -f "$PLIST" ]; then
  launchctl bootout system "$PLIST" >/dev/null 2>&1
  launchctl bootstrap system "$PLIST" >/dev/null 2>&1
fi
if command -v uicache >/dev/null 2>&1; then
  uicache -p /var/jb/Applications/SwitchPad.app >/dev/null 2>&1
fi
exit 0
EOF

cat > "$W"/m/DEBIAN/postrm <<'EOF'
#!/bin/sh
PLIST=/var/jb/Library/LaunchDaemons/com.kun.switchhelper.plist
if [ -f "$PLIST" ]; then
  launchctl bootout system "$PLIST" >/dev/null 2>&1
fi
if command -v uicache >/dev/null 2>&1; then
  uicache -p /var/jb/Applications/SwitchPad.app >/dev/null 2>&1
fi
exit 0
EOF
chmod 755 "$W"/m/DEBIAN/postinst "$W"/m/DEBIAN/postrm

mkdir -p "$OUT"
dpkg-deb --root-owner-group -b "$W"/m "$OUT"/com.kun.akunbackup_1.0.0_iphoneos-arm64.deb
rm -rf "$W"
ls -l "$OUT"
