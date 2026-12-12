#!/bin/bash
# Log file for debugging
# 目前支持少部分第三方软件apk 通过打开shell/apk-custom-packages.sh的注释来集成
source shell/apk-custom-packages.sh
echo "第三方apk软件包: $CUSTOM_PACKAGES"
LOGFILE="/tmp/uci-defaults-log.txt"
echo "Starting 99-custom.sh at $(date)" >> $LOGFILE
echo "编译固件大小为: $PROFILE MB"
echo "Include Docker: $INCLUDE_DOCKER"

echo "Create pppoe-settings"
mkdir -p  /home/build/immortalwrt/files/etc/config

# 创建pppoe配置文件 yml传入环境变量ENABLE_PPPOE等 写入配置文件 供99-custom.sh读取（单引号安全转义且不在日志中打印明文凭据）
sh_quote() {
    printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"
}
{
    printf 'enable_pppoe=%s\n' "$(sh_quote "${ENABLE_PPPOE}")"
    printf 'pppoe_account=%s\n' "$(sh_quote "${PPPOE_ACCOUNT}")"
    printf 'pppoe_password=%s\n' "$(sh_quote "${PPPOE_PASSWORD}")"
} > /home/build/immortalwrt/files/etc/config/pppoe-settings
chmod 600 /home/build/immortalwrt/files/etc/config/pppoe-settings

echo "pppoe-settings created (enable_pppoe=${ENABLE_PPPOE}, credentials redacted)"

if [ -z "$CUSTOM_PACKAGES" ]; then
  echo "⚪️ 未选择 任何第三方软件包"
