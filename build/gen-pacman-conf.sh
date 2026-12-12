#!/usr/bin/env bash
# ============================================================================
# gen-pacman-conf.sh —— 生成【profile 根目录】的 pacman.conf
#
# 为什么需要这个文件：
#   archiso 的 profile 根目录必须有一份 pacman.conf，用来把 packages.x86_64
#   里的包装进 work/x86_64/airootfs。它和 airootfs/etc/pacman.conf 是两回事：
#     - profile/pacman.conf     构建期用，给 mkarchiso
#     - airootfs/etc/pacman.conf 运行期用，装出来的系统里
#
# 少了前者，mkarchiso 会报莫名其妙的
#     realpath: '': No such file or directory
# ——因为它拿着一个空路径去 realpath 了。
#
# 关键点：[build] 源必须指向本机的绝对路径，因为 packages.x86_64 里有
# calamares 等只有本地仓库才有的包。
# ============================================================================
set -euo pipefail

PROFILE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT="$PROFILE_DIR/pacman.conf"
BUILD_REPO="$PROFILE_DIR/airootfs/etc/pacman.d/build-repo"

[[ -d "$BUILD_REPO" ]] || { echo "ERROR: 找不到本地仓库 $BUILD_REPO" >&2; exit 1; }

# ⚠️ [archlinuxcn] 这段是【有就写、没有就跳过】的。
#    之前写死成 Include = /etc/pacman.d/mirrorlist.archlinuxcn，
#    但 CI 的「选镜像源」步骤只建了 /etc/pacman.d/mirrorlist（官方源），
#    那个文件根本不存在。pacman 读不到就直接中断整个配置文件解析：
#        error: config file /etc/pacman.d/mirrorlist.archlinuxcn could not be read
#        error: no usable package repositories configured.
#    ——注意 [core]/[extra] 本来是好的，被这一行连坐了。
#    本机自己构建时想用国内源，手动放一个 mirrorlist.archlinuxcn 进去就会被自动识别。
{
  cat <<'CONF'
[options]
HoldPkg          = pacman glibc
Architecture     = auto
SigLevel         = Required DatabaseOptional
LocalFileSigLevel = Optional
CheckSpace

# ⚠️ 别装文档/手册/许可证。
#    我们这套 138 个包（KDE 全家桶 + LibreOffice + 双内核 + 内核头文件），
#    光 doc/man/info/licenses 就要吃掉好几个 GB。
#    GitHub 标准 runner 的 / 只有 25~30 GB，而构建期峰值需要：
#        airootfs 14 GB + squashfs 6 GB + ISO 6.5 GB ≈ 27 GB
#    去掉文档之后能省下 2~3 GB，正好从"卡在悬崖边"变成"稳稳的"。
#    （官方 releng 是注释掉的，但官方 ISO 根本没装这么多包。）
#
#    ⚠️ 千万别顺手把 usr/share/locale 也加进来 ——
#    我们要中文界面，砍了 locale 中文直接变方块。
#
#    ⚠️ 也【不要】砍 usr/share/licenses：
#    GPL / Apache 那些协议要求分发作品时必须附带许可证全文，
#    官方 archiso releng 的 pacman.conf 里 NoExtract 整行是【注释掉的】，
#    也就是说官方 ISO 是带着许可证发布的。
#    砍掉它属于违反被砍那些包自己的协议，而且它只占 1~3 MB ——
#    4.2 GB 的 ISO 里完全可以忽略，省这点不划算。
NoExtract = usr/share/doc/* usr/share/man/* usr/share/info/*

[core]
Include = /etc/pacman.d/mirrorlist

[extra]
Include = /etc/pacman.d/mirrorlist
CONF

  # ⚠️⚠️ 这里查的必须是【profile 里】的那份，不是宿主机的 /etc ——
  #    因为这个 pacman.conf 是给【chroot 里的 pacman】用的，
  #    里面的 Include = /etc/pacman.d/xxx 指的是 chroot 里的路径，
  #    也就是 profile 的 airootfs/etc/pacman.d/xxx。
  #
  #    之前查的是宿主机的 /etc/pacman.d/mirrorlist.archlinuxcn：
  #      · CI 容器（archlinux:latest）没有这个文件 → 误判成"没有"，
  #        于是 [archlinuxcn] 被省略 —— 【碰巧】保护了构建
  #        （美国 runner 连不上国内 archlinuxcn 源）；
  #      · 换个环境（比如本地装了 archlinuxcn）就变成"有"，
  #        于是写了 Include = /etc/pacman.d/mirrorlist.archlinuxcn，
  #        而 CI 容器里那文件并不存在 → pacman 直接中断：
  #            error: config file ... could not be read
  #            error: no usable package repositories configured.
  #    靠巧合在保护，不是靠设计 —— 现在改成查 profile 里那份，
  #    而且还得【探一下可达性】：文件在不代表当前环境连得上。
  _MLCN_P="$PROFILE_DIR/airootfs/etc/pacman.d/mirrorlist.archlinuxcn"
  _MLCN_OK=0
  if [[ -f "$_MLCN_P" ]]; then
    _u=$(grep -E '^[[:space:]]*Server[[:space:]]*=' "$_MLCN_P" | head -1 | sed -E 's/.*=[[:space:]]*//')
    _u="${_u/\$arch/x86_64}"
    if [[ -n "$_u" ]] && curl -sf -o /dev/null --max-time 12 "${_u}/archlinuxcn.db" 2>/dev/null; then
      _MLCN_OK=1
    fi
  fi
  if [[ "$_MLCN_OK" == "1" ]]; then
    cat <<'CONF'

[archlinuxcn]
Include = /etc/pacman.d/mirrorlist.archlinuxcn
CONF
    echo "  （profile 里且可达的 mirrorlist.archlinuxcn，已加入国内源）"
  elif [[ -f "$_MLCN_P" ]]; then
    echo "  （profile 里有 mirrorlist.archlinuxcn，但【当前环境连不上】→ 跳过国内源）"
    echo "     原因：Include 指向的文件连不上时 pacman 会直接中断整个配置解析。"
    echo "     这不是配置错，是位置决定的（CI 在境外 runner 上）。"
  else
    echo "  （profile 里没有 mirrorlist.archlinuxcn，跳过国内源）"
  fi

  # 自编译的 Calamares 和预编译的 AUR 包都在这儿。
  # SigLevel = Optional TrustAll：这些包是我们自己编的，没签名。
  # 注意用 Server = file://，不是 Include —— Include 是「当配置读」的。
  cat <<CONF

[build]
SigLevel = Optional TrustAll
Server = file://$BUILD_REPO
CONF
} > "$OUT"

echo "已生成 $OUT"
echo "  [build] 源 -> $BUILD_REPO"
ls -1 "$BUILD_REPO"/*.pkg.tar.zst 2>/dev/null | sed 's|.*/|    |' || echo "    (仓库里还没有包)"
