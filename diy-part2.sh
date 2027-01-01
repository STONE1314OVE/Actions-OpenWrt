#!/bin/bash
# Description: OpenWrt DIY script part 2 (After Update feeds)
set -e

# 1. 卸载 feeds 中可能存在的 dae / daed 冲突包
./scripts/feeds uninstall dae daed luci-app-dae luci-app-daed luci-app-daede 2>/dev/null || true

# 2. 对齐 daeuniverse/honk 官方文档内核要求（保留 cls_bpf/nft_queue 为独立 .ko 模块）
KERNEL_CONFIG_PATH="target/linux/mediatek/filogic/config-*"

for config in $KERNEL_CONFIG_PATH; do
    [ -f "$config" ] || continue
    echo "正在修补内核配置文件: $config"

    sed -i \
        -e '/CONFIG_NET_CLS_BPF=/d' \
        -e '/CONFIG_NET_ACT_BPF=/d' \
        -e '/CONFIG_NFT_QUEUE=/d' \
        -e '/CONFIG_NETFILTER_NETLINK_QUEUE=/d' \
        -e '/CONFIG_MODULE_SIG/d' \
        "$config"

    cat >> "$config" << 'KCFG_EOF'
CONFIG_BPF=y
CONFIG_BPF_SYSCALL=y
CONFIG_BPF_JIT=y
CONFIG_CGROUP_BPF=y
CONFIG_NET_SCHED=y
CONFIG_NET_CLS_ACT=y
CONFIG_NET_XGRESS=y
CONFIG_NET_NS=y
CONFIG_NETKIT=y
CONFIG_XDP_SOCKETS=y
CONFIG_DEBUG_INFO_BTF=y
CONFIG_BPF_EVENTS=y
CONFIG_FTRACE=y
CONFIG_FUNCTION_TRACER=y
CONFIG_DYNAMIC_FTRACE=y
# CONFIG_MODULE_SIG is not set
KCFG_EOF
done

# 3. 强制锁定 Honk / luci-app-honk 运行依赖到 .config
cat >> .config << 'EOF'
CONFIG_KERNEL_NET_NS=y
CONFIG_KERNEL_FUNCTION_TRACER=y
CONFIG_KERNEL_DYNAMIC_FTRACE=y
CONFIG_PACKAGE_ca-bundle=y
CONFIG_PACKAGE_cgi-io=y
CONFIG_PACKAGE_coreutils=y
CONFIG_PACKAGE_coreutils-stat=y
CONFIG_PACKAGE_sqlite3-cli=y
CONFIG_PACKAGE_ucode-mod-socket=y
CONFIG_PACKAGE_usign=y
CONFIG_PACKAGE_kmod-sched-core=y
CONFIG_PACKAGE_kmod-sched-bpf=y
CONFIG_PACKAGE_kmod-veth=y
CONFIG_PACKAGE_kmod-nft-queue=y
EOF

# 4. 修复 Aurora 主题的构建冲突
sed -i 's/npm install/npm install --legacy-peer-deps/g' package/luci-theme-aurora/Makefile

# 5. 下载 aarch64_cortex-a53 架构的 honk 与 luci-app-honk，并提前拉取在线源配置与公钥
echo "=== 正在从 kenzok8/openwrt-honk 下载最新 Release 安装包 ==="
rm -rf honk_apks
mkdir -p honk_apks files/usr/share/honk files/etc/apk/keys files/etc/apk/repositories.d

gh release download -R kenzok8/openwrt-honk \
    --pattern "*aarch64_cortex-a53.apk" \
    --dir honk_apks --clobber

