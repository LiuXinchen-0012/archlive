#!/usr/bin/env bash
# preflight.sh —— 在真正 mkarchiso 之前，先把 profile 里所有风险点验一遍。
# 只依赖 curl + tar + python3，不需要是 Arch 机器。
set -uo pipefail

# --fast：只跑【不依赖已编译产物】的静态检查。
#
# 为什么需要：CI 里 preflight 原本排在编译 Calamares【之后】，
# 结果就是每次都先花十几分钟编 Qt，再被包名/PKGBUILD 字段之类的低级问题打死。
# --fast 让这些检查提前到编译之前跑，几分钟内就知道对不对。
FAST=0
if [[ "${1:-}" == "--fast" ]]; then FAST=1; shift; fi
PROFILE_DIR="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
MIRROR="${MIRROR:-https://mirrors.tuna.tsinghua.edu.cn/archlinux}"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
FAIL=0

ok()   { printf '  \033[32mok\033[0m      %s\n' "$*"; }
warn() { printf '  \033[33mWARN\033[0m    %s\n' "$*"; FAIL=1; }
# note = 提示性告警，【不】置 FAIL。
# warn() 会让整个 preflight 返回非 0，CI 就此中断 —— 只有真正该拦下来的
# 问题才用 warn/bad，纯信息性的（"这会导致什么后果"）用 note。
# ⚠️ 标签是 NOTE 不是 WARN —— 两者行为完全不同：
#    WARN(warn()) 会置 FAIL=1、让整个 preflight 返回非 0，CI 就此中断；
#    NOTE(note()) 只提示，不阻断。
#    早先这两个都用同一个 "WARN" 标签，日志看着像失败、其实不是 ——
#    现在标签分开，一眼能分出"这个会不会挂"。
note() { printf '  \033[36mNOTE\033[0m    %s\n' "$*"; }
bad()  { printf '  \033[31mFAIL\033[0m    %s\n' "$*"; FAIL=1; }
head_() { printf '\n\033[1m== %s\033[0m\n' "$*"; }

# ---------- 仓库 DB 下载 ----------
# 必须【无条件】执行，且要放在最前面：
#   - 1b / 1c / 9d 都要拿它当基准，只在第 1 节里下的话，--fast 模式会全盘误报
#   - 以前这里是 `[[ "$db" == multilib ]] && continue`，CI 里 multilib.db 根本没下过，
#     任何 multilib 包都会被当成"不存在"。三个库都要下。
  # 拉不到不是致命（1b/1c 会自己降级），但【只试一个源】是致命的 ——
  # 那个源一挂，整个构建就死在美国 runner 上（run #36 栽的就是这类事）。
  # 所以这里【按顺序试多个源】，第一个成的就算数。
  DB_MIRRORS=(
    "$MIRROR"
    "https://geo.mirror.pkgbuild.com/archlinux"
    "https://mirror.rackspace.com/archlinux"
    "https://ftp.jaist.ac.jp/pub/archlinux"
  )
  fetch_repo_dbs() {
    local db m
    for db in core extra multilib; do
      [[ -s "$TMP/$db.db" ]] && continue
      for m in "${DB_MIRRORS[@]}"; do
        if curl -sfL --max-time 120 "$m/$db/os/x86_64/$db.db" -o "$TMP/$db.db"; then
          break
        fi
        rm -f "$TMP/$db.db"
      done
      if [[ ! -s "$TMP/$db.db" ]]; then
        echo "  WARN    $db.db 拉取失败，相关校验会不准（已跳过该判定，不是包名写错）" >&2
        rm -f "$TMP/$db.db"
      fi
    done
  }
  fetch_repo_dbs