else
  # ============= 同步第三方插件库==============
  # 同步第三方软件仓库run/apk
  echo "🔄 正在同步第三方软件仓库 Cloning run file repo..."
  git clone --depth=1 https://github.com/wukongdaily/apk.git /tmp/store-apk-repo

  # 拷贝 run/x86 下所有 run 文件和apk文件 到 extra-packages 目录
  mkdir -p /home/build/immortalwrt/extra-packages
  cp -r /tmp/store-apk-repo/run/x86/* /home/build/immortalwrt/extra-packages/

  echo "✅ Run files copied to extra-packages:"
  # 解压并拷贝apk到packages目录（作为保底基础包）
  sh shell/apk-prepare-packages.sh

  # ============= 实时拉取第三方插件官方最新 APK（失败自动回退到 wukongdaily/apk） ==============
  PKG_DIR="/home/build/immortalwrt/packages"

  gh_latest_asset_urls() {
      local repo="$1"
      local pattern="$2"
      local final_url tag assets_html
      final_url=$(curl -fsSLI -o /dev/null -w '%{url_effective}' "https://github.com/${repo}/releases/latest") || return 1
      tag="${final_url##*/}"
      [ -n "$tag" ] && [ "$tag" != "latest" ] || return 1
      assets_html=$(curl -fsSL "https://github.com/${repo}/releases/expanded_assets/${tag}") || return 1
      printf '%s\n' "$assets_html" \
        | grep -oE "/${repo}/releases/download/[^\"]+" \
        | grep -E "$pattern" \
        | awk '!seen[$0]++ {print "https://github.com" $0}'
  }

  # 1. Nikki 官方最新 25.12 x86_64 APK（含 nikki + luci-app-nikki + zh-cn + mihomo-alpha）
  if echo "$CUSTOM_PACKAGES" | grep -q "nikki"; then
      echo "🔄 正在拉取 Nikki 官方最新 25.12 APK..."
      TMP_DIR="/tmp/up-nikki"
      rm -rf "$TMP_DIR" && mkdir -p "$TMP_DIR"
      if curl -fsSL "https://github.com/nikkinikki-org/OpenWrt-nikki/releases/latest/download/nikki_x86_64-openwrt-25.12.tar.gz" -o "$TMP_DIR/nikki.tar.gz" \
        && tar -xzf "$TMP_DIR/nikki.tar.gz" -C "$TMP_DIR" \
        && ls "$TMP_DIR"/nikki-*.apk "$TMP_DIR"/luci-app-nikki-*.apk >/dev/null 2>&1; then
          rm -f "$PKG_DIR"/nikki-*.apk "$PKG_DIR"/luci-app-nikki-*.apk "$PKG_DIR"/luci-i18n-nikki-*.apk "$PKG_DIR"/mihomo-*.apk
          cp -v "$TMP_DIR"/nikki-*.apk "$TMP_DIR"/luci-app-nikki-*.apk "$PKG_DIR"/
          cp -v "$TMP_DIR"/luci-i18n-nikki-zh-cn-*.apk "$PKG_DIR"/ 2>/dev/null || true
          # 仅保留单个 mihomo 提供者（与路由器一致优先 mihomo-alpha，否则回退 mihomo-meta），避免虚拟包歧义
          if ls "$TMP_DIR"/mihomo-alpha-*.apk >/dev/null 2>&1; then
              cp -v "$TMP_DIR"/mihomo-alpha-*.apk "$PKG_DIR"/
          elif ls "$TMP_DIR"/mihomo-meta-*.apk >/dev/null 2>&1; then
              cp -v "$TMP_DIR"/mihomo-meta-*.apk "$PKG_DIR"/
          fi
          echo "✅ Nikki 已更新至官方最新版"
      else
          echo "⚠️ Nikki 官方最新包拉取失败，回退使用基础库版本"
      fi
  fi

  # 2. PassWall2 官方最新 APK + x86_64 依赖包（sing-box/xray-core/geoview/tcping/geoip/geosite）
  if echo "$CUSTOM_PACKAGES" | grep -q "luci-app-passwall2"; then
      echo "🔄 正在拉取 PassWall2 官方最新 APK..."
      TMP_DIR="/tmp/up-pw2"
      rm -rf "$TMP_DIR" && mkdir -p "$TMP_DIR"
      PW2_URLS=$(gh_latest_asset_urls "Openwrt-Passwall/openwrt-passwall2" '(luci-app-passwall2-[^/]+\.apk|luci-i18n-passwall2-zh-cn-[^/]+\.apk|packages_apk_x86_64\.zip)$' || true)
      if [ -n "$PW2_URLS" ]; then
          PW2_OK=1
          for u in $PW2_URLS; do
              curl -fsSL "$u" -o "$TMP_DIR/$(basename "$u")" || PW2_OK=0
          done
          if [ "$PW2_OK" = "1" ] && ls "$TMP_DIR"/luci-app-passwall2-*.apk "$TMP_DIR"/packages_apk_x86_64.zip >/dev/null 2>&1; then
              mkdir -p "$TMP_DIR/deps"
              if command -v unzip >/dev/null 2>&1; then
                  unzip -oq "$TMP_DIR/packages_apk_x86_64.zip" -d "$TMP_DIR/deps"
              else
                  python3 -m zipfile -e "$TMP_DIR/packages_apk_x86_64.zip" "$TMP_DIR/deps"
              fi
              rm -f "$PKG_DIR"/luci-app-passwall2-*.apk "$PKG_DIR"/luci-i18n-passwall2-*.apk \
                    "$PKG_DIR"/geoview-*.apk "$PKG_DIR"/v2ray-geoip-*.apk "$PKG_DIR"/v2ray-geosite-*.apk \
                    "$PKG_DIR"/sing-box-*.apk "$PKG_DIR"/xray-core-*.apk "$PKG_DIR"/tcping-*.apk "$PKG_DIR"/chinadns-ng-*.apk \
                    "$PKG_DIR"/shadowsocksr-libev-ssr-*.apk
              cp -v "$TMP_DIR"/luci-app-passwall2-*.apk "$TMP_DIR"/luci-i18n-passwall2-zh-cn-*.apk "$PKG_DIR"/
              cp -v "$TMP_DIR"/deps/*.apk "$PKG_DIR"/
              echo "✅ PassWall2 及核心依赖已更新至官方最新版"
          else
              echo "⚠️ PassWall2 官方最新包拉取不完整，回退使用基础库版本"
          fi
      fi
  fi

  # 3. Bandix 官方最新 x86_64 APK
  if echo "$CUSTOM_PACKAGES" | grep -q "luci-app-bandix"; then
      echo "🔄 正在拉取 Bandix 官方最新 APK..."
      TMP_DIR="/tmp/up-bandix"
      rm -rf "$TMP_DIR" && mkdir -p "$TMP_DIR"
      B_CORE=$(gh_latest_asset_urls "timsaya/openwrt-bandix" 'bandix-[^/]+_x86_64\.apk$' | head -n1 || true)
      B_LUCI=$(gh_latest_asset_urls "timsaya/luci-app-bandix" '(luci-app-bandix-[^/]+_all\.apk|luci-i18n-bandix-zh-cn-[^/]+_all\.apk)$' || true)
      if [ -n "$B_CORE" ] && [ -n "$B_LUCI" ]; then
          B_OK=1
          for u in $B_CORE $B_LUCI; do
              curl -fsSL "$u" -o "$TMP_DIR/$(basename "$u")" || B_OK=0
          done
          if [ "$B_OK" = "1" ] && ls "$TMP_DIR"/bandix-*.apk "$TMP_DIR"/luci-app-bandix-*.apk >/dev/null 2>&1; then
              rm -f "$PKG_DIR"/bandix-*.apk "$PKG_DIR"/luci-app-bandix-*.apk "$PKG_DIR"/luci-i18n-bandix-*.apk
              # 规范化文件名为 <pkgname>-<pkgver>.apk（GitHub Release 资产带 _x86_64/_all 后缀或将 ~ 转为 .，会导致 apk mkndx 索引与文件名不匹配）
              for f in "$TMP_DIR"/*.apk; do
                  nv=$(python3 -c '
import sys, zlib
d = open(sys.argv[1], "rb").read(8192)
b = zlib.decompressobj(-15).decompress(d[4:]) if d[:4] == b"ADBd" else d
i = b.find(b"ADB.pckg")
if i >= 0:
    p = i + 20
    nlen = b[p]; name = b[p+1:p+1+nlen].decode("ascii")
    p = p + 1 + nlen
    vlen = b[p]; ver = b[p+1:p+1+vlen].decode("ascii")
    print(f"{name}-{ver}")
' "$f" 2>/dev/null || true)
                  if [ -n "$nv" ]; then
                      cp -v "$f" "$PKG_DIR/${nv}.apk"
                  else
                      bn=$(basename "$f" | sed -E 's/_(x86_64|all)\.apk$/.apk/; s/([0-9]{2}\.[0-9]{3}\.[0-9]{5})\.([0-9a-f]{7})/\1~\2/')
                      cp -v "$f" "$PKG_DIR/$bn"
                  fi
              done
              echo "✅ Bandix 已更新至官方最新版"
          else
              echo "⚠️ Bandix 官方最新包拉取失败，回退使用基础库版本"
          fi
      fi
  fi

  # 4. Lucky 官方最新 SNAPSHOT x86_64 APK（sirpdboy）
  if echo "$CUSTOM_PACKAGES" | grep -q "luci-app-lucky"; then
      echo "🔄 正在拉取 Lucky 官方最新 APK..."
      TMP_DIR="/tmp/up-lucky"
      rm -rf "$TMP_DIR" && mkdir -p "$TMP_DIR"
      if curl -fsSL "https://github.com/sirpdboy/luci-app-lucky/releases/latest/download/SNAPSHOT-x86_64.tar.gz" -o "$TMP_DIR/lucky.tar.gz" \
        && tar -xzf "$TMP_DIR/lucky.tar.gz" -C "$TMP_DIR" \
        && find "$TMP_DIR" -name 'lucky-*.apk' | grep -q .; then
          rm -f "$PKG_DIR"/lucky-*.apk "$PKG_DIR"/luci-app-lucky-*.apk "$PKG_DIR"/luci-i18n-lucky-*.apk
          find "$TMP_DIR" -type f -name '*.apk' -exec cp -v {} "$PKG_DIR"/ \;
          echo "✅ Lucky 已更新至官方最新版"
      else
          echo "⚠️ Lucky 官方最新包拉取失败，回退使用基础库版本"
      fi
  fi

  # 5. Partexp 官方最新 SNAPSHOT x86_64 APK（sirpdboy）
  if echo "$CUSTOM_PACKAGES" | grep -q "luci-app-partexp"; then
      echo "🔄 正在拉取 Partexp 官方最新 APK..."
      TMP_DIR="/tmp/up-partexp"
      rm -rf "$TMP_DIR" && mkdir -p "$TMP_DIR"
      if curl -fsSL "https://github.com/sirpdboy/luci-app-partexp/releases/latest/download/SNAPSHOT-x86_64.tar.gz" -o "$TMP_DIR/partexp.tar.gz" \
        && tar -xzf "$TMP_DIR/partexp.tar.gz" -C "$TMP_DIR" \
        && find "$TMP_DIR" -name 'luci-app-partexp-*.apk' | grep -q .; then
          rm -f "$PKG_DIR"/luci-app-partexp-*.apk "$PKG_DIR"/luci-i18n-partexp-*.apk
          find "$TMP_DIR" -type f -name '*.apk' -exec cp -v {} "$PKG_DIR"/ \;
          echo "✅ Partexp 已更新至官方最新版"
      else
          echo "⚠️ Partexp 官方最新包拉取失败，回退使用基础库版本"
      fi
  fi

  # 6. iStore & QuickStart 官方最新 APK（istore.istoreos.com/repo-apk）
  if echo "$CUSTOM_PACKAGES" | grep -qE "luci-app-store|luci-i18n-quickstart"; then
      echo "🔄 正在拉取 iStore / QuickStart 官方最新 APK..."
      TMP_DIR="/tmp/up-istore"
      rm -rf "$TMP_DIR" && mkdir -p "$TMP_DIR"
      fetch_dir_apks() {
          local base_url="$1"
          local pattern="$2"
          local html files f
          html=$(curl -fsSL "$base_url") || return 1
          files=$(printf '%s\n' "$html" | grep -oE 'href="[^"]+\.apk"' | sed 's/^href="//;s/"$//' | grep -E "$pattern" | sort -u)
          [ -n "$files" ] || return 1
          for f in $files; do
              curl -fsSL "${base_url}${f}" -o "$TMP_DIR/$f" || return 1
          done
      }
      if fetch_dir_apks "https://istore.istoreos.com/repo-apk/all/store/" '^(luci-app-store|luci-lib-taskd|luci-lib-xterm|taskd)-' \
        && fetch_dir_apks "https://istore.istoreos.com/repo-apk/all/nas_luci/" '^(luci-app-quickstart|luci-i18n-quickstart-zh-cn)-' \
        && fetch_dir_apks "https://istore.istoreos.com/repo-apk/x86_64/nas/" '^quickstart-'; then
          rm -f "$PKG_DIR"/luci-app-store-*.apk "$PKG_DIR"/luci-lib-taskd-*.apk "$PKG_DIR"/luci-lib-xterm-*.apk "$PKG_DIR"/taskd-*.apk \
                "$PKG_DIR"/quickstart-*.apk "$PKG_DIR"/luci-app-quickstart-*.apk "$PKG_DIR"/luci-i18n-quickstart-*.apk
          cp -v "$TMP_DIR"/*.apk "$PKG_DIR"/
          echo "✅ iStore 与 QuickStart 已更新至官方最新版"
      else
          echo "⚠️ iStore / QuickStart 官方源拉取失败，回退使用基础库版本"
      fi
  fi

  # 7. rtp2httpd：移除 wukongdaily/apk 中的旧版 3.12.2，直接使用 ImmortalWrt 25.12.2 官方源新版（3.16.0+）
  if echo "$CUSTOM_PACKAGES" | grep -q "rtp2httpd"; then
      rm -f "$PKG_DIR"/rtp2httpd-*.apk "$PKG_DIR"/luci-app-rtp2httpd-*.apk "$PKG_DIR"/luci-i18n-rtp2httpd-*.apk
      echo "✅ 已清理旧版本地 rtp2httpd，将直接使用 ImmortalWrt 25.12.2 官方源最新版本"
  fi

  ls -lah "$PKG_DIR"/
fi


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

# 文件管理器
PACKAGES="$PACKAGES luci-i18n-filemanager-zh-cn"
# ======== shell/apk-custom-packages.sh =======
# 合并imm仓库以外的第三方插件 暂时注释
PACKAGES="$PACKAGES $CUSTOM_PACKAGES"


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
    # Download latest openclash Client（优先网页重定向解析，避免 api.github.com 匿名限流）
    URL=$(gh_latest_asset_urls "vernesong/OpenClash" 'luci-app-openclash[^/]*\.apk$' | head -n1 || true)
    if [ -z "$URL" ]; then
        URL=$(curl -fsSL https://api.github.com/repos/vernesong/OpenClash/releases/latest \
          | grep "browser_download_url.*apk" \
          | head -n1 \
          | cut -d '"' -f 4 || true)
    fi
    echo "OpenClash latest apk: $URL"
    if [ -n "$URL" ]; then
        rm -f /home/build/immortalwrt/packages/luci-app-openclash-*.apk
        curl -fsSL "$URL" -o "/home/build/immortalwrt/packages/$(basename "$URL")"
    else
        echo "⚠️ OpenClash 最新 apk 解析失败，将使用仓库内置版本"
    fi
else
    echo "⚪️ 未选择 luci-app-openclash"
fi

if echo "$PACKAGES" | grep -q "luci-app-ssr-plus"; then
    if echo "$PACKAGES" | grep -q "nikki"; then
        echo "ℹ️ 同时选择了 nikki 与 luci-app-ssr-plus，跳过写入 files/usr/bin/mihomo（直接复用 nikki 自带的 mihomo 内核，避免冲突）"
    else
        echo "✅ 已选择 luci-app-ssr-plus，添加 mihomo core"
        mkdir -p files/usr/bin
        # Download mihomo
        MIHOMO_URL="https://github.com/MetaCubeX/mihomo/releases/download/v1.19.24/mihomo-linux-amd64-compatible-v1.19.24.gz"
        wget -qO- "$MIHOMO_URL" | gzip -dc > files/usr/bin/mihomo
        chmod +x files/usr/bin/mihomo
        echo "✅ 已下载 mihomo core"
        ls -lah files/usr/bin
    fi
else
    echo "⚪️ 未选择 luci-app-ssr-plus"
fi

# 构建镜像
echo "$(date '+%Y-%m-%d %H:%M:%S') - Building image with the following packages:"
echo "$PACKAGES"

make image PROFILE="generic" PACKAGES="$PACKAGES" FILES="/home/build/immortalwrt/files" ROOTFS_PARTSIZE=$PROFILE

if [ $? -ne 0 ]; then
    echo "$(date '+%Y-%m-%d %H:%M:%S') - Error: Build failed!"
    exit 1
fi

echo "$(date '+%Y-%m-%d %H:%M:%S') - Build completed successfully."
