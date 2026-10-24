#!/bin/bash

# =============================================================================
# 飞牛OS存储空间自动化扩容脚本
# 适用于ESXi虚拟化环境下的飞牛OS系统
# 版本: 1.2.2（增加独立系统根分区安全扩容入口）
# 作者: AI Assistant
# 日期: $(date +%Y-%m-%d)
# 更新: 保留独立根分区扩容入口，修复 lsblk JSON 树形输出兼容性
# =============================================================================

# 颜色定义
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m' # No Color

# 日志文件
LOG_FILE="/var/log/fnos_storage_expand_$(date +%Y%m%d_%H%M%S).log"
BACKUP_DIR="/tmp/fnos_expand_backup_$(date +%Y%m%d_%H%M%S)"

# 全局变量
STORAGE_DEVICE=""
STORAGE_PARTITION=""
STORAGE_MOUNT_POINT=""
FILESYSTEM_TYPE=""
VG_NAME=""
LV_NAME=""
PV_NAME=""
TARGET_SIZE_BYTES=""
TARGET_SIZE_HUMAN=""

# =============================================================================
# 系统根分区专用流程：/dev/sda2 -> /，与原有 /vol1 LVM 流程隔离。
# 默认只预检。配置/原始扇区备份不是完整系统备份，不得自动回滚！
# =============================================================================

root_die() {
    printf '\n[停止] %s\n' "$*" >&2
    return 1
}