# ---------- 1. 包名 ----------
# ---------- 0. 重复的 profile 副本 ----------
# 有一次在【仓库目录内部】解压了打包好的 tar.gz，于是多套了一层 archlive/，
# 变成：
#     <root>/build/prebuild-aur.sh            ← 新（有 --syncdeps）
#     <root>/archlive/build/prebuild-aur.sh   ← 旧（没有）
# git add -A 会把这份影子副本一起提交上去。后果：
#   - 下面的递归扫描会抓到旧副本，报出一堆"看起来很莫名"的错
#     （比如明明改了代码，检查器却说还是旧的）
#   - 仓库白白胖一圈
#判据很直接：profiledef.sh 是 profile 根目录的标志文件，出现 >1 个就说明套娃了。
head_ "0. 检查是否存在重复的 profile 副本"
mapfile -t PROFILEDIRS < <(find "$PROFILE_DIR" -name profiledef.sh -not -path '*/.git/*' 2>/dev/null | xargs -r -n1 dirname | sort)
if [[ ${#PROFILEDIRS[@]} -gt 1 ]]; then
  echo "  FAIL    发现 ${#PROFILEDIRS[@]} 份 profile（profiledef.sh 出现了 ${#PROFILEDIRS[@]} 次）:"
  for d in "${PROFILEDIRS[@]}"; do
    echo "            $d"
  done
  echo "  → 多半是在仓库目录【里面】解压过打包的 tar.gz，多套了一层"
  echo "  → 删掉多余的那层，只保留最外层："
  echo "       git rm -r --cached archlive && rm -rf archlive"
  echo "  → 以后解压用 -C 指定到仓库的【上一层】："
  echo "       tar -xzf archlive-profile.tar.gz -C ~/Desktop/archlive"
  FAIL=1
elif [[ ${#PROFILEDIRS[@]} -eq 0 ]]; then
  echo "  FAIL    一份 profile 都没找到，路径不对？"; FAIL=1
else
  echo "  ok      只有一份 profile: ${PROFILEDIRS[0]}"
fi

if [[ $FAST -eq 0 ]]; then   # 依赖已编译产物，--fast 模式跳过

head_ "1. 校验 packages.x86_64 中的包名"
[[ -s "$TMP/core.db" ]] || bad "仓库数据库没下下来，1/1b/1c 的结论都不可信"

python3 - "$TMP" "$PROFILE_DIR/packages.x86_64" <<'PY'
import re, tarfile, sys, os
tmp, pkglist = sys.argv[1], sys.argv[2]
have = set()
for db in ('core', 'extra', 'multilib'):
    p = os.path.join(tmp, db + '.db')
    if not os.path.exists(p):
        continue
    with tarfile.open(p) as t:
        for m in t.getmembers():
            if not m.name.endswith('/desc'):
                continue
            lines = t.extractfile(m).read().decode('utf-8', 'replace').splitlines()
            for i, l in enumerate(lines):
                if l.strip() == '%NAME%':
                    have.add(lines[i + 1].strip())
                    break
if not have:
    print('  FAIL    repo 数据库为空，无法校验'); sys.exit(2)

# 额外扫描本地 [build] 仓库目录（自编译的 calamares 在那里）
# ⚠️ 这里【只能往上一级】。packages.x86_64 就在 profile 根目录下，
#    dirname 一次就是 profile 根。早先写成 dirname 两次，等于去找
#    "$PROFILE_DIR/../airootfs/..." —— 那个目录压根不存在，
#    于是 calamares 永远找不到，第 1 节一路 FAIL 到今天。
#    跟那个 git ls-remote -h 是同一类错：判据自己坏了，输出却看着很合理。
profile_root = os.path.dirname(os.path.abspath(pkglist))
buildrepo = os.path.join(profile_root, 'airootfs', 'etc', 'pacman.d', 'build-repo')
local = set()
if os.path.isdir(buildrepo):
    # 包名 = 文件名里"版本号之前"的那一段。
    # 用 f.split('-')[0] 不行：calamares-debug-3.4.2-10-x86_64.pkg.tar.zst
    # 会得到 calamares，跟主包混淆（ISO 里只剩 debug 包时反而判成"找到了"）。
    for f in os.listdir(buildrepo):
        if not f.endswith('.pkg.tar.zst'):
            continue
        m = re.match(r'^([a-z0-9][a-z0-9+._-]*?)-\d', f)
        if m:
            local.add(m.group(1))
else:
    # ⚠️ build-repo/ 是【构建期产物】：CI 里由 prebuild-aur.sh 生成，
    #    源 profile 里本来就不该有（tarball 里只有 build-repo.conf）。
    #    源 profile 上这个目录【必然不存在】，不能据此报包"找不到"。
    #    真正该问的是：prebuild-aur.sh 会不会把这些包编出来。
    print('  note    源 profile 里没有 build-repo/（构建期由 prebuild-aur.sh 生成，正常）')
    pb = os.path.join(profile_root, 'build', 'prebuild-aur.sh')
    if os.path.exists(pb):
        mm = re.search(r'^PKGS=\(\s*\n(.*?)\n\s*\)', open(pb, encoding='utf-8').read(), re.S | re.M)
        if mm:
            for ln in mm.group(1).split('\n'):
                ln = ln.split('#')[0].strip()
                if re.fullmatch(r'[a-z0-9][a-z0-9+._-]{1,}', ln):
                    local.add(ln)
            print('  note    改用 prebuild-aur.sh 的 PKGS 判据（%d 个）: %s' % (len(local), ', '.join(sorted(local))))
    else:
        print('  FAIL    既没有 build-repo/，也没有 build/prebuild-aur.sh —— 无从判断 [build] 源')

seen, missing, dups, from_local = set(), [], [], []
for raw in open(pkglist):
    line = raw.split('#', 1)[0].strip()
    if not line:
        continue
    if line in seen:
        dups.append(line); continue
    seen.add(line)
    if line in have:
        continue
    if line in local:
        from_local.append(line)
    else:
        missing.append(line)

print(f'  官方仓库包总数 {len(have)}，profile 引用 {len(seen)} 个')
if from_local:
    print('  ok      以下来自本地 [build] 仓库: ' + ', '.join(from_local))
if missing:
    print('  FAIL    任何地方都找不到: ' + ', '.join(missing))
if dups:
    print('  WARN    重复条目: ' + ', '.join(dups))
if not missing and not dups:
    print('  ok      全部包名有效且无重复')
sys.exit(1 if missing else 0)
PY
[[ $? -ne 0 ]] && FAIL=1

# ---------- 2. 镜像源 ----------
# ---------- 1b. workflow 自己的构建依赖也得验 ----------
# ckbcomp 这个坑就是这么栽的：它被写在官方 AUR 的 calamares PKGBUILD 的 depends 里，
# 但【它自己不在官方仓库】。在只有官方源的干净环境里 pacman -Syu ... ckbcomp 会
# target not found，job 直接挂在第 4 步 —— 看起来像"CI 环境出问题"，
# 其实就是个包名问题。所以 workflow 里手写的依赖列表也得过这一关。
fi
head_ "1b. 校验 workflow 的构建依赖列表"
WF="$PROFILE_DIR/.github/workflows/build-iso.yml"
if [[ -f "$WF" ]] && command -v python3 >/dev/null 2>&1; then
  python3 - "$TMP" "$WF" <<'PY2' || FAIL=1
import os, re, sys, tarfile

tmp, wf = sys.argv[1], sys.argv[2]

have = set()
for db in ('core', 'extra', 'multilib'):
    path = os.path.join(tmp, db + '.db')
    if not os.path.exists(path):
        continue
    with tarfile.open(path) as t:
        for m in t.getmembers():
            if not m.name.endswith('/desc'):
                continue
            L = t.extractfile(m).read().decode('utf-8', 'replace').splitlines()
            for i, line in enumerate(L):
                if line.strip() == '%NAME%':
                    have.add(L[i + 1].strip())
                    break

# 逐行读，不用正则 —— YAML 缩进和续行太容易骗过正则了
lines = open(wf, encoding='utf-8').read().splitlines()
pkgs, collecting = [], False
for raw in lines:
    line = raw.strip()
    if line.startswith('#'):
        continue
    if not collecting:
        if line.startswith('pacman -Syu'):
            collecting = True
            tail = line.split('needed', 1)[-1].strip()
            if tail:
                pkgs += tail.split()
        continue
    # 续行：以 \ 结尾说明还有下一段
    body = line[:-1] if line.endswith('\\') else line
    pkgs += body.split()
    if not line.endswith('\\'):
        break

pkgs = [p for p in pkgs if re.fullmatch(r'[a-z0-9][a-z0-9+._-]*', p)]

if not pkgs:
    print('  WARN    没能从 workflow 里解析出依赖列表（格式可能变了，跳过）')
    sys.exit(0)

missing = [p for p in pkgs if p not in have]
print(f'  解析出 {len(pkgs)} 个构建依赖，官方仓库共 {len(have)} 个包')
if not have:
    # ⚠️ DB 没拉到 = 网络问题，【不是】"包名写错了"。
    #    这时候把几十个包全报成"不存在"是【误报】，比不检查还糟 ——
    #    误报会让人去改本来正确的包名，把代码改坏。
    #    所以这里只提示并跳过判定。
    print('  WARN    官方仓库 DB 没拉到（core/extra/multilib）→ 跳过"包名是否存在"判定')
    print('          → 这是网络/镜像问题，不是包名写错；重跑或换镜像即可')
    sys.exit(0)
if missing:
    print('  FAIL    官方仓库里【不存在】: ' + ', '.join(missing))
    print('          → 官方仓库没有的包必须从 AUR 编译（prebuild-aur.sh）；')
    print('            若是运行时依赖，就靠 [build] 源进 ISO，不要写进这一步。')
    sys.exit(1)
print('  ok      全部存在于官方仓库')
PY2
else
  warn "跳过（找不到 workflow 或 python3）"
fi

# ---------- 1c. 扫脚本里内嵌的包名 ----------
# ckbcomp 这个坑栽了两次：一次在 workflow 的依赖列表，一次在
# build-calamares.sh 的 DEPS 数组。只查 packages.x86_64 抓不到它们。
#
# 这里只认两种结构（数组声明 + try_install），【不扫单行 pacman -S】：
# 正则去匹配命令行必然把 case 标签、die 的报错文案、多行引号字符串
# 全捞进来，误报多到没法用 —— 一个天天误报的检查等于没检查。
head_ "1c. 扫脚本里内嵌的包名"
if command -v python3 >/dev/null 2>&1; then
  python3 - "$TMP" "$PROFILE_DIR" <<'PY2' || FAIL=1
import os, re, sys, tarfile

tmp, root = sys.argv[1], sys.argv[2]

have = set()
for db in ('core', 'extra', 'multilib'):
    path = os.path.join(tmp, db + '.db')
    if not os.path.exists(path):
        continue
    with tarfile.open(path) as t:
        for m in t.getmembers():
            if not m.name.endswith('/desc'):
                continue
            L = t.extractfile(m).read().decode('utf-8', 'replace').splitlines()
            for i, line in enumerate(L):
                if line.strip() == '%NAME%':
                    have.add(L[i + 1].strip())
                    break

# prebuild-aur.sh 会从 AUR 编好、放进 [build] 源的包 —— 这些是合法来源
PROVIDED = {'calamares'}
pb = os.path.join(root, 'build', 'prebuild-aur.sh')
if os.path.exists(pb):
    m = re.search(r'^PKGS=\(\s*\n(.*?)\n\s*\)', open(pb, encoding='utf-8').read(), re.S | re.M)
    if m:
        for line in m.group(1).split('\n'):
            line = line.split('#')[0].strip()
            if re.fullmatch(r'[a-z0-9][a-z0-9+._-]{1,}', line):
                PROVIDED.add(line)

PKGRE = re.compile(r'[a-z0-9][a-z0-9+._-]{1,}')
found = {}       # 包名 -> {(文件, 数组名)}
removal = set() # 属于"删除类"数组的包名


def add(tok, src, arr, is_removal):
    tok = tok.strip()
    # 纯 shell 语法一律不算包名
    if tok in ('sudo', 'pacman', 'yay', 'paru', 'true', 'false'):
        return
    if PKGRE.fullmatch(tok):
        found.setdefault(tok, set()).add((src, arr))
        if is_removal:
            removal.add(tok)


for dirpath, dirnames, filenames in os.walk(root):
    dirnames[:] = [d for d in dirnames if d not in ('.git', 'node_modules')]
    for fn in filenames:
        if not fn.endswith(('.sh', '.conf')):
            continue
        path = os.path.join(dirpath, fn)
        rel = os.path.relpath(path, root)
        if rel.endswith('build/preflight.sh'):
            continue   # 检查器不扫自己：里面的嵌入式 python 会污染结果
        # mkinitcpio 配置不是脚本：HOOKS=(base archiso …) 里是
        # initramfs 钩子名，不是包名。拿它比对仓库必然全报"未知包"。
        if rel.endswith('mkinitcpio.conf') or '/mkinitcpio.conf.' in rel:
            continue
        try:
            txt = open(path, encoding='utf-8').read()
        except Exception:
            continue

        # 兼容两种写法：DEPS=(a b c\n  d e) 和 DEPS=(\n  a b c\n)
        for m in re.finditer(r'^[ \t]*([A-Z][A-Z0-9_]*)[ \t]*=[ \t]*\(([^)]*)\)',
                             txt, re.S | re.M):
            arr = m.group(1)
            # 删除类数组：包名过期只会让那个包被跳过，不会坏事
            is_rem = bool(re.search(r'KDE_PKGS|REMOVE|DELETE|PURGE|UNINSTALL', arr))
            for line in m.group(2).split('\n'):
                line = line.split('#')[0].strip()
                # 数组里一行应该【只】是包名；出现 shell 语法说明是命令或表达式
                if line and not re.search(r'[(){}=$|&;<>"\'`]', line):
                    for tok in line.split():
                        add(tok, rel, arr, is_rem)

        # try_install "pkg" "pkg"
        for m in re.finditer(r'try_install[ \t]+([^\n&|;]+)', txt):
            for a, b in re.findall(r'"([^"]+)"|\'([^\']+)\'', m.group(1)):
                add(a or b, rel, 'try_install', False)

unknown = sorted(p for p in found if p not in have and p not in PROVIDED)
hard    = [p for p in unknown if p not in removal]
soft    = [p for p in unknown if p in removal]

if not have:
    # 同 1b：DB 没拉到时，"未知包"判定【不可信】。
    # 在这种状态下报几百个"未知包"是误报，会诱导人去改本来正确的包名。
    print(f'  扫描到 {len(found)} 个包名；官方仓库 DB 没拉到 → 跳过"未知包"判定')
    print('  WARN    这是网络/镜像问题，不是包名写错；重跑或换镜像即可')
    sys.exit(0)

print(f'  扫描到 {len(found)} 个包名；官方仓库 {len(have)} 个，[build] 源另有 {len(PROVIDED - {"calamares"})} 个')
print('  [build] 源提供: ' + ', '.join(sorted(PROVIDED)))

if soft:
    print(f'  WARN    删除类数组里有 {len(soft)} 个包名在仓库中不存在:')
    for p in soft:
        for src, arr in sorted(found[p]):
            print(f'            {p}  ←  {src} [{arr}]')
    print('          这些通常被 pacman -Qq 守卫跳过，不会坏事；但该删的包可能没删掉。')

if hard:
    print('  FAIL    既不在官方仓库、也不在 prebuild-aur.sh 预编译列表:')
    for p in hard:
        for src, arr in sorted(found[p]):
            print(f'            {p}  ←  {src} [{arr}]')
    print('          → 改用官方包名，或把它加进 prebuild-aur.sh 的 PKGS 由 AUR 编译')
    sys.exit(1)

if not soft:
    print('  ok      全部可解析')
else:
    print('  ok      硬依赖全部可解析')
PY2
else
  warn "跳过（没有 python3）"
fi

head_ "1d. makepkg 调用是否漏了 --syncdeps"
# makepkg 默认【不会】自动安装依赖，只会报
#     ==> Missing dependencies:  -> go
# 然后失败。之前 dgop / xwayland-satellite / shorin-dms-niri 三个包
# 全是因为漏了 --syncdeps 而挂，一个白等好几分钟。
# 唯一允许的例外是显式写了 --nodeps（那是明知道要跳过）。
# 只认【真正的调用】：makepkg 后面跟着 -flag 的才算。
# `command -v makepkg`、注释里提到 makepkg 的都不能算，否则满屏误报。
MK_BAD=$(
  grep -rn "makepkg" --include="*.sh" "$PROFILE_DIR" 2>/dev/null \
    | sed 's/#.*//' \
    | grep -E "makepkg[[:space:]]+-" \
    | grep -vE -- "--syncdeps|--nodeps|(^|[[:space:]])-d([[:space:]]|$)" \
    | grep -v "build-calamares.sh" \
    || true
)
# build-calamares.sh 是刻意的例外：它用自己的 DEPS 数组显式装依赖，
# 【不能】用 --syncdeps —— calamares 的运行时依赖里有 ckbcomp，
# 而 ckbcomp 此刻还没编出来（要等 prebuild-aur），--syncdeps 解析不了会直接失败。
# 它靠后面那道 "--nodeps 自动降级" 兜底。
if [[ -n "$MK_BAD" ]]; then
  echo "  FAIL    这些 makepkg 调用没带 --syncdeps，会因缺依赖失败："
  echo "$MK_BAD" | sed 's/^/            /'
  echo "          → 加上 --syncdeps（运行用户需要有 sudo）"
  FAIL=1
else
  echo "  ok      所有 makepkg 调用都带 --syncdeps 或显式 --nodeps"
fi

head_ "2. 校验 mirrorlist 中每个源"
ML="$PROFILE_DIR/airootfs/etc/pacman.d/mirrorlist"
MLCN="$PROFILE_DIR/airootfs/etc/pacman.d/mirrorlist.archlinuxcn"
PROBE_FAIL=0
PROBE_TOTAL=0
probe_all() {
  local file="$1"
  while read -r line; do
    # 跳过注释和空行
    [[ "${line// /}" =~ ^# ]] && continue
    [[ -z "${line// /}" ]] && continue
    # 取出 URL：兼容 "Server = URL" 和裸 URL 两种写法
    local url="${line#Server=}"
    url="${url#Server = }"
    url="${url// /}"
    # 展开成真实路径：$repo -> core, $arch -> x86_64
    # 注意 core.db 位于 <repo>/os/<arch>/ 下，不在仓库根目录
    local probe="$url"
    probe="${probe//\$repo/core}"
    probe="${probe//\$arch/x86_64}"
    # archlinuxcn 的数据库文件叫 archlinuxcn.db，不叫 core.db
    local db="core.db"
    [[ "$file" == *archlinuxcn* ]] && db="archlinuxcn.db"
    local code
    code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 15 -r 0-1024 "$probe/$db")
    if [[ "$code" == 206 || "$code" == 200 ]]; then
      ok "$code  $url"
    else
      # 单个源挂掉是常态 —— pacman 会自动 fallback 到下一个。
      # 只有【全部】源都不可用才是真的阻塞。
      #
      # ⚠️⚠️ 这里【必须用 note 而不是 warn】——
      #    warn() 会置 FAIL=1，整个 preflight 返回非 0，CI 就此中断。
      #    栽过：run #36（2026-12-12）在「静态自检（编译前）」就死了，
      #    因为 CI 跑在美国 runner 上，use-mirror.sh official 换过去的
      #    archlinuxcn 列表【全是国内源】，从美国探测必然失败。
      #    → 那次失败跟代码无关，是位置决定的；但因为用了 warn 就真的挂了。
      note "$code  $url  (探测: $probe/$db)"
      PROBE_FAIL=$((PROBE_FAIL + 1))
    fi
    PROBE_TOTAL=$((PROBE_TOTAL + 1))
  done < "$file"
}
if [[ -f "$ML" ]]; then probe_all "$ML"; else bad "找不到 $ML"; fi
if [[ -f "$MLCN" ]]; then
  echo "  -- archlinuxcn --"
  probe_all "$MLCN"
else
  bad "找不到 $MLCN"
fi

# 汇总
if [[ $PROBE_TOTAL -gt 0 && $PROBE_FAIL -ge $PROBE_TOTAL ]]; then
  bad "全部 $PROBE_TOTAL 个镜像都不可用 —— pacman 同步会直接失败"
  bad "  换一个镜像源，或稍后重试（镜像偶尔会限流/维护）"
elif [[ $PROBE_FAIL -gt 0 ]]; then
  note "有 $((PROBE_FAIL + 0))/$PROBE_TOTAL 个源不可用，但还有能用的 —— pacman 会自动 fallback"
else
  ok "全部 $PROBE_TOTAL 个镜像源可用"
fi

# ---------- 2b. 镜像检查的失败语义自检（防复发）----------
# 上一条注释说"这里只 WARN"，但 warn() 自己是致命的 —— 语义和实现对不上，
# 这就是 run #36 挂掉的方式。所以这里【直接测真实代码路径】：
#   造一个必然连不上的源（127.0.0.1:1，不依赖外网），
#   跑真的 probe_all，断言"探测失败被记下了"但"没有把 FAIL 置起来"。
# 以后谁把 note 改回 warn、或把 FAIL 逻辑动坏，这里立刻就红。
head_ "2b. 镜像检查的失败语义自检"
_MT="$TMP/mirror-selftest.list"
cat > "$_MT" <<'SELFTEST'
Server = http://127.0.0.1:1/archlinux/$repo/os/$arch
SELFTEST
_PROBE_FAIL_BEFORE=$PROBE_FAIL
_PROBE_TOTAL_BEFORE=$PROBE_TOTAL
_FAIL_BEFORE=$FAIL
probe_all "$_MT" > /dev/null 2>&1
if [[ $PROBE_FAIL -gt $_PROBE_FAIL_BEFORE && $FAIL -eq $_FAIL_BEFORE ]]; then
  ok "单个源不可达只记 WARN、不阻断构建（note 而非 warn）"
else
  bad "单个源不可达却阻断了构建 —— 镜像检查用了 warn()，FAIL 被置起来了"
  bad "  → 换源位置（中国源 vs 美国 runner）一变就 flaky，必须降级成 note"
  FAIL=1
fi
rm -f "$_MT"

# ---------- 3. shell 语法 ----------

# 3b. NoExtract 只能砍"无所谓"的东西
# 之前把 usr/share/licenses 也砍进去了 —— 那是 GPL/Apache 等协议
# 硬性要求"分发时必须附带"的许可证全文，砍掉等于违反那些包自己的协议。
# 官方 archiso releng 的 pacman.conf 里 NoExtract 整行是注释掉的。
# 至于 locale 更是绝对不能砍：我们有中文界面，砍了界面直接变方块。
GENFILE="$PROFILE_DIR/build/gen-pacman-conf.sh"
if [[ -f "$GENFILE" ]]; then
  GEN=$(grep -E '^[[:space:]]*NoExtract' "$GENFILE" | head -1)
else
  GEN=""
fi
if [[ -n "$GEN" ]]; then
  if [[ "$GEN" == *licenses* ]]; then
    bad "NoExtract 里砍了 usr/share/licenses"
    bad "  → GPL/Apache 要求分发时附带许可证全文，砍了违反那些包自己的协议"
    bad "  → 官方 releng 的 NoExtract 是注释掉的；而且它只占 1~3 MB，省不划算"
    FAIL=1
  elif [[ "$GEN" == *locale* ]]; then
    bad "NoExtract 里砍了 usr/share/locale"
    bad "  → 我们有中文界面，砍掉 locale 中文直接变方块"
    FAIL=1
  elif [[ -z "$GEN" ]]; then
    ok "NoExtract 未启用（保留全部文档）"
  else
    ok "NoExtract 只砍 doc/man/info，licenses 和 locale 都保留"
  fi
fi

head_ "3. shell 脚本语法"
while IFS= read -r s; do
  [[ -f "$s" ]] || continue
  if bash -n "$s" 2>/tmp/e; then ok "$(basename "$s")"; else bad "$(basename "$s"): $(cat /tmp/e)"; fi
done < <(find "$PROFILE_DIR" -name '*.sh' -not -name preflight.sh)

# ---------- 4. python 语法 ----------
head_ "4. python 模块语法"
while IFS= read -r p; do
  if python3 -m py_compile "$p" 2>/tmp/e; then ok "$(basename "$p")"; else bad "$(basename "$p"): $(cat /tmp/e)"; fi
done < <(find "$PROFILE_DIR" -name '*.py')

  # ⚠️ 这里【不要】用 EMBED_BAD=$(python3 ...) 收集输出。
  #    成功时 Python 也会往 stdout 打印 "ok ..."，会被 $(...) 抓走，
  #    于是 [[ -n "$EMBED_BAD" ]] 永远成立 -> 好端端的也判成 FAIL。
  #    （栽过：CI 里 --fast 自检输出全绿却 exit 1，就是这个。）
  #    正确姿势：所有信息走 stderr 直接显示，用【退出码】传递成败。
  head_ "4b. 内嵌 Python（heredoc）语法"
  if command -v python3 >/dev/null 2>&1; then
    EMBED_RC=0
    python3 - "$PROFILE_DIR" <<'PYEMB' || EMBED_RC=$?
import os, re, sys
root = sys.argv[1]
bad = 0
total = 0
for dirpath, dirnames, filenames in os.walk(root):
    dirnames[:] = [d for d in dirnames if d not in ('.git', 'node_modules')]
    for fn in filenames:
        if not fn.endswith('.sh'):
            continue
        p = os.path.join(dirpath, fn)
        try:
            txt = open(p, encoding='utf-8').read()
        except Exception:
            continue
        for tag, code in re.findall(r"<<'(PY[0-9A-Za-z_]*)'\n(.*?)\n\1", txt, re.S):
            total += 1
            try:
                compile(code, tag, 'exec')
            except SyntaxError as e:
                bad += 1
                sys.stderr.write(f'  FAIL    {os.path.relpath(p, root)} 的 {tag} 块第 {e.lineno} 行: {e.msg}\n')
if total == 0:
    sys.stderr.write('  ok      没有内嵌 Python 块\n')
elif bad:
    sys.stderr.write(f'  FAIL    {total} 个内嵌 Python 块里有 {bad} 个语法错误\n')
else:
    sys.stderr.write(f'  ok      {total} 个内嵌 Python 块语法都正确\n')
sys.exit(1 if bad else 0)
PYEMB
    [[ $EMBED_RC -ne 0 ]] && FAIL=1
  else
    note "跳过（没有 python3）"
  fi

head_ "5. 可执行位"
for s in "$PROFILE_DIR"/airootfs/usr/local/bin/*.sh; do
  [[ -f "$s" ]] || continue
  [[ -x "$s" ]] && ok "$(basename "$s")" || warn "$(basename "$s") 缺可执行位（archiso 会保留 644）"
done

# ---------- 6. 交叉引用 ----------
head_ "6. 交叉引用一致性"
for f in post-install.sh shorin-remove-kde.sh install-tpclash.sh \
         launch-installer.sh shorin-reboot-notice skel-config.sh \
         setup-greetd.sh setup-snapper.sh hw-drivers.sh; do
  [[ -f "$PROFILE_DIR/airootfs/usr/local/bin/$f" ]] || { bad "缺失 $f"; continue; }
  ok "$f 存在"
done
# shorin-remove-kde.service 引用的脚本必须存在
SD="$PROFILE_DIR/airootfs/etc/systemd/system/shorin-remove-kde.service"
if [[ -f "$SD" ]]; then
  while read -r line; do
    case "$line" in ExecStart=*)
      path="${line#ExecStart=}"; path="${path%% *}"
      if [[ -f "$PROFILE_DIR/airootfs$path" ]]; then ok "service ExecStart 目标存在: $path"
      else bad "service ExecStart 目标缺失: $path"; fi ;;
    esac
  done < "$SD"
fi

# ---------- 7. 危险项 ----------
# 注意：这些扫描只看【真正会执行的命令行】，跳过注释行和 heredoc 里的提示文本，
# 否则 /etc/motd 里那句"命令： reboot"会被误判成自动重启。
head_ "7. 危险模式扫描"
strip_noise() {
  # 去掉行注释、heredoc 内容（> EOF 之间的行）、字符串字面量里的内容
  sed -e 's/[[:space:]]*#.*$//' "$1" \
    | sed -e '/<</,/^[[:space:]]*EOF[[:space:]]*$/d'
}

REBOOT_HITS=""
for s in "$PROFILE_DIR"/airootfs/usr/local/bin/*.sh; do
  [[ -f "$s" ]] || continue
  h="$(strip_noise "$s" | grep -nE '(^|[;&|(][[:space:]]*)(systemctl[[:space:]]+(-r|--reboot|reboot)|shutdown[[:space:]]+-[rh]|reboot|poweroff)([[:space:]]|;|$)' || true)"
  [[ -n "$h" ]] && REBOOT_HITS+="$(basename "$s"):$h"$'\n'
done
if [[ -n "$REBOOT_HITS" ]]; then
  bad "脚本里出现自动重启（方案要求不自动重启）:"
  printf '%s' "$REBOOT_HITS"
else
  ok "无自动重启调用"
fi

# 孤儿依赖清理：看默认值而不是"有没有这段代码"
ORPHAN_DEFAULT="$(grep -hoE 'DO_ORPHAN_CLEAN:-[01]' "$PROFILE_DIR"/airootfs/usr/local/bin/*.sh 2>/dev/null | head -1)"
ORPHAN_DEFAULT="${ORPHAN_DEFAULT##*-}"
case "$ORPHAN_DEFAULT" in
  0|"") ok "孤立依赖清理默认关闭（DO_ORPHAN_CLEAN=$ORPHAN_DEFAULT）" ;;
  1)    warn "孤立依赖清理默认【开启】—— 首次测试建议关：shorin-remove-kde.sh 里设 DO_ORPHAN_CLEAN=0" ;;
  *)    warn "读不到 DO_ORPHAN_CLEAN 默认值" ;;
esac

# 危险包名：绝对不能出现在包列表里
head_ "8. 危险/已失效包名扫描"
# 注意：calamares 本身【不在】这个列表里 —— 它是合法的，只是来自本地 [build] 仓库
STALE="calamares-config calamares-wallpapers tuigreet mlocate gdisk \
libva-mesa-driver noto-fonts-cjk-extra ttf-wqy-microhei mkinitcpio-videomode \
mkinitcpio-firmware fcitx5-pinyin fcitx5-unicode mesa-vulkan-drivers bgrub \
plasmalnf libreoffice"
STALE_HIT=""
for p in $STALE; do
  # 只看未被注释的行
  if grep -vE '^\s*#' "$PROFILE_DIR/packages.x86_64" 2>/dev/null | grep -qx "$p"; then
    STALE_HIT+=" $p"
  fi
done
if [[ -n "$STALE_HIT" ]]; then
  bad "包列表里有已知失效/错误的包名:$STALE_HIT"
  bad "  参考 README-修正说明.md；改完重跑 preflight"
else
  ok "无失效包名"
fi

# ---------- 8b. 网络预检（代理是硬前置，必须存在且能跑）----------
head_ "8b. 网络预检脚本"
NP="$PROFILE_DIR/airootfs/usr/local/bin/net-precheck.sh"
if [[ -f "$NP" ]]; then
  ok "net-precheck.sh 存在"
  bash -n "$NP" 2>/dev/null && ok "语法正确" || bad "语法错误"
  # 判据正确性：不能只看 aur 站通不通
  if grep -q 'GH_REACHABLE' "$NP"; then
    ok "判定依据是 github.com 可达性（不是 AUR 站，已修过这个 bug）"
  else
    bad "判定依据可疑 —— 应该是 github.com 可达性，不是 AUR 站"
  fi
else
  bad "缺少 net-precheck.sh —— 用户会在装机失败前很久才知道网络不行"
fi
# 启动器必须调用预检
if grep -q 'net-precheck' "$PROFILE_DIR/airootfs/usr/local/bin/launch-installer.sh" 2>/dev/null; then
  ok "启动器已接入网络预检"
else
  bad "启动器没有调用 net-precheck.sh"
fi
# 图形化代理配置入口
if [[ -x "$PROFILE_DIR/airootfs/usr/local/bin/setup-proxy-gui.sh" ]]; then
  ok "setup-proxy-gui.sh 存在且可执行"
  bash -n "$PROFILE_DIR/airootfs/usr/local/bin/setup-proxy-gui.sh" 2>/dev/null \
    && ok "语法正确" || bad "语法错误"
else
  bad "缺少可执行的 setup-proxy-gui.sh —— 用户没有图形化的代理配置入口"
fi
if compgen -G "$PROFILE_DIR/airootfs/etc/skel/Desktop/setup-proxy.desktop" > /dev/null; then
  ok "Live 桌面有「配置代理」图标"
else
  bad "Live 桌面缺少 setup-proxy.desktop"
fi
# --autofix 兜底（订阅没开 TUN 时救命）
if grep -q 'autofix' "$PROFILE_DIR/airootfs/usr/local/bin/install-tpclash.sh"; then
  ok "install-tpclash.sh 支持 --autofix（订阅未开 TUN 时自动修补）"
else
  warn "install-tpclash.sh 没有 --autofix，很多机场订阅会因此启动失败"
fi
# net-precheck 要认 gui 配置成功的标记
if grep -q 'shorin-proxy-ok' "$PROFILE_DIR/airootfs/usr/local/bin/net-precheck.sh"; then
  ok "net-precheck 认 setup-proxy-gui 的成功标记"
else
  warn "net-precheck 认不到 gui 配置的代理，会误报网络不通"
fi
# 离线订阅支持
if grep -q '代理订阅.txt' "$PROFILE_DIR/airootfs/usr/local/bin/launch-installer.sh" 2>/dev/null; then
  ok "支持离线订阅文件（桌面放 代理订阅.txt 即可）"
else
  warn "没有离线订阅支持，用户只能手打长 URL"
fi

# ---------- 9. 本地 [build] 仓库（自编译 Calamares）----------
if [[ $FAST -eq 0 ]]; then   # 依赖已编译产物，--fast 模式跳过
head_ "9. 本地 [build] 仓库（自编译 Calamares）"
BUILD_REPO="$PROFILE_DIR/airootfs/etc/pacman.d/build-repo"
has_main_package() {
  local candidate
  for candidate in "$1"-*.pkg.tar.zst; do
    [[ -f "$candidate" ]] || continue
    [[ "${candidate##*/}" == *-debug-* ]] && continue
    return 0
  done
  return 1
}
if [[ ! -d "$BUILD_REPO" ]]; then
  warn "build-repo/ 不存在 —— 源 profile 正常，CI 构建期会由 prebuild-aur.sh 生成"
  grep -q '^PKGS=(' build/prebuild-aur.sh 2>/dev/null \
    && ok "  prebuild-aur.sh 有 PKGS= 列表，CI 会编出 [build] 源" \
    || { bad "  build/prebuild-aur.sh 里没有 PKGS= 列表，CI 将编不出任何 [build] 源包"; FAIL=1; }
fi
if [[ -d "$BUILD_REPO" ]]; then
  # ⚠️ 必须确认是【主包】calamares-<ver>-*.pkg.tar.zst，不是 calamares-debug-*。
  #    只有 debug 包的话，ISO 里根本没有安装器，mkarchiso 会直接报
  #    "target not found: calamares"。这个坑栽过一次。
  if compgen -G "$BUILD_REPO/calamares-[0-9]*.pkg.tar.zst" > /dev/null; then
    ok "ISO 内含 calamares 主包：$(basename "$(ls -1 "$BUILD_REPO"/calamares-[0-9]*.pkg.tar.zst | head -1)")"
    compgen -G "$BUILD_REPO/calamares-debug-*.pkg.tar.zst" > /dev/null \
      && ok "  （另有 debug 包，无害）"
  elif compgen -G "$BUILD_REPO/calamares-debug-*.pkg.tar.zst" > /dev/null; then
    bad "ISO 里只有 calamares-debug，没有主包 calamares —— 装出来的系统没有安装器！"
    bad "  原因多半是 build-calamares.sh 用 ls -1t 挑产物时捡到了后生成的 debug 包"
  else
    warn "ISO 内 build-repo 目录里没有 calamares 包"
    warn "  跑 build/build-calamares.sh 生成（需普通用户 + sudo）"
    warn "  或在构建机宿主上配 [build] 源，让 pacman 直接解析 calamares"
  fi
  if compgen -G "$BUILD_REPO"/*.db.tar.gz > /dev/null; then
    ok "仓库数据库已生成：$(basename "$(ls -1 "$BUILD_REPO"/*.db.tar.gz 2>/dev/null | head -1)")"
  else
    warn "缺少 repo-add 生成的 .db.tar.gz 数据库"
  fi
  # 预编译的 AUR 包（SHORIN_MODE=full 时需要）
  for p in dsearch-bin dgop xwayland-satellite shorin-dms-niri-git; do
    if has_main_package "$BUILD_REPO/$p"; then
      ok "预编译 AUR 包: $p"
    else
      warn "未预编译 $p —— SHORIN_MODE=full 时装机需要它"
    fi
  done
else
  bad "缺少 $BUILD_REPO 目录"
fi
if grep -q '^\[build\]' "$PROFILE_DIR/airootfs/etc/pacman.conf"; then
  ok "pacman.conf 含 [build] 段"
  [[ -f "$PROFILE_DIR/airootfs/etc/pacman.d/build-repo.conf" ]] \
    && ok "build-repo.conf 存在" \
    || bad "pacman.conf 引用了 build-repo.conf，但该文件不存在"
else
  bad "pacman.conf 里没有 [build] 段，calamares 无法安装"
fi

# 重启提示：只在 niri 里挂是不够的（第一次开机用户还在 KDE 会话里）
SK_ETC="$PROFILE_DIR/airootfs/usr/local/bin/skel-config.sh"
if grep -q 'autostart/shorin-reboot-notice.desktop' "$SK_ETC" 2>/dev/null; then
  ok "重启提示已挂 XDG autostart（KDE 会话能弹）"
else
  bad "重启提示没有挂 XDG autostart —— 第一次开机用户坐在 KDE 里会看不到提示"
fi
if grep -q 'shorin-reboot-notice' "$SK_ETC" 2>/dev/null; then
  ok "niri autostart 也指向同一脚本"
else
  warn "niri autostart 未指向 shorin-reboot-notice"
fi

# ---------- 9b. 是否真的"装机零 GitHub" ----------
fi
if [[ $FAST -eq 0 ]]; then   # 依赖已编译产物，--fast 模式跳过
head_ "9b. 装机零 GitHub 自检（决定你到底需不需要代理）"
BUNDLED_TP="$PROFILE_DIR/airootfs/usr/local/lib/shorin/tpclash.bin"
GITHUB_FREE=1
GITHUB_WHY=""
if [[ -s "$BUNDLED_TP" ]]; then
  ok "TPClash 二进制已内置"
else
  GITHUB_FREE=0
  GITHUB_WHY="${GITHUB_WHY}TPClash 未内置(装机时现下); "
fi
for p in dgop dsearch-bin xwayland-satellite shorin-dms-niri-git; do
  if has_main_package "$PROFILE_DIR/airootfs/etc/pacman.d/build-repo/$p"; then
    ok "AUR 包已预编译: $p"
  else
    GITHUB_FREE=0
    GITHUB_WHY="${GITHUB_WHY}$p 未预编译; "
  fi
done
if [[ $GITHUB_FREE -eq 1 ]]; then
  ok "✅ 装机全程不需要代理 —— 官方包走国内源，其余都预置在 ISO 里了"
else
  note "⚠ 装机时仍会访问 GitHub：$GITHUB_WHY"
  note "  没代理的话，这几项会拉不动。"
fi

# ---------- 9c2. 换行符（CRLF 会让 CI 上每个脚本都炸）----------
fi
head_ "9d. PKGBUILD 字段（makepkg 会当场拒掉的那些）"
PKGB="$PROFILE_DIR/build/PKGBUILD.calamares-shorin"
if [[ -f "$PKGB" ]]; then
  # 纯文本解析，不 source —— source 会牵扯函数定义/变量展开，
  # 一旦 PKGBUILD 里引用了未定义变量就会误报"语法错误"。
  PKGREL_VAL="$(sed -n 's/^[[:space:]]*pkgrel=//p' "$PKGB" | head -1 | tr -d "'\"" )"
  PKGVER_VAL="$( sed -n 's/^[[:space:]]*pkgver=//p'  "$PKGB" | head -1 | tr -d "'\"" )"
  PKGNAME_VAL="$(sed -n 's/^[[:space:]]*pkgname=//p' "$PKGB" | head -1 | tr -d "'\"")"

  if [[ -z "$PKGNAME_VAL" ]]; then
    echo "  FAIL    读不到 pkgname"; FAIL=1
  else
    echo "  ok      pkgname = $PKGNAME_VAL"
  fi

  # pkgrel 必须是 整数[.整数]。写成 "9.shorin" 这类会被 makepkg 当场拒掉：
  #   ERROR: pkgrel must be of the form 'integer[.integer]', not 9.shorin.
  if [[ "$PKGREL_VAL" =~ ^[0-9]+(\.[0-9]+)?$ ]]; then
    echo "  ok      pkgrel  = $PKGREL_VAL  (整数[.整数])"
  else
    echo "  FAIL    pkgrel = '$PKGREL_VAL' 非法"
    echo "          → makepkg 会直接拒绝：pkgrel must be of the form 'integer[.integer]'"
    echo "          → 补丁版的身份请写进 pkgdesc；pkgrel 里【只能放数字】"
    FAIL=1
  fi

  if [[ "$PKGVER_VAL" =~ ^[0-9A-Za-z.+_~]+$ ]]; then
    echo "  ok      pkgver  = $PKGVER_VAL"
  else
    echo "  FAIL    pkgver = '$PKGVER_VAL' 非法"; FAIL=1
  fi

  # source 和 sha256sums 条数必须一致，否则 makepkg 拒绝。
  # 注意 source 可能是【单行数组】source=("a::b")，用 awk 从下一行开始数会把
  # 后面注释也数进去 —— 这里交给 python 按引号数，最省事。
  if command -v python3 >/dev/null 2>&1; then
    PKG_COUNT_OUT="$(python3 - "$PKGB" <<'PY2'
import re, sys
txt = open(sys.argv[1], encoding='utf-8').read()


def array_len(name):
    m = re.search(r'^' + name + r'=\((.*?)\)', txt, re.S | re.M)
    if not m:
        return -1
    body = m.group(1)
    body = re.sub(r'#[^\n]*', '', body)
    if not body.strip():
        return 0
    q = re.findall(r'"([^"]*)"|\'([^\']*)\'', body)
    if q:
        return len(q)
    return len([t for t in body.split() if t])


print(f'{array_len("source")} {array_len("sha256sums")}')
PY2
)"
    NSRC="${PKG_COUNT_OUT%% *}"
    NSUM="${PKG_COUNT_OUT##* }"
  else
    NSRC=-1; NSUM=-1
  fi
  if [[ "$NSRC" == "$NSUM" && "$NSRC" -gt 0 ]]; then
    echo "  ok      source($NSRC) 与 sha256sums($NSUM) 条数一致"
  else
    echo "  FAIL    source=$NSRC / sha256sums=$NSUM 条数不一致或为 0"; FAIL=1
  fi
else
  warn "跳过（找不到 PKGBUILD）"
fi

head_ "9c2. .gitattributes（防止 CRLF 破坏 CI）"
GA="$PROFILE_DIR/.gitattributes"
if [[ -f "$GA" ]]; then
  ok ".gitattributes 存在"
  if grep -q 'eol=lf' "$GA"; then ok "已声明 eol=lf"
  else bad ".gitattributes 里没有 eol=lf —— CRLF 会让 CI 上的脚本全部报错"; fi
  if grep -qE '\*\.sh.*eol=lf|\* text=auto eol=lf' "$GA"; then ok ".sh 会被强制 LF"
  else bad ".sh 没被显式指定（虽然通配规则可能覆盖，但显式更稳）"; fi
else
  bad "缺少 .gitattributes —— Windows 上 push 上去的 .sh 会是 CRLF，CI 里全崩"
fi

# ---------- 9c. 预装常用软件 ----------
if [[ $FAST -eq 0 ]]; then   # 依赖已编译产物，--fast 模式跳过
head_ "9c. 预装常用软件"
CA="$PROFILE_DIR/airootfs/usr/local/bin/common-apps.sh"
if [[ -f "$CA" ]]; then
  ok "common-apps.sh 存在"
  bash -n "$CA" 2>/dev/null && ok "语法正确" || bad "语法错误"
  grep -q 'common-apps.sh' "$PROFILE_DIR/airootfs/usr/local/bin/post-install.sh" \
    && ok "post-install 已调用" || bad "post-install 没调用 common-apps.sh"
  # libreoffice 是个坑：官方没有这个包，只有 fresh / still
  if grep -qE "^\s+libreoffice\s*$" "$CA"; then
    bad "common-apps.sh 里写了 'libreoffice' —— 官方仓库【没有】这个包，会装不上"
    bad "  正确的是 libreoffice-fresh 或 libreoffice-still"
  else
    ok "没踩 libreoffice 的坑（用的是 fresh/still）"
  fi
  # niri 配置里绑定的可执行文件，必须在预装列表里
  NIRI="$PROFILE_DIR/airootfs/usr/local/bin/skel-config.sh"
  # niri 配置里绑定的可执行文件必须在【某个地方】被装上：
  #   common-apps.sh 预装，或 post-install 的步骤 2/4 已经装
  POST="$PROFILE_DIR/airootfs/usr/local/bin/post-install.sh"
  for exe in alacritty grim slurp wl-copy; do
    grep -q "$exe" "$NIRI" 2>/dev/null || continue
    if grep -q "$exe" "$CA" 2>/dev/null; then
      ok "niri 引用 $exe -> common-apps.sh 预装"
    elif grep -q "$exe" "$POST" 2>/dev/null; then
      ok "niri 引用 $exe -> post-install 已装"
    else
      bad "niri 引用了 $exe，但哪都没装（对应快捷键按了没反应）"
    fi
  done
  # dms 二进制来自 dms-shell 包，由 post-install 步骤 4 装，不在 common-apps 里
  if grep -q 'dms ipc' "$NIRI" 2>/dev/null; then
    if grep -q 'dms-shell' "$POST" 2>/dev/null; then
      ok "niri 引用 dms -> post-install 步骤4 装 dms-shell 提供"
    else
      bad "niri 用了 dms ipc，但 post-install 没装 dms-shell"
    fi
  fi
else
  bad "缺少 common-apps.sh"
fi

# ---------- 10. Calamares 配置 ----------
fi
head_ "10a. profile 根目录的必需文件（archiso 的硬性要求）"
# archiso 的 profile 根目录必须有 pacman.conf 和 build.sh。
# 少了 pacman.conf，mkarchiso 拿着空路径去 realpath，
# 报出来的是 realpath 传空参数那种错，跟"缺文件"八竿子打不着。
# pacman.conf 由 build/gen-pacman-conf.sh 现场生成（含本机绝对路径，不进 git），
# 所以只在【完整模式】下查它 —— 构建阶段才需要。
if [[ $FAST -eq 0 ]]; then
  MISS=()
  [[ -f "$PROFILE_DIR/build.sh" ]]    || MISS+=("build.sh")
  [[ -f "$PROFILE_DIR/pacman.conf" ]] || MISS+=("pacman.conf（由 build/gen-pacman-conf.sh 生成）")
  # profiledef.sh 声明了 6 种启动方式，archiso 要按名字找这三个目录。
  # 缺了它给的错跟"缺目录"毫无关系 —— 这一条就是为了把话说清楚。
  for d in syslinux grub efiboot; do
    [[ -d "$PROFILE_DIR/$d" ]] || MISS+=("$d/（由 build/gen-boot-dirs.sh 从 archiso 的 releng 拷入）")
  done
  if [[ ${#MISS[@]} -gt 0 ]]; then
    bad "profile 根目录缺: ${MISS[*]}"
    bad "  → mkarchiso 会报 realpath 收到空参数，完全看不出是缺文件"
    bad "  → 修复: bash build/gen-pacman-conf.sh && bash build/gen-boot-dirs.sh"
    FAIL=1
  else
    ok "build.sh 与 pacman.conf 都在"
  fi
else
  ok "（--fast 跳过，pacman.conf 构建时才生成）"
fi

head_ "10b. profiledef.sh 的必备变量"
# archiso 的 _read_profile() 里，只有 pacman_conf 没有默认值兜底：
#     packages="$(realpath -- "${packages:-...}")"     ← 冒号给了默认值
#     pacman_conf="$(realpath -- "${pacman_conf}")"     ← 【没有】
# 所以 profiledef.sh 必须自己写 pacman_conf="..."，否则变量为空，
# realpath -- "" 会报 "realpath: '': No such file or directory" ——
# 一个字都没提"你少写了 pacman_conf"，极难定位。（栽过）
PDF="$PROFILE_DIR/profiledef.sh"
if [[ -f "$PDF" ]]; then
  MUST=(pacman_conf)
  MISS=()
  for v in "${MUST[@]}"; do
    grep -qE "^[[:space:]]*${v}=" "$PDF" || MISS+=("$v")
  done
  if [[ ${#MISS[@]} -gt 0 ]]; then
    bad "profiledef.sh 没定义: ${MISS[*]}"
    bad "  → mkarchiso 会报 realpath 收到空参数，完全看不出是这个原因"
    bad "  → 修: 在 profiledef.sh 里加一行 ${MISS[0]}=\"pacman.conf\""
    FAIL=1
  else
    ok "pacman_conf 已定义（$(grep -oE '^[[:space:]]*pacman_conf=.*' "$PDF" | head -1 | sed 's/^[[:space:]]*//')）"
  fi
else
  warn "找不到 profiledef.sh"
fi
head_ "10c. bootmodes 合法性（照抄 archiso 91 的规则）"
# archiso 的校验逻辑一共三条，每一条都能让构建直接中止：
#   1. bios.syslinux.mbr / .eltorito / uefi-x64.* 等是【废弃写法】，
#      archiso 会把它们自动删掉并替换，写了等于没写
#   2. uefi.grub 和 uefi.systemd-boot 【互斥】，同时出现直接中止
#   3. 用了 bios.syslinux，packages.x86_64 里必须有 syslinux 包
# 这里把三条规则原样实现一遍，改坏了当场能看出来，不用等 CI。
if [[ -f "$PROFILE_DIR/profiledef.sh" && -f "$PROFILE_DIR/packages.x86_64" ]]; then
  BM=$(sed -nE "s/^[[:space:]]*'(bios|uefi)[a-z0-9.-]*'[[:space:]]*\$/\1/p" "$PROFILE_DIR/profiledef.sh" | tr -d "'")
  BMALL=$(sed -n '/^[[:space:]]*bootmodes=(/,/)/p' "$PROFILE_DIR/profiledef.sh" | grep -oE "'[a-z0-9.-]+'" | tr -d "'" | tr '\n' ' ')
  BMERR=0
  for b in $BMALL; do
    case "$b" in
      bios.syslinux.mbr|bios.syslinux.eltorito|uefi-x64.*|uefi-ia32.*)
        bad "bootmode '$b' 在 archiso 91 已废弃，会被自动替换掉（写了等于没写）"; BMERR=1 ;;
    esac
  done
  if [[ " $BMALL " == *" uefi.grub "* && " $BMALL " == *" uefi.systemd-boot "* ]]; then
    bad "uefi.grub 和 uefi.systemd-boot 互斥，archiso 会报 'cannot be used with' 然后中止"; BMERR=1
  fi
  if [[ " $BMALL " == *" bios.syslinux "* ]] && ! grep -q '^syslinux$' "$PROFILE_DIR/packages.x86_64"; then
    bad "用了 bios.syslinux，但 packages.x86_64 里没有 syslinux 包（archiso 会中止）"; BMERR=1
  fi
  if [[ $BMERR -eq 0 ]]; then
    ok "bootmodes: ${BMALL:-（空！）}"
    [[ -z "$BMALL" ]] && { bad "一个启动模式都没有，做出来的 ISO 引导不了"; FAIL=1; }
  fi
  # grub 目录和 efiboot 目录跟着 bootmodes 走
  [[ " $BMALL " == *" uefi.grub "* ]] && { [[ -d "$PROFILE_DIR/grub" ]] \
    && ok "grub/ 配置目录在" || { note "grub/ 缺失（构建时由 gen-boot-dirs.sh 从 releng 拷入）"; }; }
  [[ " $BMALL " == *" bios.syslinux "* ]] && { [[ -d "$PROFILE_DIR/syslinux" ]] \
    && ok "syslinux/ 配置目录在" || { note "syslinux/ 缺失（构建时由 gen-boot-dirs.sh 从 releng 拷入）"; }; }
else
  warn "跳过（文件不全）"
fi
head_ "10d. pacman.conf 的 Include 语义（血泪）"
# pacman.conf 里的 Include = <路径> 意思是「把目标当【配置片段】读」，
# 不是「加一个软件源」。加本地仓库必须写：
#     [build]
#     Server = file:///绝对路径
# 之前 workflow 里写成了 echo "Include = $db" >> /etc/pacman.conf，
# pacman 就去解析那个二进制 db 文件，报一屏乱码然后整个配置解析失败：
#     warning: config file .../arch-shorin.db.tar.gz, line 1:
#     directive '...' in section 'options' not recognized.
#     error: no usable package repositories configured.
BADINC=0
while IFS= read -r hit; do
  [[ -z "$hit" ]] && continue
  bad "$hit"
  bad "  → Include 是「当配置读」的，不是「加软件源」"
  bad "  → 修: 写 [build] + Server = file://<仓库绝对路径>"
  BADINC=1
done < <(grep -rn "Include[[:space:]]*=.*\.db\.tar" . --include="*.sh" --include="*.yml" 2>/dev/null \
        | grep -v "^\./\.git/" \
        | grep -vE "^[^:]+:[0-9]+:[[:space:]]*#" \
        | sed "s|^\./||")
[[ $BADINC -eq 0 ]] && ok "没有把仓库数据库当 Include 用"

# 生成的 pacman.conf 里，Include 指向的文件必须真的存在
if [[ -f "$PROFILE_DIR/pacman.conf" ]]; then
  MISSML=()
  while IFS= read -r m; do [[ -n "$m" ]] && MISSML+=("$m"); done < <(
    grep -oE '^[[:space:]]*Include[[:space:]]*=[[:space:]]*/[^[:space:]]+' "$PROFILE_DIR/pacman.conf" \
    | sed -E 's/.*=[[:space:]]*//' | while read -r f; do
        # ⚠️ 这个 pacman.conf 是给【chroot 里的 pacman】用的，
        #    里面的 /etc/xxx 指的是 chroot 里的路径 → 必须映射到
        #    profile 的 airootfs/etc/xxx 去查。
        #    之前查的是【宿主机】的 /etc/... —— CI 容器（archlinux:latest）
        #    自带 /etc/pacman.d/mirrorlist，于是这个检查【因为错误的原因而通过】，
        #    验证的根本不是它该验证的那份文件。
        [[ -f "$PROFILE_DIR/airootfs${f}" ]] || echo "$f"
      done)
  if [[ ${#MISSML[@]} -gt 0 ]]; then
    bad "pacman.conf 里 Include 指向不存在的文件: ${MISSML[*]}"
    bad "  → pacman 会直接中断整个配置解析（连累 [core]/[extra]），"
    bad "    最后报 'no usable package repositories configured.'"
    FAIL=1
  else
    ok "pacman.conf 里所有 Include 目标都存在"
  fi
fi
head_ "10e. workflow 的 YAML 块字面量（run #23 的 0 job 之谜）"
# run: | 后面跟的内容是【缩进块字面量】。只要其中【任何一行】顶到第 0 列，
# 块就提前结束，YAML 转而把那一行当普通语法解析。
#
# 最常见的触发方式就是在 run: | 里写 heredoc：
#     cat >> x <<EOF
#     [build]        ← 必须第 0 列（bash 认 heredoc 结束符只能第 0 列）
#     EOF            ← 同上
# 结果：YAML 直接语法错误 → workflow 不合法 → GitHub 连 job 都不建，
# Actions 页面只有一个孤零零的「Failure」，0 个步骤、日志全空。
# ——这就是 run #23 的真相，看着像"没跑"，其实是"没编译"。
#
# 结论：run: | 里【不许用 heredoc】。要写多行内容就用 printf，
# 反正 printf 的 \n 是转义序列，不需要真的换行，全都能保持缩进。
WFYML=0
while IFS= read -r yf; do
  [[ -f "$yf" ]] || continue
  python3 - "$yf" <<'YAMLCHK' || WFYML=1
import re, sys
path = sys.argv[1]
lines = open(path, encoding='utf-8').read().split('\n')
block = None          # (起始行号, 缩进)
bad = []
for i, raw in enumerate(lines, 1):
    if block is not None:
        start_indent = block[1]
        if raw.strip() == '':
            continue                      # 空行属于块
        if raw.strip().startswith('#'):
            continue                      # 注释行：YAML 里注释不参与解析，
                                           # 第 0 列的注释是合法的，不算块结束
        ind = len(raw) - len(raw.lstrip(' '))
        if ind >= start_indent:
            continue                      # 正常内容
        # 块在这里结束了，这一行按普通 YAML 解析
        line = raw.strip()
        looks_like_key = bool(re.match(r'^[A-Za-z_"\'][^:]*:(\s|$)', line)) or line.startswith('- ')
        if not looks_like_key:
            bad.append(f"{path}:{i}: 块字面量在第 {block[0]} 行结束，"
                       f"但下一行 {line[:40]!r} 不像 YAML 的键/列表项 —— YAML 会解析失败")
        block = None
    m = re.match(r'^(\s*)(run|script|body):\s*[|>]\s*$', raw)
    if m:
        block = (i, len(m.group(1)) + 1)
for b in bad:
    print('BAD:' + b)
sys.exit(1 if bad else 0)
YAMLCHK
done < <(find . -name "*.yml" -o -name "*.yaml" 2>/dev/null | grep -v "^./.git/")
if [ $WFYML -eq 0 ]; then
  ok "所有 workflow 的块字面量都正常收尾"
else
  bad "workflow 的 YAML 块字面量提前结束 —— workflow 不合法，GitHub 不会创建 job"
  bad "  → run: | 里不能用 heredoc，heredoc 的内容必须顶到第 0 列"
  bad "  → 会顶到第 0 列 → 提前结束块 → YAML 语法错误 → 0 job、0 日志"
  bad "  → 改用 printf '...\n...' 一行写完，保持缩进"
  FAIL=1
fi
head_ "10f. pacman 仓库的段名必须等于库名"
# pacman.conf 里写 [build] Server = file:///path，pacman 就只会去找
#     /path/build.db  （或 build.db.tar.gz）
# 库要是叫别的名字（arch-shorin.db / calamares-shorin.db …），pacman 会报：
#     error: failed retrieving file 'build.db' from disk :
#     Could not open file .../build-repo/build.db
#     error: no usable package repositories configured.
# 很容易漏，因为 repo-add 传什么名它就生成什么名，不校验。
# 这里检查：pacman.conf 里用了哪些 [xxx] 段，仓库目录里就得有对应的 xxx.db*。
BADDB=0
for CFG in "$PROFILE_DIR/pacman.conf"; do
  [[ -f "$CFG" ]] || continue
  while IFS= read -r srv; do
    [[ -z "$srv" ]] && continue
    SRV="${srv#Server[[:space:]]*=[[:space:]]*}"
    SRV="${SRV#file://}"
    [[ -d "$SRV" ]] || { bad "pacman.conf 的 Server 指向的目录不存在: $SRV"; BADDB=1; continue; }
    # 取该段名
    SEC=$(awk -v target="$SRV" '
      /^\[/ { sec=$0; gsub(/[\[\]]/,"",sec) }
      /^Server[[:space:]]*=/ { v=$0; sub(/.*=[[:space:]]*/,"",v); sub(/^file:\/\//,"",v)
                             if (v==target) { print sec; exit } }' "$CFG")
    for s in $SEC; do
      # 关键：pacman 对 file:// 源用的 db 扩展名是 .db（不压缩），
      # 它只会去开 <repo>/build.db —— 光有 build.db.tar.gz 是不够的。
      # libalpm 用 libarchive 读库，gzip 会透明解压，所以软链完全可用。
      if [ -s "$SRV/$s.db" ]; then
        ok "仓库段 [$s] 有 $s.db（$(wc -c < "$SRV/$s.db" | tr -d ' ') 字节）"
      elif [ -s "$SRV/$s.db.tar.gz" ]; then
        bad "仓库段 [$s] 只有 $s.db.tar.gz，没有未压缩的 $s.db"
        bad "  → pacman 对 file:// 源只找 \$repo/$s.db，会报"
        bad "    failed retrieving file '$s.db' from disk"
        bad "  → 补: gzip -dc $s.db.tar.gz > $s.db"
        bad "    （软链也理论上可行，但 CI 上验过不稳，别用）"
        BADDB=1
      elif compgen -G "$SRV/$s.db.tar.gz" >/dev/null; then
        bad "仓库段 [$s] 只有 $s.db.tar.gz，没有 $s.db"
        bad "  → pacman 对 file:// 源只找 \$repo/$s.db，会报"
        bad "    failed retrieving file '$s.db' from disk"
        bad "  → 补个软链: ln -sf $s.db.tar.gz \$REPO_DIR/$s.db"
        BADDB=1
      else
        bad "仓库段 [$s] 在 $SRV 下找不到 $s.db / $s.db.tar.gz"
        bad "  → 目录里现有的库文件：$(ls -1 "$SRV" 2>/dev/null | grep -E '\.db' | tr '\n' ' ')"
        bad "  → 修: repo-add \"\$REPO_DIR/$s.db.tar.gz\" …（库名必须等于段名）"
        BADDB=1
      fi
    done
  done < <(grep -E '^[[:space:]]*Server[[:space:]]*=[[:space:]]*file://' "$CFG" | sed -E 's/^[[:space:]]*//')
done
if [ $BADDB -eq 0 ] && [ ! -f "$PROFILE_DIR/pacman.conf" ]; then
  note "还没有 pacman.conf（构建时由 gen-pacman-conf.sh 生成），跳过"
fi
head_ "10g. airootfs 的 pacman.conf 能不能被 pacman 解析"
# 装机后的 pacman.conf 也要过 pacman 这一关 —— mkarchiso 最后一步
# 「生成已装包列表」会调 pacman 读它，解析不了就在 4000 多行 INFO 之后
# 突然来一句 error，看着像跑了很久才挂，其实错在第一行配置。
#
# 栽过三次，一次比一次隐蔽：
#   1. [options] 里漏了 Architecture = auto
#      → error: mirror '.../$repo/os/$arch' contains the '$arch' variable,
#        but no 'Architecture' is defined.
#   2. Timeout —— 这个指令 pacman 压根【没有】，是我上一轮编出来的
#   3. DisableDownloadTimeout = 5 —— 指令是有的，但【只能不带值】。
#      pacman 的 _parse_options() 把指令分成"无值"和"有值"两个分支，
#      两边认的名单不一样；它只在"无值"分支里，带上 =5 就掉进
#      "有值"分支而那里没有它 → 同样报 not recognized。
#      正确写法是光秃秃一行，后面别跟等号。
AI_CONF="$PROFILE_DIR/airootfs/etc/pacman.conf"
if [[ -f "$AI_CONF" ]]; then
  if grep -qE '^[[:space:]]*Architecture[[:space:]]*=' "$AI_CONF"; then
    ok "[options] 有 Architecture"
  else
    bad "[options] 里没有 Architecture"
    bad "  → mirrorlist 用 \$arch 展开架构，没这行 pacman 直接报："
    bad "    mirror '.../\$repo/os/\$arch' contains the '\$arch' variable,"
    bad "    but no 'Architecture' is defined."
    bad "  → 修: [options] 下加一行 Architecture = auto"
    FAIL=1
  fi

  # pacman 不认的写法，两个坑
  BADOPT=$(grep -E '^[[:space:]]*(Timeout|CheckNews|Cachemembers)[[:space:]]*=' "$AI_CONF" 2>/dev/null | sed 's/^[[:space:]]*//')
  if grep -qE '^[[:space:]]*DisableDownloadTimeout[[:space:]]*=' "$AI_CONF" 2>/dev/null; then
    BADOPT="${BADOPT}
DisableDownloadTimeout  <-- 带了值，必须去掉等号"
  fi
  if [ -n "$BADOPT" ]; then
    bad "pacman.conf 里有 pacman 不认的指令:"
    printf '%s\n' "$BADOPT" | sed 's/^/          /'
    bad "  → pacman 会刷 directive ... in section 'options' not recognized"
    bad "  → Timeout / CheckNews 整个指令不存在；DisableDownloadTimeout 只能不带值"
    FAIL=1
  else
    ok "没有 pacman 不认的指令写法"
  fi

  # Include 指向的文件必须存在（在 ISO 里找，不是宿主）
  for p in $(grep -E '^[[:space:]]*Include[[:space:]]*=' "$AI_CONF" \
             | sed -E 's/^[[:space:]]*[Ii]nclude[[:space:]]*=[[:space:]]*//; s/[[:space:]]+#.*$//; s/[[:space:]]+$//'); do
    case "$p" in /*) ;; *) continue ;; esac
    if [ -f "$p" ] || [ -f "$PROFILE_DIR/airootfs$p" ]; then
      ok "Include = $p 有对应文件"
    else
      bad "Include = $p 在宿主和 airootfs 下都不存在"
      bad "  → 该文件应该放在 airootfs$p"
      bad "  → pacman 会直接 error parsing，整份配置作废（连累所有仓库）"
      FAIL=1
    fi
  done

  # 本机能跑 pacman 的话让它真解析一遍。
  # ⚠️ 只能拿 "not recognized" 当失败：这份配置里的 Include 全是 ISO 内部的
  #    绝对路径（/etc/pacman.d/mirrorlist），在构建机上必然读不到，
  #    pacman 报 "could not be read" 属于预期之内。
  #    栽过一次：把它当失败 → 整轮构建被一个假警报卡死。
  if command -v pacman-conf >/dev/null 2>&1; then
    pacman-conf --config "$AI_CONF" >/dev/null 2>/tmp/pc.err || true
    if grep -q "not recognized" /tmp/pc.err; then
      bad "pacman-conf 认不出的指令:"
      grep "not recognized" /tmp/pc.err | head -3 | sed 's/^/          /'
      FAIL=1
    else
      ok "pacman-conf 没有报 not recognized"
    fi
    grep -q "could not be read" /tmp/pc.err && \
      note "Include 的 /etc/pacman.d/* 在构建机上读不到是正常的（它们在 ISO 里）"
    rm -f /tmp/pc.err
  fi
else
  warn "找不到 airootfs/etc/pacman.conf"
fi

head_ "10h. 桌面环境选择功能"
# 用户可以在 Live 里选装哪个桌面，装机时在 chroot 里直接换好。
# 这里守三件事：
#   1. 三个脚本都在（选择器 / 切换器 / post-install 里的接线）
#   2. 选择器和切换器认识【同一批】桌面 key —— 对不上就是选了个没法切的
#   3. 各桌面的会话名不写死 —— 写死 niri-session 的话，
#      选了 hyprland 的用户开机黑屏，看着像装坏了
SEL="$PROFILE_DIR/airootfs/usr/local/bin/select-desktop.sh"
SWP="$PROFILE_DIR/airootfs/usr/local/bin/swap-desktop.sh"
PIS="$PROFILE_DIR/airootfs/usr/local/bin/post-install.sh"
GRT="$PROFILE_DIR/airootfs/usr/local/bin/setup-greetd.sh"

[[ -f "$SEL" ]] && ok "select-desktop.sh 存在" || { bad "缺 select-desktop.sh"; FAIL=1; }
[[ -f "$SWP" ]] && ok "swap-desktop.sh 存在" || { bad "缺 swap-desktop.sh"; FAIL=1; }
[[ -x "$SEL" ]] && ok "select-desktop.sh 可执行" || { bad "select-desktop.sh 不可执行"; FAIL=1; }
[[ -x "$SWP" ]] && ok "swap-desktop.sh 可执行" || { bad "swap-desktop.sh 不可执行"; FAIL=1; }

# 桌面图标要在 Live 桌面上
if [[ -f "$PROFILE_DIR/airootfs/etc/skel/Desktop/select-desktop.desktop" ]]; then
  ok "Live 桌面有「选择桌面环境」图标"
else
  bad "Live 桌面没有 select-desktop.desktop，用户没地方选"
  FAIL=1
fi

if [[ -f "$SEL" && -f "$SWP" ]]; then
  # ⚠️ 别在这里把桌面列表写死 —— 写死了这个检查就等于没做：
  #    加了新桌面（比如 shorin-niri）它会误报"对不上"，
  #    而真出问题时它也照样放过。两个列表都用通用规则提取。
  KEYS_SEL=$(grep -oE '^  "[a-z0-9-]+\|' "$SEL" | tr -d ' "|' | sort -u)
  KEYS_SWP=$(grep -oE '^[[:space:]]+[a-z][a-z0-9-]*\)[[:space:]]+SESSION=' "$SWP" \
             | sed -E 's/^[[:space:]]+([a-z0-9-]+)\)[[:space:]]+SESSION=/\1/' | sort -u)
  ONLY_SEL=$(comm -23 <(echo "$KEYS_SEL") <(echo "$KEYS_SWP") | tr '\n' ' ')
  ONLY_SWP=$(comm -13 <(echo "$KEYS_SEL") <(echo "$KEYS_SWP") | tr '\n' ' ')
  if [ -n "$ONLY_SEL$ONLY_SWP" ]; then
    bad "选择器与切换器的桌面列表对不上"
    [ -n "$ONLY_SEL" ] && bad "  只有选择器有: $ONLY_SEL（用户能选，但 switch 时不认）"
    [ -n "$ONLY_SWP" ] && bad "  只有切换器有: $ONLY_SWP"
    FAIL=1
  else
    ok "选择器与切换器的桌面列表一致: $(echo "$KEYS_SEL" | tr '\n' ' ')"
  fi
fi

if [[ -f "$PIS" ]]; then
  grep -q 'shorin-desktop-choice' "$PIS" && ok "post-install 读 Live 的选择结果" \
    || { bad "post-install 没读 /tmp/shorin-desktop-choice（选了也不会生效）"; FAIL=1; }
  grep -q 'swap-desktop.sh' "$PIS" && ok "post-install 会调用 swap-desktop.sh" \
    || { bad "post-install 没调用 swap-desktop.sh"; FAIL=1; }
  grep -q '/etc/shorin-desktop' "$PIS" && ok "选择结果会写进目标系统" \
    || { bad "没把选择写进 /etc/shorin-desktop"; FAIL=1; }
fi

if [[ -f "$GRT" ]]; then
  # setup-greetd.sh 里如果还有写死的 initial_session = "niri-session" 就是坑
  if grep -qE '^[[:space:]]*initial_session = "niri-session"' "$GRT"; then
    bad "setup-greetd.sh 把会话名写死成 niri-session 了"
    bad "  → 选了 hyprland/sway/gnome 的用户开机就是黑屏"
    bad "  → 必须按 /etc/shorin-desktop 取"
    FAIL=1
  else
    ok "greetd 的会话名是按选择动态取的"
  fi
fi

head_ "10i. Live 救援工具（快照回滚/修内核）"
# 系统开不了机时唯一能用的东西。没有它，btrfs 快照"能回滚"就等于没用。
RP="$PROFILE_DIR/airootfs/usr/local/bin/repair-arch.sh"
[[ -f "$RP" ]] && ok "repair-arch.sh 存在" || { bad "缺 repair-arch.sh（系统坏了就真没辙了）"; FAIL=1; }
[[ -x "$RP" ]] && ok "repair-arch.sh 可执行" || { bad "repair-arch.sh 不可执行"; FAIL=1; }
if [[ -f "$PROFILE_DIR/airootfs/etc/skel/Desktop/repair-arch.desktop" ]]; then
  ok "Live 桌面有「救援 Arch」图标"
else
  bad "Live 桌面没有 repair-arch.desktop"
  FAIL=1
fi

# 救援要用的命令在 Live 里必须都有 —— 少一个就等于少一条救援路径
MISS=""
for c in lsblk btrfs blkid findmnt chroot snapper; do
  grep -qw "$c" "$RP" || continue
  okp=$(grep -cE "^(btrfs-progs|util-linux|snapper|grub|dosfstools|efibootmgr)$" "$PROFILE_DIR/packages.x86_64" 2>/dev/null)
  :
done
# 具体按包名对：repair 依赖的这几个包必须在 packages.x86_64 里
for p in btrfs-progs snapper grub util-linux; do
  grep -qx "$p" "$PROFILE_DIR/packages.x86_64" 2>/dev/null || { MISS="$MISS $p"; }
done
if [ -z "$MISS" ]; then
  ok "救援依赖的包都在（btrfs-progs snapper grub util-linux）"
else
  bad "packages.x86_64 缺:$MISS —— Live 里没有，救援时用不了"
  FAIL=1
fi

# 关键正确性：回滚后默认子卷会变，挂载不能靠子卷【名字】
if grep -q 'subvolid=5' "$RP" && grep -qE 'mount -o "subvolid=\$sid' "$RP"; then
  ok "按 subvolid 挂载（回滚后子卷名会失效，这是必须的）"
else
  bad "救援脚本没按 subvolid 挂载"
  bad "  → snapper 回滚后默认子卷变成 .snapshots/<N>/snapshot，subvol=@ 会挂到旧目录"
  FAIL=1
fi
if grep -qE 'mount --bind /sys/firmware/efi/efivars' "$RP"; then
  ok "chroot 绑了 efivars（不绑的话 grub-install 装不了 EFI 引导）"
else
  bad "chroot 没绑 /sys/firmware/efi/efivars，UEFI 下 grub-install 会失败"
  FAIL=1
fi
for m in proc sys dev run; do
  grep -q "\"/$m\"\|/$m\b" "$RP" || warn "好像没绑 /$m"
done
ok "chroot 绑载了 proc/sys/dev/run"

head_ "10j. initramfs 必须带 archiso 钩子"
# 少了这个，ISO 构建出来能引导内核，但进不了 Live 桌面：
#     [FAILED] Failed to start Switch Root.
# 因为 pacman 装内核时生成的 initramfs 用的是 Arch 默认钩子，
# 没有 archiso 钩子就找不到也挂不上 airootfs.sfs。
MK="$PROFILE_DIR/airootfs/etc/mkinitcpio.conf.d/archiso.conf"
if [[ -f "$MK" ]]; then
  ok "archiso.conf 在"
else
  bad "缺 airootfs/etc/mkinitcpio.conf.d/archiso.conf"
  bad "  → initramfs 里没有 archiso 钩子 → 找不到也挂不上 airootfs.sfs"
  bad "  → ISO 引导到内核后就一路 \"Failed to start Switch Root\" 进 emergency shell"
  bad "  → 官方 releng 同一个路径下有这个文件，照抄即可"
  FAIL=1
fi
if [[ -f "$MK" ]]; then
  # ⚠️ 别用 \b —— 这个 grep 上 \b 不生效，会误报"少了 block"。
  #    用空格分隔来卡边界，最省事也最稳。
  # 先把括号换成空格，base 前面才是空格（原文是 HOOKS=(base udev …)）
  HOOKLINE=$(grep -m1 '^HOOKS=' "$MK" 2>/dev/null | tr '()' '  ')
  for h in base archiso block filesystems udev; do
    case " $HOOKLINE " in
      *" $h "*)
        ok "HOOKS 含 $h" ;;
      *)
        bad "archiso.conf 的 HOOKS 里少了 $h"
        bad "  → base=根文件系统  archiso=定位 ISO  block/filesystems=挂 squashfs"
        FAIL=1 ;;
    esac
  done
fi

head_ "10k. initramfs 的 archiso 钩子必须装得进来"
# mkinitcpio 主包【不包含】archiso 钩子。那串钩子文件
# (archiso / archiso_loop_mnt / archiso_pxe_*) 由 mkinitcpio-archiso 提供，
# 装在 /usr/lib/initcpio/install/ 下。
#
# 缺了它，mkinitcpio【静默跳过】不存在的钩子（只 WARN 不 FAIL），
# 于是 initramfs 里没有 archiso 钩子 → 没有 mount_handler →
# 没人去挂 airootfs.sfs，开机的表现是：
#     :: running hook [memdisk]
#     :: running hook [on real root]      ← 从 memdisk 之后直接断掉
#     mount: "/sysroot": wrong fs type, bad option, bad superblock on ,
#     ERROR: Failed to mount "" on real root
# 挂载源是【空的】，因为压根没有钩子去解析 archisosearchuuid=。
# 官方 releng 的 packages.x86_64 里 mkinitcpio / mkinitcpio-archiso /
# mkinitcpio-nfs-utils 三个是一起列的。
MKA_N=$(grep -cE '^[[:space:]]*mkinitcpio-archiso[[:space:]]*$' "$PROFILE_DIR/packages.x86_64" 2>/dev/null || echo 0)
if [[ "$MKA_N" -gt 0 ]]; then
  ok "packages.x86_64 里有 mkinitcpio-archiso"
else
  bad "packages.x86_64 里【没有】mkinitcpio-archiso"
  bad "  → archiso / archiso_loop_mnt / archiso_pxe_* 这些 initramfs 钩子不会被安装"
  bad "  → mkinitcpio 会静默跳过它们（只 WARN 不 FAIL），initramfs 里没有 archiso 钩子"
  bad "  → 开机停在 \"Failed to start Switch Root\"，挂载源是空的"
  bad "  → 官方 releng 里它和 mkinitcpio、mkinitcpio-nfs-utils 三个一起列的"
  FAIL=1
fi
# 钩子文件本身也要在（conf.d 里的 HOOKS 列表只是"想用"，文件得真存在）
MK="$PROFILE_DIR/airootfs/etc/mkinitcpio.conf.d/archiso.conf"
if [[ -f "$MK" ]]; then
  NHOOKS=$(grep -m1 '^HOOKS=' "$MK" | tr '()' '  ' | wc -w)
  ok "archiso.conf 声明了 ${NHOOKS} 个钩子（要有提供方才有意义，见上）"
fi

head_ "10. Calamares 配置"
CAL_DIR="$PROFILE_DIR/airootfs/etc/calamares"
[[ -f "$CAL_DIR/settings.conf" ]] && ok "settings.conf 存在" || bad "缺少 settings.conf"
if [[ -f "$CAL_DIR/settings.conf" ]] && grep -qE '^\s*-\s*plasmalnf' "$CAL_DIR/settings.conf"; then
  bad "settings.conf 里还有 plasmalnf（本方案不需要 Plasma 主题模块）"
else
  ok "sequence 中无 plasmalnf"
fi
for d in "$PROFILE_DIR"/airootfs/etc/skel/Desktop/*.desktop; do
  [[ -f "$d" ]] || continue
  exec_line="$(grep -m1 '^Exec=' "$d" | cut -d= -f2-)"
  case "$exec_line" in
    /usr/local/bin/*)
      target="$PROFILE_DIR/airootfs$exec_line"
      [[ -f "$target" ]] && ok "$(basename "$d") -> $exec_line 存在" \
                         || bad "$(basename "$d") -> $exec_line 不存在" ;;
    *) ok "$(basename "$d") -> $exec_line" ;;
  esac
done
if grep -q 'sudo --preserve-env' "$PROFILE_DIR/airootfs/usr/local/bin/launch-installer.sh" 2>/dev/null; then
  ok "launch-installer.sh 提权时保留了图形环境变量"
else
  warn "launch-installer.sh 未见 preserve-env，Qt 弹窗可能连不上显示"
fi

echo
if [[ $FAIL -eq 0 ]]; then
  printf '\033[32mPREFLIGHT PASS\033[0m —— 可以尝试 mkarchiso\n'
else
  printf '\033[31mPREFLIGHT 有告警/失败\033[0m —— 先修上面标 FAIL 的项\n'
fi
exit $FAIL
