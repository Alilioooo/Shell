#!/bin/bash
# 脚本名称：changeCard.sh
# 功能：单张双口高速光网卡标准命名；Debian 子配置按 Wan/Lan 归类
# 环境：CentOS 7 / Debian 12（Bash 4+、ethtool、awk、udevadm）
# 用法：root 执行 bash changeCard.sh；核验配置后在维护窗口重启

set -u

BACKUP_TAG=$(date +%F_%H%M%S)

# 固定命令搜索路径，避免 Ansible 非登录 Shell 环境 PATH 不完整
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

# 固定语言环境，避免命令输出受到 locale 影响
export LANG=C
export LC_ALL=C

echo "============== Start processing the naming of a single dual-port 10 Gigabit optical network card =============="

# 获取系统类型
if [ -f /etc/os-release ]; then
    . /etc/os-release
    OS_ID="${ID:-unknown}"
else
    echo "Operating system not recognized, exiting."
    exit 1
fi

declare -A fibre_groups
declare -A iface_pci_full

# 遍历所有网络接口
for iface_path in /sys/class/net/*; do
    iface=$(basename "$iface_path")

    # 排除 loopback
    [ "$iface" = "lo" ] && continue

    # 排除 VLAN 子接口，例如 eth0.100、Wan.100
    [[ "$iface" =~ \.[0-9]+$ ]] && continue

    # 排除 bridge、bond、veth、tun 等没有 PCI device 的虚拟接口
    [ -e "/sys/class/net/$iface/device" ] || continue

    # 获取网卡能力信息
    if ! ethinfo=$(ethtool "$iface" 2>&1); then
        echo "Skip interface $iface: ethtool query failed."
        continue
    fi

    # 只识别 FIBRE 类型接口
    if ! grep -Eq '^[[:space:]]*Supported ports:.*FIBRE' <<< "$ethinfo"; then
        continue
    fi

    # 只识别支持 10Gbps 及以上速率的接口
    #
    # 仅检查 Supported link modes 区域，不检查 Advertised link modes，
    # 防止因为当前协商/配置状态导致误判。
    #
    # ethtool 常见格式：
    #   10000baseT/Full
    #   25000baseCR/Full
    #   40000baseKR4/Full
    #   100000baseSR4/Full
    #
    # 提取 "base" 前的数字，单位为 Mb/s；
    # >= 10000 即认为网卡支持 10Gbps 及以上速率。
    if ! awk '
        /^[[:space:]]*Supported link modes:/ {
            in_supported = 1
        }

        in_supported {
            for (i = 1; i <= NF; i++) {
                if ($i ~ /^[0-9]+base/) {
                    speed = $i
                    sub(/base.*/, "", speed)

                    if ((speed + 0) >= 10000) {
                        found = 1
                    }
                }
            }
        }

        /^[[:space:]]*Supported pause frame use:/ {
            in_supported = 0
        }

        END {
            exit(found ? 0 : 1)
        }
    ' <<< "$ethinfo"; then
        echo "Skip optical interface $iface: no 10Gbps or higher mode detected."
        continue
    fi

    pci_full=$(basename "$(readlink -f "/sys/class/net/$iface/device")")
    pci_group="${pci_full%.*}"

    iface_pci_full["$iface"]="$pci_full"
    fibre_groups["$pci_group"]="${fibre_groups[$pci_group]:-} $iface"

    echo "Discover high-speed optical interface: $iface PCI: $pci_full Group: $pci_group"
done

# 找出恰好包含两个高速光口的 PCI group
matched_groups=()

for group in "${!fibre_groups[@]}"; do
    read -ra group_ifaces <<< "${fibre_groups[$group]}"

    if [ "${#group_ifaces[@]}" -eq 2 ]; then
        matched_groups+=("$group")
    fi
done

# 安全控制
if [ "${#matched_groups[@]}" -eq 0 ]; then
    echo "Target network card not found, exit."
    exit 1
fi

if [ "${#matched_groups[@]}" -gt 1 ]; then
    echo "Multiple dual-port optical cards detected, skipping."
    exit 0
