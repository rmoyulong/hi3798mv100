#!/bin/bash
set -euo pipefail

# ============================================================
# histb 补丁应用脚本（批量快速版）
#   补丁来源：https://github.com/histb-mainline/patches
#   清单规则：有 series 按 series 顺序；没有则按文件名序号应用根目录全部 *.patch
#   应用方式：一次 git apply 批量应用全部补丁（严格上下文，等价 quilt --fuzz=0）
#            不做逐补丁 git am / git commit，CI 只关心最终源码树
#   失败时回滚到应用前状态，并逐个复现以精确定位冲突补丁
#   内置上游补丁库适配层（UPSTREAM_ADAPT=auto，仅原样应用失败时按需启用）：
#     - 900-mach-cv200-bring-up-instruments.patch 旧版依赖已删除的
#       ARCH_HI3716CV200 Kconfig 符号，属过时 bench-only 补丁，排除
#     - 810-03 旧版 Makefile hunk 与新版 805-02 上下文重叠，
#       去掉其 Makefile hunk 后由脚本幂等追加 dtb-$(CONFIG_ARCH_HISI) 行
#   上游 2026-12-24 已修正这两处，因此现在默认走原样应用、不会触发适配层
#
# 用法：
#   cd <内核源码根目录>
#   bash /path/to/apply_histb_patches.sh [-y|--yes]
#
# 可用环境变量：
#   PATCHES_DIR        补丁目录，默认 ../histb-hi3798-patches
#   LOG_FILE           日志文件，默认 /tmp/histb_patch_apply.log
#   SKIP_ON_CONFLICT   1 = 跳过冲突补丁继续（默认 0，遇冲突即中止并回滚）
#   COMMIT_RESULT      1 = 全部成功后把结果提交为一个 commit（默认 0，CI 无需提交）
#   UPSTREAM_ADAPT     auto = 失败后按需回退（默认）；1 = 强制适配；0 = 禁用
# ============================================================

PATCHES_DIR="${PATCHES_DIR:-../histb-hi3798-patches}"
LOG_FILE="${LOG_FILE:-/tmp/histb_patch_apply.log}"
SKIP_ON_CONFLICT="${SKIP_ON_CONFLICT:-0}"
COMMIT_RESULT="${COMMIT_RESULT:-0}"
UPSTREAM_ADAPT="${UPSTREAM_ADAPT:-auto}"

# 非交互判定：CI=true 或 -y/--yes，避免无终端时 read 失败
AUTO_YES=0
if [[ "${CI:-}" == "true" ]]; then
    AUTO_YES=1
fi
for arg in "$@"; do
    case "$arg" in
        -y|--yes) AUTO_YES=1 ;;
    esac
done

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; NC='\033[0m'
log_info()  { echo -e "${GREEN}[INFO]${NC} $1"  | tee -a "$LOG_FILE"; }
log_warn()  { echo -e "${YELLOW}[WARN]${NC} $1" | tee -a "$LOG_FILE"; }
log_error() { echo -e "${RED}[ERROR]${NC} $1"   | tee -a "$LOG_FILE"; }

TMP_DIR=""
cleanup_tmp() {
    if [[ -n "$TMP_DIR" ]]; then
        rm -rf "$TMP_DIR" || true
    fi
    return 0
}
trap cleanup_tmp EXIT

ask_continue() {
    local prompt="$1"
    if [[ $AUTO_YES -eq 1 ]]; then
        log_warn "$prompt（非交互模式，自动继续）"
        return 0
    fi
    read -p "$prompt (y/N) " -n 1 -r || true
    echo ""
    if [[ ! "${REPLY:-}" =~ ^[Yy]$ ]]; then
        log_info "用户取消操作"
        exit 0
    fi
}

# 失败回滚：工作树原本干净时彻底恢复，否则仅反向撤销本次应用
rollback() {
    if [[ "$DIRTY_BEFORE" == "0" ]]; then
        git reset --hard -q HEAD >/dev/null 2>&1 || true
        git clean -fdq >/dev/null 2>&1 || true
    else
        git apply -R --whitespace=nowarn "${PATCH_FILES[@]}" >/dev/null 2>&1 || true
    fi
}

