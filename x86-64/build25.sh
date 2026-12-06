#!/bin/bash
set -o pipefail
umask 022

# Log file for debugging
# 目前支持少部分第三方软件apk 通过打开shell/apk-custom-packages.sh的注释来集成
source shell/apk-custom-packages.sh
echo "第三方apk软件包: $CUSTOM_PACKAGES"
LOGFILE="/tmp/uci-defaults-log.txt"
FILES_DIR="/home/build/immortalwrt/files"
PKG_DIR="/home/build/immortalwrt/packages"
INCLUDE_DOCKER="${INCLUDE_DOCKER:-no}"
echo "Starting 99-custom.sh at $(date)" >> $LOGFILE
echo "编译固件大小为: $PROFILE MB"
echo "Include Docker: $INCLUDE_DOCKER"

echo "Create pppoe-settings"
mkdir -p "$FILES_DIR/etc/config" "$PKG_DIR"

# 创建pppoe配置文件 yml传入环境变量ENABLE_PPPOE等 写入配置文件 供99-custom.sh读取
cat << EOF > "$FILES_DIR/etc/config/pppoe-settings"
enable_pppoe=${ENABLE_PPPOE}
pppoe_account=${PPPOE_ACCOUNT}
pppoe_password=${PPPOE_PASSWORD}
EOF

echo "cat pppoe-settings"
cat "$FILES_DIR/etc/config/pppoe-settings"

github_api_get() {
    local url="$1"
    if [ -n "${GITHUB_TOKEN:-}" ]; then
        curl -fsSL -H "Accept: application/vnd.github+json" -H "Authorization: Bearer ${GITHUB_TOKEN}" "$url"
    else
        curl -fsSL -H "Accept: application/vnd.github+json" "$url"
    fi
}

# apk 本地仓库要求文件名为 <name>-<version>.apk（GitHub Release 资产常带 _x86_64/_all 后缀或将 ~ 替换为 .）
install_canonical_apk() {
    local src="$1"
    local dst_dir="$2"
    local apk_bin="/home/build/immortalwrt/staging_dir/host/bin/apk"
    [ -x "$apk_bin" ] || apk_bin=$(command -v apk 2>/dev/null || true)
    local canonical=""
    if [ -n "$apk_bin" ]; then
        canonical=$("$apk_bin" adbdump --format json "$src" 2>/dev/null \
            | python3 -c "import sys,json; i=json.load(sys.stdin)['info']; print(f\"{i['name']}-{i['version']}.apk\")" 2>/dev/null || true)
    fi
    if [ -z "$canonical" ]; then
        canonical=$(basename "$src")
    fi
    cp -v "$src" "${dst_dir}/${canonical}"
}

if [ -z "$CUSTOM_PACKAGES" ]; then
  echo "⚪️ 未选择 任何第三方软件包"