for f in honk_apks/*-aarch64_cortex-a53.apk; do
    [ -f "$f" ] && mv -f "$f" "${f%-aarch64_cortex-a53.apk}.apk"
done

curl -fsSL --retry 3 --connect-timeout 15 \
    https://down.dllkids.xyz/openwrt-feed/openwrt-feed-setup.sh \
    -o files/usr/share/honk/openwrt-feed-setup.sh
chmod 755 files/usr/share/honk/openwrt-feed-setup.sh

curl -fsSL --retry 3 --connect-timeout 15 \
    https://down.dllkids.xyz/openwrt-feed/keys/dllkids-feed.pub.pem \
    -o files/etc/apk/keys/dllkids-feed.pub.pem
echo "https://down.dllkids.xyz/openwrt-feed/25.12/aarch64_cortex-a53/packages.adb" \
    > files/etc/apk/repositories.d/dllkids.list

echo "=== 已规范化命名的 Honk 软件包列表 ==="
ls -lh honk_apks/*.apk

# 6. 在 rootfs 阶段构建本地 APKv3 索引并通过原生 apk add 正式安装（纯离线，无外网依赖）
cat << 'EOF' > honk_apks/install_honk.sh
#!/bin/sh
set -e
TOPDIR="$1"
TARGET_DIR="$2"
APK_BIN="$3"

echo ">>> 正在生成 Honk 本地 APKv3 索引并执行原生安装..."
mkdir -p "$TARGET_DIR/etc/apk"
echo "aarch64_cortex-a53" > "$TARGET_DIR/etc/apk/arch"

cd "$TOPDIR/honk_apks"
ln -sfn . aarch64_cortex-a53
"$APK_BIN" mkndx --allow-untrusted --output packages.adb *.apk
cd "$TOPDIR"

REPO_ARGS="--repository $TOPDIR/honk_apks/packages.adb"
for adb in $(find "$TOPDIR/staging_dir/packages" "$TOPDIR/bin" -name "packages.adb" 2>/dev/null); do
    REPO_ARGS="$REPO_ARGS --repository $adb"
done

"$APK_BIN" --root "$TARGET_DIR" --arch aarch64_cortex-a53 \
    --repositories-file /dev/null $REPO_ARGS \
    --no-cache --no-logfile --preserve-env --allow-untrusted \
    add --no-scripts --force-overwrite "$TOPDIR"/honk_apks/*.apk || \
"$APK_BIN" --root "$TARGET_DIR" --arch aarch64_cortex-a53 \
    --repositories-file /dev/null $REPO_ARGS \
    --no-cache --no-logfile --preserve-env --allow-untrusted \
    add --no-scripts --force-overwrite honk luci-app-honk

chmod 755 "$TARGET_DIR/etc/init.d/honk" "$TARGET_DIR/usr/bin/honk"* "$TARGET_DIR/usr/share/honk"/*.sh "$TARGET_DIR/usr/libexec/rpcd"/* 2>/dev/null || true

if ! "$APK_BIN" --root "$TARGET_DIR" info -e honk >/dev/null 2>&1 || \
   ! "$APK_BIN" --root "$TARGET_DIR" info -e luci-app-honk >/dev/null 2>&1; then
    echo "❌ 错误：APK 包管理器未能识别 honk 或 luci-app-honk 安装状态，终止构建！"
    exit 1
fi
echo "✅ APK 包管理器已正式识别: $("$APK_BIN" --root "$TARGET_DIR" list -I honk luci-app-honk)"
EOF
chmod +x honk_apks/install_honk.sh

grep -q 'honk_apks/install_honk.sh' package/Makefile || \
    sed -i '/\$(call prepare_rootfs,\$(TARGET_DIR),\$(TOPDIR)\/files)/i \\t\$(TOPDIR)/honk_apks/install_honk.sh "\$(TOPDIR)" "\$(TARGET_DIR)" "\$(STAGING_DIR_HOST)/bin/apk"' package/Makefile

# 7. 系统初始化定制 (UCI Defaults)
mkdir -p files/etc/uci-defaults
cat > files/etc/uci-defaults/99-custom-settings <<'EOF'
#!/bin/sh

uci set system.@system[0].zram_size_mb='256'
uci set system.@system[0].zram_comp_algo='lzo-rle'
uci set system.@system[0].zram_priority='100'
uci commit system

uci set firewall.@defaults[0].flow_offloading='0'
uci set firewall.@defaults[0].flow_offloading_hw='0'
uci commit firewall

uci set luci.main.mediaurlbase='/luci-static/aurora'
uci set luci.main.resourcebase='/luci-static/resources'
uci set luci.themes.Aurora='/luci-static/aurora'
uci delete luci.themes.Bootstrap 2>/dev/null || true
uci commit luci

mkdir -p /sys/fs/bpf
mountpoint -q /sys/fs/bpf || mount -t bpf bpf /sys/fs/bpf 2>/dev/null || true
for mod in cls_bpf act_bpf veth nfnetlink_queue nft_queue; do
    modprobe "$mod" 2>/dev/null || true
done

mkdir -p /etc/honk /var/lib/honk
chmod 700 /etc/honk /var/lib/honk
chmod 755 /etc/init.d/honk /usr/bin/honk* /usr/share/honk/*.sh /usr/libexec/rpcd/* 2>/dev/null || true
rm -rf /tmp/luci-indexcache /tmp/luci-modulecache

cat >> /etc/sysctl.conf <<'SYSCTL_EOF'
net.ipv4.tcp_congestion_control = bbr
net.core.default_qdisc = fq
net.ipv4.tcp_fastopen = 3
net.core.netdev_max_backlog = 16384
net.core.somaxconn = 4096
net.ipv4.tcp_max_syn_backlog = 8192
net.ipv4.tcp_rmem = 4096 87380 4194304
net.ipv4.tcp_wmem = 4096 16384 4194304
SYSCTL_EOF

sysctl -p >/dev/null 2>&1 || true

exit 0
EOF

chmod +x files/etc/uci-defaults/99-custom-settings
