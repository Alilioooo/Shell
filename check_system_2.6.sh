#!/bin/bash
# 版本 2.6：CentOS / Debian 系统巡检。无参数执行全部检查，带参数只执行选中项。
# 不修改分区、文件系统、挂载配置或网络配置。
# 不启用 set -e：某项查询失败或 Ping 丢包不应中断其余检查。

export LC_ALL=C

# ---------- 只读配置 ----------
readonly IPV4_PING_TARGET="8.8.8.8"
readonly IPV6_PING_TARGET="2400:3200::1"
readonly -a EXCLUDED_DEVICES=("/dev/sdr0")
readonly SYS_NET="/sys/class/net"
readonly SYS_HWMON="/sys/class/hwmon"
readonly SYS_CPU="/sys/devices/system/cpu"
readonly SYS_POWERCAP="/sys/class/powercap"
readonly RED=$'\033[91;1m'
readonly YELLOW=$'\033[93;1m'
readonly GREEN=$'\033[92;1m'
readonly PURPLE=$'\033[35;1m'
readonly BG_PURPLE=$'\033[45;1m'
readonly RESET=$'\033[0m'

# ---------- 公共输出 ----------
color_line() {
    local color="$1"
    shift
    if [[ -t 1 ]]; then
        printf '%s%s%s\n' "$color" "$*" "$RESET"
    else
        printf '%s\n' "$*"
    fi
}

section() {
    color_line "$RED" "$1"
    printf '%s\n' '------------------------------------------------------------'
}

warning() {
    color_line "$YELLOW" "$1"
}

show_device_info() {
    local host_name
    host_name=$(hostname 2>/dev/null)
    section '设备信息：'
    printf 'Hostname: %s\n' "${host_name:-无法获取}"
    dmidecode -t 1 2>/dev/null | awk '
        sub(/^[[:space:]]*Serial Number:[[:space:]]*/, "") { serial = $0; next }
        sub(/^[[:space:]]*UUID:[[:space:]]*/, "") { uuid = $0 }
        END {
            print "Serial Number: " (serial != "" ? serial : "无法获取")
            print "UUID: " (uuid != "" ? uuid : "无法获取")
        }'
    printf '\n'
}

# 按显示宽度排版 TSV，避免 C locale 下 column 将中文转成字节串。
print_tsv_table() {
    awk -F '\t' '
        function width(s, i,c,n) {
            n=0
            for(i=1;i<=length(s);i++) {
                c=substr(s,i,1)
                if(c ~ /[\340-\357]/) {n+=2;i+=2}
                else if(c ~ /[\360-\367]/) {n+=2;i+=3}
                else if(c ~ /[\300-\337]/) {n++;i++}
                else n++
            }
            return n
        }
        NF {
            rows++;if(NF>columns)columns=NF
            for(i=1;i<=NF;i++) {cell[rows,i]=$i;w=width($i);if(w>size[i])size[i]=w}
        }
        END {
            for(r=1;r<=rows;r++) {
                for(c=1;c<=columns;c++) {
                    printf "%s",cell[r,c]
                    if(c<columns)printf "%*s",size[c]-width(cell[r,c])+2,""
                }
                printf "\n"
            }
        }'
}

show_help() {
    local script_name="${1##*/}"
    cat <<EOF
用法：
  $script_name              执行全部检查
  $script_name -i           只显示设备信息
  $script_name -m           只检查内存
  $script_name -m -d        检查内存和硬盘（也可写成 -md）

检查项：
  -i  设备信息（主机名、序列号和 UUID）
  -c  CPU 核心
  -m  内存容量及插槽
  -s  系统盘及分区
  -p  /data/proclog 挂载路径
  -d  硬盘汇总及数据盘使用情况
  -n  网卡接口信息
  -w  整机功耗及 CPU / 平台功耗限制
  -T  CPU 当前温度（大写 T）
  -f  风扇转速及状态
  -P  电源模块安装及供电状态（大写 P）
  -t  IP 连通性（包含原有内网扫描及 Ping）
  -h  显示帮助

单独使用 -i 时只显示设备信息。其他巡检也会先显示一次设备信息。
多个检查项按上述顺序执行，重复选项只执行一次。
依赖命令需提前安装。完整硬件查询及原有 Ping 用法建议以 root 执行。
新增查询依赖 ethtool、ipmitool、sensors；无对应硬件支持时显示未知。
EOF
}

# ---------- 设备查询：结果通过标准输出返回，不设置调用者变量 ----------
get_system_disks() {
    local root_id root_source root_device block_list disks

    root_id=$(findmnt -nro MAJ:MIN --target / 2>/dev/null)
    root_id=${root_id%%$'\n'*}
    if [[ -n "$root_id" && -b "/dev/block/$root_id" ]]; then
        root_device="/dev/block/$root_id"
    else
        root_source=$(findmnt -nro SOURCE --target / 2>/dev/null)
        root_source=${root_source%%$'\n'*}
        # Btrfs 等来源可能包含 [/子卷] 后缀。
        root_device=${root_source%%\[*}
        [[ "$root_device" == /dev/* ]] || return 1
    fi

    block_list=$(lsblk -snrpo NAME,TYPE "$root_device" 2>/dev/null) || return 1
    disks=$(printf '%s\n' "$block_list" | awk '$2 == "disk" && !seen[$1]++ {print $1}')
    [[ -n "$disks" ]] || return 1
    printf '%s\n' "$disks"
}

is_excluded_disk() {
    local device="$1" excluded
    for excluded in "${EXCLUDED_DEVICES[@]}"; do
        [[ "$device" == "$excluded" ]] && return 0
    done
    return 1
}

list_disks() {
    local inventory device device_type bytes
    inventory=$(lsblk -bdnrpo NAME,TYPE,SIZE 2>/dev/null) || return 1
    # 仅统计 TYPE=disk 的整盘；分区、光驱、loop、映射设备不计数。
    while read -r device device_type bytes; do
        [[ "$device_type" == "disk" ]] || continue
        is_excluded_disk "$device" && continue
        printf '%s\t%s\n' "$device" "$bytes"
    done <<< "$inventory"
    return 0
}

disk_category() {
    local device="$1" transport rotation
    transport=$(lsblk -dnro TRAN "$device" 2>/dev/null)
    rotation=$(lsblk -dnro ROTA "$device" 2>/dev/null)

    if [[ "$transport" == "nvme" || "${device##*/}" =~ ^nvme[0-9]+n[0-9]+$ ]]; then
        printf '%s\n' 'NVMe'
    elif [[ "$transport" == "sata" || "$transport" == "sas" || "$transport" == "scsi" || "$transport" == "ata" ]]; then
        case "$rotation" in
            1) printf '%s\n' 'SCSI/SATA/SAS HDD' ;;
            0) printf '%s\n' 'SCSI/SATA/SAS SSD' ;;
            *) printf '%s\n' 'SCSI/SATA/SAS（介质未知）' ;;
        esac
    else
        case "$rotation" in
            1) printf '%s\n' '其他 HDD（系统报告为旋转介质）' ;;
            0) printf '%s\n' '其他 SSD（系统报告为非旋转介质）' ;;
            *) printf '%s\n' '其他硬盘（介质未知）' ;;
        esac
    fi
}