else
  # ============= 同步第三方插件库==============
  # 同步第三方软件仓库run/apk
  echo "🔄 正在同步第三方软件仓库 Cloning run file repo..."
  git clone --depth=1 https://github.com/wukongdaily/apk.git /tmp/store-apk-repo || exit 1

  # 拷贝 run/x86 下所有 run 文件和apk文件 到 extra-packages 目录
  mkdir -p /home/build/immortalwrt/extra-packages
  cp -r /tmp/store-apk-repo/run/x86/* /home/build/immortalwrt/extra-packages/

  echo "✅ Run files copied to extra-packages:"
  # 解压并拷贝apk到packages目录
  sh shell/apk-prepare-packages.sh || exit 1
  ls -lah "$PKG_DIR/"
fi

mkdir -p "$PKG_DIR"

# ============= 更新 Bandix 为上游最新 Release APK（失败时回退到 wukongdaily/apk） =============
if echo "$CUSTOM_PACKAGES" | grep -qw "bandix"; then
    echo "🔄 正在获取 Bandix 上游最新 Release APK..."
    BANDIX_TMP="/tmp/bandix-dl"
    rm -rf "$BANDIX_TMP"
    mkdir -p "$BANDIX_TMP"
    BANDIX_CORE_URL=$(github_api_get "https://api.github.com/repos/timsaya/openwrt-bandix/releases/latest" \
        | python3 -c "import sys,json; d=json.load(sys.stdin); print(next((a['browser_download_url'] for a in d.get('assets',[]) if a['name'].startswith('bandix-') and a['name'].endswith('_x86_64.apk')), ''))" 2>/dev/null || true)
    BANDIX_LUCI_JSON=$(github_api_get "https://api.github.com/repos/timsaya/luci-app-bandix/releases/latest" 2>/dev/null || true)
    BANDIX_APP_URL=$(printf '%s' "$BANDIX_LUCI_JSON" \
        | python3 -c "import sys,json; d=json.load(sys.stdin); print(next((a['browser_download_url'] for a in d.get('assets',[]) if a['name'].startswith('luci-app-bandix-') and a['name'].endswith('_all.apk')), ''))" 2>/dev/null || true)
    BANDIX_ZH_URL=$(printf '%s' "$BANDIX_LUCI_JSON" \
        | python3 -c "import sys,json; d=json.load(sys.stdin); print(next((a['browser_download_url'] for a in d.get('assets',[]) if a['name'].startswith('luci-i18n-bandix-zh-cn-') and a['name'].endswith('_all.apk')), ''))" 2>/dev/null || true)

    if [ -n "$BANDIX_CORE_URL" ] && [ -n "$BANDIX_APP_URL" ] && [ -n "$BANDIX_ZH_URL" ] \
        && curl -fsSL "$BANDIX_CORE_URL" -o "$BANDIX_TMP/$(basename "$BANDIX_CORE_URL")" \
        && curl -fsSL "$BANDIX_APP_URL" -o "$BANDIX_TMP/$(basename "$BANDIX_APP_URL")" \
        && curl -fsSL "$BANDIX_ZH_URL" -o "$BANDIX_TMP/$(basename "$BANDIX_ZH_URL")"; then
        rm -f "$PKG_DIR"/bandix-*.apk "$PKG_DIR"/luci-app-bandix-*.apk "$PKG_DIR"/luci-i18n-bandix-*.apk
        for apk_file in "$BANDIX_TMP"/*.apk; do
            install_canonical_apk "$apk_file" "$PKG_DIR" || exit 1
        done
        echo "✅ 已更新 Bandix 为上游最新 Release APK"
    else
        echo "⚠️ 获取 Bandix 上游最新 Release 失败，继续使用第三方仓库中的 APK"
    fi
    rm -rf "$BANDIX_TMP"
fi

# ============= 集成 direct-guard（FogMoe/openwrt-direct-guard 最新 Release APK） =============
echo "🔄 正在下载并校验 direct-guard 最新 Release APK..."
DG_TMP="/tmp/direct-guard-dl"
rm -rf "$DG_TMP"
mkdir -p "$DG_TMP"
curl -fsSL "https://github.com/FogMoe/openwrt-direct-guard/releases/latest/download/SHA256SUMS" -o "$DG_TMP/SHA256SUMS" \
    || { echo "❌ 下载 direct-guard SHA256SUMS 失败"; exit 1; }
DG_LINE=$(grep '\.apk$' "$DG_TMP/SHA256SUMS" | head -n1)
DG_SHA=$(printf '%s\n' "$DG_LINE" | awk '{print $1}')
DG_FILE=$(printf '%s\n' "$DG_LINE" | awk '{print $2}' | sed 's/^\*//')
if [ -z "$DG_SHA" ] || [ -z "$DG_FILE" ]; then
    echo "❌ 无法从 SHA256SUMS 解析 direct-guard APK 文件名"
    exit 1
fi
curl -fsSL "https://github.com/FogMoe/openwrt-direct-guard/releases/latest/download/${DG_FILE}" -o "$DG_TMP/${DG_FILE}" \
    || { echo "❌ 下载 ${DG_FILE} 失败"; exit 1; }
DG_ACTUAL_SHA=$(sha256sum "$DG_TMP/${DG_FILE}" | awk '{print $1}')
if [ "$DG_ACTUAL_SHA" != "$DG_SHA" ]; then
    echo "❌ direct-guard SHA256 校验失败: expected=${DG_SHA}, actual=${DG_ACTUAL_SHA}"
    exit 1