# 不解析交互 fdisk 表格，使用结构化数据及实际文件系统签名。
root_inspect() {
    python3 - "$@" <<'ROOT_PY'
import json
import re
import struct
import sys
from pathlib import Path


def require(ok, message):
    if not ok:
        raise ValueError(message)


def load_state(directory):
    d = Path(directory)
    read = lambda name: json.loads((d / name).read_text())
    version = re.search(r'(\d+)\.(\d+)(?:\.(\d+))?', (d / 'sfdisk-version').read_text())
    require(version and tuple(map(int, version.groups(default='0'))) >= (2, 32, 0),
            '需要 util-linux/sfdisk 2.32 或更新版本，拒绝旧版分区表工具。')
    table = read('partition-table.json')['partitiontable']
    mounts = read('mount.json')['filesystems']
    require(len(mounts) == 1, '无法唯一识别根挂载点。')
    mount = mounts[0]
    require((d / 'root-device').read_text().strip() == '/dev/sda2',
            '根目录并非直接来自 /dev/sda2；不处理 LVM、加密、RAID 或其他设备。')
    require(mount['fstype'] in ('ext4', 'xfs'), '仅支持直接分区上的 ext4/xfs 根文件系统。')
    require('rw' in mount['options'].split(','), '根文件系统不是可写挂载。')
    require(table['device'] == '/dev/sda' and table['unit'] == 'sectors', '分区表设备或单位错误。')
    require(table['label'] in ('gpt', 'dos') and table.get('id'), '分区表类型或磁盘标识未知。')
    ss = int((d / 'sector-size').read_text())
    total = int((d / 'disk-bytes').read_text())
    kernel = int((d / 'partition-bytes').read_text())
    require(ss in (512, 4096) and table.get('sectorsize') == ss, '逻辑扇区大小未知或不一致。')
    require(total > 0 and total % ss == 0, '磁盘容量异常。')
    require(table['label'] != 'dos' or total <= 2**41, '不自动处理大于 2 TiB 的 MBR 系统盘。')
    parts = table['partitions']
    require(len(parts) == 2 and {p['node'] for p in parts} == {'/dev/sda1', '/dev/sda2'},
            '必须仅有 sda1 和 sda2；其他布局拒绝自动处理。')
    parts = sorted(parts, key=lambda p: int(p['start']))
    end = 0
    for part in parts:
        start, size = int(part['start']), int(part['size'])
        require(start > 0 and size > 0 and start >= end, '存在无效或重叠分区。')
        end = start + size
        require(end <= total // ss, '分区超过磁盘边界。')
        require(str(part['type']).lower() not in ('5', 'f', '85', '8e', '05', '0f'),
                '不处理扩展分区或 LVM 类型。')
    part = parts[-1]
    require(part['node'] == '/dev/sda2', 'sda2 不是最后一个分区。')
    require(str(part['type']).lower() != 'e6d6d379-f507-44c2-a23c-238f2a3df928',
            '根分区带有 LVM 类型标记。')
    if table['label'] == 'gpt':
        require(int(table['firstlba']) <= int(parts[0]['start']), 'GPT 首个可用扇区异常。')
        require(end - 1 <= int(table['lastlba']) < total // ss, 'GPT 可用扇区边界异常。')
    devices = read('devices.json')['blockdevices']
    require(len(devices) == 1, '无法唯一识别系统磁盘。')
    disk = devices[0]
    require(disk['path'] == '/dev/sda' and disk['type'] == 'disk' and not disk['ro'],
            'sda 不是可写的普通磁盘。')
    require(int(disk['size']) == total, '磁盘容量检测结果不一致。')
    children = disk.get('children', [])
    require(len(children) == 2 and {c['path'] for c in children} == {'/dev/sda1', '/dev/sda2'},
            '块设备拓扑与分区表不一致。')
    device = next(c for c in children if c['path'] == '/dev/sda2')
    require(device['type'] == 'part' and not device['ro'] and not device.get('children'),
            'sda2 不是独立可写分区，或存在其他映射层。')
    require(int(device['size']) == kernel, '内核容量检测不一致。')
    require(device['fstype'] == mount['fstype'], '挂载与设备文件系统类型不一致。')
    signature = dict(line.split('=', 1) for line in (d / 'signature').read_text().splitlines() if '=' in line)
    require(signature.get('TYPE') == mount['fstype'] and signature.get('UUID'), '无法确认根分区签名。')
    require(signature['UUID'] == device.get('uuid') and device.get('partuuid'), 'UUID/PARTUUID 缺失或不一致。')
    return dict(table=table, part=part, ss=ss, disk_bytes=total, kernel_bytes=kernel,
                fstype=mount['fstype'], uuid=signature['UUID'], partuuid=device['partuuid'])


def make_plan(directory, output, rc):
    state = load_state(directory)
    part, ss = state['part'], state['ss']
    start, old = int(part['start']), int(part['size'])
    require(state['kernel_bytes'] == old * ss,
            '分区表与内核容量不同步。不要扩文件系统；先复核，必要时重启后重新预检。')
    text = Path(output).read_text()
    if rc == 0:
        matches = re.findall(r'^CHANGE: partition=(\d+) start=(\d+) old: size=(\d+) '
                             r'end=(\d+) new: size=(\d+) end=(\d+)\s*$', text, re.M)
        require(len(matches) == 1, '无法可靠解析 growpart 预演结果，不猜测执行。')
        number, pstart, pold, old_end, new, new_end = map(int, matches[0])
        require((number, pstart, pold) == (2, start, old), '预演目标或起始位置不符。')
        require(old_end in (start + old - 1, start + old), '预演原分区边界不一致。')
        require(new > old and new_end == start + new - 1, '预演不是单纯向后扩分区。')
        require(new_end < state['disk_bytes'] // ss, '预演目标越过磁盘末尾。')
    else:
        require(rc == 1 and re.search(r'^NOCHANGE:', text, re.M), 'growpart 预演失败，不是正常的无空闲空间。')
        require(state['disk_bytes'] - (start + old) * ss <= 8 * 1024**2,
                '尾部仍有明显空闲空间但工具无法扩容，请人工检查。')
        new = old
    plan = dict(fstype=state['fstype'], sector_size=ss, start=start,
                old_size=old, new_size=new, disk_bytes=state['disk_bytes'])
    Path(directory, 'plan.json').write_text(json.dumps(plan, indent=2) + '\n')
    print(f"{state['fstype']} {ss} {start} {old} {new} {state['disk_bytes']}")


def verify(before_dir, after_dir, expected):
    before, after = load_state(before_dir), load_state(after_dir)
    for key in ('ss', 'disk_bytes', 'fstype', 'uuid', 'partuuid'):
        require(before[key] == after[key], f'扩容前后 {key} 意外变化！')
    a, b = before['table'], after['table']
    for key in set(a) | set(b):
        if key not in ('partitions', 'lastlba'):
            require(a.get(key) == b.get(key), f'分区表字段 {key} 意外变化！')
    if a['label'] == 'gpt':
        require(int(b['lastlba']) >= int(a['lastlba']), 'GPT 可用边界缩小！')
    old_parts = {p['node']: p for p in a['partitions']}
    new_parts = {p['node']: p for p in b['partitions']}
    require(old_parts.keys() == new_parts.keys(), '分区列表意外变化！')
    for node, old in old_parts.items():
        new = new_parts[node]
        if node == '/dev/sda2':
            require({k: v for k, v in old.items() if k != 'size'} ==
                    {k: v for k, v in new.items() if k != 'size'},
                    'sda2 起始扇区、类型、UUID、名称或属性发生变化！')
            require(int(new['size']) == expected >= int(old['size']), '实际容量与计划不一致！')
        else:
            require(old == new, 'sda1 意外变化！不要自动回滚或重启，请保留日志人工检查。')
    print('核对通过：sda1 未变，sda2 起始位置、类型及标识未变，仅允许容量增加。')



def check_filesystem(fs, filename, partition_bytes, strict, before_bytes, must_grow):
    text = Path(filename).read_text()
    if fs == 'ext4':
        count = re.search(r'^Block count:\s*(\d+)\s*$', text, re.M)
        block = re.search(r'^Block size:\s*(\d+)\s*$', text, re.M)
        state = re.search(r'^Filesystem state:\s*(.+)$', text, re.M)
        require(state and 'error' not in state[1].lower(), 'ext4 存在错误或状态未知，请先离线检查修复。')
        require(count and block, '无法读取 ext4 原生块数和块大小。')
        size, block_size = int(count[1]) * int(block[1]), int(block[1])
        tolerance = block_size
    else:
        data = re.search(r'^data\s*=\s*bsize=(\d+)\s+blocks=(\d+)', text, re.M)
        require(data and re.search(r'^log\s*=\s*internal', text, re.M),
                '无法确认 XFS 几何信息或 XFS 使用外部日志设备。')
        require(re.search(r'^realtime\s*=\s*none', text, re.M), '不处理带实时设备的 XFS。')
        block_size, count = map(int, data.groups())
        size, tolerance = block_size * count, 16 * 1024**2
    require(0 < size <= partition_bytes and block_size >= 512, '文件系统容量超出分区边界。')
    require(size >= before_bytes, '文件系统容量意外缩小。')
    if strict:
        require(partition_bytes - size < tolerance, '文件系统尚未充分利用扩展后的分区，请保留日志复核。')
        require(not must_grow or size > before_bytes, '分区扩大了，但文件系统容量没有增加。')
    print(size)


def backup_sectors(directory):
    d = Path(directory)
    state = load_state(d / 'before')
    total, ss = state['disk_bytes'], state['ss']
    with open('/dev/sda', 'rb', buffering=0) as disk:
        regions = [('disk-head.bin', 0, min(1024**2, total)),
                   ('disk-tail.bin', max(0, total - 1024**2), min(1024**2, total))]
        if state['table']['label'] == 'gpt':
            disk.seek(ss)
            header = disk.read(ss)
            require(header[:8] == b'EFI PART', 'GPT 主表签名无效，无法备份。')
            backup_lba = struct.unpack_from('<Q', header, 32)[0]
            require(1 < backup_lba < total // ss, 'GPT 旧备份表位置无效。')
            offset = max(0, (backup_lba + 1) * ss - 1024**2)
            regions.append(('gpt-original-tail.bin', offset, (backup_lba + 1) * ss - offset))
        manifest = []
        for name, offset, count in regions:
            disk.seek(offset)
            data = disk.read(count)
            require(len(data) == count, '原始扇区读取不完整。')
            (d / name).write_bytes(data)
            manifest.append(dict(file=name, offset_bytes=offset, size_bytes=count))
        (d / 'raw-sectors.json').write_text(json.dumps(manifest, indent=2) + '\n')


try:
    action, *args = sys.argv[1:]
    if action == 'plan':
        make_plan(args[0], args[1], int(args[2]))
    elif action == 'verify':
        verify(args[0], args[1], int(args[2]))
    elif action == 'fs-check':
        check_filesystem(args[0], args[1], *map(int, args[2:]))
    elif action == 'backup-sectors':
        backup_sectors(args[0])
    else:
        raise ValueError('未知检查操作。')
except (ValueError, KeyError, TypeError, OSError, StopIteration, struct.error) as error:
    print(f'[安全检查失败] {error}', file=sys.stderr)
    sys.exit(1)
ROOT_PY
}

root_capture_state() {
    local dest="$1" source
    mkdir -p -- "$dest"
    source=$(findmnt --noheadings --output SOURCE --mountpoint /)
    readlink -e -- "$source" > "$dest/root-device"
    findmnt --json --mountpoint / --output SOURCE,FSTYPE,OPTIONS > "$dest/mount.json"
    # JSON 的 children 依赖树形输出；不能省略 NAME/--tree，否则部分版本会平铺设备。
    lsblk --bytes --json --tree --paths --output NAME,PATH,TYPE,SIZE,FSTYPE,UUID,PARTUUID,RO /dev/sda > "$dest/devices.json"
    sfdisk --version > "$dest/sfdisk-version"
    sfdisk --json /dev/sda > "$dest/partition-table.json"
    sfdisk --dump /dev/sda > "$dest/partition-table.sfdisk"
    blockdev --getsize64 /dev/sda > "$dest/disk-bytes"
    blockdev --getsize64 /dev/sda2 > "$dest/partition-bytes"
    blockdev --getss /dev/sda > "$dest/sector-size"
    blkid -p -o export /dev/sda2 > "$dest/signature"
    df -B1 / > "$dest/df.txt"
}

root_capture_fs_geometry() {
    if [[ "$1" == ext4 ]]; then
        dumpe2fs -h /dev/sda2 > "$2"
    else
        xfs_growfs -n / > "$2"
    fi
}

root_check_device_nodes() {
    [[ -b /dev/sda && -b /dev/sda2 ]] || root_die '找不到 /dev/sda 或 /dev/sda2 块设备。'
}

root_expand_help() {
    cat <<'ROOT_HELP'
系统根分区扩容（仅 /dev/sda2 -> /，不走 /vol1 的 LVM 扩容）：
  sudo bash fnos_storage_expand.sh --root
  sudo bash fnos_storage_expand.sh --root --dry-run
  sudo bash fnos_storage_expand.sh --root --apply
  sudo bash fnos_storage_expand.sh --root --apply --backup-dir /其他已挂载磁盘/备份目录

默认只预检和 growpart 预演，不修改分区或文件系统。
--apply 必须从交互终端运行，并确认已完成可恢复的完整系统盘备份。
默认配置备份目录：/vol1/fnos-root-expand-backups，不能位于 sda 上。
只支持 sda1+sda2、sda2 直接挂载 /、ext4/xfs，其他布局安全退出。
不格式化，不走原有删建分区/LVM/自动恢复流程，不自动重启。
配置及原始扇区备份不是完整系统备份；扩容后绝不能盲目还原旧分区表。
内核容量未更新时，先复核日志，必要时重启，再从 --root 预检开始。
ROOT_HELP
}

# 严格错误处理仅限此子 shell，保留原有 LVM 功能的 shell 语义。
root_expand_main() (
    set -Eeuo pipefail
    export LC_ALL=C GROWPART_RESIZER=sfdisk PYTHONIOENCODING=utf-8
    umask 077
    local mode=dry-run backup_base=/vol1/fnos-root-expand-backups
    local work='' backup='' stage='参数检查' cmd rc fs ss start old_size new_size disk_bytes
    local grow_rc=0 answer backup_source backup_fs ancestors actual_bytes baseline fs_before must_grow=0
    trap 'rc=$?; if [[ -n "$work" ]]; then rm -rf -- "$work"; fi; exit "$rc"' EXIT
    trap 'rc=$?; printf "\n[停止] 阶段：%s，退出码：%s。未自动回滚或重启。\n配置备份（若已创建）：%s\n" "$stage" "$rc" "${backup:-尚未创建}" >&2; exit "$rc"' ERR
    while (($#)); do
        case "$1" in
            --apply)
                [[ "$mode" != explicit-dry-run ]] || root_die '--apply 与 --dry-run 不能同时使用。'
                mode=apply ;;
            --dry-run)
                [[ "$mode" != apply ]] || root_die '--apply 与 --dry-run 不能同时使用。'
                mode=explicit-dry-run ;;
            --backup-dir)
                (($# >= 2)) || root_die '--backup-dir 缺少目录。'
                backup_base="$2"; shift ;;
            --help|-h) root_expand_help; exit 0 ;;
            *) root_die "未知系统盘选项：$1" ;;
        esac
        shift
    done
    [[ $(uname -s) == Linux ]] || root_die '此入口只能在飞牛 Linux 本机运行。'
    ((EUID == 0)) || root_die '请使用 sudo bash 执行预检/扩容。'
    for cmd in python3 findmnt lsblk sfdisk blockdev blkid growpart readlink df mktemp flock tee sha256sum sync stat cp mountpoint grep find sort xargs; do
        command -v "$cmd" >/dev/null || root_die "缺少命令 $cmd。飞牛通常需安装 cloud-guest-utils、util-linux、python3；脚本不会自动安装软件。"
    done
    root_check_device_nodes
    exec 9>/run/lock/fnos-root-expand.lock
    flock -n 9 || root_die '另一个系统盘检查/扩容实例正在运行。'
    work=$(mktemp -d /tmp/fnos-root-check.XXXXXXXX)
    stage='只读预检'
    root_capture_state "$work/before"
    rc=0
    growpart --dry-run --fudge 1048576 /dev/sda 2 > "$work/growpart-preview.txt" 2>&1 || rc=$?
    if root_inspect plan "$work/before" "$work/growpart-preview.txt" "$rc" > "$work/plan-values"; then
        :
    else
        # 预检目录退出时会清理，先显示原始错误，避免丢掉关键诊断信息。
        cat "$work/growpart-preview.txt" >&2
        root_die '只读预检未通过，未修改分区或文件系统。'
    fi
    read -r fs ss start old_size new_size disk_bytes < "$work/plan-values"
    case "$fs" in
        ext4) cmd=resize2fs ;;
        xfs) cmd=xfs_growfs ;;
        *) root_die '文件系统不支持。' ;;
    esac
    command -v "$cmd" >/dev/null || root_die "缺少 $cmd；ext4 安装 e2fsprogs，XFS 安装 xfsprogs。"
    if [[ "$fs" == ext4 ]]; then
        command -v dumpe2fs >/dev/null || root_die '缺少 dumpe2fs，请安装 e2fsprogs。'
    fi
    root_capture_fs_geometry "$fs" "$work/before/filesystem-geometry.txt"
    fs_before=$(root_inspect fs-check "$fs" "$work/before/filesystem-geometry.txt" "$((old_size * ss))" 0 0 0)
    printf '\n[系统盘扩容计划]\n目标：/dev/sda2 -> /（%s）\n' "$fs"
    printf '逻辑扇区：%s 字节；起始扇区：%s（必须不变）\n' "$ss" "$start"
    python3 - "$old_size" "$new_size" "$ss" <<'SIZE_PY'
import sys
a, b, s = map(int, sys.argv[1:])
print(f'分区容量：{a*s/2**30:.3f} GiB -> {b*s/2**30:.3f} GiB，增加 {(b-a)*s/2**30:.3f} GiB')
SIZE_PY
    printf 'sda1 保持不变；不修改 sdb 分区及 /vol1 的 LVM 配置。\n'
    if ((new_size == old_size)); then
        printf '分区已无明显可扩空间；正式执行时仅扩文件系统，可用于中断后续跑。\n'
    fi
    if [[ "$mode" != apply ]]; then
        printf '\n[预检通过] 未修改分区/文件系统。正式执行：\n'
        printf '  sudo bash %q --root --apply\n' "$0"
        printf '请先完成可恢复的完整系统盘备份；配置备份不能代替它。\n'
        exit 0
    fi
    stage='备份前人工确认'
    printf '\n[重要] 无法承诺零风险。先关机完成可恢复的系统盘完整备份（虚拟机需备份完整系统盘及配置）。\n'
    printf '配置备份默认放 /vol1，不复制整个系统；不提供自动回滚或强制缩分区。\n'
    read -r -p '已经完成可恢复的完整备份才输入 BACKUP-READY：' answer </dev/tty
    [[ "$answer" == BACKUP-READY ]] || root_die '未确认完整备份，取消。'
    read -r -p '确认目标请输入 EXPAND /dev/sda2：' answer </dev/tty
    [[ "$answer" == 'EXPAND /dev/sda2' ]] || root_die '目标确认不匹配，取消。'
    stage='独立磁盘配置备份'
    [[ "$backup_base" == /* ]] || root_die '备份目录必须是绝对路径。'
    if [[ "$backup_base" == /vol1/* ]]; then
        mountpoint -q /vol1 || root_die '/vol1 未挂载，不能误写到系统盘。'
    fi
    mkdir -p -- "$backup_base"
    backup_base=$(readlink -e -- "$backup_base")
    [[ $(stat -c %d -- "$backup_base") != $(stat -c %d /) ]] || root_die '备份与根目录处于同一文件系统。'
    backup_source=$(findmnt --noheadings --output SOURCE --target "$backup_base")
    backup_source=${backup_source%%\[*}
    backup_source=$(readlink -e -- "$backup_source")
    [[ -b "$backup_source" ]] || root_die '配置备份必须位于独立持久块设备文件系统。'
    backup_fs=$(findmnt --noheadings --output FSTYPE --target "$backup_base")
    [[ "$backup_fs" != tmpfs && "$backup_fs" != ramfs && "$backup_fs" != overlay ]] || root_die '备份不是持久存储。'
    ancestors=$(lsblk --inverse --list --noheadings --paths --output PATH "$backup_source")
    if grep -Fxq /dev/sda <<< "$ancestors"; then
        root_die '备份设备依赖 sda，请换另一块磁盘。'
    fi
    backup=$(mktemp -d "$backup_base/expand-$(date +%Y%m%d-%H%M%S)-XXXXXXXX")
    exec > >(tee -a "$backup/run.log") 2>&1
    printf '配置备份：%s\n' "$backup"
    cp -a -- "$work/before" "$backup/before"
    cp -- "$work/growpart-preview.txt" "$backup/growpart-preview.txt"
    cp -- "$work/before/plan.json" "$backup/plan.json"
    cp -- /etc/fstab "$backup/fstab"
    if [[ -f "${BASH_SOURCE[0]}" ]]; then cp -- "${BASH_SOURCE[0]}" "$backup/script.sh"; fi
    root_inspect backup-sectors "$backup"
    printf '%s\n' '仅用于专业人工恢复分析，不是完整系统备份。' \
        '文件系统扩容后，不得直接还原旧分区表/原始扇区，可能截断文件系统！' > "$backup/README-DO-NOT-AUTO-RESTORE.txt"
    (cd "$backup"; find . -type f ! -name run.log ! -name SHA256SUMS -print0 | sort -z | xargs -0 sha256sum > SHA256SUMS; sha256sum -c SHA256SUMS)
    sync
    stage='写盘前再次核对'
    root_capture_state "$work/recheck"
    root_inspect verify "$backup/before" "$work/recheck" "$old_size"
    actual_bytes=$(blockdev --getsize64 /dev/sda2)
    ((actual_bytes == old_size * ss)) || root_die '确认期间内核容量变化，停止。'
    baseline="$backup/before"
    if ((new_size > old_size)); then
        stage='扩展 sda2 分区末尾'
        growpart --fudge 1048576 --update on /dev/sda 2 > "$backup/growpart-apply.txt" 2>&1 || grow_rc=$?
        cat "$backup/growpart-apply.txt"
        sync
        stage='核对实际分区表及内核容量'
        root_capture_state "$backup/after-partition"
        root_inspect verify "$baseline" "$backup/after-partition" "$new_size"
        actual_bytes=$(blockdev --getsize64 /dev/sda2)
        if ((actual_bytes != new_size * ss)); then
            root_die '分区表已扩大但内核未更新。未扩文件系统；复核日志，必要时重启后重新运行 --root 预检，再 --root --apply 续跑。'
        fi
        ((grow_rc == 0)) || root_die 'growpart 报错，即使分区表核对通过仍停止。检查日志后重新预检，不自动回滚。'
        sfdisk --verify /dev/sda
    fi
    stage='扩展根文件系统'
    if ((new_size > old_size)); then must_grow=1; fi
    if [[ "$fs" == ext4 ]]; then
        resize2fs /dev/sda2
    else
        xfs_growfs -d /
    fi
    sync
    stage='最终验证'
    root_capture_state "$backup/after-filesystem"
    root_inspect verify "$baseline" "$backup/after-filesystem" "$new_size"
    actual_bytes=$(blockdev --getsize64 /dev/sda2)
    ((actual_bytes == new_size * ss)) || root_die '最终内核容量与计划不一致。'
    root_capture_fs_geometry "$fs" "$backup/after-filesystem/filesystem-geometry.txt"
    root_inspect fs-check "$fs" "$backup/after-filesystem/filesystem-geometry.txt" "$actual_bytes" 1 "$fs_before" "$must_grow" > "$backup/after-filesystem/filesystem-bytes"
    printf '\n[完成] 系统根分区扩容及标识核对通过。\n'
    df -hT /
    lsblk --output NAME,TYPE,SIZE,FSTYPE,MOUNTPOINTS /dev/sda
    printf '\n配置备份和日志：%s\n未自动重启，重启正常与否仍需后续实际验证。\n' "$backup"
)

# =============================================================================
# 工具函数
# =============================================================================

# 打印带颜色的消息
print_info() {
    echo -e "${BLUE}[信息]${NC} $1" | tee -a "$LOG_FILE"
}

print_success() {
    echo -e "${GREEN}[成功]${NC} $1" | tee -a "$LOG_FILE"
}

print_warning() {
    echo -e "${YELLOW}[警告]${NC} $1" | tee -a "$LOG_FILE"
}

print_error() {
    echo -e "${RED}[错误]${NC} $1" | tee -a "$LOG_FILE"
}

# 显示进度条
show_progress() {
    local current=$1
    local total=$2
    local width=50
    local percentage=$((current * 100 / total))
    local completed=$((width * current / total))
    local remaining=$((width - completed))
    
    printf "\r${BLUE}["
    printf "%${completed}s" | tr ' ' '#'
    printf "%${remaining}s" | tr ' ' '-'
    printf "] %d%%${NC}" $percentage
}

# 确认操作
confirm_operation() {
    local message="$1"
    echo -e "${YELLOW}$message${NC}"
    read -p "请输入 'yes' 确认继续，或按回车取消: " confirm
    if [[ "$confirm" != "yes" ]]; then
        print_warning "操作已取消"
        exit 0
    fi
}

# 检查命令是否存在
check_command() {
    if ! command -v "$1" &> /dev/null; then
        print_error "命令 '$1' 未找到，请先安装相关工具"
        exit 1
    fi
}

# 验证数值是否有效
validate_numeric_value() {
    local value="$1"
    local description="$2"
    
    if [[ -z "$value" ]] || [[ ! "$value" =~ ^[0-9]+$ ]]; then
        print_error "无效的数值: $description = '$value'"
        print_info "请检查设备是否存在且可访问"
        return 1
    fi
    
    if [[ "$value" -eq 0 ]]; then
        print_error "数值为零: $description = '$value'"
        return 1
    fi
    
    return 0
}

# 构建逻辑卷路径
build_lv_path() {
    local vg_name="$1"
    local lv_name="$2"
    local storage_device="$3"
    
    # 尝试标准路径
    local lv_path="/dev/$vg_name/$lv_name"
    if [[ -e "$lv_path" ]]; then
        echo "$lv_path"
        return 0
    fi
    
    # 尝试mapper路径
    local vg_name_clean=$(echo "$vg_name" | tr '-' '_')
    local lv_name_clean=$(echo "$lv_name" | tr '-' '_')
    lv_path="/dev/mapper/${vg_name_clean}-${lv_name_clean}"
    if [[ -e "$lv_path" ]]; then
        echo "$lv_path"
        return 0
    fi
    
    # 使用原始存储设备路径
    echo "$storage_device"
    return 0
}

# =============================================================================
# 环境检测和预检查
# =============================================================================

check_environment() {
    print_info "开始环境检测..."
    
    # 检查是否为root用户
    if [[ $EUID -ne 0 ]]; then
        print_error "此脚本需要root权限运行，请使用 sudo 执行"
        exit 1
    fi
    
    # 检查必要的命令
    local required_commands=("fdisk" "pvdisplay" "vgdisplay" "lvdisplay" "df" "lsblk" "mount" "numfmt")
    for cmd in "${required_commands[@]}"; do
        check_command "$cmd"
    done
    
    # 检查是否为飞牛OS系统
    if [[ ! -f "/etc/fnos-release" ]] && [[ ! -d "/vol1" ]]; then
        print_warning "未检测到飞牛OS特征，请确认这是飞牛OS系统"
        confirm_operation "是否继续执行？"
    fi
    
    # 创建备份目录
    mkdir -p "$BACKUP_DIR"
    print_success "环境检测完成，备份目录: $BACKUP_DIR"
}

# =============================================================================
# 自动检测存储配置
# =============================================================================

detect_storage_config() {
    print_info "正在检测存储配置..."
    
    # 检测存储空间挂载点（通常是/vol1）
    local mount_points=("/vol1" "/volume1" "/mnt/storage")
    for mp in "${mount_points[@]}"; do
        if mountpoint -q "$mp" 2>/dev/null; then
            STORAGE_MOUNT_POINT="$mp"
            break
        fi
    done
    
    if [[ -z "$STORAGE_MOUNT_POINT" ]]; then
        print_error "未找到存储空间挂载点"
        print_info "当前挂载点列表："
        mount | grep -E "(vol|storage|data)" | tee -a "$LOG_FILE"
        exit 1
    fi
    
    print_info "检测到存储挂载点: $STORAGE_MOUNT_POINT"
    
    # 获取文件系统信息
    local fs_info=$(df -T "$STORAGE_MOUNT_POINT" | tail -n 1)
    STORAGE_DEVICE=$(echo "$fs_info" | awk '{print $1}')
    FILESYSTEM_TYPE=$(echo "$fs_info" | awk '{print $2}')
    
    print_info "存储设备: $STORAGE_DEVICE"
    print_info "文件系统类型: $FILESYSTEM_TYPE"
    
    # 检测LVM信息
    if [[ "$STORAGE_DEVICE" =~ /dev/mapper/ ]] || [[ "$STORAGE_DEVICE" =~ /dev/dm- ]]; then
        print_info "检测到LVM设备，正在获取LVM信息..."
        
        # 获取LV信息
        local lv_info=$(lvdisplay "$STORAGE_DEVICE" 2>/dev/null)
        if [[ -n "$lv_info" ]]; then
            VG_NAME=$(echo "$lv_info" | grep "VG Name" | awk '{print $3}')
            LV_NAME=$(echo "$lv_info" | grep "LV Name" | awk '{print $3}')
            print_info "卷组名称: $VG_NAME"
            print_info "逻辑卷名称: $LV_NAME"
        fi
        
        # 获取PV信息
        local pv_list=$(pvdisplay 2>/dev/null | grep -B1 -A10 "$VG_NAME" | grep "PV Name" | awk '{print $3}')
        for pv in $pv_list; do
            if [[ -n "$pv" ]]; then
                PV_NAME="$pv"
                # 从PV名称推导出基础设备名
                if [[ "$PV_NAME" =~ ^/dev/([a-z]+)[0-9]+$ ]]; then
                    STORAGE_PARTITION="$PV_NAME"
                    local base_device="${BASH_REMATCH[1]}"
                    local base_device_path="/dev/$base_device"
                    
                    # 验证基础设备是否存在
                    if [[ -b "$base_device_path" ]]; then
                        # 检查这个设备是否有足够的未分配空间
                        local device_size=$(lsblk -b -n -o SIZE "$base_device_path" 2>/dev/null | head -1 | tr -d ' \n')
                        local partition_size=$(lsblk -b -n -o SIZE "$PV_NAME" 2>/dev/null | head -1 | tr -d ' \n')
                        
                        if validate_numeric_value "$device_size" "设备大小" && validate_numeric_value "$partition_size" "分区大小" && [[ $device_size -gt $partition_size ]]; then
                            print_info "找到可扩容的设备: $base_device_path"
                            print_info "设备总大小: $(numfmt --to=iec $device_size)"
                            print_info "当前分区大小: $(numfmt --to=iec $partition_size)"
                            print_info "可扩容空间: $(numfmt --to=iec $((device_size - partition_size)))"
                            break
                        fi
                    fi
                fi
            fi
        done
    else
        print_error "未检测到LVM配置，此脚本主要适用于LVM环境"
        exit 1
    fi
    
    if [[ -z "$PV_NAME" ]] || [[ -z "$VG_NAME" ]] || [[ -z "$LV_NAME" ]]; then
        print_error "无法获取完整的LVM信息"
        print_info "请检查以下信息："
        print_info "PV名称: $PV_NAME"
        print_info "VG名称: $VG_NAME" 
        print_info "LV名称: $LV_NAME"
        exit 1
    fi
    
    print_success "存储配置检测完成"
}

# =============================================================================
# 显示磁盘状态和扩容选项
# =============================================================================

show_disk_status_and_options() {
    print_info "当前磁盘状态分析"
    echo ""
    
    # 获取基础设备信息
    local base_device=$(echo "$PV_NAME" | sed 's/[0-9]*$//')
    local device_size_bytes=$(lsblk -b -n -o SIZE "$base_device" 2>/dev/null | head -1 | tr -d ' \n')
    local partition_size_bytes=$(lsblk -b -n -o SIZE "$PV_NAME" 2>/dev/null | head -1 | tr -d ' \n')
    local current_fs_size_bytes=$(df -B1 "$STORAGE_MOUNT_POINT" | tail -n 1 | awk '{print $2}')
    local current_fs_used_bytes=$(df -B1 "$STORAGE_MOUNT_POINT" | tail -n 1 | awk '{print $3}')
    local current_fs_avail_bytes=$(df -B1 "$STORAGE_MOUNT_POINT" | tail -n 1 | awk '{print $4}')
    
    # 验证获取的数值
    if ! validate_numeric_value "$device_size_bytes" "设备总大小"; then
        print_error "无法获取有效的设备大小信息"
        exit 1
    fi
    
    if ! validate_numeric_value "$partition_size_bytes" "分区大小"; then
        print_error "无法获取有效的分区大小信息"
        exit 1
    fi
    
    if ! validate_numeric_value "$current_fs_size_bytes" "文件系统大小"; then
        print_error "无法获取有效的文件系统大小信息"
        exit 1
    fi
    
    # 转换为人类可读格式
    local device_size_human=$(numfmt --to=iec $device_size_bytes)
    local partition_size_human=$(numfmt --to=iec $partition_size_bytes)
    local current_fs_size_human=$(numfmt --to=iec $current_fs_size_bytes)
    local current_fs_used_human=$(numfmt --to=iec $current_fs_used_bytes)
    local current_fs_avail_human=$(numfmt --to=iec $current_fs_avail_bytes)
    local expandable_space_bytes=$((device_size_bytes - partition_size_bytes))
    local expandable_space_human=$(numfmt --to=iec $expandable_space_bytes)
    
    # 计算使用率
    local usage_percent=$((current_fs_used_bytes * 100 / current_fs_size_bytes))
    
    # 显示详细状态表格
    echo -e "${BLUE}╔══════════════════════════════════════════════════════════════╗${NC}"
    echo -e "${BLUE}║                        磁盘状态详情                          ║${NC}"
    echo -e "${BLUE}╠══════════════════════════════════════════════════════════════╣${NC}"
    printf "${BLUE}║${NC} %-20s ${YELLOW}│${NC} %-35s ${BLUE}║${NC}\n" "虚拟磁盘设备" "$base_device"
    printf "${BLUE}║${NC} %-20s ${YELLOW}│${NC} %-35s ${BLUE}║${NC}\n" "存储分区" "$PV_NAME"
    printf "${BLUE}║${NC} %-20s ${YELLOW}│${NC} %-35s ${BLUE}║${NC}\n" "挂载点" "$STORAGE_MOUNT_POINT"
    printf "${BLUE}║${NC} %-20s ${YELLOW}│${NC} %-35s ${BLUE}║${NC}\n" "文件系统类型" "$FILESYSTEM_TYPE"
    echo -e "${BLUE}╠══════════════════════════════════════════════════════════════╣${NC}"
    printf "${BLUE}║${NC} %-20s ${YELLOW}│${NC} %-35s ${BLUE}║${NC}\n" "虚拟磁盘总大小" "$device_size_human"
    printf "${BLUE}║${NC} %-20s ${YELLOW}│${NC} %-35s ${BLUE}║${NC}\n" "当前分区大小" "$partition_size_human"
    printf "${BLUE}║${NC} %-20s ${YELLOW}│${NC} %-35s ${BLUE}║${NC}\n" "当前文件系统大小" "$current_fs_size_human"
    printf "${BLUE}║${NC} %-20s ${YELLOW}│${NC} %-35s ${BLUE}║${NC}\n" "已使用空间" "$current_fs_used_human ($usage_percent%)"
    printf "${BLUE}║${NC} %-20s ${YELLOW}│${NC} %-35s ${BLUE}║${NC}\n" "可用空间" "$current_fs_avail_human"
    echo -e "${BLUE}╠══════════════════════════════════════════════════════════════╣${NC}"
    if [[ $expandable_space_bytes -gt 0 ]]; then
        printf "${BLUE}║${NC} %-20s ${YELLOW}│${NC} ${GREEN}%-35s${NC} ${BLUE}║${NC}\n" "可扩容空间" "$expandable_space_human"
        printf "${BLUE}║${NC} %-20s ${YELLOW}│${NC} ${GREEN}%-35s${NC} ${BLUE}║${NC}\n" "扩容后总大小" "$device_size_human"
    else
        printf "${BLUE}║${NC} %-20s ${YELLOW}│${NC} ${RED}%-35s${NC} ${BLUE}║${NC}\n" "可扩容空间" "无可扩容空间"
    fi
    echo -e "${BLUE}╚══════════════════════════════════════════════════════════════╝${NC}"
    
    echo ""
    
    # 检查是否可以扩容
    if [[ $expandable_space_bytes -le 0 ]]; then
        print_warning "当前磁盘没有可扩容的空间"
        print_info "请先在ESXi中扩容虚拟磁盘，然后重新运行此脚本"
        exit 0
    fi
    
    # 提供扩容选项
    print_info "扩容选项："
    echo "1. 扩容到最大可用空间 ($device_size_human)"
    echo "2. 自定义扩容大小"
    echo "3. 取消扩容"
    echo ""
    
    while true; do
        read -p "请选择扩容方式 (1-3): " expansion_choice
        
        case $expansion_choice in
            1)
                print_info "选择扩容到最大可用空间: $device_size_human"
                TARGET_SIZE_BYTES=$device_size_bytes
                TARGET_SIZE_HUMAN=$device_size_human
                break
                ;;
            2)
                echo ""
                print_info "当前可扩容范围: $current_fs_size_human ~ $device_size_human"
                while true; do
                    read -p "请输入目标大小 (例如: 80G, 1T): " custom_size
                    
                    # 验证输入格式
                    if [[ "$custom_size" =~ ^[0-9]+[KMGT]?$ ]]; then
                        # 转换为字节
                        local target_bytes=$(numfmt --from=iec "$custom_size" 2>/dev/null)
                        
                        if [[ -n "$target_bytes" ]] && [[ $target_bytes -gt $current_fs_size_bytes ]] && [[ $target_bytes -le $device_size_bytes ]]; then
                            TARGET_SIZE_BYTES=$target_bytes
                            TARGET_SIZE_HUMAN=$(numfmt --to=iec $target_bytes)
                            print_success "目标大小设置为: $TARGET_SIZE_HUMAN"
                            break 2
                        else
                            print_error "目标大小必须大于当前大小 ($current_fs_size_human) 且不超过最大可用大小 ($device_size_human)"
                        fi
                    else
                        print_error "格式错误，请输入如 80G 或 1T 的格式"
                    fi
                done
                ;;
            3)
                print_info "扩容操作已取消"
                exit 0
                ;;
            *)
                print_error "无效选项，请输入 1-3"
                ;;
        esac
    done
    
    echo ""
    print_info "扩容计划："
    echo "  当前大小: $current_fs_size_human"
    echo "  目标大小: $TARGET_SIZE_HUMAN"
    echo "  扩容空间: $(numfmt --to=iec $((TARGET_SIZE_BYTES - current_fs_size_bytes)))"
    echo ""
    
    confirm_operation "确认执行扩容操作？"
}

# =============================================================================
# 备份关键配置
# =============================================================================

backup_configurations() {
    print_info "正在备份关键配置..."
    
    # 备份分区表
    local base_device=$(echo "$PV_NAME" | sed 's/[0-9]*$//')
    if [[ -b "$base_device" ]]; then
        print_info "备份分区表: $base_device"
        sfdisk -d "$base_device" > "$BACKUP_DIR/partition_table.backup" 2>/dev/null
    fi
    
    # 备份LVM配置
    print_info "备份LVM配置..."
    vgcfgbackup "$VG_NAME" -f "$BACKUP_DIR/lvm_backup" 2>/dev/null
    
    # 备份fstab
    print_info "备份fstab..."
    cp /etc/fstab "$BACKUP_DIR/fstab.backup"
    
    # 记录当前状态
    print_info "记录当前系统状态..."
    {
        echo "=== 磁盘信息 ==="
        lsblk
        echo ""
        echo "=== 分区信息 ==="
        fdisk -l "$base_device" 2>/dev/null
        echo ""
        echo "=== LVM信息 ==="
        pvdisplay
        echo ""
        vgdisplay
        echo ""
        lvdisplay
        echo ""
        echo "=== 文件系统信息 ==="
        df -h
        echo ""
        echo "=== 挂载信息 ==="
        mount | grep -E "(vol|storage|data)"
    } > "$BACKUP_DIR/system_status.txt"
    
    print_success "配置备份完成，备份位置: $BACKUP_DIR"
}

# =============================================================================
# 分区扩展
# =============================================================================

extend_partition() {
    print_info "开始扩展分区..."
    
    local base_device=$(echo "$PV_NAME" | sed 's/[0-9]*$//')
    local partition_number=$(echo "$PV_NAME" | sed 's/.*[^0-9]//')
    
    print_info "基础设备: $base_device"
    print_info "分区号: $partition_number"
    print_info "目标大小: $TARGET_SIZE_HUMAN"
    
    # 显示当前分区信息
    print_info "当前分区信息:"
    fdisk -l "$base_device" | tee -a "$LOG_FILE"
    
    confirm_operation "即将扩展分区 $PV_NAME 到 $TARGET_SIZE_HUMAN，这将删除并重建分区（数据不会丢失，但有风险）"
    
    # 获取分区的起始扇区
    local start_sector=$(fdisk -l "$base_device" | grep "$PV_NAME" | awk '{print $2}')
    
    if [[ -z "$start_sector" ]]; then
        print_error "无法获取分区起始扇区"
        exit 1
    fi
    
    print_info "分区起始扇区: $start_sector"
    
    # 计算目标结束扇区
    local sector_size=512  # 通常为512字节
    local device_size_bytes=$(lsblk -b -n -o SIZE "$base_device" 2>/dev/null | head -1 | tr -d ' \n')
    local end_sector=""
    
    # 如果目标大小等于设备总大小，使用默认（最大）
    if [[ $TARGET_SIZE_BYTES -eq $device_size_bytes ]]; then
        end_sector=""  # 使用默认值（磁盘末尾）
        print_info "扩展到磁盘最大容量"
    else
        # 计算目标结束扇区
        local target_sectors=$((TARGET_SIZE_BYTES / sector_size))
        end_sector=$((start_sector + target_sectors - 1))
        print_info "计算的结束扇区: $end_sector"
    fi
    
    # 检测分区表类型
    local partition_table_type=$(fdisk -l "$base_device" 2>/dev/null | grep "Disklabel type" | awk '{print $3}')
    
    # 使用fdisk扩展分区
    print_info "正在扩展分区..."
    print_info "分区表类型: $partition_table_type"
    
    if [[ "$partition_table_type" == "gpt" ]]; then
        # GPT分区表
        {
            echo "d"           # 删除分区
            echo "$partition_number"  # 分区号
            echo "n"           # 新建分区
            echo "$partition_number"  # 分区号
            echo "$start_sector"      # 起始扇区
            echo "$end_sector"        # 结束扇区（空字符串表示使用默认值）
            echo "t"           # 修改分区类型
            echo "$partition_number"  # 分区号
            echo "31"          # Linux LVM类型 (GPT)
            echo "w"           # 写入并退出
        } | fdisk "$base_device" >> "$LOG_FILE" 2>&1
    else
        # MBR分区表
        {
            echo "d"           # 删除分区
            echo "$partition_number"  # 分区号
            echo "n"           # 新建分区
            echo "p"           # 主分区
            echo "$partition_number"  # 分区号
            echo "$start_sector"      # 起始扇区
            echo "$end_sector"        # 结束扇区（空字符串表示使用默认值）
            echo "t"           # 修改分区类型
            echo "$partition_number"  # 分区号
            echo "8e"          # LVM类型 (MBR)
            echo "w"           # 写入并退出
        } | fdisk "$base_device" >> "$LOG_FILE" 2>&1
    fi
    
    if [[ $? -eq 0 ]]; then
        print_success "分区扩展完成"
    else
        print_error "分区扩展失败，请检查日志: $LOG_FILE"
        exit 1
    fi
    
    # 通知内核重新读取分区表
    print_info "通知内核重新读取分区表..."
    partprobe "$base_device" 2>/dev/null || true
    sleep 2
    
    # 验证分区扩展
    print_info "验证分区扩展结果:"
    fdisk -l "$base_device" | tee -a "$LOG_FILE"
}

# =============================================================================
# LVM扩容
# =============================================================================

extend_lvm() {
    print_info "开始LVM扩容..."
    
    # 扩展物理卷
    print_info "扩展物理卷: $PV_NAME"
    if pvresize "$PV_NAME" >> "$LOG_FILE" 2>&1; then
        print_success "物理卷扩展完成"
    else
        print_error "物理卷扩展失败"
        exit 1
    fi
    
    # 显示PV状态
    print_info "物理卷状态:"
    pvdisplay "$PV_NAME" | tee -a "$LOG_FILE"
    
    # 显示VG状态
    print_info "卷组状态:"
    vgdisplay "$VG_NAME" | tee -a "$LOG_FILE"
    
    # 构建完整的逻辑卷路径
    local lv_path=$(build_lv_path "$VG_NAME" "$LV_NAME" "$STORAGE_DEVICE")
    print_info "逻辑卷路径: $lv_path"
    
    # 计算需要扩展的大小
    local current_lv_size_bytes=$(lvdisplay "$lv_path" | grep "LV Size" | awk '{print $3}' | numfmt --from=iec 2>/dev/null || echo "0")
    local base_device=$(echo "$PV_NAME" | sed 's/[0-9]*$//')
    local device_size_bytes=$(lsblk -b -n -o SIZE "$base_device" 2>/dev/null | head -1 | tr -d ' \n')
    
    # 扩展逻辑卷
    print_info "扩展逻辑卷: $lv_path 到 $TARGET_SIZE_HUMAN"
    
    # 如果目标大小等于设备总大小，使用所有可用空间
    if [[ $TARGET_SIZE_BYTES -eq $device_size_bytes ]]; then
        print_info "扩展到最大可用空间"
        if lvresize -l +100%FREE "$lv_path" >> "$LOG_FILE" 2>&1; then
            print_success "逻辑卷扩展完成"
        else
            print_error "逻辑卷扩展失败"
            exit 1
        fi
    else
        # 使用指定大小扩展
        print_info "扩展到指定大小: $TARGET_SIZE_HUMAN"
        if lvresize -L "$TARGET_SIZE_HUMAN" "$lv_path" >> "$LOG_FILE" 2>&1; then
            print_success "逻辑卷扩展完成"
        else
            print_error "逻辑卷扩展失败"
            exit 1
        fi
    fi
    
    # 显示LV状态
    print_info "逻辑卷状态:"
    lvdisplay "$lv_path" | tee -a "$LOG_FILE"
}

# =============================================================================
# 文件系统扩容
# =============================================================================

extend_filesystem() {
    print_info "开始文件系统扩容..."
    print_info "文件系统类型: $FILESYSTEM_TYPE"
    
    case "$FILESYSTEM_TYPE" in
        "btrfs")
            print_info "扩容btrfs文件系统..."
            if btrfs filesystem resize max "$STORAGE_MOUNT_POINT" >> "$LOG_FILE" 2>&1; then
                print_success "btrfs文件系统扩容完成"
            else
                print_error "btrfs文件系统扩容失败"
                exit 1
            fi
            ;;
        "ext4"|"ext3"|"ext2")
            print_info "扩容ext文件系统..."
            if resize2fs "$STORAGE_DEVICE" >> "$LOG_FILE" 2>&1; then
                print_success "ext文件系统扩容完成"
            else
                print_error "ext文件系统扩容失败"
                exit 1
            fi
            ;;
        "xfs")
            print_info "扩容xfs文件系统..."
            if xfs_growfs "$STORAGE_MOUNT_POINT" >> "$LOG_FILE" 2>&1; then
                print_success "xfs文件系统扩容完成"
            else
                print_error "xfs文件系统扩容失败"
                exit 1
            fi
            ;;
        *)
            print_warning "不支持的文件系统类型: $FILESYSTEM_TYPE"
            print_info "请手动扩容文件系统"
            ;;
    esac
}

# =============================================================================
# 验证扩容结果
# =============================================================================

verify_expansion() {
    print_info "验证扩容结果..."
    
    # 显示磁盘使用情况
    print_info "当前磁盘使用情况:"
    df -h "$STORAGE_MOUNT_POINT" | tee -a "$LOG_FILE"
    
    # 显示LVM状态
    print_info "LVM状态:"
    {
        echo "=== 物理卷状态 ==="
        pvdisplay "$PV_NAME"
        echo ""
        echo "=== 卷组状态 ==="
        vgdisplay "$VG_NAME"
        echo ""
        echo "=== 逻辑卷状态 ==="
        local lv_display_path=$(build_lv_path "$VG_NAME" "$LV_NAME" "$STORAGE_DEVICE")
        lvdisplay "$lv_display_path"
    } | tee -a "$LOG_FILE"
    
    # 检查文件系统完整性
    print_info "检查文件系统完整性..."
    case "$FILESYSTEM_TYPE" in
        "btrfs")
            btrfs filesystem show "$STORAGE_MOUNT_POINT" >> "$LOG_FILE" 2>&1
            ;;
        "ext4"|"ext3"|"ext2")
            # 对于已挂载的ext文件系统，只能进行只读检查
            tune2fs -l "$STORAGE_DEVICE" >> "$LOG_FILE" 2>&1
            ;;
        "xfs")
            xfs_info "$STORAGE_MOUNT_POINT" >> "$LOG_FILE" 2>&1
            ;;
    esac
    
    print_success "扩容验证完成"
}

# =============================================================================
# 清理和总结
# =============================================================================

cleanup_and_summary() {
    print_info "清理临时文件和生成总结报告..."
    
    # 生成总结报告
    local report_file="$BACKUP_DIR/expansion_report.txt"
    {
        echo "飞牛OS存储扩容报告"
        echo "===================="
        echo "执行时间: $(date)"
        echo "日志文件: $LOG_FILE"
        echo "备份目录: $BACKUP_DIR"
        echo ""
        echo "扩容前后对比:"
        echo "============"
        echo "存储设备: $STORAGE_DEVICE"
        echo "挂载点: $STORAGE_MOUNT_POINT"
        echo "文件系统: $FILESYSTEM_TYPE"
        echo "物理卷: $PV_NAME"
        echo "卷组: $VG_NAME"
        echo "逻辑卷: $LV_NAME"
        echo ""
        echo "当前磁盘使用情况:"
        df -h "$STORAGE_MOUNT_POINT"
        echo ""
        echo "LVM状态摘要:"
        vgdisplay "$VG_NAME" | grep -E "(VG Size|Free)"
        local lv_summary_path=$(build_lv_path "$VG_NAME" "$LV_NAME" "$STORAGE_DEVICE")
        lvdisplay "$lv_summary_path" | grep -E "(LV Size)"
    } > "$report_file"
    
    print_success "扩容操作完成！"
    print_info "总结报告: $report_file"
    print_info "详细日志: $LOG_FILE"
    print_info "配置备份: $BACKUP_DIR"
    
    echo ""
    print_info "请在飞牛OS管理界面中确认存储空间大小是否正确显示"
    print_warning "建议重启系统以确保所有更改生效"
}

# =============================================================================
# 主函数
# =============================================================================

main() {
    echo -e "${BLUE}"
    echo "=============================================="
    echo "    飞牛OS存储空间自动化扩容脚本 v1.2.2"
    echo "=============================================="
    echo -e "${NC}"
    
    print_info "开始执行存储扩容操作..."
    print_info "日志文件: $LOG_FILE"
    
    # 执行各个步骤
    local steps=(
        "check_environment:环境检测"
        "detect_storage_config:存储配置检测"
        "show_disk_status_and_options:磁盘状态分析和扩容选择"
        "backup_configurations:备份配置"
        "extend_partition:扩展分区"
        "extend_lvm:LVM扩容"
        "extend_filesystem:文件系统扩容"
        "verify_expansion:验证结果"
        "cleanup_and_summary:清理总结"
    )
    
    local total_steps=${#steps[@]}
    local current_step=0
    
    for step_info in "${steps[@]}"; do
        local step_func="${step_info%%:*}"
        local step_desc="${step_info##*:}"
        
        current_step=$((current_step + 1))
        echo ""
        print_info "步骤 $current_step/$total_steps: $step_desc"
        show_progress $current_step $total_steps
        echo ""
        
        # 执行步骤函数
        if ! $step_func; then
            print_error "步骤失败: $step_desc"
            exit 1
        fi
    done
    
    echo ""
    print_success "所有步骤执行完成！"
}

# =============================================================================
# 脚本入口
# =============================================================================

# =============================================================================
# 备份恢复功能（集成自backup_restore.sh）
# =============================================================================

# 创建备份
create_backup() {
    local backup_dir="$1"
    
    print_info "开始创建系统备份..."
    print_info "备份目录: $backup_dir"
    
    # 创建备份目录
    mkdir -p "$backup_dir"
    
    # 备份分区表
    print_info "备份磁盘分区表..."
    for disk in $(lsblk -d -n -o NAME | grep -E '^[a-z]+$'); do
        if [[ -b "/dev/$disk" ]]; then
            print_info "备份 /dev/$disk 分区表"
            sfdisk -d "/dev/$disk" > "$backup_dir/partition_table_${disk}.backup" 2>/dev/null
        fi
    done
    
    # 备份LVM配置
    print_info "备份LVM配置..."
    if command -v vgdisplay &> /dev/null; then
        # 获取所有卷组
        local vg_list=$(vgdisplay 2>/dev/null | grep "VG Name" | awk '{print $3}')
        for vg in $vg_list; do
            if [[ -n "$vg" ]]; then
                print_info "备份卷组: $vg"
                vgcfgbackup "$vg" -f "$backup_dir/lvm_backup_${vg}" 2>/dev/null
            fi
        done
        
        # 备份LVM元数据
        print_info "备份LVM元数据..."
        {
            echo "=== 物理卷信息 ==="
            pvdisplay 2>/dev/null
            echo ""
            echo "=== 卷组信息 ==="
            vgdisplay 2>/dev/null
            echo ""
            echo "=== 逻辑卷信息 ==="
            lvdisplay 2>/dev/null
        } > "$backup_dir/lvm_metadata.txt"
    fi
    
    # 备份关键系统文件
    print_info "备份关键系统文件..."
    local files_to_backup=(
        "/etc/fstab"
        "/etc/mtab"
        "/proc/mounts"
        "/proc/partitions"
    )
    
    for file in "${files_to_backup[@]}"; do
        if [[ -f "$file" ]]; then
            local basename=$(basename "$file")
            cp "$file" "$backup_dir/${basename}.backup" 2>/dev/null
            print_info "已备份: $file"
        fi
    done
    
    # 记录系统状态
    print_info "记录系统状态信息..."
    {
        echo "备份创建时间: $(date)"
        echo "系统信息: $(uname -a)"
        echo "主机名: $(hostname)"
        echo ""
        echo "=== 磁盘信息 ==="
        lsblk
        echo ""
        echo "=== 磁盘分区详情 ==="
        fdisk -l 2>/dev/null
        echo ""
        echo "=== 挂载信息 ==="
        mount
        echo ""
        echo "=== 文件系统使用情况 ==="
        df -h
        echo ""
        echo "=== 内存信息 ==="
        free -h
        echo ""
        echo "=== 网络接口 ==="
        ip addr show
    } > "$backup_dir/system_status.txt"
    
    # 创建备份清单
    print_info "创建备份清单..."
    {
        echo "飞牛OS存储扩容备份清单"
        echo "========================"
        echo "备份时间: $(date)"
        echo "备份目录: $backup_dir"
        echo ""
        echo "备份文件列表:"
        find "$backup_dir" -type f -exec ls -lh {} \;
    } > "$backup_dir/backup_manifest.txt"
    
    # 计算备份文件的校验和
    print_info "计算文件校验和..."
    find "$backup_dir" -type f -name "*.backup" -exec md5sum {} \; > "$backup_dir/checksums.md5"
    
    print_success "备份创建完成！"
    print_info "备份位置: $backup_dir"
    print_info "备份清单: $backup_dir/backup_manifest.txt"
}

# 恢复备份
restore_backup() {
    local backup_dir="$1"
    
    if [[ ! -d "$backup_dir" ]]; then
        print_error "备份目录不存在: $backup_dir"
        exit 1
    fi
    
    print_warning "即将从备份恢复系统配置"
    print_warning "这将覆盖当前的系统配置！"
    echo ""
    read -p "请输入 'RESTORE' 确认恢复操作: " confirm
    
    if [[ "$confirm" != "RESTORE" ]]; then
        print_info "恢复操作已取消"
        exit 0
    fi
    
    print_info "开始恢复系统配置..."
    print_info "备份目录: $backup_dir"
    
    # 验证备份完整性
    print_info "验证备份完整性..."
    if [[ -f "$backup_dir/checksums.md5" ]]; then
        if md5sum -c "$backup_dir/checksums.md5" --quiet; then
            print_success "备份文件完整性验证通过"
        else
            print_warning "备份文件完整性验证失败，但继续恢复"
        fi
    fi
    
    # 恢复分区表
    print_info "恢复磁盘分区表..."
    for backup_file in "$backup_dir"/partition_table_*.backup; do
        if [[ -f "$backup_file" ]]; then
            local disk_name=$(basename "$backup_file" | sed 's/partition_table_\(.*\)\.backup/\1/')
            local disk_device="/dev/$disk_name"
            
            if [[ -b "$disk_device" ]]; then
                print_warning "即将恢复 $disk_device 的分区表"
                read -p "确认恢复 $disk_device 分区表? (y/N): " confirm_disk
                
                if [[ "$confirm_disk" =~ ^[Yy]$ ]]; then
                    print_info "恢复 $disk_device 分区表..."
                    if sfdisk "$disk_device" < "$backup_file" 2>/dev/null; then
                        print_success "分区表恢复成功: $disk_device"
                        # 通知内核重新读取分区表
                        partprobe "$disk_device" 2>/dev/null || true
                    else
                        print_error "分区表恢复失败: $disk_device"
                    fi
                else
                    print_info "跳过 $disk_device 分区表恢复"
                fi
            fi
        fi
    done
    
    # 恢复LVM配置
    print_info "恢复LVM配置..."
    for backup_file in "$backup_dir"/lvm_backup_*; do
        if [[ -f "$backup_file" ]]; then
            local vg_name=$(basename "$backup_file" | sed 's/lvm_backup_\(.*\)/\1/')
            
            print_warning "即将恢复卷组: $vg_name"
            read -p "确认恢复卷组 $vg_name? (y/N): " confirm_vg
            
            if [[ "$confirm_vg" =~ ^[Yy]$ ]]; then
                print_info "恢复卷组: $vg_name"
                if vgcfgrestore "$vg_name" -f "$backup_file" 2>/dev/null; then
                    print_success "卷组恢复成功: $vg_name"
                else
                    print_error "卷组恢复失败: $vg_name"
                fi
            else
                print_info "跳过卷组 $vg_name 恢复"
            fi
        fi
    done
    
    # 恢复系统文件
    print_info "恢复系统文件..."
    local files_to_restore=(
        "fstab"
        "mtab"
    )
    
    for file in "${files_to_restore[@]}"; do
        local backup_file="$backup_dir/${file}.backup"
        local target_file="/etc/$file"
        
        if [[ -f "$backup_file" ]]; then
            print_info "恢复 $target_file"
            cp "$backup_file" "$target_file" 2>/dev/null
            print_success "已恢复: $target_file"
        fi
    done
    
    print_success "系统配置恢复完成！"
    print_warning "建议重启系统以确保所有更改生效"
}

# 列出备份
list_backups() {
    local search_dir="${1:-/tmp}"
    
    print_info "搜索备份目录: $search_dir"
    
    local backup_dirs=$(find "$search_dir" -maxdepth 1 -type d -name "fnos_*backup*" 2>/dev/null | sort)
    
    if [[ -z "$backup_dirs" ]]; then
        print_warning "未找到备份目录"
        return
    fi
    
    echo ""
    print_info "找到的备份目录:"
    echo "================================"
    
    local count=1
    for dir in $backup_dirs; do
        echo -e "${BLUE}[$count]${NC} $dir"
        
        if [[ -f "$dir/backup_manifest.txt" ]]; then
            local backup_time=$(grep "备份时间:" "$dir/backup_manifest.txt" 2>/dev/null | cut -d: -f2-)
            echo "    备份时间:$backup_time"
        fi
        
        if [[ -f "$dir/system_status.txt" ]]; then
            local system_info=$(grep "系统信息:" "$dir/system_status.txt" 2>/dev/null | cut -d: -f2-)
            echo "    系统信息:$system_info"
        fi
        
        local dir_size=$(du -sh "$dir" 2>/dev/null | cut -f1)
        echo "    目录大小: $dir_size"
        echo ""
        
        count=$((count + 1))
    done
}

# 验证备份
verify_backup() {
    local backup_dir="$1"
    
    if [[ ! -d "$backup_dir" ]]; then
        print_error "备份目录不存在: $backup_dir"
        exit 1
    fi
    
    print_info "验证备份: $backup_dir"
    
    # 检查必要文件
    local required_files=(
        "backup_manifest.txt"
        "system_status.txt"
    )
    
    local missing_files=()
    for file in "${required_files[@]}"; do
        if [[ ! -f "$backup_dir/$file" ]]; then
            missing_files+=("$file")
        fi
    done
    
    if [[ ${#missing_files[@]} -gt 0 ]]; then
        print_warning "缺少以下文件:"
        for file in "${missing_files[@]}"; do
            echo "  - $file"
        done
    else
        print_success "必要文件检查通过"
    fi
    
    # 验证文件完整性
    if [[ -f "$backup_dir/checksums.md5" ]]; then
        print_info "验证文件完整性..."
        if md5sum -c "$backup_dir/checksums.md5" --quiet; then
            print_success "文件完整性验证通过"
        else
            print_error "文件完整性验证失败"
        fi
    else
        print_warning "未找到校验和文件"
    fi
    
    # 显示备份信息
    if [[ -f "$backup_dir/backup_manifest.txt" ]]; then
        echo ""
        print_info "备份清单:"
        cat "$backup_dir/backup_manifest.txt"
    fi
}

# 清理备份
cleanup_backups() {
    local search_dir="${1:-/tmp}"
    local days="${2:-7}"
    
    print_info "清理 $days 天前的备份文件..."
    print_info "搜索目录: $search_dir"
    
    local old_backups=$(find "$search_dir" -maxdepth 1 -type d -name "fnos_*backup*" -mtime +$days 2>/dev/null)
    
    if [[ -z "$old_backups" ]]; then
        print_info "未找到需要清理的备份"
        return
    fi
    
    echo ""
    print_warning "将要删除以下备份目录:"
    for dir in $old_backups; do
        local dir_size=$(du -sh "$dir" 2>/dev/null | cut -f1)
        echo "  - $dir (大小: $dir_size)"
    done
    
    echo ""
    read -p "确认删除这些备份? (y/N): " confirm
    
    if [[ "$confirm" =~ ^[Yy]$ ]]; then
        for dir in $old_backups; do
            print_info "删除: $dir"
            rm -rf "$dir"
        done
        print_success "备份清理完成"
    else
        print_info "清理操作已取消"
    fi
}

# 备份恢复主菜单
show_backup_menu() {
    echo ""
    print_info "备份恢复功能菜单:"
    echo "1. 创建备份"
    echo "2. 恢复备份"
    echo "3. 列出备份"
    echo "4. 验证备份"
    echo "5. 清理旧备份"
    echo "6. 返回主菜单"
    echo ""
    read -p "请输入选项 (1-6): " choice
    
    case $choice in
        1)
            read -p "请输入备份目录路径 (回车使用默认): " input_dir
            local backup_dir="${input_dir:-$BACKUP_DIR}"
            create_backup "$backup_dir"
            ;;
        2)
            read -p "请输入备份目录路径: " input_dir
            if [[ -n "$input_dir" ]]; then
                restore_backup "$input_dir"
            else
                print_error "请提供备份目录路径"
            fi
            ;;
        3)
            read -p "请输入搜索目录 (回车使用 /tmp): " search_dir
            list_backups "${search_dir:-/tmp}"
            ;;
        4)
            read -p "请输入备份目录路径: " input_dir
            if [[ -n "$input_dir" ]]; then
                verify_backup "$input_dir"
            else
                print_error "请提供备份目录路径"
            fi
            ;;
        5)
            read -p "请输入搜索目录 (回车使用 /tmp): " search_dir
            read -p "请输入保留天数 (回车使用 7): " days
            cleanup_backups "${search_dir:-/tmp}" "${days:-7}"
            ;;
        6)
            return 0
            ;;
        *)
            print_error "无效选项，请重新选择"
            show_backup_menu
            ;;
    esac
    
    echo ""
    read -p "按回车继续..." 
    show_backup_menu
}

# 主功能选择菜单
show_main_menu() {
    echo -e "${BLUE}"
    echo "=============================================="
    echo "    飞牛OS存储空间自动化扩容脚本 v1.2.2"
    echo "=============================================="
    echo -e "${NC}"
    
    echo ""
    print_info "请选择功能:"
    echo "1. /vol1 数据存储扩容（原有 LVM 流程，不是系统盘）"
    echo "2. 原有配置备份恢复管理（不是整盘备份，勿用于根分区扩容回滚）"
    echo "3. /vol1 LVM 干运行检测"
    echo "4. 退出"
    echo "5. 系统盘 sda2 只读预检（你的系统盘需求请选此项）"
    echo "6. 系统盘 sda2 正式扩容（必须先完整备份）"
    echo ""
    read -r -p "请输入选项 (1-6): " main_choice
    
    case $main_choice in
        1)
            print_info "开始存储空间扩容..."
            main
            return $?
            ;;
        2)
            show_backup_menu
            show_main_menu  # 备份菜单结束后返回主菜单
            ;;
        3)
            print_info "执行干运行检测..."
            check_environment
            detect_storage_config
            show_dry_run_status
            echo ""
            read -p "按回车返回主菜单..." 
            show_main_menu
            ;;
        4)
            print_info "退出程序"
            exit 0
            ;;
        5)
            root_expand_main --dry-run
            return $?
            ;;
        6)
            root_expand_main --apply
            return $?
            ;;
        *)
            print_error "无效选项，请重新选择"
            show_main_menu
            ;;
    esac
}

# 干运行状态显示
show_dry_run_status() {
    print_info "当前磁盘状态分析"
    echo ""
    
    # 获取基础设备信息
    local base_device=$(echo "$PV_NAME" | sed 's/[0-9]*$//')
    local device_size_bytes=$(lsblk -b -n -o SIZE "$base_device" 2>/dev/null | head -1 | tr -d ' \n')
    local partition_size_bytes=$(lsblk -b -n -o SIZE "$PV_NAME" 2>/dev/null | head -1 | tr -d ' \n')
    local current_fs_size_bytes=$(df -B1 "$STORAGE_MOUNT_POINT" | tail -n 1 | awk '{print $2}')
    local current_fs_used_bytes=$(df -B1 "$STORAGE_MOUNT_POINT" | tail -n 1 | awk '{print $3}')
    local current_fs_avail_bytes=$(df -B1 "$STORAGE_MOUNT_POINT" | tail -n 1 | awk '{print $4}')
    
    # 验证获取的数值
    if ! validate_numeric_value "$device_size_bytes" "设备总大小"; then
        print_error "无法获取有效的设备大小信息"
        return 1
    fi
    
    if ! validate_numeric_value "$partition_size_bytes" "分区大小"; then
        print_error "无法获取有效的分区大小信息"
        return 1
    fi
    
    if ! validate_numeric_value "$current_fs_size_bytes" "文件系统大小"; then
        print_error "无法获取有效的文件系统大小信息"
        return 1
    fi
    
    # 转换为人类可读格式
    local device_size_human=$(numfmt --to=iec $device_size_bytes)
    local partition_size_human=$(numfmt --to=iec $partition_size_bytes)
    local current_fs_size_human=$(numfmt --to=iec $current_fs_size_bytes)
    local current_fs_used_human=$(numfmt --to=iec $current_fs_used_bytes)
    local current_fs_avail_human=$(numfmt --to=iec $current_fs_avail_bytes)
    local expandable_space_bytes=$((device_size_bytes - partition_size_bytes))
    local expandable_space_human=$(numfmt --to=iec $expandable_space_bytes)
    
    # 计算使用率
    local usage_percent=$((current_fs_used_bytes * 100 / current_fs_size_bytes))
    
    # 显示详细状态表格
    echo -e "${BLUE}╔══════════════════════════════════════════════════════════════╗${NC}"
    echo -e "${BLUE}║                        磁盘状态详情                          ║${NC}"
    echo -e "${BLUE}╠══════════════════════════════════════════════════════════════╣${NC}"
    printf "${BLUE}║${NC} %-20s ${YELLOW}│${NC} %-35s ${BLUE}║${NC}\n" "虚拟磁盘设备" "$base_device"
    printf "${BLUE}║${NC} %-20s ${YELLOW}│${NC} %-35s ${BLUE}║${NC}\n" "存储分区" "$PV_NAME"
    printf "${BLUE}║${NC} %-20s ${YELLOW}│${NC} %-35s ${BLUE}║${NC}\n" "挂载点" "$STORAGE_MOUNT_POINT"
    printf "${BLUE}║${NC} %-20s ${YELLOW}│${NC} %-35s ${BLUE}║${NC}\n" "文件系统类型" "$FILESYSTEM_TYPE"
    echo -e "${BLUE}╠══════════════════════════════════════════════════════════════╣${NC}"
    printf "${BLUE}║${NC} %-20s ${YELLOW}│${NC} %-35s ${BLUE}║${NC}\n" "虚拟磁盘总大小" "$device_size_human"
    printf "${BLUE}║${NC} %-20s ${YELLOW}│${NC} %-35s ${BLUE}║${NC}\n" "当前分区大小" "$partition_size_human"
    printf "${BLUE}║${NC} %-20s ${YELLOW}│${NC} %-35s ${BLUE}║${NC}\n" "当前文件系统大小" "$current_fs_size_human"
    printf "${BLUE}║${NC} %-20s ${YELLOW}│${NC} %-35s ${BLUE}║${NC}\n" "已使用空间" "$current_fs_used_human ($usage_percent%)"
    printf "${BLUE}║${NC} %-20s ${YELLOW}│${NC} %-35s ${BLUE}║${NC}\n" "可用空间" "$current_fs_avail_human"
    echo -e "${BLUE}╠══════════════════════════════════════════════════════════════╣${NC}"
    if [[ $expandable_space_bytes -gt 0 ]]; then
        printf "${BLUE}║${NC} %-20s ${YELLOW}│${NC} ${GREEN}%-35s${NC} ${BLUE}║${NC}\n" "可扩容空间" "$expandable_space_human"
        printf "${BLUE}║${NC} %-20s ${YELLOW}│${NC} ${GREEN}%-35s${NC} ${BLUE}║${NC}\n" "扩容后总大小" "$device_size_human"
        echo -e "${BLUE}╚══════════════════════════════════════════════════════════════╝${NC}"
        echo ""
        print_success "检测到可扩容空间: $expandable_space_human"
        print_info "可以扩容到最大: $device_size_human"
    else
        printf "${BLUE}║${NC} %-20s ${YELLOW}│${NC} ${RED}%-35s${NC} ${BLUE}║${NC}\n" "可扩容空间" "无可扩容空间"
        echo -e "${BLUE}╚══════════════════════════════════════════════════════════════╝${NC}"
        echo ""
        print_warning "当前磁盘没有可扩容的空间"
        print_info "请先在ESXi中扩容虚拟磁盘"
    fi
}

# =============================================================================
# 脚本入口和参数处理
# =============================================================================

# 检查参数
if [[ "${1:-}" == "--help" ]] || [[ "${1:-}" == "-h" ]]; then
    echo "飞牛OS存储空间自动化扩容脚本"
    echo ""
    echo "用法: $0 [选项]"
    echo ""
    echo "选项:"
    echo "  -h, --help     显示此帮助信息"
    echo "  --root         系统盘 sda2 扩容入口（默认只预检）"
    echo "  --root --apply 正式扩系统根分区，必须备份并人工确认"
    echo "  --dry-run      仅检测 /vol1 的 LVM 存储配置"
    echo "  --menu         显示功能选择菜单"
    echo "  --backup       原有配置备份恢复工具（不是系统镜像）"
    echo ""
    root_expand_help
    echo ""
    echo "备份恢复命令（原有 LVM 工具，不用于回滚根分区扩容）:"
    echo "  --backup create [目录]        创建备份"
    echo "  --backup restore <目录>       恢复备份"
    echo "  --backup list [搜索目录]      列出备份"
    echo "  --backup verify <目录>        验证备份"
    echo "  --backup cleanup [目录] [天数] 清理旧备份"
    echo ""
    echo "注意事项:"
    echo "1. 请确保已在ESXi中扩容虚拟磁盘"
    echo "2. 系统盘扩容前必须完成可恢复的整盘备份，快照不能代替独立备份"
    echo "3. 此脚本需要root权限运行"
    echo ""
    echo "项目地址: https://github.com/3377/fnos_storage_expand"
    echo ""
    exit 0
fi

# 处理命令行参数
case "${1:-}" in
    "--root")
        shift
        root_expand_main "$@"
        exit $?
        ;;
    "--dry-run")
        print_info "干运行模式：仅检测配置"
        check_environment
        detect_storage_config
        show_dry_run_status
        print_info "干运行模式检测完成，退出"
        exit 0
        ;;
    "--menu")
        # 显示主菜单，菜单自身执行对应流程
        show_main_menu
        exit $?
        ;;
    "--backup")
        # 备份恢复功能
        case "${2:-}" in
            "create")
                backup_dir="${3:-$BACKUP_DIR}"
                create_backup "$backup_dir"
                ;;
            "restore")
                if [[ -n "$3" ]]; then
                    restore_backup "$3"
                else
                    print_error "请提供备份目录路径"
                    echo "用法: $0 --backup restore <备份目录>"
                    exit 1
                fi
                ;;
            "list")
                list_backups "${3:-/tmp}"
                ;;
            "verify")
                if [[ -n "$3" ]]; then
                    verify_backup "$3"
                else
                    print_error "请提供备份目录路径"
                    echo "用法: $0 --backup verify <备份目录>"
                    exit 1
                fi
                ;;
            "cleanup")
                cleanup_backups "${3:-/tmp}" "${4:-7}"
                ;;
            "")
                # 进入备份恢复交互菜单
                show_backup_menu
                ;;
            *)
                print_error "未知备份选项: $2"
                echo "使用 '$0 --help' 查看帮助信息"
                exit 1
                ;;
        esac
        exit 0
        ;;
    "")
        # 无参数时显示主菜单
        show_main_menu
        exit $?
        ;;
    *)
        printf '未知参数：%s。使用 --help 查看帮助；系统盘请用 --root。\n' "$1" >&2
        exit 2
        ;;
esac 