# 失败后逐个复现，精确定位第一个冲突补丁，并将工作树恢复原状
locate_bad_patch() {
    local p bad="" applied=()
    for p in "${PATCH_FILES[@]}"; do
        if git apply --whitespace=nowarn "$p" >>"$LOG_FILE" 2>&1; then
            applied+=( "$p" )
        else
            bad="$(basename "$p")"
            break
        fi
    done
    if (( ${#applied[@]} > 0 )); then
        git apply -R --whitespace=nowarn "${applied[@]}" >/dev/null 2>&1 || rollback
    fi
    printf '%s' "$bad"
}

T0=$SECONDS
: > "$LOG_FILE"
log_info "====== 开始 histb 补丁应用流程 ======"

if ! git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    log_error "当前目录不是 Git 仓库，请在内核源码根目录运行本脚本"
    exit 1
fi

git config user.email >/dev/null 2>&1 || git config user.email "ci-builder@localhost"
git config user.name  >/dev/null 2>&1 || git config user.name  "CI Builder"

if [[ ! -d "$PATCHES_DIR" ]]; then
    log_error "补丁目录不存在：$PATCHES_DIR"
    exit 1
fi
PATCHES_DIR="$(cd "$PATCHES_DIR" && pwd)"
log_info "补丁目录：$PATCHES_DIR"

if [[ -f "$PATCHES_DIR/baseline" ]]; then
    log_info "补丁仓库 baseline："
    sed 's/^/    /' "$PATCHES_DIR/baseline" | tee -a "$LOG_FILE"
fi

DIRTY_BEFORE=0
if [[ -n "$(git status --porcelain)" ]]; then
    DIRTY_BEFORE=1
    log_warn "检测到 Git 工作区有未提交修改，继续可能导致冲突："
    git status --short | head -20 | tee -a "$LOG_FILE"
    ask_continue "是否继续？"
fi

log_info "当前内核版本：$(git describe --tags --always 2>/dev/null || echo unknown)"

PATCH_FILES=()
if [[ -f "$PATCHES_DIR/series" ]]; then
    log_info "检测到 series 文件，按 series 顺序组装清单"
    while IFS= read -r line; do
        line="${line%%#*}"
        read -r name _rest <<< "$line"
        if [[ -z "${name:-}" || "${name:0:1}" == "-" ]]; then
            continue
        fi
        PATCH_FILES+=( "$PATCHES_DIR/$name" )
    done < "$PATCHES_DIR/series"
else
    log_info "未找到 series 文件，按文件名序号组装根目录全部补丁"
    mapfile -t PATCH_FILES < <(find "$PATCHES_DIR" -maxdepth 1 -name '*.patch' -type f | LC_ALL=C sort -V)
fi

if [[ ${#PATCH_FILES[@]} -eq 0 ]]; then
    log_error "补丁清单为空，请检查 $PATCHES_DIR"
    exit 1
fi

for p in "${PATCH_FILES[@]}"; do
    if [[ ! -f "$p" ]]; then
        log_error "清单中的补丁不存在：$p"
        exit 1
    fi
done
log_info "共 ${#PATCH_FILES[@]} 个补丁待应用"

# Windows 下 git clone 若开启 autocrlf，补丁会被转成 CRLF 导致上下文不匹配；
# 检测到 CRLF 时统一转换为 LF 临时副本再应用（Linux/CI 上不会触发）
if ! tr -d '\r' < "${PATCH_FILES[0]}" | cmp -s - "${PATCH_FILES[0]}"; then
    log_warn "检测到补丁为 CRLF 行尾，转换为 LF 后应用"
    TMP_DIR="$(mktemp -d)"
    NORMALIZED=()
    for p in "${PATCH_FILES[@]}"; do
        dst="$TMP_DIR/$(basename "$p")"
        tr -d '\r' < "$p" > "$dst"
        NORMALIZED+=( "$dst" )
    done
    PATCH_FILES=( "${NORMALIZED[@]}" )
fi

NEED_EC6108_DTB=0

# 上游补丁库适配层：兼容 2026-12-24 之前 810-03/900 的内部冲突版本
enable_upstream_adapt() {
    local PY ADAPTED=() p name dst
    PY="$(command -v python3 || command -v python || true)"
    if [[ -z "$PY" ]]; then
        log_error "上游适配层需要 python3，请安装或设 UPSTREAM_ADAPT=0"
        exit 1
    fi
    [[ -n "$TMP_DIR" ]] || TMP_DIR="$(mktemp -d)"
    for p in "${PATCH_FILES[@]}"; do
        name="$(basename "$p")"
        case "$name" in
            900-mach-cv200-bring-up-instruments.patch)
                if grep -q "ARCH_HI3716CV200" "$p"; then
                    log_warn "上游适配：排除过时 bench 补丁 $name（依赖已删除的 ARCH_HI3716CV200）"
                    continue
                fi
                ADAPTED+=( "$p" )
                ;;
            810-03-ARM-dts-hisilicon-add-the-Huawei-EC6108V9C-board.patch)
                dst="$TMP_DIR/adapted-$name"
                "$PY" - "$p" "$dst" <<'PY'
import sys
src, dst = sys.argv[1], sys.argv[2]
lines = open(src, encoding='utf-8', errors='replace').read().splitlines(keepends=True)
out, skip = [], False
for line in lines:
    if line.startswith('--- a/arch/arm/boot/dts/hisilicon/Makefile'):
        skip = True
        continue
    if skip and (line.startswith('--- ') or line.startswith('diff --git ')):
        skip = False
    if not skip:
        out.append(line)
with open(dst, 'w', encoding='utf-8', newline='') as f:
    f.writelines(out)
PY
                log_warn "上游适配：移除 $name 的 Makefile hunk（与新版 805-02 冲突），改由脚本追加 DTB 行"
                ADAPTED+=( "$dst" )
                NEED_EC6108_DTB=1
                ;;
            *)
                ADAPTED+=( "$p" )
                ;;
        esac
    done
    PATCH_FILES=( "${ADAPTED[@]}" )
    log_info "适配后实际待应用：${#PATCH_FILES[@]} 个补丁"
}

batch_apply() {
    git apply --whitespace=nowarn "${PATCH_FILES[@]}" >>"$LOG_FILE" 2>&1
}

if [[ "$SKIP_ON_CONFLICT" != "1" ]]; then
    # 严格模式（默认）：一次批量应用，正确处理补丁间依赖（前序补丁新增文件、后序补丁修改）
    [[ "$UPSTREAM_ADAPT" == "1" ]] && enable_upstream_adapt
    log_info "一次性批量应用（git apply，严格上下文，等价 quilt --fuzz=0）…"
    if batch_apply; then
        OK=${#PATCH_FILES[@]}
        SKIPPED=0
    else
        rollback
        if [[ "$UPSTREAM_ADAPT" == "auto" ]]; then
            log_warn "原样应用失败，启用上游补丁库适配层重试…"
            enable_upstream_adapt
            if batch_apply; then
                OK=${#PATCH_FILES[@]}
                SKIPPED=0
            else
                rollback
                bad="$(locate_bad_patch)"
                log_error "  [FAIL] ${bad:-未知补丁}"
                log_error "适配后仍失败，已回滚，内核源码恢复原状；详细错误见 $LOG_FILE 末尾"
                tail -20 "$LOG_FILE" >&2
                exit 1
            fi
        else
            bad="$(locate_bad_patch)"
            log_error "  [FAIL] ${bad:-未知补丁}"
            log_error "批量应用失败，已回滚，内核源码恢复原状；详细错误见 $LOG_FILE 末尾"
            tail -20 "$LOG_FILE" >&2
            exit 1
        fi
    fi
else
    # 宽松模式：逐个应用并跳过冲突项，便于排查问题补丁
    log_warn "SKIP_ON_CONFLICT=1：逐个应用并跳过冲突补丁"
    OK=0
    SKIPPED=0
    for p in "${PATCH_FILES[@]}"; do
        name="$(basename "$p")"
        if git apply --whitespace=nowarn "$p" >>"$LOG_FILE" 2>&1; then
            OK=$((OK + 1))
            log_info "  [OK] $name"
        else
            SKIPPED=$((SKIPPED + 1))
            log_warn "  [SKIP] $name"
        fi
    done
    if [[ $OK -eq 0 ]]; then
        log_error "没有任何补丁被成功应用"
        exit 1
    fi
fi

if [[ "$NEED_EC6108_DTB" == "1" ]]; then
    MK="arch/arm/boot/dts/hisilicon/Makefile"
    if [[ -f "$MK" ]] && ! grep -q 'hi3798mv100-ec6108v9c.dtb' "$MK"; then
        printf 'dtb-$(CONFIG_ARCH_HISI) += hi3798mv100-ec6108v9c.dtb\n' >> "$MK"
        log_info "上游适配：已向 $MK 追加 hi3798mv100-ec6108v9c.dtb"
    fi
fi

if [[ "$COMMIT_RESULT" == "1" ]]; then
    git add -A
    git commit -q -m "Apply histb patches ($OK patches)"
    log_info "已将补丁结果提交为单个 commit"
fi

log_info "====== 补丁应用完成（耗时 $((SECONDS - T0)) 秒）======"
log_info "成功应用：$OK / ${#PATCH_FILES[@]} 个"
if [[ $SKIPPED -gt 0 ]]; then
    log_warn "跳过冲突：$SKIPPED 个"
fi