fi
rm -f "$PKG_DIR"/direct-guard-*.apk
install_canonical_apk "$DG_TMP/${DG_FILE}" "$PKG_DIR" || exit 1
rm -rf "$DG_TMP"
echo "✅ direct-guard APK 校验通过并已放入 packages/"

# ============= 集成 Open-Box（liandu2024/Open-Box 最新 Release） =============
echo "🔄 正在下载并校验 Open-Box 最新 x64 Release..."
OB_TMP="/tmp/open-box-dl"
OB_ROOT="$FILES_DIR/opt/open-box"
rm -rf "$OB_TMP" "$OB_ROOT"
mkdir -p "$OB_TMP" "$OB_ROOT"
OB_BASE_URL="https://github.com/liandu2024/Open-Box/releases/latest/download"
curl -fsSL "${OB_BASE_URL}/open-box-linux-x64.tar.gz" -o "$OB_TMP/open-box-linux-x64.tar.gz" \
    || { echo "❌ 下载 open-box-linux-x64.tar.gz 失败"; exit 1; }
curl -fsSL "${OB_BASE_URL}/open-box-linux-x64.tar.gz.sha256" -o "$OB_TMP/open-box-linux-x64.tar.gz.sha256" \
    || { echo "❌ 下载 open-box-linux-x64.tar.gz.sha256 失败"; exit 1; }
OB_EXPECTED_SHA=$(awk '{print $1; exit}' "$OB_TMP/open-box-linux-x64.tar.gz.sha256")
OB_ACTUAL_SHA=$(sha256sum "$OB_TMP/open-box-linux-x64.tar.gz" | awk '{print $1}')
if [ -z "$OB_EXPECTED_SHA" ] || [ "$OB_ACTUAL_SHA" != "$OB_EXPECTED_SHA" ]; then
    echo "❌ Open-Box SHA256 校验失败: expected=${OB_EXPECTED_SHA}, actual=${OB_ACTUAL_SHA}"
    exit 1
fi
echo "✅ Open-Box SHA256 校验通过: ${OB_ACTUAL_SHA}"

tar -xzf "$OB_TMP/open-box-linux-x64.tar.gz" -C "$OB_ROOT" \
    || { echo "❌ 解压 open-box-linux-x64.tar.gz 失败"; exit 1; }
chown -R 0:0 "$OB_ROOT"
rm -rf "$OB_TMP"

# 映射到 OpenWrt 对应目录（与官方 install.sh 保持一致，不预置任何现网 data/etc 敏感文件）
mkdir -p \
    "$OB_ROOT/data" \
    "$OB_ROOT/etc" \
    "$FILES_DIR/etc/init.d" \
    "$FILES_DIR/usr/bin" \
    "$FILES_DIR/www/luci-static/resources/view/openbox" \
    "$FILES_DIR/usr/share/luci/menu.d" \
    "$FILES_DIR/usr/share/rpcd/acl.d" \
    "$FILES_DIR/lib/upgrade/keep.d"

cp "$OB_ROOT/openwrt/initd/openbox" "$FILES_DIR/etc/init.d/openbox" || exit 1
cp "$OB_ROOT/openwrt/initd/openbox-panel" "$FILES_DIR/etc/init.d/openbox-panel" || exit 1
chmod 755 "$FILES_DIR/etc/init.d/openbox" "$FILES_DIR/etc/init.d/openbox-panel"

chmod 755 "$OB_ROOT/openwrt/bin/open-box"
ln -sf /opt/open-box/openwrt/bin/open-box "$FILES_DIR/usr/bin/open-box"

cp "$OB_ROOT/openwrt/luci/htdocs/luci-static/resources/view/openbox/"*.js \
    "$FILES_DIR/www/luci-static/resources/view/openbox/" || exit 1
chmod 644 "$FILES_DIR/www/luci-static/resources/view/openbox/"*.js

cp "$OB_ROOT/openwrt/luci/root/usr/share/luci/menu.d/luci-app-openbox.json" \
    "$FILES_DIR/usr/share/luci/menu.d/luci-app-openbox.json" || exit 1
chmod 644 "$FILES_DIR/usr/share/luci/menu.d/luci-app-openbox.json"