# ---------- 各检查项 ----------
check_cpu() {
    local cpu_info cores threads_per_core
    section 'CPU核心：'
    cpu_info=$(lscpu) || return 1
    cores=$(printf '%s\n' "$cpu_info" | awk '/^CPU\(s\):/ {print; exit}')
    if [[ -n "$cores" ]]; then
        printf '%s\n' "$cores"
    else
        warning '未读取到 CPU 核心信息。'
        printf '\n'
        return 1
    fi
    threads_per_core=$(printf '%s\n' "$cpu_info" | awk -F ':' '
        /^[[:space:]]*Thread\(s\) per core:/ {
            value=$2; gsub(/[[:space:]]/, "", value); print value; exit
        }')
    if [[ "$threads_per_core" =~ ^[0-9]+$ ]] && (( 10#$threads_per_core > 1 )); then
        printf '超线程：已开启（每核 %s 线程）\n' "$threads_per_core"
    elif [[ "$threads_per_core" == "1" ]]; then
        printf '超线程：未开启（每核 1 线程）\n'
    else
        printf '超线程：无法判断\n'
    fi
    printf '\n'
}

# 优先使用在线容量，其次合计内存条，最后读取系统可见容量。
memory_total_gi() {
    local total
    total=$(lsmem -b 2>/dev/null | awk '
        /^[[:space:]]*Total online memory:/ && $4 ~ /^[0-9]+([.][0-9]+)?([KMGT]i?B?)?$/ && $4+0>0 {print $4; exit}')
    if [[ -z "$total" ]]; then
        # 跳过空插槽，容量未知时放弃合计，避免只统计部分内存条。
        total=$(awk '
            /^Handle[[:space:]]/ { active=0 }
            /^[[:space:]]*Memory Device[[:space:]]*$/ { active=1; count++; next }
            active && $1=="Size:" {
                active=0; count--
                if ($2=="No" && $3=="Module") next
                if ($2 !~ /^[0-9]+$/ || $3 !~ /^[KMGT]B$/) invalid=1
                else bytes += $2 * 1024 ^ index("KMGT",substr($3,1,1))
            }
            END { if (!invalid && !count && bytes>0) printf "%.0f", bytes }
        ' <<< "$1")
    fi
    if [[ -z "$total" ]]; then
        total=$(free -b 2>/dev/null | awk '$1=="Mem:" {print $2; exit}')
    fi
    awk '
        $1 ~ /^[0-9]+([.][0-9]+)?([KMGT]i?B?)?$/ && $1+0>0 {
            unit=$1; sub(/^[0-9.]+/, "", unit)
            power=unit=="" ? 0 : index("KMGT",substr(unit,1,1))
            size=sprintf("%.1f", ($1+0) * 1024 ^ (power-3))
            sub(/[.]0$/, "", size)
            print size "Gi"
        }' <<< "$total"
}

check_memory() {
    local total dmi_info slots status=0
    section '内存容量：'
    dmi_info=$(dmidecode -t memory 2>/dev/null) || { dmi_info=""; status=1; }
    total=$(memory_total_gi "$dmi_info")
    printf 'Mem:                           %s\n' "${total:-无法获取}"
    [[ -n "$total" ]] || status=1
    printf '\n内存插槽信息：\n'
    if [[ -z "$dmi_info" ]]; then
        warning '无法读取内存插槽信息，请检查权限和硬件支持情况。'
        printf '\n'
        return 1
    fi
    # 收集完整的 Memory Device 记录后再输出，兼容字段顺序差异和缺失。
    # 不将中文送入 C locale 下的 column，避免部分版本将中文转义为字节串。
    slots=$(printf '%s\n' "$dmi_info" | awk '
        function known(value) {
            return value!="" && value!="Unknown" && value!="Not Specified" && value!="None"
        }
        function emit(   position, rate) {
            if (!active || size !~ /^[0-9]/ || size+0<=0) return
            position=known(locator)?locator:known(bank)?bank:"未知位置"
            rate=known(speed)?speed:known(configured)?configured:"-"
            printf "%s\t%s\t%s\t%s\n", position, size, known(type)?type:"-", rate
        }
        /^Handle[[:space:]]/ {emit(); active=0}
        /^[[:space:]]*Memory Device[[:space:]]*$/ {
            emit(); active=1
            locator=""; bank=""; size=""; type=""; speed=""; configured=""
            next
        }
        active {
            key=$0; sub(/:.*/, "", key); sub(/^[[:space:]]+/, "", key)
            value=$0; sub(/^[^:]*:[[:space:]]*/, "", value); sub(/[[:space:]]+$/, "", value)
            if (key=="Locator") locator=value
            else if (key=="Bank Locator") bank=value
            else if (key=="Size") size=value
            else if (key=="Type") type=value
            else if (key=="Speed") speed=value
            else if (key=="Configured Memory Speed" || key=="Configured Clock Speed") configured=value
        }
        END {emit()}
    ')
    if [[ -n "$slots" ]]; then
        # 标题直接输出；数据列仅补空格，不经过会转义中文的排版工具。
        printf '位置                    单条容量        类型          速率\n'
        printf '%s\n' "$slots" | awk -F '\t' '{printf "%-24s%-16s%-14s%s\n", $1, $2, $3, $4}'
    else
        printf '未读取到已安装内存条的位置和容量。\n'
    fi
    printf '\n'
    return "$status"
}

check_system_disk() {
    local system_disks device status=0
    section '系统盘及分区：'
    if ! system_disks=$(get_system_disks); then
        warning '无法追溯根目录所在的底层系统盘。'
        printf '\n'
        return 1
    fi
    while IFS= read -r device; do
        printf '系统盘：%s\n\n' "$device"
        show_disk_details "$device" || status=1
    done <<< "$system_disks"
    return "$status"
}

# 解析 lsblk 的键值输出，不使用 eval；十进制容量与文件系统剩余空间无关。
format_block_table() {
    local mode="${1:-detail}"
    awk -v mode="$mode" '
        function capacity(b, u,i) {
            split("B K M G T P",u," ")
            for(i=1;b>=1000 && i<6;i++) b/=1000
            return i<4?sprintf("%.0f%s",b,u[i]):sprintf("%.1f%s",b,u[i])
        }
        {
            for(k in v) delete v[k]
            line=$0
            while(match(line,/[A-Z_:]+="[^"]*"/)) {
                pair=substr(line,RSTART,RLENGTH); key=pair; sub(/=.*/,"",key)
                sub(/^[^=]*="/,"",pair); sub(/"$/,"",pair); v[key]=pair
                line=substr(line,RSTART+RLENGTH)
            }
            if(v["NAME"]=="") next
            n++; name[n]=v["NAME"]; parent[n]=v["PKNAME"]
            if(parent[n]!="" && parent[n]!~/^\/dev\//) parent[n]="/dev/" parent[n]
            parents[name[n]]=parent[n]
            size[n]=capacity(v["SIZE"]+0); fs[n]=v["FSTYPE"]; type[n]=v["TYPE"]; mount[n]=v["MOUNTPOINT"]
        }
        END {
            print (mode=="detail"?"NAME\tSIZE\tFSTYPE\tTYPE\tMOUNTPOINT":"NAME\tSIZE\tFSTYPE\tTYPE")
            for(i=1;i<=n;i++) {
                label=name[i]; p=parent[i]; depth=0
                while(mode=="detail" && p!="" && p in parents && depth<16) {depth++; p=parents[p]}
                if(depth>0) {prefix=""; for(j=1;j<depth;j++) prefix=prefix "  "; label=prefix "|-" label}
                printf "%s\t%s\t%s\t%s",label,size[i],fs[i],type[i]
                if(mode=="detail") printf "\t%s",mount[i]
                printf "\n"
            }
        }' | print_tsv_table
}

show_disk_details() {
    local device="$1" data
    data=$(lsblk -b -P -p -o NAME,PKNAME,SIZE,FSTYPE,TYPE,MOUNTPOINT "$device") || return 1
    printf '%s\n' "$data" | format_block_table detail
    printf '\n'
}

check_proclog() {
    local mounts candidates system_disks source target ancestors disk placement rows="" priority
    section '检查分区：'
    if ! mounts=$(findmnt -r -n -o SOURCE,TARGET); then
        warning '无法读取全机挂载信息，不能判断 /data/proclog 是否存在。'
        printf '\n'; return 1
    fi
    system_disks=$(get_system_disks)
    # 正确路径严格相等；近似拼写只作为候选，不能当成正确挂载。
    candidates=$(printf '%s\n' "$mounts" | awk '
        function distance(a,b, i,j,cost,above,left,diagonal) {
            for(j=0;j<=length(b);j++) previous[j]=j
            for(i=1;i<=length(a);i++) {
                current[0]=i
                for(j=1;j<=length(b);j++) {
                    cost=(substr(a,i,1)==substr(b,j,1)?0:1)
                    above=previous[j]+1;left=current[j-1]+1;diagonal=previous[j-1]+cost
                    current[j]=above<left?above:left
                    if(diagonal<current[j])current[j]=diagonal
                }
                for(j=0;j<=length(b);j++)previous[j]=current[j]
            }
            return previous[length(b)]
        }
        $1 ~ /^\/dev\// {
            path=tolower($2);sub(/\/$/,"",path);n=split(path,parts,"/")
            if(n==3 && distance(parts[2],"data")<=1 &&
               (distance(parts[3],"proclog")<=2 || parts[3]~/^proclog[._-]/) && !seen[$0]++)print
        }')
    if [[ -z "$candidates" ]]; then
        color_line "$RED" '无法找到 /data/proclog 或近似拼写的磁盘挂载点。'
        printf '\n'; return 0
    fi
    while read -r source target; do
        [[ -n "$source" && -n "$target" ]] || continue
        placement='所在磁盘无法确认'; priority=2
        if ancestors=$(lsblk -snrpo NAME,TYPE "${source%%\[*}" 2>/dev/null); then
            ancestors=$(printf '%s\n' "$ancestors" | awk '$2=="disk" {print $1}')
            if [[ -n "$system_disks" && -n "$ancestors" ]]; then
                placement='非系统盘'; priority=1
                while IFS= read -r disk; do
                    if printf '%s\n' "$system_disks" | grep -Fxq "$disk"; then placement='系统盘'; priority=0; break; fi
                done <<< "$ancestors"
            fi
        fi
        rows+="$priority"$'\t'"$source"$'\t'"$target"$'\t'"$placement"$'\n'
    done <<< "$candidates"
    while IFS=$'\t' read -r priority source target placement; do
        [[ -n "$source" ]] || continue
        printf '挂载路径: %b\n挂载设备: %s\n所在位置: %s\n' "$target" "$source" "$placement"
        if [[ "${target%/}" == '/data/proclog' ]]; then
            color_line "$GREEN" '路径名称正确。'
        else
            warning '【提示：路径与 /data/proclog 不一致，请核对拼写】'
        fi
        [[ "$placement" != '非系统盘' ]] || warning '【提示：该挂载位于非系统盘，与标准化布局不一致】'
        printf '\n'
    done < <(printf '%s' "$rows" | sort -t $'\t' -k1,1n -k2,2)
}

check_disks() {
    local inventory system_disks device bytes category records="" topology details="" overview="" data status=0
    section '硬盘类型及数据盘使用情况：'
    if ! inventory=$(list_disks); then warning '无法读取硬盘列表。'; printf '\n'; return 1; fi
    if [[ -z "$inventory" ]]; then printf '未发现可统计的硬盘。\n\n'; return 0; fi
    while read -r device bytes; do
        category=$(disk_category "$device")
        records+="$category"$'\t'"$bytes"$'\n'
    done <<< "$inventory"
    printf '硬盘汇总（包含系统盘；系统可见整盘；十进制 GB/TB）：\n'
    printf '%s' "$records" | awk -F '\t' '
        NF==2 {count[$1 FS $2]++} END {for(k in count) print k FS count[k]}
    ' | sort -t $'\t' -k1,1 -k2,2n | awk -F '\t' '
        function capacity(b,u,i) {
            split("B KB MB GB TB PB",u," ")
            for(i=1;b>=1000 && i<6;i++) b/=1000
            return sprintf("%.1f %s",b,u[i])
        }
        $1!=previous {printf "  %s\n",$1;previous=$1}
        {printf "    %s × %d 块\n",capacity($2),$3}'
    printf '\n'
    if ! system_disks=$(get_system_disks); then
        warning '无法可靠识别系统盘，跳过数据盘展示，避免误列系统盘。'
        printf '\n'; return 1
    fi
    while read -r device bytes; do
        printf '%s\n' "$system_disks" | grep -Fxq "$device" && continue
        if data=$(lsblk -b -d -P -p -o NAME,SIZE,FSTYPE,TYPE "$device" 2>/dev/null); then
            overview+="$data"$'\n'
        else
            warning "无法读取 $device 的整盘信息。"; status=1
        fi
        if ! topology=$(lsblk -P -p -o TYPE,MOUNTPOINT "$device" 2>/dev/null); then
            warning "无法读取 $device 的分区和挂载信息。"; status=1; continue
        fi
        # 文件系统类型不等于分区。仅实际 part 或 / 开头的挂载目录触发提醒。
        if printf '%s\n' "$topology" | awk '
            /TYPE="part"/ || /MOUNTPOINT="\// {found=1} END {exit !found}'; then
            details+="$device"$'\n'
        fi
    done < <(printf '%s\n' "$inventory" | sort -k1,1)
    if [[ -n "$details" ]]; then
        warning '【注意：以下数据盘存在分区或挂载目录，请核对用途】'
        while IFS= read -r device; do
            [[ -n "$device" ]] || continue
            show_disk_details "$device" || status=1
        done <<< "$details"
    fi
    if [[ -n "$overview" ]]; then
        printf '【数据盘总览（不含系统盘）】\n'
        printf '%s' "$overview" | format_block_table overview
        printf '\n'
    elif [[ "$status" -eq 0 ]]; then
        printf '未发现系统盘以外的可统计数据盘。\n\n'
    fi
    return "$status"
}


# ---------- 网络检查 ----------
# 只选择已启用且有 IPv4 或非 fe80 IPv6 的业务接口；不单列闲置物理口。
get_interfaces() {
    local links addresses
    links=$(ip -o link show) || return 1
    addresses=$(ip -o addr show) || return 1
    awk '
        FNR==NR {
            name=$2; sub(/:$/, "", name); sub(/@.*/, "", name)
            if (match($0, /<[^>]*>/)) {
                flags=substr($0,RSTART+1,RLENGTH-2)
                if (flags ~ /(^|,)UP(,|$)/) enabled[name]=1
            }
            next
        }
        {
            name=$2; sub(/@.*/, "", name)
            usable=($3=="inet" || ($3=="inet6" && tolower($4)!~/^fe80/ && $4!~/^::1\//))
            if (name!="lo" && enabled[name] && usable && $0!~/tentative|dadfailed/ && !seen[name]++) print name
        }
    ' <(printf '%s\n' "$links") <(printf '%s\n' "$addresses")
}

is_public_ip() {
    local ip="$1"
    # 保留原有公网/内网判定口径。
    if [[ "$ip" =~ ^10\. || "$ip" =~ ^172\.1[6-9]\. || "$ip" =~ ^172\.2[0-9]\. || "$ip" =~ ^172\.3[0-1]\. || "$ip" =~ ^192\.168\. || "$ip" =~ ^127\. ]]; then
        return 1
    fi
    return 0
}

# 读取以冒号分隔的单行字段，字段名精确匹配。
text_field() {
    local text="$1" field="$2"
    printf '%s\n' "$text" | awk -v wanted="$field" '
        index($0, ":") {
            key=$0; sub(/:.*/, "", key); gsub(/^[[:space:]]+|[[:space:]]+$/, "", key)
            if (key==wanted) {
                sub(/^[^:]*:[[:space:]]*/, ""); sub(/[[:space:]]+$/, ""); print; exit
            }
        }'
}

# 从 VLAN、bond 等关系递归追溯物理口；不根据接口名字推断类型。
get_physical_ports() {
    local interface="$1" depth="${2:-0}" visited="${3:-}"
    local slaves slave lower parent children=0
    (( depth < 16 )) || return 1
    case " $visited " in *" $interface "*) return 1 ;; esac
    visited+=" $interface"
    if [[ -r "$SYS_NET/$interface/bonding/slaves" ]]; then
        IFS= read -r slaves < "$SYS_NET/$interface/bonding/slaves"
        for slave in $slaves; do
            get_physical_ports "$slave" "$((depth+1))" "$visited"
        done
        return 0
    fi
    for lower in "$SYS_NET/$interface"/lower_*; do
        [[ -e "$lower" ]] || continue
        children=1
        parent=${lower##*/lower_}
        get_physical_ports "$parent" "$((depth+1))" "$visited"
    done
    if [[ "$children" -eq 0 && -e "$SYS_NET/$interface/device" ]]; then
        printf '%s\n' "$interface"
    fi
    return 0
}

# 按实际承载关系分组，遇到 bond 即保留为一组；普通 VLAN 继续向下追溯。
get_network_groups() {
    local interface="$1" depth="${2:-0}" visited="${3:-}" lower parent children=0
    (( depth < 16 )) || return 1
    case " $visited " in *" $interface "*) return 1 ;; esac
    visited+=" $interface"
    if [[ -d "$SYS_NET/$interface/bonding" ]]; then printf '%s\tbond\n' "$interface"; return 0; fi
    for lower in "$SYS_NET/$interface"/lower_*; do
        [[ -e "$lower" ]] || continue
        children=1; parent=${lower##*/lower_}
        get_network_groups "$parent" "$((depth+1))" "$visited"
    done
    if [[ "$children" -eq 0 ]]; then
        if [[ -e "$SYS_NET/$interface/device" ]]; then printf '%s\tphysical\n' "$interface"
        else printf '%s\tvirtual\n' "$interface"; fi
    fi
}

get_port_row() {
    local interface="$1" settings link='未知' speed='未知' duplex='未知' autoneg='未知' port='未知' mtu='未知'
    if settings=$(ethtool "$interface" 2>/dev/null); then
        link=$(text_field "$settings" 'Link detected')
        speed=$(text_field "$settings" 'Speed'); duplex=$(text_field "$settings" 'Duplex')
        autoneg=$(text_field "$settings" 'Auto-negotiation'); port=$(text_field "$settings" 'Port')
        case "$link" in yes) link='已连接' ;; no) link='未连接' ;; *) link='未知' ;; esac
        [[ "$speed" != Unknown* ]] || speed='未知'
        [[ "$duplex" != Unknown* ]] || duplex='未知'
    fi
    [[ ! -r "$SYS_NET/$interface/mtu" ]] || IFS= read -r mtu < "$SYS_NET/$interface/mtu"
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$interface" "$link" "${speed:-未知}" "${duplex:-未知}" "${autoneg:-未知}" "${port:-未知}" "$mtu"
}

check_network() {
    local interfaces interface info address groups group kind i index mode ports port row members printed='|'
    local lower parent link speed duplex autoneg media mtu status=0
    local -a names=() kinds=() associations=()
    section '网卡接口信息：'
    interfaces=$(get_interfaces) || return 1
    if [[ -z "$interfaces" ]]; then printf '未发现已启用且配置业务 IP 的非回环接口。\n\n'; return 0; fi
    while IFS= read -r interface; do
        printf '接口: %s\n' "$interface"
        if ! info=$(ip a show dev "$interface"); then warning "无法读取 $interface 的地址。"; status=1; continue; fi
        while IFS= read -r address; do
            [[ -n "$address" ]] && color_line "$PURPLE" "  IPv4 地址: $address"
        done < <(printf '%s\n' "$info" | awk '$1=="inet" {print $2}')
        while IFS= read -r address; do
            [[ -n "$address" ]] && color_line "$PURPLE" "  IPv6 地址: $address"
        done < <(printf '%s\n' "$info" | awk '$1=="inet6" && tolower($2)!~/^fe80/ && $2!~/^::1\// && $0!~/tentative|dadfailed/ {print $2}')
        for lower in "$SYS_NET/$interface"/lower_*; do
            [[ -e "$lower" ]] || continue
            # bond 的 lower_* 是成员，不在地址区重复罗列。
            [[ ! -d "$SYS_NET/$interface/bonding" ]] || break
            parent=${lower##*/lower_}; printf '  承载接口: %s\n' "$parent"
        done
        groups=$(get_network_groups "$interface" | awk '!seen[$0]++')
        while IFS=$'\t' read -r group kind; do
            [[ -n "$group" ]] || continue
            index=-1
            for ((i=0;i<${#names[@]};i++)); do [[ "${names[i]}" != "$group" ]] || { index=$i; break; }; done
            if [[ "$index" -lt 0 ]]; then
                names+=("$group"); kinds+=("$kind"); associations+=("$interface")
            else
                associations[index]+="、$interface"
            fi
        done <<< "$groups"
        printf '\n'
    done <<< "$interfaces"
    printf '对应网卡信息：\n%s\n' '------------------------------------------------------------'
    for ((i=0;i<${#names[@]};i++)); do
        group=${names[i]}; kind=${kinds[i]}
        if [[ "$kind" == bond ]]; then
            mode=$(read_attribute "$SYS_NET/$group/bonding/mode")
            printf 'Bond: %s\n  模式: %s\n  关联接口: %s\n  成员网卡（全部已配置成员）：\n' "$group" "${mode:-未知}" "${associations[i]}"
            ports=$(get_physical_ports "$group" | sort -u)
            members=$'网卡\t链路\t速率\t双工\t自动协商\t介质\tMTU\n'
            while IFS= read -r port; do
                [[ -n "$port" ]] || continue
                case "$printed" in *"|$port|"*) printf '  %s：物理口详情见上。\n' "$port"; continue ;; esac
                row=$(get_port_row "$port"); members+="$row"$'\n'; printed+="$port|"
            done <<< "$ports"
            if [[ -n "$ports" ]]; then printf '%s' "$members" | print_tsv_table
            else printf '  未读取到成员网卡。\n'; fi
        elif [[ "$kind" == physical ]]; then
            printf '网卡: %s\n  关联接口: %s\n' "$group" "${associations[i]}"
            case "$printed" in *"|$group|"*) printf '  物理口详情见上。\n'; continue ;; esac
            IFS=$'\t' read -r port link speed duplex autoneg media mtu < <(get_port_row "$group")
            printf '  链路: %s | 速率: %s | 双工: %s\n' "$link" "$speed" "$duplex"
            printf '  自动协商: %s | 介质: %s | MTU: %s\n' "$autoneg" "$media" "$mtu"
            printed+="$group|"
        else
            printf '接口: %s\n  关联接口: %s\n  底层物理网卡无法识别或该接口为虚拟接口。\n' "$group" "${associations[i]}"
        fi
        printf '\n'
    done
    return "$status"
}


check_connectivity() {
    local interfaces interface address_info ipv4_addresses ipv6_addresses ipv4 ipv6
    local subnet_prefix network alive_ips ip scan_rc index cache_index key
    local ipv4_ping_target="$IPV4_PING_TARGET" ipv6_ping_target="$IPV6_PING_TARGET" status=0
    local -a scan_keys=() scan_results=()
    section 'IP连通性：'
    interfaces=$(get_interfaces) || return 1
    if [[ -z "$interfaces" ]]; then
        printf '未发现已启用且配置业务 IP 的非回环接口。\n\n'
        return 0
    fi
    while IFS= read -r interface; do
        color_line "$BG_PURPLE" "网卡: $interface"
        if ! address_info=$(ip a show dev "$interface"); then
            warning "无法读取网卡 $interface 的地址。"
            status=1
            continue
        fi
        ipv4_addresses=$(printf '%s\n' "$address_info" | awk '$1=="inet" {split($2,a,"/"); print a[1]}')
        while IFS= read -r ipv4; do
            [[ -n "$ipv4" ]] || continue
            printf '\n  IPv4地址: %s\n' "$ipv4"
            if is_public_ip "$ipv4"; then
                printf '  Ping %s...\n' "$ipv4_ping_target"
                # 公网仍绑定接口，保留用户测试过的选项和绑定方式。
                ping -c 20 -i 0.2 -q -I $interface $ipv4_ping_target
            else
                network=${ipv4%.*}.
                subnet_prefix="${network}0/24"
                printf '  内网网段: %s\n' "$subnet_prefix"
                key="$interface|$subnet_prefix"
                cache_index=-1
                for ((index=0; index<${#scan_keys[@]}; index++)); do
                    [[ "${scan_keys[index]}" == "$key" ]] && cache_index=$index && break
                done
                if [[ "$cache_index" -ge 0 ]]; then
                    alive_ips=${scan_results[cache_index]}
                    printf '  复用本接口该网段的 fping 扫描结果。\n'
                else
                    printf '  扫描内网存活IP...\n'
                    alive_ips=$(timeout 10s fping -a -g ${network}0/24 2>/dev/null)
                    scan_rc=$?
                    # fping 返回 1 表示部分目标不可达，属于正常扫描结果。
                    if [[ "$scan_rc" -eq 124 ]]; then
                        warning '  fping 扫描达到 10 秒超时，继续处理已发现的地址。'
                    elif [[ "$scan_rc" -gt 1 ]]; then
                        warning "  fping 扫描未正常完成（返回值 $scan_rc）。"
                        status=1
                    fi
                    scan_keys+=("$key")
                    scan_results+=("$alive_ips")
                fi
                if [[ -z "$alive_ips" ]]; then
                    printf '  本次扫描未发现存活 IP。\n'
                else
                    printf '  Ping内网存活IP...\n\n'
                    for ip in $alive_ips; do
                        color_line "$RED" "  Ping $ip..."
                        ping -fc 100 -I $ipv4 $ip
                    done
                fi
            fi
        done <<< "$ipv4_addresses"
        ipv6_addresses=$(printf '%s\n' "$address_info" | awk '
            $1=="inet6" && tolower($2)!~/^fe80/ && $2!~/^::1\// && $0!~/tentative|dadfailed/ {split($2,a,"/"); print a[1]}')
        while IFS= read -r ipv6; do
            [[ -n "$ipv6" ]] || continue
            color_line "$RED" "  IPv6地址: $ipv6"
            color_line "$RED" "  Ping    : $ipv6_ping_target..."
            ping6 -c 20 -i 0.2 -q -I $ipv6 $ipv6_ping_target
        done <<< "$ipv6_addresses"
        printf '%s\n' '------------------------------'
    done <<< "$interfaces"
    printf '\n'
    return "$status"
}


# ---------- 功耗、温度及风扇：只读取，不修改硬件或固件设置 ----------
query_bmc() {
    command -v ipmitool >/dev/null 2>&1 || return 127
    timeout 10s ipmitool "$@" 2>/dev/null
}

read_attribute() {
    local attribute="$1" value
    [[ -r "$attribute" ]] || return 1
    IFS= read -r value < "$attribute"
    [[ -n "$value" ]] || return 1
    printf '%s\n' "$value"
}



# 输出 TSV：芯片、传感器标签、读数、状态、阈值。
# sensors -u 兼容旧版 lm-sensors，不依赖 JSON 或 jq。
get_sensor_rows() {
    local kind="$1" raw
    command -v sensors >/dev/null 2>&1 || return 1
    raw=$(sensors -u 2>/dev/null) || return 1
    printf '%s\n' "$raw" | awk -v wanted="$kind" '
        function numeric(v) {return v ~ /^[-+]?[0-9]+([.][0-9]+)?$/}
        function clear( key) {
            for (key in values) delete values[key]
            category=""; label=""
        }
        function emit( state, limits, reading, lowerchip, lowerlabel) {
            if (category!=wanted || (!numeric(values["input"]) && values["fault"]+0!=1)) return
            lowerchip=tolower(chip); lowerlabel=tolower(label)
            if (wanted=="temp" && lowerchip!~/^(coretemp|k10temp|zenpower|cpu_thermal|x86_pkg_temp)[-_]/ && lowerlabel!~/^(cpu[ _0-9-]*|processor[ _0-9-]*|package id [0-9]+|tdie|tctl|core [0-9]+)$/) return
            reading=values["input"]
            state="未知"; limits="-"
            if (wanted=="temp") {
                if (numeric(values["max"])) limits="高温阈值 " values["max"] " °C"
                if (numeric(values["crit"])) limits=(limits=="-"?"":limits "; ") "临界阈值 " values["crit"] " °C"
                if (numeric(values["max"]) || numeric(values["crit"])) state="阈值内"
                if (numeric(values["max"]) && reading+0>=values["max"]+0) state="高温告警"
                if (numeric(values["crit"]) && reading+0>=values["crit"]+0) state="临界高温告警"
            } else {
                if (numeric(values["min"]) && values["min"]+0>0) {limits="最低 " values["min"] " RPM"; state="阈值内"}
                if (numeric(values["max"]) && values["max"]+0>0) {limits=(limits=="-"?"":limits "; ") "最高 " values["max"] " RPM"; state="阈值内"}
                if (numeric(values["min"]) && values["min"]+0>0 && reading+0<values["min"]+0) state="低转速告警"
                if (numeric(values["max"]) && values["max"]+0>0 && reading+0>values["max"]+0) state="高转速告警"
            }
            if (values["alarm"]=="0" && state=="未知") state="未报告告警"
            if (values["alarm"]+0==1 || values["crit_alarm"]+0==1 || values["max_alarm"]+0==1 || values["min_alarm"]+0==1) state="硬件告警"
            if (values["fault"]+0==1) {state="传感器故障，读数无效"; reading="-"}
            printf "%s\t%s\t%s\t%s\t%s\n",chip,label,reading,state,limits
        }
        /^[^[:space:]]/ && NF {
            emit(); clear()
            if ($0 ~ /:[[:space:]]*$/) {label=$0; sub(/:[[:space:]]*$/, "", label)}
            else if (index($0,":")==0) chip=$0
            next
        }
        /^[[:space:]]+(temp|fan)[0-9]+_/ {
            key=$1; sub(/:$/, "", key)
            category=key; sub(/[0-9]+_.*/, "", category)
            sub(/^(temp|fan)[0-9]+_/, "", key)
            values[key]=$2
        }
        END {emit()}'
}

# BMC SDR：只处理实际传感器行，不把查询错误当成状态。
get_bmc_sensor_rows() {
    local kind="$1" raw
    raw=$(query_bmc sdr type "$kind") || return 1
    printf '%s\n' "$raw" | awk -F '|' -v kind="$kind" '
        function trim(v) {gsub(/^[[:space:]]+|[[:space:]]+$/, "", v); return v}
        NF>=5 {
            name=trim($1); state=trim($3); reading=trim($5); lower=tolower(name)
            if (kind=="Temperature" && (lower!~/cpu|processor/ || lower~/vrm|dimm|margin|inlet|ambient|pch/)) next
            if (state=="ok") state="正常"
            else if (state=="nc") state="非严重告警"
            else if (state=="cr") state="严重告警"
            else if (state=="nr") state="不可恢复告警"
            else if (state=="ns" || state=="") state="未知"
            if (reading=="") reading="无法读取"
            if (tolower(reading) ~ /not present|not installed|absent/) state="未安装"
            else if (tolower(reading) ~ /no reading|disabled|not available|^na$|^n\/a$/ || reading=="无法读取") state="无法读取"
            printf "%s\t%s\t%s\n",name,reading,state
        }'
}



check_fans() {
    local rows chip label value state limits
    section '风扇信息：'
    rows=$(get_bmc_sensor_rows Fan)
    if [[ -n "$rows" ]]; then
        printf '数据来源: BMC / IPMI\n'
        while IFS=$'\t' read -r label value state; do
            printf '  %s: %s | 状态: %s\n' "$label" "$value" "$state"
        done <<< "$rows"
    else
        rows=$(get_sensor_rows fan)
        if [[ -n "$rows" ]]; then
            printf '数据来源: sensors\n'
            while IFS=$'\t' read -r chip label value state limits; do
                printf '  %s / %s: %s RPM | 状态: %s\n' "$chip" "$label" "$value" "$state"
                [[ "$limits" != '-' ]] && printf '    %s\n' "$limits"
            done <<< "$rows"
        else
            printf '未读取到风扇转速及状态，设备不支持、无访问权限或查询超时。\n'
        fi
    fi
    printf '\n'
}


# 标准化 IPMI 列表：名称、数值/状态描述、单位、状态、实体、来源。
normalize_bmc_rows() {
    local format="$1"
    awk -F '|' -v format="$format" '
        function trim(v) {gsub(/^[[:space:]]+|[[:space:]]+$/,"",v); return v}
        NF>=4 {
            name=trim($1); entity="-"
            if(format=="sensor") {reading=trim($2); unit=trim($3); state=trim($4)}
            else if(NF>=5) {reading=trim($5); unit="-"; state=trim($3); entity=trim($4)}
            else next
            if(name=="") next
            if(format!="sensor" && reading ~ /^[-+]?[0-9]+([.][0-9]+)?[[:space:]]+/) {
                unit=reading; sub(/^[-+]?[0-9]+([.][0-9]+)?[[:space:]]+/,"",unit)
                sub(/[[:space:]].*$/,"",reading)
            }
            printf "%s\t%s\t%s\t%s\t%s\t%s\n",name,reading,unit,state,entity,format
        }'
}

# 给整机总功耗排优先级；未明确范围的读数不标成整机功耗，也不自动求和。
select_power_reading() {
    awk -F '\t' '
        {
            name=tolower($1); unit=tolower($3); state=tolower($4)
            if($2!~/^[0-9]+([.][0-9]+)?$/ || unit!~/^(watts?|w)$/ || state!="ok") next
            if(name~/limit|cap|rated|rating|peak|max|min|average|avg|budget|threshold/) next
            rank=0
            if(name~/power|watt|pwr/) {
                rank=1
                if(name~/system|platform|whole|total/ && name!~/cpu|gpu|memory|dimm/) rank=3
                if(name~/^(pwr|power)[ _-]*(consumption|consumed|reading)$/) rank=3
                if(name~/cpu|gpu|memory|dimm|fan|psu[ _-]*[0-9]|ps[ _-]*[0-9]/) rank=1
            }
            if(rank>best) {best=rank; row=$0}
        }
        END {if(best>0) print best "\t" row}'
}

check_power() {
    local reading limits current reading_state limit_state power_limit normalized selected="" candidate rank=0
    local name value unit state entity origin zone canonical seen="" enabled constraint constraint_name window zone_rows found=0
    section '功耗及限制：'
    if reading=$(query_bmc dcmi power reading); then
        current=$(text_field "$reading" 'Instantaneous power reading')
        reading_state=$(text_field "$reading" 'Power reading state is')
        if [[ "$current" =~ ^[0-9]+[[:space:]]+Watts$ && "$reading_state" == activated ]]; then
            printf '整机当前功耗: %s W\n数据来源: BMC / DCMI\n' "${current%% *}"
            found=1
        fi
    fi
    if [[ "$found" -eq 0 ]]; then
        if reading=$(query_bmc sdr elist); then
            normalized=$(printf '%s\n' "$reading" | normalize_bmc_rows elist)
            selected=$(printf '%s\n' "$normalized" | select_power_reading)
        fi
        rank=${selected%%$'\t'*}; rank=${rank:-0}
        if [[ "$rank" -lt 3 ]] && reading=$(query_bmc sensor list); then
            normalized=$(printf '%s\n' "$reading" | normalize_bmc_rows sensor)
            candidate=$(printf '%s\n' "$normalized" | select_power_reading)
            if [[ -n "$candidate" && "${candidate%%$'\t'*}" -gt "$rank" ]]; then selected=$candidate; fi
        fi
        if [[ -n "$selected" ]]; then
            IFS=$'\t' read -r rank name value unit state entity origin <<< "$selected"
            if [[ "$rank" -ge 3 ]]; then
                printf '整机当前功耗: %s W\n数据来源: BMC / %s（%s）\n' "$value" "$name" "$origin"
            else
                printf '整机当前功耗: 无法确认（仅找到局部或范围未明确的功耗读数）\n'
                printf '功耗传感器: %s = %s W（%s）\n' "$name" "$value" "$origin"
            fi
        else
            printf '整机当前功耗: 无法读取（不支持、无访问权限或 BMC 查询超时）\n'
        fi
    fi
    if limits=$(query_bmc dcmi power get_limit); then
        limit_state=$(text_field "$limits" 'Current Limit State'); power_limit=$(text_field "$limits" 'Power Limit')
        [[ "$power_limit" =~ ^[0-9]+[[:space:]]+Watts$ ]] || power_limit='未知'
        printf '整机配置的功耗上限: %s\n' "$power_limit"
        case "$limit_state" in
            'Power Limit Active') printf '整机 DCMI 限制状态: 已启用\n'; warning '【提示：发现已启用的整机功耗限制，请核对是否符合预期】' ;;
            'No Active Power Limit') printf '整机 DCMI 限制状态: 未启用\n' ;;
            *) printf '整机 DCMI 限制状态: 无法判断\n' ;;
        esac
    else
        printf '整机功耗限制: 无法判断（不支持、无访问权限或 BMC 查询超时）\n'
    fi
    found=0
    for zone in "$SYS_POWERCAP"/intel-rapl:* "$SYS_POWERCAP"/amd-rapl:* \
                "$SYS_POWERCAP"/intel-rapl/intel-rapl:* "$SYS_POWERCAP"/amd-rapl/amd-rapl:*; do
        [[ -d "$zone" ]] || continue
        canonical=$(readlink -f "$zone" 2>/dev/null); canonical=${canonical:-$zone}
        case "$seen" in *"|$canonical|"*) continue ;; esac
        seen+="|$canonical|"
        name=$(read_attribute "$zone/name"); case "$name" in package-*|psys) ;; *) continue ;; esac
        zone_rows=""
        for constraint in "$zone"/constraint_*_power_limit_uw; do
            value=$(read_attribute "$constraint")
            [[ "$value" =~ ^[0-9]+$ ]] || continue
            constraint_name=$(read_attribute "${constraint%_power_limit_uw}_name")
            constraint_name=${constraint_name:-${constraint##*/}}
            window=$(read_attribute "${constraint%_power_limit_uw}_time_window_us")
            zone_rows+="    $constraint_name: $(awk -v value="$value" 'BEGIN {printf "%.2f W",value/1000000}')"
            if [[ "$window" =~ ^[0-9]+$ ]]; then
                zone_rows+=" | 时间窗口: $(awk -v value="$window" 'BEGIN {printf "%.3f 秒",value/1000000}')"
            fi
            zone_rows+=$'\n'
        done
        [[ -n "$zone_rows" ]] || continue
        enabled=$(read_attribute "$zone/enabled")
        case "$enabled" in 1) enabled='已启用' ;; 0) enabled='未启用' ;; *) enabled='未知' ;; esac
        [[ "$found" -ne 0 ]] || printf '\nCPU / 平台功耗限制（powercap）：\n'
        printf '  功耗域: %s | 域启用状态: %s\n%s' "$name" "$enabled" "$zone_rows"
        found=1
    done
    [[ "$found" -ne 0 ]] || printf '\nCPU功耗限制: 未读取到可用限制值，无法判断。\n'
    printf '\n'
}

get_cpu_socket_ids() {
    local data ids
    data=$(lscpu -p=SOCKET 2>/dev/null)
    ids=$(printf '%s\n' "$data" | awk -F ',' '!/^#/ && $1~/^[0-9]+$/ && !seen[$1]++ {print $1}' | sort -n)
    if [[ -z "$ids" ]]; then
        data=$(lscpu 2>/dev/null)
        ids=$(printf '%s\n' "$data" | awk -F ':' '/^Socket\(s\):/ {for(i=0;i<$2+0;i++) print i}')
    fi
    [[ -n "$ids" ]] || return 1
    printf '%s\n' "$ids"
}

# 多路 AMD：仅在 PCI 本地 CPU 列表能唯一定位 socket 时建立对应。
get_sensor_socket() {
    local chip="$1" hw driver pci domain bus device function code cpus cpu ids="" id
    for hw in "$SYS_HWMON"/hwmon*; do
        [[ -d "$hw" ]] || continue
        driver=$(read_attribute "$hw/name")
        pci=$(readlink -f "$hw/device" 2>/dev/null); pci=${pci##*/}
        if [[ "$pci" =~ ^([0-9a-fA-F]{4}):([0-9a-fA-F]{2}):([0-9a-fA-F]{2})\.([0-7])$ ]]; then
            domain=${BASH_REMATCH[1]}; bus=${BASH_REMATCH[2]}; device=${BASH_REMATCH[3]}; function=${BASH_REMATCH[4]}
            printf -v code '%02x%02x' "$((16#$bus))" "$((16#$device*8+10#$function))"
            [[ "$chip" == "$driver-pci-$code" ]] || continue
            cpus=$(read_attribute "$hw/device/local_cpulist")
            [[ -n "$cpus" ]] || continue
            while IFS= read -r cpu; do
                id=$(read_attribute "$SYS_CPU/cpu$cpu/topology/physical_package_id")
                [[ "$id" =~ ^[0-9]+$ ]] && ids+="$id"$'\n'
            done < <(printf '%s\n' "$cpus" | awk -F ',' '{for(i=1;i<=NF;i++){n=split($i,a,"-");for(j=a[1]+0;j<=(n==2?a[2]+0:a[1]+0);j++)print j}}')
        fi
    done
    ids=$(printf '%s' "$ids" | sort -nu)
    [[ -n "$ids" && "$ids" != *$'\n'* ]] || return 1
    printf '%s\n' "$ids"
}

check_temperature() {
    local socket_ids count bmc rows candidates="" chip label value state limits socket priority kind source
    local bmc_ids base=-1 id matched unmapped="" selected display result="" idx
    section 'CPU温度：'
    socket_ids=$(get_cpu_socket_ids)
    count=$(printf '%s\n' "$socket_ids" | awk 'NF {n++} END {print n+0}')
    case "$count" in
        0) printf 'CPU数量: 无法确认\n\n' ;;
        1) printf 'CPU数量: 1 颗（单路）\n\n' ;;
        2) printf 'CPU数量: 2 颗（双路）\n\n' ;;
        *) printf 'CPU数量: %s 颗\n\n' "$count" ;;
    esac
    bmc=$(get_bmc_sensor_rows Temperature)
    # 明确出现 CPU0 时按零起始；完整出现 1..N 时才能按一起始对应。
    bmc_ids=$(printf '%s\n' "$bmc" | awk -F '\t' '{s=tolower($1);if(match(s,/(cpu|processor)[ _-]*[0-9]+/)){s=substr(s,RSTART,RLENGTH);sub(/^[^0-9]*/,"",s);print s+0}}' | sort -nu)
    if printf '%s\n' "$bmc_ids" | grep -qx 0; then base=0
    elif [[ "$count" -gt 0 && "$(printf '%s\n' "$bmc_ids" | awk 'NF{n++} END{print n+0}')" -eq "$count" ]]; then
        matched=1; for ((idx=1;idx<=count;idx++)); do printf '%s\n' "$bmc_ids" | grep -qx "$idx" || matched=0; done
        [[ "$matched" -ne 1 ]] || base=1
    fi
    while IFS=$'\t' read -r label value state; do
        [[ -n "$label" ]] || continue
        if [[ "$value" =~ ^([-+]?[0-9]+([.][0-9]+)?)[[:space:]]+degrees[[:space:]]C$ ]]; then value=${BASH_REMATCH[1]}; else continue; fi
        socket=""
        if [[ "$count" -eq 1 ]]; then socket=$socket_ids
        elif [[ "$base" -ge 0 ]]; then
            id=$(printf '%s' "$label" | awk '{s=tolower($0);if(match(s,/(cpu|processor)[ _-]*[0-9]+/)){s=substr(s,RSTART,RLENGTH);sub(/^[^0-9]*/,"",s);print s+0}}')
            [[ -z "$id" ]] || socket=$(printf '%s\n' "$socket_ids" | sed -n "$((id-base+1))p" 2>/dev/null)
        fi
        source="BMC / $label"
        if [[ -n "$socket" ]]; then candidates+="$socket"$'\t30\t'"$value"$'\t'"$state"$'\t'"$source"$'\t-\n'
        else unmapped+="$label"$'\t'"$value °C"$'\t'"$state"$'\tBMC（插槽对应未确认）\n'; fi
    done <<< "$bmc"
    rows=$(get_sensor_rows temp)
    while IFS=$'\t' read -r chip label value state limits; do
        [[ "$value" =~ ^[-+]?[0-9]+([.][0-9]+)?$ ]] || continue
        socket=""; priority=0; kind='温度'
        case "$label" in
            'Package id '*) socket=${label#Package id }; priority=20 ;;
            Tdie) priority=20 ;;
            Tctl) priority=10; kind='控制温度' ;;
            'Core '*) priority=5; kind='最高核心温度（回退）' ;;
            Tccd*) priority=3; kind='最高CCD温度（回退）' ;;
            *) continue ;;
        esac
        if [[ -z "$socket" && "$count" -eq 1 ]]; then socket=$socket_ids
        elif [[ -z "$socket" ]]; then socket=$(get_sensor_socket "$chip"); fi
        [[ "$state" != '未知' ]] || state='未提供阈值'
        source="$label / $chip"; [[ "$kind" == '温度' ]] || source="$kind / $chip"
        if [[ -n "$socket" ]] && printf '%s\n' "$socket_ids" | grep -Fxq "$socket"; then
            candidates+="$socket"$'\t'"$priority"$'\t'"$value"$'\t'"$state"$'\t'"$source"$'\t'"$limits"$'\n'
        elif [[ "$priority" -ge 10 ]]; then
            unmapped+="$chip / $label"$'\t'"$value °C"$'\t'"$state"$'\t插槽对应未确认\n'
        fi
    done <<< "$rows"
    selected=$(printf '%s' "$candidates" | awk -F '\t' '
        NF>=6 {id=$1;if(!(id in rank) || $2+0>rank[id] || ($2+0==rank[id] && $3+0>temp[id])) {rank[id]=$2+0;temp[id]=$3+0;row[id]=$0}}
        END {for(id in row)print row[id]}')
    result=$'CPU\t当前温度\t状态\t数据来源\n'
    while IFS= read -r socket; do
        [[ -n "$socket" ]] || continue
        display=$(printf '%s\n' "$selected" | awk -F '\t' -v id="$socket" '$1==id {printf "CPU%s\t%.1f °C\t%s\t%s\n",id,$3,$4,$5}')
        if [[ -n "$display" ]]; then result+="$display"$'\n'
        else result+="CPU$socket"$'\t未读取到\t无法判断\t无可靠对应的读数\n'; fi
    done <<< "$socket_ids"
    if [[ "$count" -gt 0 ]]; then printf '%s' "$result" | print_tsv_table; fi
    if [[ -n "$unmapped" ]]; then
        printf '\n未能可靠对应 CPU 插槽的温度传感器：\n'
        { printf '传感器\t温度\t状态\t说明\n'; printf '%s' "$unmapped"; } | print_tsv_table
    fi
    if [[ -z "$selected$unmapped" ]]; then printf '未读取到可识别的 CPU 温度。\n'; fi
    # 正常时不重复阈值；告警时补充该 CPU 对应的阈值。
    printf '%s\n' "$selected" | awk -F '\t' '$4~/告警/ && $6!="-" {printf "CPU%s：%s\n",$1,$6}'
    printf '\n'
}

# 只识别电源 Status 记录，不把 Pin/Pout、功耗或冗余传感器计作电源。
# 保留空状态列：在查询成功、状态 ok 的明确 Status 行中，空描述按现场
# 拔出测试的口径判为未安装；ns/No Reading/数值位图不作此判断。
summarize_power_statuses() {
    awk -F '|' '
        function trim(s) {gsub(/^[[:space:]]+|[[:space:]]+$/,"",s);return s}
        function explicit_index(s) {
            s=tolower(s);gsub(/[[:space:]_-]/,"",s)
            if(s!~/^(psu|ps|pwr|powersupply)[0-9]+(status|state)$/)return -1
            sub(/^[^0-9]*/,"",s);sub(/[^0-9].*$/,"",s);return s+0
        }
        function hexnum(s, i,n,d) {
            s=tolower(s);sub(/h$/,"",s);sub(/^0x/,"",s);n=0
            for(i=1;i<=length(s);i++){d=index("0123456789abcdef",substr(s,i,1))-1;if(d<0)return 65536;n=n*16+d}
            return n
        }
        NF>=5 {
            name=trim($1);sid=tolower(trim($2));status=tolower(trim($3));entity=trim($4);description=trim($5)
            lower=tolower(name);idx=explicit_index(name)
            if(idx<0 && !(lower=="status" && entity~/^10\.[0-9]+$/))next
            n++;names[n]=name;sids[n]=sid;entities[n]=entity;texts[n]=description;states[n]=status;indices[n]=idx
            if(idx>=0) {
                used[idx]=1
                if(entity~/^10\.[0-9]+$/)entity_index[entity]=idx
            }
        }
        END {
            if(n==0)exit
            for(i=1;i<=n;i++) {
                idx=indices[i];entity=entities[i]
                if(idx<0 && entity in entity_index)idx=entity_index[entity]
                if(idx>=0)key="P" idx
                else if(entity~/^10\.[0-9]+$/)key="E" entity
                else key="S" sids[i]
                if(!(key in exists)) {
                    exists[key]=1;keys[++groups]=key;number[key]=idx
                    order[key]=100000+hexnum(sids[i])
                    if(entity~/^10\.[0-9]+$/){instance=entity;sub(/^10\./,"",instance);order[key]=instance+0}
                }
                text=tolower(texts[i]);state=states[i];presence="—";input="—";rank=0;bad=0;fault=0
                # 读取无效与明确缺席分开；数值状态不猜测含义。
                if(state~/^(ok|nc|cr|nr)$/ && text!~/^(no reading|na|n\/a|disabled|not available)$/ && text!~/^0x[0-9a-f]+$/) {
                    if(text=="" && state=="ok") {presence="未安装";rank=30}
                    else if(text~/not present|not installed|absent|presence.*not detected/) {presence="未安装";rank=50}
                    else if(text~/presence detected/) {
                        presence="已安装";input="未报告输入丢失";rank=40
                        if(text~/ac lost|input.*(lost|fail|absent)|no input|input.*out.of.range/) {input="未通电（AC lost）";bad=1;rank=60}
                        if(text~/failure detected|predictive.*fail|fault|malfunction/) {fault=1;rank=60;if(!bad)input="模块故障（BMC）"}
                    } else if(text~/failure detected|predictive.*fail|fault|malfunction/) {fault=1;input="模块故障（BMC）";rank=10}
                }
                if(!(key in quality) || rank>quality[key]) {
                    quality[key]=rank;installed_state[key]=presence;input_state[key]=input
                    lost[key]=bad;failed[key]=fault
                }
            }
            # 匿名 Status 按实体编号、传感器编号稳定排序，分配未占用的 PSU 序号。
            for(i=2;i<=groups;i++) {
                key=keys[i];j=i-1
                while(j>=1 && (order[keys[j]]>order[key] || (order[keys[j]]==order[key] && keys[j]>key))) {keys[j+1]=keys[j];j--}
                keys[j+1]=key
            }
            next_index=1
            for(i=1;i<=groups;i++) {
                key=keys[i]
                if(number[key]<0) {while(next_index in used)next_index++;number[key]=next_index;used[next_index]=1}
                if(installed_state[key]=="已安装")installed++
                else if(installed_state[key]=="未安装")absent++
                else unread++
                if(lost[key])unpowered++
            }
            if(installed+absent>0) {
                summary="已确认安装电源: " (installed+0) " 个"
                if(absent>0)summary=summary "；未安装槽位: " absent " 个"
                if(unpowered>0)summary=summary "；未供电电源: " unpowered " 个"
                print "@INFO\t" summary
            } else print "@INFO\t电源安装状态未读取到。"
            for(i=1;i<=groups;i++) {
                key=keys[i]
                printf "@ROW\t%d\tPSU%d\t%s\t%s\n",number[key],number[key],installed_state[key],input_state[key]
                if(lost[key])printf "@WARN\t【提示：PSU%d 输入电源丢失，请检查电源线及上游供电】\n",number[key]
                else if(failed[key])printf "@WARN\t【提示：PSU%d 报告模块故障，请检查对应电源】\n",number[key]
            }
        }'
}

check_power_supplies() {
    local raw summary="" successful=0 warning_text
    section '电源模块：'
    # 使用一个有效快照，不叠加不同列表造成重名或重复模块。
    if raw=$(query_bmc sdr type 'Power Supply'); then
        successful=1
        summary=$(printf '%s\n' "$raw" | summarize_power_statuses)
    fi
    if [[ -z "$summary" ]] && raw=$(query_bmc sdr elist); then
        successful=1
        summary=$(printf '%s\n' "$raw" | summarize_power_statuses)
    fi
    if [[ -z "$summary" ]]; then
        if [[ "$successful" -eq 1 ]]; then
            printf '未找到有效的电源 Status 记录，无法判断安装数量和供电状态。\n\n'
        else
            printf '无法读取电源状态（不支持、无访问权限或 BMC 查询超时）。\n\n'
        fi
        return 0
    fi
    printf '%s\n' "$summary" | awk -F '\t' '$1=="@INFO" {print $2}'
    { printf '电源\t安装状态\t输入状态\n'
      printf '%s\n' "$summary" | awk -F '\t' '$1=="@ROW" {sub(/^[^\t]*\t/,"");print}' | sort -t $'\t' -k1,1n | cut -f2-
    } | print_tsv_table
    while IFS= read -r warning_text; do
        [[ -z "$warning_text" ]] || warning "$warning_text"
    done < <(printf '%s\n' "$summary" | awk -F '\t' '$1=="@WARN" {print $2}')
    printf '\n'
}


# ---------- 入口：参数先全部校验，再开始检查 ----------
main() {
    local option OPTIND=1 OPTARG info=0
    local cpu=0 memory=0 system=0 proclog=0 disks=0 network=0 connectivity=0 help=0
    local power=0 temperature=0 fans=0 supplies=0 selected=0 status=0
    while getopts ':icmspdntwTfPh' option; do
        case "$option" in
            i) info=1 ;;
            c) cpu=1; selected=1 ;;
            m) memory=1; selected=1 ;;
            s) system=1; selected=1 ;;
            p) proclog=1; selected=1 ;;
            d) disks=1; selected=1 ;;
            n) network=1; selected=1 ;;
            t) connectivity=1; selected=1 ;;
            w) power=1; selected=1 ;;
            T) temperature=1; selected=1 ;;
            f) fans=1; selected=1 ;;
            P) supplies=1; selected=1 ;;
            h) help=1 ;;
            *) printf '错误：不支持的参数 -%s。请使用 -h 查看帮助。\n' "$OPTARG" >&2; return 2 ;;
        esac
    done
    shift $((OPTIND - 1))
    if [[ "$#" -gt 0 ]]; then
        printf '错误：不支持的位置参数 %s。请使用 -h 查看帮助。\n' "$1" >&2
        return 2
    fi
    if [[ "$help" -eq 1 ]]; then
        show_help "$0"
        return 0
    fi
    show_device_info
    if [[ "$selected" -eq 0 ]]; then
        if [[ "$info" -eq 1 ]]; then
            return 0
        fi
        cpu=1; memory=1; system=1; proclog=1; disks=1; network=1; connectivity=1
        power=1; temperature=1; fans=1; supplies=1
    fi
    section '当前系统资源使用情况：'
    printf '\n'
    if [[ "$cpu" -eq 1 ]]; then check_cpu || status=1; fi
    if [[ "$memory" -eq 1 ]]; then check_memory || status=1; fi
    if [[ "$system" -eq 1 ]]; then check_system_disk || status=1; fi
    if [[ "$proclog" -eq 1 ]]; then check_proclog || status=1; fi
    if [[ "$disks" -eq 1 ]]; then check_disks || status=1; fi
    if [[ "$network" -eq 1 ]]; then check_network || status=1; fi
    if [[ "$power" -eq 1 ]]; then check_power || status=1; fi
    if [[ "$temperature" -eq 1 ]]; then check_temperature || status=1; fi
    if [[ "$fans" -eq 1 ]]; then check_fans || status=1; fi
    if [[ "$supplies" -eq 1 ]]; then check_power_supplies || status=1; fi
    if [[ "$connectivity" -eq 1 ]]; then check_connectivity || status=1; fi
    return "$status"
}

main "$@"