fi

target_group="${matched_groups[0]}"
target_ifaces=$(echo "${fibre_groups[$target_group]}" | xargs)

echo
echo "Target dual-port optical card grouping: $target_group"
echo "Internal group interface: $target_ifaces"

# 排序（.0 → Wan, .1 → Lan）
sorted_ifaces=$(for iface in $target_ifaces; do
    echo "${iface_pci_full[$iface]} $iface"
done | sort | awk '{print $2}')

wan_if=$(echo "$sorted_ifaces" | sed -n '1p')
lan_if=$(echo "$sorted_ifaces" | sed -n '2p')

if [ -z "$wan_if" ] || [ -z "$lan_if" ]; then
    echo "Network card recognition failed, exit."
    exit 1
fi

wan_mac=$(cat "/sys/class/net/$wan_if/address")
lan_mac=$(cat "/sys/class/net/$lan_if/address")

echo
echo "============== Recognition results =============="
echo "First  optical port -> Wan : $wan_if   MAC: $wan_mac"
echo "Second optical port -> Lan : $lan_if   MAC: $lan_mac"

########################################
# CentOS / RHEL 处理
########################################

write_rhel_rules() {
    local rule_file="/usr/lib/udev/rules.d/60-net.rules"

    [ -f "$rule_file" ] && cp -a "$rule_file" "${rule_file}.bak.${BACKUP_TAG}"

    cat > "$rule_file" <<EOF
ACTION=="add", SUBSYSTEM=="net", DRIVERS=="?*", ATTR{type}=="1", ATTR{address}=="$wan_mac", NAME="Wan"
ACTION=="add", SUBSYSTEM=="net", DRIVERS=="?*", ATTR{type}=="1", ATTR{address}=="$lan_mac", NAME="Lan"
EOF
    echo "Already written into udev rules: $rule_file"
}

rename_ifcfg_rhel() {
    local old_name="$1"
    local new_name="$2"
    local cfg_dir="/etc/sysconfig/network-scripts"
    local old_cfg="$cfg_dir/ifcfg-$old_name"
    local new_cfg="$cfg_dir/ifcfg-$new_name"
    local old_vlan_cfg new_vlan_cfg vlan_id

    # 处理物理网卡配置文件
    if [ "$old_cfg" != "$new_cfg" ] && [ -f "$old_cfg" ]; then
        mv -f "$old_cfg" "$new_cfg" || return 1
    fi

    if [ ! -f "$new_cfg" ]; then
        cat > "$new_cfg" <<EOF
DEVICE=$new_name
ONBOOT=yes
EOF
    else
        if grep -q '^DEVICE=' "$new_cfg"; then
            sed -i "s/^DEVICE=.*/DEVICE=$new_name/" "$new_cfg"
        else
            echo "DEVICE=$new_name" >> "$new_cfg"
        fi

        if grep -q '^ONBOOT=' "$new_cfg"; then
            sed -i 's/^ONBOOT=.*/ONBOOT=yes/' "$new_cfg"
        else
            echo "ONBOOT=yes" >> "$new_cfg"
        fi
    fi

    echo "Configuration file ready: $new_cfg"

    # 自动查找并重命名 VLAN 配置文件
    for old_vlan_cfg in "$cfg_dir/ifcfg-$old_name".[0-9]*; do
      [ -f "$old_vlan_cfg" ] || continue

    # 提取 VLAN ID，只接受纯数字后缀
    vlan_id="${old_vlan_cfg##*.}"
      [[ "$vlan_id" =~ ^[0-9]+$ ]] || continue
      new_vlan_cfg="$cfg_dir/ifcfg-$new_name.$vlan_id"

    # 重命名 VLAN 配置文件，直接覆盖目标文件
    if [ "$old_vlan_cfg" != "$new_vlan_cfg" ]; then
        mv -f "$old_vlan_cfg" "$new_vlan_cfg" || return 1
    fi

    # 更新 DEVICE 字段
    if grep -q '^DEVICE=' "$new_vlan_cfg"; then
        sed -i "s/^DEVICE=.*/DEVICE=$new_name.$vlan_id/" "$new_vlan_cfg" || return 1
    else
        echo "DEVICE=$new_name.$vlan_id" >> "$new_vlan_cfg"
    fi

    echo "VLAN configuration ready: $new_vlan_cfg"

done
}