cp "$OB_ROOT/openwrt/luci/root/usr/share/rpcd/acl.d/luci-app-openbox.json" \
    "$FILES_DIR/usr/share/rpcd/acl.d/luci-app-openbox.json" || exit 1
chmod 644 "$FILES_DIR/usr/share/rpcd/acl.d/luci-app-openbox.json"

cat << 'EOF' > "$FILES_DIR/lib/upgrade/keep.d/open-box"
/opt/open-box/data
/opt/open-box/etc
EOF
chmod 644 "$FILES_DIR/lib/upgrade/keep.d/open-box"
echo "✅ Open-Box 已集成至 files/"

# ============= 集成 Muse Gadget（burndown/luci-muse-gadget + Meta SDK + websockets） =============
echo "🔄 正在集成 Muse Gadget（仅代码与默认模板，不含任何配对凭据）..."
MG_TMP="/tmp/musegadget-dl"
MG_CODE="$FILES_DIR/usr/lib/musegadget"
rm -rf "$MG_TMP" "$MG_CODE"
mkdir -p "$MG_TMP" "$MG_CODE/lib"
git clone --depth=1 https://github.com/burndown/luci-muse-gadget.git "$MG_TMP/luci-muse-gadget" \
    || { echo "❌ 克隆 burndown/luci-muse-gadget 失败"; exit 1; }

MG_SDK_REF=$(sed -n 's/^SDK_REF=//p' "$MG_TMP/luci-muse-gadget/install.sh" | head -n1)
MG_SDK_REF="${MG_SDK_REF:-74a5e2d7fc895f109f83a9a1dbed705dbcd8b1ff}"
MG_WS_VER=$(sed -n 's/^WEBSOCKETS_VERSION=//p' "$MG_TMP/luci-muse-gadget/install.sh" | head -n1)
MG_WS_VER="${MG_WS_VER:-15.0.1}"

curl -fsSL "https://codeload.github.com/facebookincubator/muse-gadget-sdk/tar.gz/${MG_SDK_REF}" \
    | tar -xz -C "$MG_TMP" || { echo "❌ 下载 muse-gadget-sdk (${MG_SDK_REF}) 失败"; exit 1; }
MG_SDK_SRC=$(echo "$MG_TMP"/muse-gadget-sdk-*/linux/src/musegadget)
if [ ! -f "$MG_SDK_SRC/__init__.py" ]; then
    echo "❌ 未找到 muse-gadget-sdk 源码: $MG_SDK_SRC"
    exit 1
fi

cp -r "$MG_SDK_SRC" "$MG_CODE/musegadget" || exit 1
find "$MG_CODE/musegadget" -name __pycache__ -prune -exec rm -rf {} +
cp -r "$MG_TMP/luci-muse-gadget/files/usr/lib/musegadget/musegadget_router" "$MG_CODE/musegadget_router" || exit 1
find "$MG_CODE/musegadget_router" -name __pycache__ -prune -exec rm -rf {} +

# 使用纯 Python wheel (py3-none-any.whl) 并校验 PyPI SHA256，避免宿主机 glibc 扩展混入 musl 固件
python3 - "$MG_WS_VER" "$MG_CODE/lib" << 'PYEOF' || { echo "❌ 安装 websockets==${MG_WS_VER} 失败"; exit 1; }
import hashlib
import json
import os
import sys
import urllib.request
import zipfile

ver, dest = sys.argv[1], sys.argv[2]
with urllib.request.urlopen(f"https://pypi.org/pypi/websockets/{ver}/json", timeout=30) as resp:
    meta = json.load(resp)

whl = next((u for u in meta["urls"] if u["filename"].endswith("-py3-none-any.whl")), None)
if not whl:
    raise RuntimeError(f"No py3-none-any wheel found for websockets=={ver}")

tmp_whl = "/tmp/websockets.whl"
urllib.request.urlretrieve(whl["url"], tmp_whl)
with open(tmp_whl, "rb") as f:
    actual = hashlib.sha256(f.read()).hexdigest()
expected = whl["digests"]["sha256"]
if actual != expected:
    raise RuntimeError(f"SHA256 mismatch for {whl['filename']}: expected={expected}, actual={actual}")

os.makedirs(dest, exist_ok=True)
with zipfile.ZipFile(tmp_whl) as zf:
    zf.extractall(dest)
os.remove(tmp_whl)
print(f"✅ 已安装并校验 {whl['filename']} -> {dest}")
PYEOF

mkdir -p \
    "$FILES_DIR/etc/config" \
    "$FILES_DIR/etc/init.d" \
    "$FILES_DIR/etc/musegadget" \
    "$FILES_DIR/usr/libexec/rpcd" \
    "$FILES_DIR/usr/share/rpcd/acl.d" \
    "$FILES_DIR/usr/share/luci/menu.d" \
    "$FILES_DIR/www/luci-static/resources/view/musegadget" \
    "$FILES_DIR/lib/upgrade/keep.d"

cp "$MG_TMP/luci-muse-gadget/files/etc/config/musegadget" "$FILES_DIR/etc/config/musegadget" || exit 1
cp "$MG_TMP/luci-muse-gadget/files/etc/init.d/musegadget" "$FILES_DIR/etc/init.d/musegadget" || exit 1
cp "$MG_TMP/luci-muse-gadget/files/usr/libexec/rpcd/musegadget" "$FILES_DIR/usr/libexec/rpcd/musegadget" || exit 1
cp "$MG_TMP/luci-muse-gadget/files/usr/share/rpcd/acl.d/luci-app-musegadget.json" "$FILES_DIR/usr/share/rpcd/acl.d/luci-app-musegadget.json" || exit 1
cp "$MG_TMP/luci-muse-gadget/files/usr/share/luci/menu.d/luci-app-musegadget.json" "$FILES_DIR/usr/share/luci/menu.d/luci-app-musegadget.json" || exit 1
cp "$MG_TMP/luci-muse-gadget/files/www/luci-static/resources/view/musegadget/main.js" "$FILES_DIR/www/luci-static/resources/view/musegadget/main.js" || exit 1

chmod 644 "$FILES_DIR/etc/config/musegadget" \
    "$FILES_DIR/usr/share/rpcd/acl.d/luci-app-musegadget.json" \
    "$FILES_DIR/usr/share/luci/menu.d/luci-app-musegadget.json" \
    "$FILES_DIR/www/luci-static/resources/view/musegadget/main.js"
chmod 755 "$FILES_DIR/etc/init.d/musegadget" "$FILES_DIR/usr/libexec/rpcd/musegadget"
chmod 700 "$FILES_DIR/etc/musegadget"

cat << 'EOF' > "$FILES_DIR/lib/upgrade/keep.d/musegadget"
/etc/musegadget
EOF
chmod 644 "$FILES_DIR/lib/upgrade/keep.d/musegadget"

chown -R 0:0 "$MG_CODE"
rm -rf "$MG_TMP"
echo "✅ Muse Gadget 已集成至 files/"


# 输出调试信息
echo "$(date '+%Y-%m-%d %H:%M:%S') - 开始构建固件..."

# ============= imm仓库内的插件==============
# 定义所需安装的包列表 下列插件你都可以自行删减
PACKAGES=""
PACKAGES="$PACKAGES curl"
PACKAGES="$PACKAGES luci-i18n-diskman-zh-cn"
PACKAGES="$PACKAGES luci-i18n-firewall-zh-cn"
PACKAGES="$PACKAGES luci-theme-argon"
PACKAGES="$PACKAGES luci-app-argon-config"
PACKAGES="$PACKAGES luci-i18n-argon-config-zh-cn"
#25.12
PACKAGES="$PACKAGES luci-i18n-package-manager-zh-cn"
PACKAGES="$PACKAGES luci-i18n-ttyd-zh-cn"
PACKAGES="$PACKAGES openssh-sftp-server"
PACKAGES="$PACKAGES luci-i18n-samba4-zh-cn"
# 文件管理器
PACKAGES="$PACKAGES luci-i18n-filemanager-zh-cn"
# 静态文件服务器dufs(推荐)
PACKAGES="$PACKAGES luci-i18n-dufs-zh-cn"
# ======== shell/apk-custom-packages.sh =======
# 合并imm仓库以外的第三方插件 暂时注释
PACKAGES="$PACKAGES $CUSTOM_PACKAGES"
#add by heigao
PACKAGES="$PACKAGES luci-app-upnp"
PACKAGES="$PACKAGES luci-app-ddns-go"
PACKAGES="$PACKAGES luci-app-autoreboot"
PACKAGES="$PACKAGES luci-app-airplay2"
PACKAGES="$PACKAGES luci-app-advanced-reboot"
PACKAGES="$PACKAGES luci-app-arpbind"
PACKAGES="$PACKAGES luci-proto-wireguard"