########################################
# Debian 处理（主文件仅改名，子文件按物理网卡归类）
########################################

# 在临时目录解析主文件和子配置文件，生成归类结果，不修改正式配置
# 依赖 Debian 基础工具 awk，不需要 Python 或额外软件包
stage_debian_interfaces() {
    local stage="$1" main="$2"
    shift 2

    awk -v stage="$stage" -v main="$main" -v wan="$wan_if" -v lan="$lan_if" '
        function fail(msg) {
            print "Error: " msg > "/dev/stderr"
            failed = 1
            exit 1
        }

        # 精确匹配原物理网卡及数字 VLAN 后缀，避免误改相似名称
        function rename_iface(name, suffix) {
            if (name == wan) return "Wan"
            if (name == lan) return "Lan"
            if (index(name, wan ".") == 1) {
                suffix = substr(name, length(wan) + 1)
                if (suffix ~ /^\.[0-9]+$/) return "Wan" suffix
            }
            if (index(name, lan ".") == 1) {
                suffix = substr(name, length(lan) + 1)
                if (suffix ~ /^\.[0-9]+$/) return "Lan" suffix
            }
            return name
        }

        function owner(name) {
            if (name ~ /^Wan(\.[0-9]+)?$/) return "Wan"
            if (name ~ /^Lan(\.[0-9]+)?$/) return "Lan"
            return "other"
        }

        # 保留空白、注释和其他配置值，只替换独立接口字段
        # 对路由等 Shell 指令，支持 dev 原网卡名等独立字段
        function rewrite(line, rest, out, token, prefix, kind) {
            rest = line; out = ""
            while (match(rest, /[^[:space:]]+/)) {
                out = out substr(rest, 1, RSTART - 1)
                token = substr(rest, RSTART, RLENGTH)
                rest = substr(rest, RSTART + RLENGTH)
                if (token ~ /^#/) return out token rest
                out = out rename_iface(token)
            }
            return out rest
        }

        function output(group, text, path) {
            if (text == "") return
            if (is_main || group == "other") path = residual
            else {
                path = stage "/merged/" group
                moved[current] = 1
                merged[group] = 1
            }
            printf "%s", text >> path
            close(path)
        }

        function flush_pending(group) {
            output(group, pending)
            pending = ""
        }

        function finish_file() {
            if (current == "") return
            # 文件末尾注释、空行跟随最后一个配置块；纯注释文件保留原处
            flush_pending(block)
        }

        function begin_file( name) {
            finish_file()
            current = FILENAME
            name = FILENAME
            sub(/^.*\//, "", name)
            is_main = (FILENAME == main)
            residual = is_main ? stage "/main" : stage "/remaining/" name
            block = "other"
            pending = ""
        }

        # auto / allow-* 可能同时列出 Wan、Lan 和其他接口
        # 单一归属保留原行；混合归属只拆分接口列表，不改变启用策略
        function activation(line, key, fields, groups, vals, n, i, g, count, head, comment, pos, order) {
            head = line
            sub(/[^[:space:]].*$/, "", head)
            comment = ""
            pos = match(line, /(^|[[:space:]])#/)
            if (pos) {
                comment = substr(line, pos)
                line = substr(line, 1, pos - 1)
            }
            sub(/^[[:space:]]+/, "", line)
            n = split(line, fields, /[[:space:]]+/)
            key = fields[1]
            count = 0
            for (i = 2; i <= n; i++) {
                if (fields[i] == "") continue
                fields[i] = rename_iface(fields[i])
                g = owner(fields[i])
                if (!(g in groups)) { groups[g] = 1; order[++count] = g }
                vals[g] = vals[g] " " fields[i]
            }
            if (count == 0) {
                flush_pending("other")
                output("other", rewrite($0) "\n")
                block = "other"
                return
            }
            flush_pending(order[1])
            if (count == 1) output(order[1], rewrite($0) "\n")
            else for (i = 1; i <= count; i++) {
                g = order[i]
                output(g, head key vals[g] comment "\n")
            }
            block = order[count]
        }

        FNR == 1 { begin_file() }

        {
            # 不尝试重组跨行语法，防止把续行误判为独立接口配置
            if ($0 !~ /^[[:space:]]*#/ && $0 ~ /\\[[:space:]]*$/)
                fail("Line continuation requires manual handling: " FILENAME ":" FNR)

            if ($0 ~ /^[[:space:]]*(#|$)/) {
                pending = pending $0 "\n"
                next
            }

            # 主文件保持原有位置和结构，记录有效的 include 方式
            if ($1 == "source" || $1 == "source-directory") {
                if (!is_main)
                    fail("Nested source requires manual handling: " FILENAME ":" FNR)
                for (i = 2; i <= NF && $i !~ /^#/; i++) {
                    if ($1 == "source" && ($i == "/etc/network/interfaces.d/*" || $i == "interfaces.d/*"))
                        wildcard++
                    else other_source++
                }
                flush_pending("other")
                output("other", $0 "\n")
                block = "other"
                next
            }

            if ($1 == "iface") {
                if (NF < 4) fail("Unsupported iface declaration: " FILENAME ":" FNR)
                name = rename_iface($2)
                block = owner(name)
                if (block != "other") {
                    key = name SUBSEP $3
                    if (key in seen)
                        fail("Duplicate interface/address family " name " " $3 " in " seen[key] " and " FILENAME ":" FNR)
                    seen[key] = FILENAME ":" FNR
                }
                flush_pending(block)
                output(block, rewrite($0) "\n")
                next
            }

            if ($1 == "auto" || $1 ~ /^allow-/ || $1 == "no-auto-down" || $1 == "no-scripts") {
                if (is_main) {
                    flush_pending("other")
                    output("other", rewrite($0) "\n")
                    block = "other"
                } else activation($0)
                next
            }

            if ($1 == "mapping") {
                # mapping 可使用通配符和外部脚本，不能安全按普通 iface 块归类
                fail("mapping requires manual handling: " FILENAME ":" FNR)
            }

            # 普通配置参数属于当前 iface 块：IP、网关、VLAN、路由等
            flush_pending(block)
            output(block, rewrite($0) "\n")
        }

        END {
            if (failed) exit 1
            finish_file()
            # 归类后文件名可能变化，必须确保主文件能加载新文件且不会重复加载
            if ((merged["Wan"] || merged["Lan"]) && (wildcard != 1 || other_source)) {
                print "Error: Consolidation requires one source /etc/network/interfaces.d/* (no other include directives)." > "/dev/stderr"
                exit 1
            }
            for (file in moved) print file > (stage "/moved")
        }
    ' "$@"
}

# 比较原文件与暂存结果；先生成完整变更计划，再修改正式配置
# 子 Shell 的 EXIT trap 负责清理临时文件，不在网络目录留下永久备份
write_debian_rules() (
    local rule_file="/usr/lib/udev/rules.d/73-special-net-names.rules"
    local interfaces_file="/etc/network/interfaces"
    local interfaces_dir="/etc/network/interfaces.d"
    local stage file filename target residual group i j backup keep_stage=0
    local -a files=() paths=() outputs=() applied=()

    # 避免已占用标准名称的异常映射导致接口互换或重复定义
    if [[ "$wan_if" == Lan || "$lan_if" == Wan ]]; then
        echo "Error: Wan/Lan names are reversed; manual handling required."
        return 1
    fi

    stage=$(mktemp -d "${interfaces_file%/*}/.changeCard.XXXXXX") || return 1
    trap 'if [ "$keep_stage" -eq 0 ]; then rm -rf -- "$stage"; fi' EXIT
    mkdir -p "$stage/remaining" "$stage/merged" "$stage/original" "$stage/install" || return 1

    # 不跟随符号链接；避免修改到本脚本处理范围以外的配置文件
    if [ -L "$interfaces_file" ] || [ -L "$interfaces_dir" ]; then
        echo "Error: Symbolic link requires manual handling: $interfaces_file or $interfaces_dir"
        return 1
    fi
    if [ -f "$interfaces_file" ]; then
        files+=("$interfaces_file")
    elif [ -e "$interfaces_file" ]; then
        echo "Error: Not a regular file: $interfaces_file"
        return 1
    fi

    # 与 source interfaces.d/* 对应，仅处理直接子文件
    for file in "$interfaces_dir"/*; do
        [ -e "$file" ] || [ -L "$file" ] || continue
        if [ -L "$file" ] || [ ! -f "$file" ]; then
            echo "Error: Unsupported entry requires manual handling: $file"
            return 1
        fi
        filename="${file##*/}"
        case "$filename" in
            *.bak|*.bak.*|*.dpkg-*|*.old|*.orig|*~)
                # wildcard source 也可能读到这些文件，不静默忽略
                echo "Error: Historical configuration in interfaces.d: $file"
                return 1
                ;;
        esac
        files+=("$file")
    done

    # 先解析、检查重复 iface 和 include；此阶段不会写正式网络文件或 udev 规则
    if [ "${#files[@]}" -gt 0 ]; then
        stage_debian_interfaces "$stage" "$interfaces_file" "${files[@]}" || return 1
    fi

    # 普通文件中只保留非目标配置；完全迁移的文件在最后删除
    for file in "${files[@]}"; do
        if [ "$file" = "$interfaces_file" ]; then
            residual="$stage/main"
        else
            filename="${file##*/}"
            residual="$stage/remaining/$filename"
            # Wan/Lan 目标文件的残留非目标内容不能被静默覆盖
            if [[ "$filename" == Wan || "$filename" == Lan ]] && [ -s "$stage/merged/$filename" ]; then
                if [ -s "$residual" ]; then
                    if grep -Eq '^[[:space:]]*[^#[:space:]]' "$residual"; then
                        echo "Error: Unrelated configuration in target file: $file"
                        return 1
                    fi
                    # 纯注释或空白保留在目标文件中
                    cat "$residual" "$stage/merged/$filename" > "$stage/merged/$filename.with-comments" || return 1
                    mv -f -- "$stage/merged/$filename.with-comments" "$stage/merged/$filename" || return 1
                fi
                continue
            fi
        fi
        if [ -f "$residual" ]; then
            if ! cmp -s -- "$file" "$residual"; then
                paths+=("$file"); outputs+=("$residual")
            fi
        elif [ -f "$stage/moved" ] && grep -Fxq -- "$file" "$stage/moved"; then
            paths+=("$file"); outputs+=("")
        fi
    done

    # Wan/Lan 内容已经在暂存目录完整生成，不创建缺少配置的接口文件
    for group in Wan Lan; do
        [ -s "$stage/merged/$group" ] || continue
        target="$interfaces_dir/$group"
        if ! cmp -s -- "$target" "$stage/merged/$group"; then
            paths+=("$target"); outputs+=("$stage/merged/$group")
        fi
    done

    # 先保留原文件的临时副本，并为所有变更生成待安装文件
    # 临时副本仅用于执行失败时回滚，成功后自动清理
    for i in "${!paths[@]}"; do
        file="${paths[$i]}"
        if [ -e "$file" ]; then
            cp -a -- "$file" "$stage/original/$i" || return 1
        fi
        if [ -n "${outputs[$i]}" ]; then
            if [ -f "$file" ]; then
                cp -a -- "$file" "$stage/install/$i" || return 1
            else
                # 新合并文件仅 root 可读，避免扩大原配置的读取权限
                install -m 0600 /dev/null "$stage/install/$i" || return 1
            fi
            cat "${outputs[$i]}" > "$stage/install/$i" || return 1
        fi
    done

    # 暂存 udev 规则，仍沿用原脚本的备份方式
    if [ -L "$rule_file" ] || { [ -e "$rule_file" ] && [ ! -f "$rule_file" ]; }; then
        echo "Error: Unsupported udev rule file: $rule_file"
        return 1
    fi
    if [ -f "$rule_file" ]; then
        cp -a -- "$rule_file" "$stage/rule.original" || return 1
        cp -a -- "$rule_file" "${rule_file}.bak.${BACKUP_TAG}" || return 1
        cp -a -- "$rule_file" "$stage/rule.new" || return 1
    else
        install -m 0644 /dev/null "$stage/rule.new" || return 1
    fi
    cat > "$stage/rule.new" <<RULE_EOF
ACTION=="add", SUBSYSTEM=="net", DRIVERS=="?*", ATTR{type}=="1", ATTR{address}=="$wan_mac", NAME="Wan"
ACTION=="add", SUBSYSTEM=="net", DRIVERS=="?*", ATTR{type}=="1", ATTR{address}=="$lan_mac", NAME="Lan"
RULE_EOF
    [ "$?" -eq 0 ] || return 1

    # 提交失败时恢复本次已经修改的文件；若回滚失败保留临时副本供人工恢复
    rollback_debian() {
        local k p failed=0
        for ((k=${#applied[@]}-1; k>=0; k--)); do
            p="${applied[$k]}"
            if [ -f "$stage/original/$p" ]; then
                cp -a -- "$stage/original/$p" "${paths[$p]}" || failed=1
            else
                rm -f -- "${paths[$p]}" || failed=1
            fi
        done
        if [ "$failed" -ne 0 ]; then
            keep_stage=1
            echo "Error: Rollback incomplete. Recovery files retained: $stage"
        else
            echo "Error: Configuration update failed; network files restored."
        fi
        return 1
    }

    # 先安装所有新配置，再删除迁移完成的旧文件
    for i in "${!paths[@]}"; do
        [ -n "${outputs[$i]}" ] || continue
        applied+=("$i")
        if ! mv -fT -- "$stage/install/$i" "${paths[$i]}"; then
            rollback_debian
            return 1
        fi
    done
    for i in "${!paths[@]}"; do
        [ -z "${outputs[$i]}" ] || continue
        applied+=("$i")
        if ! rm -f -- "${paths[$i]}"; then
            rollback_debian
            return 1
        fi
    done

    # 规则最后提交，避免配置解析失败时提前修改命名规则
    if ! mv -fT -- "$stage/rule.new" "$rule_file"; then
        if [ -f "$stage/rule.original" ]; then
            cp -a -- "$stage/rule.original" "$rule_file" || keep_stage=1
        else
            rm -f -- "$rule_file" || keep_stage=1
        fi
        rollback_debian
        [ "$keep_stage" -eq 0 ] || echo "Recovery files retained: $stage"
        return 1
    fi

    for i in "${!paths[@]}"; do
        if [ -n "${outputs[$i]}" ]; then
            echo "Debian network configuration ready: ${paths[$i]}"
        else
            echo "Merged configuration removed: ${paths[$i]}"
        fi
    done
    echo "Already written into Debian udev rules: $rule_file"
    return 0
)

########################################
# 分支执行
########################################

case "$OS_ID" in
    centos|rhel|rocky|almalinux)
        write_rhel_rules
        rename_ifcfg_rhel "$wan_if" "Wan"
        rename_ifcfg_rhel "$lan_if" "Lan"
        udevadm control --reload-rules
        ;;
    debian|ubuntu)
        write_debian_rules || exit 1
        udevadm control --reload-rules || exit 1
        ;;
    *)
        echo "Unsupported system types: $OS_ID"
        exit 1
        ;;
esac

########################################

echo
echo "============== Processing complete =============="
echo "Wan: $wan_if -> Wan"
echo "Lan: $lan_if -> Lan"
echo
echo "Please restart your system for the changes to take effect ! ! !"