# Open-Box 与透明代理/防直连所需内核模块与工具（移除 openclash 后仍需保留）
PACKAGES="$PACKAGES kmod-tun kmod-nft-tproxy kmod-inet-diag kmod-nft-queue kmod-nfnetlink-queue kmod-nft-nat kmod-veth"
PACKAGES="$PACKAGES conntrack ip-full bash luci-compat unzip"

# direct-guard 防直连护盾
PACKAGES="$PACKAGES direct-guard"

# Muse Gadget 运行时依赖
PACKAGES="$PACKAGES python3 python3-cryptography python3-pip shadow-useradd"


# 判断是否需要编译 Docker 插件
if [ "$INCLUDE_DOCKER" = "yes" ]; then
    PACKAGES="$PACKAGES luci-i18n-dockerman-zh-cn"
    echo "Adding package: luci-i18n-dockerman-zh-cn"
fi

# 若构建openclash 则添加内核
if echo "$PACKAGES" | grep -q "luci-app-openclash"; then
    echo "✅ 已选择 luci-app-openclash，添加 openclash core"
    mkdir -p files/etc/openclash/core
    # Download clash_meta
    META_URL="https://raw.githubusercontent.com/vernesong/OpenClash/core/master/meta/clash-linux-amd64-v1.tar.gz"
    wget -qO- $META_URL | tar xOvz > files/etc/openclash/core/clash_meta
    chmod +x files/etc/openclash/core/clash_meta
    # Download GeoIP and GeoSite
    wget -q https://github.com/Loyalsoldier/v2ray-rules-dat/releases/latest/download/geoip.dat -O files/etc/openclash/GeoIP.dat
    wget -q https://github.com/Loyalsoldier/v2ray-rules-dat/releases/latest/download/geosite.dat -O files/etc/openclash/GeoSite.dat
    # Download latest openclash Client
    URL=$(curl -s https://api.github.com/repos/vernesong/OpenClash/releases/latest \
      | grep "browser_download_url.*apk" \
      | head -n1 \
      | cut -d '"' -f 4)
    echo "OpenClash latest apk: $URL"
    wget "$URL" -P "$PKG_DIR/"
else
    echo "⚪️ 未选择 luci-app-openclash"
fi

if echo "$PACKAGES" | grep -q "luci-app-ssr-plus"; then
    echo "✅ 已选择 luci-app-ssr-plus，添加 mihomo core"
    mkdir -p files/usr/bin
    # Download mihomo
    MIHOMO_URL="https://github.com/MetaCubeX/mihomo/releases/download/v1.19.24/mihomo-linux-amd64-compatible-v1.19.24.gz"
    mkdir -p files/usr/bin
    wget -qO- "$MIHOMO_URL" | gzip -dc > files/usr/bin/mihomo
    chmod +x files/usr/bin/mihomo
    echo "✅ 已下载 mihomo core"
    ls -lah files/usr/bin
else
    echo "⚪️ 未选择 luci-app-ssr-plus"
fi

# 构建镜像
echo "$(date '+%Y-%m-%d %H:%M:%S') - Building image with the following packages:"
echo "$PACKAGES"

make image PROFILE="generic" PACKAGES="$PACKAGES" FILES="$FILES_DIR" ROOTFS_PARTSIZE=$PROFILE

if [ $? -ne 0 ]; then
    echo "$(date '+%Y-%m-%d %H:%M:%S') - Error: Build failed!"
    exit 1
fi

# ============= 构建产物自检 =============
MANIFEST=$(ls /home/build/immortalwrt/bin/targets/x86/64/*.manifest 2>/dev/null | head -n1)
if [ -n "$MANIFEST" ]; then
    echo "🔍 校验构建清单: $MANIFEST"
    for pkg in bandix luci-app-bandix luci-i18n-bandix-zh-cn direct-guard conntrack \
        kmod-nfnetlink-queue kmod-nft-queue kmod-tun kmod-nft-tproxy kmod-inet-diag \
        python3 python3-cryptography shadow-useradd bash curl; do
        if ! grep -Eq "^${pkg}([[:space:]]|$)" "$MANIFEST"; then
            echo "❌ 构建清单缺少预期软件包: $pkg"
            exit 1
        fi
    done
    if grep -Eq "^luci-app-openclash([[:space:]]|$)" "$MANIFEST"; then
        echo "❌ 构建清单仍包含已移除的 luci-app-openclash"
        exit 1
    fi
    if [ "$INCLUDE_DOCKER" != "yes" ]; then
        for docker_pkg in docker dockerd containerd luci-app-dockerman luci-i18n-dockerman-zh-cn; do
            if grep -Eq "^${docker_pkg}([[:space:]]|$)" "$MANIFEST"; then
                echo "❌ INCLUDE_DOCKER=${INCLUDE_DOCKER} 时构建清单仍包含 Docker 相关包: ${docker_pkg}"
                exit 1
            fi
        done
        echo "✅ 已确认构建清单不包含 Docker 相关软件包"
    fi
    echo "✅ 构建清单校验通过，关键软件包版本："
    grep -E "^(bandix|luci-app-bandix|luci-i18n-bandix-zh-cn|direct-guard|conntrack|kmod-nfnetlink-queue|kmod-nft-queue|kmod-tun|kmod-nft-tproxy|kmod-inet-diag|python3|python3-cryptography|shadow-useradd|bash|curl)([[:space:]]|$)" "$MANIFEST" || true
fi

for f in \
    "$FILES_DIR/opt/open-box/bin/openbox-panel" \
    "$FILES_DIR/etc/init.d/openbox" \
    "$FILES_DIR/etc/init.d/openbox-panel" \
    "$FILES_DIR/usr/bin/open-box" \
    "$FILES_DIR/usr/share/luci/menu.d/luci-app-openbox.json" \
    "$FILES_DIR/usr/share/rpcd/acl.d/luci-app-openbox.json" \
    "$FILES_DIR/etc/init.d/musegadget" \
    "$FILES_DIR/etc/config/musegadget" \
    "$FILES_DIR/usr/libexec/rpcd/musegadget" \
    "$FILES_DIR/usr/lib/musegadget/musegadget/__init__.py" \
    "$FILES_DIR/usr/lib/musegadget/musegadget_router/__main__.py" \
    "$FILES_DIR/usr/lib/musegadget/lib/websockets/__init__.py" \
    "$FILES_DIR/usr/share/luci/menu.d/luci-app-musegadget.json" \
    "$FILES_DIR/usr/share/rpcd/acl.d/luci-app-musegadget.json" \
    "$FILES_DIR/www/luci-static/resources/view/musegadget/main.js"; do
    if [ ! -e "$f" ] && [ ! -L "$f" ]; then
        echo "❌ 缺少预期集成文件: $f"
        exit 1
    fi
done
if [ "$(readlink "$FILES_DIR/usr/bin/open-box" 2>/dev/null)" != "/opt/open-box/openwrt/bin/open-box" ]; then
    echo "❌ /usr/bin/open-box 软链目标异常"
    exit 1
fi

for forbidden in \
    "$FILES_DIR/opt/open-box/data/openbox.sqlite" \
    "$FILES_DIR/opt/open-box/etc/config.json" \
    "$FILES_DIR/etc/musegadget/pairing.json" \
    "$FILES_DIR/etc/musegadget/sdk_token" \
    "$FILES_DIR/etc/musegadget/identity.json"; do
    if [ -e "$forbidden" ]; then
        echo "❌ 检测到禁止打包的敏感文件: $forbidden"
        exit 1
    fi
done
echo "✅ 集成文件与安全自检全部通过"

echo "$(date '+%Y-%m-%d %H:%M:%S') - Build completed successfully."
