#!/usr/bin/env python3
# -*- coding: utf-8 -*-
# 版本 1.1：新增系统盘 SWAP 启用状态和 32G 容量检查。
"""
check_physical.py
功能：在 Ansible 控制端读取 *-system.txt，检查单台设备并汇总同批设备的规格和状态。
      从同批报告的内网地址核对应测的 Ping 方向，按实测组合列出硬件规格。
环境：Python 3.6 及以上，仅依赖标准库，无需 pip 安装。
用法：在项目根目录运行 python3 script/check_physical.py
      或 python3 check_physical.py --system-dir ./remote_host/system
      指定功耗、温度偏差可用 --power-delta-w 50 --temp-delta-c 10（示例值）。

标准库：argparse 处理参数，ipaddress 解析地址，math 校验阈值，
        re 解析文本，sys 处理终端输出，collections 用于分组和计数，
        decimal 统一容量单位，pathlib 读取巡检文件，textwrap 排版设备列表，
        unicodedata 计算网卡字段的终端显示宽度。
"""

import argparse
import ipaddress
import math
import re
import sys
import textwrap
import unicodedata
from collections import Counter, defaultdict, namedtuple
from decimal import Decimal
from pathlib import Path

DEFAULT_DIR = Path("remote_host/system")
EXPECTED_SWAP_SIZE = "32G"
SUFFIX = "-system.txt"
ANSI = re.compile(r"\x1b\[[0-?]*[ -/]*[@-~]")
SEPARATOR = re.compile(r"-{10,}")
NUMBER = r"[+-]?\d+(?:\.\d+)?"
PRIVATE_V4 = tuple(ipaddress.ip_network(item) for item in
                   ("10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16"))
SECTIONS = {
    "当前系统资源使用情况": "header",
    "CPU核心": "cpu", "CPU 核心": "cpu",
    "内存容量": "memory", "系统盘及分区": "root", "系统盘": "root",
    "检查分区": "proclog", "硬盘类型及数据盘使用情况": "disk",
    "硬盘类型": "disk", "硬盘类型及容量": "disk",
    "硬盘规格": "disk", "硬盘信息": "disk", "硬盘容量": "disk",
    "网卡接口信息": "network", "对应网卡信息": "ports", "IP连通性": "ping",
    "功耗及限制": "power", "CPU温度": "temperature",
    "风扇信息": "fans", "电源模块": "psu",
}
PORT_FIELDS = ("链路", "速率", "双工", "自动协商", "介质", "MTU")
PORT_LABELS = {"成员数": "成  员  数", "模式": "模      式", "链路": "链      路",
               "速率": "速      率", "双工": "双      工", "自动协商": "自动  协商",
               "介质": "介      质"}
PUBLIC_LINES = {"CMN", "CNC", "TEL", "HK", "BGP", "CBN", "CER", "CRC",
                "CTM", "GWB", "ALI", "TCN", "CSN", "WMH", "ZEN", "AWS"}
WAN_VLANS = {"100": "CMN", "101": "CNC", "102": "TEL"}
NETWORK_TYPES = (("公网 IPv4", 4, "公网"), ("公网 IPv6", 6, "公网"), ("内网 IPv4", 4, "内网"))
Mount = namedtuple("Mount", "path device location")
Temperature = namedtuple("Temperature", "label value state source detail")
Fan = namedtuple("Fan", "label reading state")
Supply = namedtuple("Supply", "label installed ac")
BlockDevice = namedtuple("BlockDevice", "name size kind mount")
LanEndpoint = namedtuple("LanEndpoint", "host interface address network vlan")


def field(line, label):
    """读取一个完整字段，兼容半角和全角冒号。"""
    match = re.match(r"^" + re.escape(label) + r"\s*[:：]\s*(.*)$", line)
    return match[1].strip() if match else None


def split_sections(text):
    """用标题和下一行分隔线识别区块，保留空区块用于识别采集失败。"""
    lines = ANSI.sub("", text).splitlines()
    sections = {}
    active = None
    for index, raw in enumerate(lines):
        line = raw.strip()
        if (line.endswith((":", "：")) and index + 1 < len(lines)
                and SEPARATOR.fullmatch(lines[index + 1].strip())):
            active = SECTIONS.get(line[:-1].strip())
            if active is not None:
                sections.setdefault(active, [])
            continue
        if active is not None and line and not SEPARATOR.fullmatch(line):
            sections[active].append(line)
    return sections


def parse_address(value):
    """将地址或 CIDR 转成可比较的地址对象。"""
    try:
        return ipaddress.ip_address(value.split("/", 1)[0].split("%", 1)[0])
    except ValueError:
        return None


def address_role(address):
    """将业务地址划为公网或 RFC1918 内网，排除链路本地等地址。"""
    if address is None:
        return None
    if address.version == 4 and any(address in prefix for prefix in PRIVATE_V4):
        return "内网"
    if (address.is_global and not address.is_multicast and not address.is_link_local
            and not address.is_loopback and not address.is_reserved
            and getattr(address, "ipv4_mapped", None) is None):
        return "公网"
    return None


def split_columns(line):
    """采集端表格使用至少两个空格分列，保留字段内部空格。"""
    return re.split(r"\s{2,}", line)


def normalize_size(value, binary=False):
    """统一容量比较单位，支持旧 free 输出的 G 和新版 Gi。"""
    match = re.fullmatch(r"(\d+(?:\.\d+)?)\s*([KMGTPE]?)(?:i)?(?:B)?",
                         value, re.IGNORECASE)
    if not match:
        return None
    prefix = match[2].upper()
    exponent = "BKMGTPE".index(prefix) if prefix else 0
    return Decimal(match[1]) * (1024 if binary else 1000) ** exponent


def read_cpu_memory(report):
    """CPU、超线程、系统可用总内存和已安装 DIMM 分别读取。"""
    for line in report.sections.get("cpu", []):
        cores = field(line, "CPU(s)")
        if cores and cores.isdigit():
            report.cpu = int(cores)
        smt = field(line, "超线程")
        if smt:
            report.smt = smt
    for line in report.sections.get("memory", []):
        size = field(line, "Mem")
        if size and normalize_size(size, binary=True) is not None:
            report.memory = size
        columns = split_columns(line)
        if len(columns) >= 4 and re.fullmatch(r"\d+(?:\.\d+)?\s+[KMGTPE]i?B",
                                              columns[1], re.IGNORECASE):
            report.dimms.append(tuple(columns[:4]))


def read_block_rows(lines):
    """按 lsblk 表格提取设备和挂载点，跳过普通文字或 /dev 提示行。"""
    for line in lines:
        row = re.match(r"^[|\\`├└─│ -]*(/dev/\S+)\s+(\S+)\s+(.*)$", line)
        if not row or normalize_size(row[2]) is None:
            continue
        parts = row[3].split()
        if not parts:
            continue
        mount = parts.pop() if parts[-1].startswith(("/", "[")) else ""
        if parts and parts[-1] in {"disk", "part", "lvm", "crypt", "mpath", "linear",
                                   "rom", "loop", "dm", "md", "raid0", "raid1",
                                   "raid4", "raid5", "raid6", "raid10"}:
            yield BlockDevice(row[1], row[2], parts[-1], mount)


def check_swap(report, system):
    """按系统盘表中的设备逐个核对 SWAP，类型为 swap 不等于已经启用。"""
    devices = {}
    incomplete = False
    for line in system:
        if not re.search(r"\s(?:swap|\[SWAP\])(?:\s|$)", line, re.IGNORECASE):
            continue
        # 同一逻辑卷可能出现在多个底层系统盘下，只检查一次。
        row = next(read_block_rows([line]), None)
        if row is None:
            incomplete = True
            continue
        devices[row.name] = row

    report.swap_details = []
    report.swap_issues = []
    expected = normalize_size(EXPECTED_SWAP_SIZE)
    for row in devices.values():
        active = row.mount == "[SWAP]"
        state = "已启用 [SWAP]" if active else "未启用"
        report.swap_details.append("{}  {}  {}".format(row.name, row.size, state))
        if not active:
            report.swap_issues.append("{} 未启用，未见 [SWAP] 标记".format(row.name))
        if normalize_size(row.size) != expected:
            report.swap_issues.append("{} 容量不符，实际 {}，要求 {}".format(
                row.name, row.size, EXPECTED_SWAP_SIZE))

    # 只有能看到根挂载点时，才把缺少 SWAP 记录判为异常。
    if not devices and not incomplete and any(row.mount == "/" for row in report.root_rows):
        report.swap_issues.append("系统盘分区表中未发现 SWAP，要求启用 {} SWAP".format(EXPECTED_SWAP_SIZE))
    if report.swap_issues:
        report.swap_status = "异常"
    elif incomplete or not devices:
        report.swap_status = None
    else:
        report.swap_status = "已启用且容量为 " + EXPECTED_SWAP_SIZE


def read_storage(report):
    """读取系统盘、proclog 明细、整盘分类和排除系统盘的数据盘总览。"""
    system = report.sections.get("root", [])
    for line in system:
        device = field(line, "系统盘")
        if device is None and re.fullmatch(r"/dev/\S+", line):
            device = line
        if device and device.startswith("/dev/"):
            report.root_disks.append(device)
    report.root_rows = list(read_block_rows(system))
    check_swap(report, system)

    section = report.sections.get("proclog", [])
    mounts = {}
    current = None
    for line in section:
        path = field(line, "挂载路径")
        if path and path.startswith("/"):
            current = path.rstrip("/") or "/"
            mounts[current] = ["", ""]
        if current:
            for index, label in enumerate(("挂载设备", "所在位置")):
                value = field(line, label)
                if value:
                    mounts[current][index] = value
        old = re.search(r"值与\s*/data/proclog\s*不一致\s*[:：]\s*(/\S+)", line)
        if old:
            mounts.setdefault(old[1].rstrip("/"), ["", ""])
        if re.search(r"/data/proclog\s+默认名称正确", line):
            mounts.setdefault("/data/proclog", ["", ""])
    report.mounts = [Mount(path, *values) for path, values in mounts.items()]
    report.mount_absent = any(line.startswith("无法找到 /data/proclog") for line in section)

    lines = report.sections.get("disk", [])
    category = None
    area = None
    overview = []
    details = []
    if lines:
        for line in lines:
            if line.startswith("【数据盘总览"):
                area = "overview"
            elif line.startswith("【注意：以下数据盘"):
                area = "details"
            elif area == "overview":
                overview.append(line)
            elif area == "details":
                details.append(line)
            elif line.startswith(("硬盘汇总", "无法", "未发现", "【")):
                category = None
            else:
                size = re.fullmatch(r"(\d+(?:\.\d+)?\s*[A-Za-z]+)\s*×\s*(\d+)\s*块", line)
                legacy = re.fullmatch(r"(Nvme|机械)\s+(\d+(?:\.\d+)?[A-Za-z]+)(?:硬盘)?[:：]\s*(\d+)块", line, re.IGNORECASE)
                if size and category:
                    capacity = normalize_size(size[1])
                    if capacity is not None:
                        report.disk_specs[(category, capacity)] += int(size[2])
                elif legacy:
                    capacity = normalize_size(legacy[2])
                    if capacity is not None:
                        kind = "NVMe" if legacy[1].lower() == "nvme" else "HDD"
                        report.disk_specs[(kind, capacity)] += int(legacy[3])
                elif line.startswith(("NVMe", "SCSI/", "其他硬盘", "其他 HDD", "其他 SSD")):
                    category = line.replace("SCSI/SATA/SAS HDD", "HDD").replace("SCSI/SATA/SAS SSD", "SSD")
        report.data_mounts = list(read_block_rows(details))
        report.data_used = bool(details)
        disks = {row.name: row.size for row in read_block_rows(overview) if row.kind == "disk"}
        if disks or (not overview and any(line.startswith(("未发现系统盘以外", "未发现可统计的硬盘")) for line in lines)):
            report.data_disks = disks
        if any(re.search(r"无法读取 .+ 的整盘信息", line) for line in lines):
            report.partial_data = True


class Interface:
    """业务接口地址及其承载接口，保留 CIDR 用于现场核查。"""

    def __init__(self, name):
        self.name = name
        self.addresses = []
        self.parent = None

    def roles(self):
        """根据实际地址形成角色集合。"""
        return {role for _, address in self.addresses for role in [address_role(address)] if role}


class PortGroup:
    """一组物理口、一个 bond 或无法解析底层的业务接口。"""

    def __init__(self, name, kind):
        self.name = name
        self.kind = kind
        self.mode = None
        self.interfaces = []
        self.ports = {}
        self.roles = ()

    def label(self):
        """为网卡差异输出关联的业务角色和 bond/物理口层级。"""
        return "/".join(self.roles) + " " + self.kind_title()

    def kind_title(self):
        """统一显示网卡类型名称。"""
        return "Bond" if self.kind == "bond" else self.kind


def named_role(name):
    """使用已知接口命名辅助识别尚未配置地址的业务角色。"""
    if re.fullmatch(r"lan(?:\.\d+)?|wan\.99", name, re.IGNORECASE):
        return "内网"
    if re.fullmatch(r"wan(?:\.\d+)?", name, re.IGNORECASE) or name.upper() in PUBLIC_LINES | {"HKT"}:
        return "公网"
    return None


def line_name(name, role):
    """保留线路身份，合并现场已有的运营商接口别名。"""
    if role == "公网":
        vlan = re.fullmatch(r"wan\.(\d+)", name, re.IGNORECASE)
        if vlan and vlan[1] in WAN_VLANS:
            return WAN_VLANS[vlan[1]]
        if name.upper() == "HKT":
            return "HK"
        if name.upper() in PUBLIC_LINES:
            return name.upper()
    return name


def line_roles(interface):
    """实际地址优先，命名只用于辅助没有可识别地址的接口。"""
    fallback = named_role(interface.name)
    return interface.roles() or ({fallback} if fallback else set())


def read_network(report):
    """按接口读地址，按物理口和 bond 成员分别读网卡参数。"""
    block = report.sections.get("network", [])
    current = None
    report.network_complete = any(line.startswith("未发现已启用") for line in block)
    address_error = False
    for line in block:
        name = field(line, "接口") or field(line, "网卡")
        if name:
            current = report.interfaces.setdefault(name, Interface(name))
        match = re.match(r"^IPv[46]\s*地址\s*[:：]\s*(\S+)", line)
        if match:
            address = parse_address(match[1])
            if current is not None and address is not None:
                current.addresses.append((match[1], address))
            elif address is None and match[1] not in {"无", "—", "-"}:
                address_error = True
        if line.startswith("无法读取"):
            address_error = True
        parent = field(line, "承载接口")
        if current is not None and parent:
            current.parent = parent
    if any(interface.addresses for interface in report.interfaces.values()):
        report.network_complete = not address_error

    group = None
    port_details = {}
    for line in report.sections.get("ports", []):
        bond, physical, virtual = (field(line, key) for key in ("Bond", "网卡", "接口"))
        if bond or physical or virtual:
            group = PortGroup(bond or physical or virtual,
                              "bond" if bond else "物理口" if physical else "虚拟接口")
            report.port_groups.append(group)
            if physical:
                group.ports[physical] = port_details.setdefault(physical, {})
            continue
        if group is None:
            continue
        associations = field(line, "关联接口")
        mode = field(line, "模式")
        if associations:
            group.interfaces = re.split(r"[、,，]\s*", associations)
        if mode and mode != "未知":
            group.mode = mode
        if group.kind == "物理口":
            for segment in line.split(" | "):
                for label in PORT_FIELDS:
                    value = field(segment, label)
                    if value is not None:
                        group.ports[group.name][label] = value
        if group.kind == "bond":
            columns = split_columns(line)
            if (len(columns) == 7 and columns[1] in {"已连接", "未连接", "未知"}
                    and columns[0] != "网卡"):
                values = port_details.setdefault(columns[0], {})
                values.update(zip(PORT_FIELDS, columns[1:]))
                group.ports[columns[0]] = values
            alias = re.fullmatch(r"(\S+?)[:：]物理口详情见上。", line)
            if alias:
                group.ports[alias[1]] = port_details.setdefault(alias[1], {})
    for group in report.port_groups:
        roles = set()
        for name in group.interfaces or [group.name]:
            interface = report.interfaces.get(name)
            role = named_role(name)
            if interface is not None and line_roles(interface):
                roles.update(line_roles(interface))
            elif role:
                roles.add(role)
        group.roles = tuple(sorted(roles or {"角色未知"}))


def read_sensors(report):
    """保留传感器原始状态和来源，数值、安装和输入掉电各自解析。"""
    power = report.sections.get("power", [])
    for line in power:
        value = field(line, "整机当前功耗")
        if value:
            report.power_reading = value
            match = re.fullmatch("(" + NUMBER + r")\s*W(?:atts)?", value, re.IGNORECASE)
            if match:
                report.watts = float(match[1])
        if line.startswith(("数据来源:", "功耗传感器:", "整机配置的功耗上限:",
                            "整机 DCMI 限制状态:", "整机功耗限制:",
                            "CPU / 平台功耗限制", "功耗域:")) or re.match(r"[^:]+:\s*\d+.*\sW", line):
            if not line.startswith("整机当前功耗"):
                report.power_details.append(line)

    temperature_lines = report.sections.get("temperature", [])
    thresholds = {}
    for line in temperature_lines:
        match = re.fullmatch(r"(CPU\d+)\s*[:：]\s*(.+)", line)
        if match:
            thresholds[match[1]] = match[2]
    for line in temperature_lines:
        if field(line, "CPU数量") is not None:
            report.socket_count = field(line, "CPU数量")
        columns = split_columns(line)
        if len(columns) >= 4 and columns[0] not in {"CPU", "传感器"}:
            label, reading, state, source = columns[:4]
            match = re.fullmatch("(" + NUMBER + r")\s*°C", reading)
            if match or re.fullmatch(r"CPU\d+", label):
                detail = thresholds.get(label, "")
                report.temperatures.append(Temperature(label, float(match[1]) if match else None,
                                                       state, source, detail))

    for line in report.sections.get("fans", []):
        source = field(line, "数据来源")
        if source:
            report.fan_source = source
        match = re.fullmatch(r"(.+?)\s*[:：]\s*(.*?)\s*\|\s*状态\s*[:：]\s*(.+)", line)
        if match:
            report.fans.append(Fan(*match.groups()))

    for line in report.sections.get("psu", []):
        columns = split_columns(line)
        if len(columns) == 3 and re.fullmatch(r"PSU\d+", columns[0], re.IGNORECASE):
            report.supplies.append(Supply(*columns))


class Ping:
    """一次 Ping 及其上下文。IPv4 公网检查只绑定接口。"""

    def __init__(self, interface, source, target, kind):
        self.interface = interface
        self.source = source
        self.target = target
        self.kind = kind
        self.loss = None

    def endpoint(self):
        """展示可从原始文本确认的发送接口和源地址。"""
        source = (str(self.source) if self.source is not None and self.kind != "公网 IPv4" else "")
        return " ".join(filter(None, (self.interface, source))) or "来源未知"


def read_pings(report):
    """读取有向探测结果和扫描范围，保留无统计及扫描不完整的证据。"""
    interface = ""
    source = None
    scan = None
    pending = None
    for line in report.sections.get("ping", []):
        name = field(line, "网卡") or field(line, "接口")
        src4 = field(line, "IPv4地址") or field(line, "IPv4 地址")
        src6 = field(line, "IPv6地址") or field(line, "IPv6 地址")
        if name or src4 or src6:
            if name:
                interface = name
                source = None
            else:
                source = parse_address(src4 or src6)
            pending = scan = None
            continue
        prefix = field(line, "内网网段")
        if prefix:
            try:
                scan = [interface, source, ipaddress.IPv4Network(prefix, strict=False), "已扫描"]
                report.scans.append(scan)
            except ValueError:
                scan = None
        if scan is not None:
            for token, state in (("超时", "扫描超时"), ("未正常完成", "扫描失败"),
                                 ("未发现存活 IP", "未发现存活 IP")):
                if token in line and scan[3] not in {"扫描超时", "扫描失败"}:
                    scan[3] = state
            if line.startswith("复用本接口"):
                previous = next((item for item in reversed(report.scans[:-1])
                                 if item[0] == scan[0] and item[2] == scan[2]), None)
                if previous:
                    scan[3] = previous[3]
        announced = re.fullmatch(r"Ping\s*(?:[:：]\s*)?(.+?)\.{3}", line, re.IGNORECASE)
        stats = re.fullmatch(r"---\s*(\S+)\s+ping statistics\s*---", line, re.IGNORECASE)
        if announced or stats:
            target = parse_address((announced or stats)[1].strip())
            if target is None:
                pending = None
                continue
            if stats and pending is not None and pending.target == target and pending.loss is None:
                continue
            if target.version == 6:
                kind = "公网 IPv6"
            elif scan is not None or address_role(target) == "内网":
                kind = "内网 IPv4"
            else:
                kind = "公网 IPv4"
            pending = Ping(interface, source, target, kind)
            report.pings.append(pending)
            continue
        loss = re.search(r"(\d+(?:\.\d+)?)\s*%\s*(?:packet loss|丢包)", line, re.IGNORECASE)
        if loss and pending is not None and 0 <= float(loss[1]) <= 100:
            pending.loss = float(loss[1])
            pending = None


class Report:
    """一台设备的巡检记录，供逐台输出和批量比较共同使用。"""

    def __init__(self, host, content):
        self.host = host
        self.sections = split_sections(content)
        self.cpu = self.smt = self.memory = None
        self.dimms = []
        self.root_disks = []
        self.root_rows = []
        self.mounts = []
        self.mount_absent = False
        self.disk_specs = Counter()
        self.data_disks = None
        self.partial_data = self.data_used = False
        self.data_mounts = []
        self.interfaces = {}
        self.port_groups = []
        self.network_complete = False
        self.pings = []
        self.scans = []
        self.watts = self.power_reading = self.socket_count = None
        self.power_details = []
        self.temperatures = []
        self.fan_source = None
        self.fans = []
        self.supplies = []
        read_cpu_memory(self)
        read_storage(self)
        read_network(self)
        read_sensors(self)
        read_pings(self)

    def has_address(self, version, role):
        """有地址、确认缺少、采集证据不足，用三种状态表示。"""
        if any(address.version == version and address_role(address) == role
               for interface in self.interfaces.values() for _, address in interface.addresses):
            return True
        return False if self.network_complete else None

    def supply_count(self):
        """有明确未装槽位才确认单电源，单条 Presence 只算确认了一个。"""
        installed = sum(supply.installed == "已安装" for supply in self.supplies)
        absent = sum(supply.installed == "未安装" for supply in self.supplies)
        if any(supply.installed not in {"已安装", "未安装"} for supply in self.supplies):
            return None
        if installed >= 2 or absent:
            return installed
        return None


class Output:
    """为异常和规格差异提供红色输出，保留纯文本标记。"""

    def __init__(self, color):
        self.color = color

    def warning(self, host, message):
        """打印可定位到设备的异常。"""
        self.red("异常  {}  {}".format(host, message))

    def red(self, line):
        """仅在启用颜色的终端为整行着色。"""
        print("\033[31m" + line + "\033[0m" if self.color else line)


def installed_fans(report):
    """返回有安装证据的风扇，未安装槽位及无效读数另行保留。"""
    return [fan for fan in report.fans if fan.state != "未安装"
            and (re.fullmatch(NUMBER + r"\s*RPM", fan.reading, re.IGNORECASE)
                 or fan.state in {"正常", "阈值内"}
                 or sensor_alarm(fan.state) and "读数无效" not in fan.state)]


def fan_count(report):
    """存在未知槽位或无效读数时，只展示已确认数量，避免误报缺风扇。"""
    confirmed = installed_fans(report)
    if report.fans and all(fan.state == "未安装" or fan in confirmed for fan in report.fans):
        return len(confirmed)
    return None


def sensor_alarm(state):
    """识别明确告警状态，排除采集端表示缺少阈值或未报告告警的文字。"""
    return bool(re.search(r"告警|故障|非可恢复", state) and "未报告告警" not in state)


def mount_check(report, allowed):
    """判断可接受挂载路径，系统盘和非系统盘都可作为来源。"""
    actual = {mount.path: mount for mount in report.mounts}
    for row in report.root_rows + report.data_mounts:
        if row.mount in allowed and row.mount not in actual:
            location = "系统盘" if row in report.root_rows else "非系统盘"
            actual[row.mount] = Mount(row.mount, row.name, location)
    matches = [actual[path] for path in allowed if path in actual]
    if matches:
        return matches, None
    if actual:
        return [], "挂载路径不符，实际为 {}，允许 {}".format("、".join(sorted(actual)), "、".join(allowed))
    if report.mount_absent and len(allowed) == 1 and allowed[0] == "/data/proclog":
        return [], "未找到 /data/proclog 挂载"
    return [], None


def storage_text(report, allowed):
    """用于单机展示，保留设备名、容量和挂载位置。"""
    if report.root_disks:
        print("  系统盘  " + "、".join(report.root_disks))
        mounts = ["{} {}".format(row.mount, row.name) for row in report.root_rows if row.mount]
        if mounts:
            print("  系统盘挂载  " + "，".join(dict.fromkeys(mounts)))
    else:
        print("  系统盘  未采集或无法确认")
    for detail in report.swap_details:
        print("  SWAP  " + detail)
    if report.swap_status is None:
        print("  SWAP  未采集或无法确认")
    mounts, _ = mount_check(report, allowed)
    for mount in mounts:
        print("  日志挂载  " + "  ".join(filter(None, mount)))
    if not mounts and report.mounts:
        for mount in report.mounts:
            print("  实际挂载  " + "  ".join(filter(None, mount)))
    elif not mounts and not report.mount_absent:
        print("  日志挂载  未采集或无法确认")
    if report.disk_specs:
        print("  整盘规格（含系统盘）  " + format_specs(report.disk_specs))
    if report.data_disks is None:
        print("  数据盘  未采集或无法确认")
    else:
        details = "，".join("{} {}".format(*item) for item in sorted(report.data_disks.items()))
        count = len(report.data_disks)
        print("  数据盘  {}{} 块{}".format("已确认 " if report.partial_data else "", count,
                                           "  " + details if details else ""))
    if report.data_used:
        used = ["{} {}".format(row.name, row.mount or "有分区")
                for row in report.data_mounts if row.mount or row.kind == "part"]
        if used:
            print("  数据盘已有分区或挂载  " + "，".join(used))


def show_host(report, allowed):
    """一至两台时，逐设备显示现场所需信息。"""
    print("\n[{}]".format(report.host))
    print("  逻辑 CPU  {}".format(str(report.cpu) + " 核" if report.cpu is not None else "未采集或无法确认"))
    print("  超线程  {}".format(report.smt or "未采集或无法确认"))
    print("  系统可见内存  {}".format(report.memory or "未采集或无法确认"))
    if report.dimms:
        print("  已安装 DIMM  {} 根".format(len(report.dimms)))
        for dimm in report.dimms:
            print("    " + "  ".join(dimm))
    else:
        print("  已安装 DIMM  未采集或无法确认")
    storage_text(report, allowed)
    print("  业务接口")
    if not report.interfaces:
        print("    " + ("未发现已启用且配置地址的业务接口" if report.network_complete else "未采集或无法确认"))
    for interface in report.interfaces.values():
        addresses = "，".join(value for value, _ in interface.addresses)
        parent = "  承载 " + interface.parent if interface.parent else ""
        print("    {}  {}{}".format(interface.name, addresses or "未采集到地址", parent))
    if report.port_groups:
        print("  对应网卡")
    for group in report.port_groups:
        print("    {}（{}）".format(group.kind_title(), group.name))
        print("      {}  {}".format(port_label("关联接口"), "、".join(group.interfaces) or "未知"))
        if group.kind == "bond":
            print("      {}  {}".format(port_label("成员数"), len(group.ports) or "无法确认"))
            print("      {}  {}".format(port_label("模式"), group.mode or "无法确认"))
            count = connected_members(group.ports.values())
            print("      {}  {}".format(port_label("已连接成员"),
                                        "{}/{} 个".format(*count) if count else "无法确认"))
        if not group.ports:
            print("      详细状态未采集或无法确认")
        for port, attrs in group.ports.items():
            indent = "      "
            if group.kind == "bond":
                print(indent + port)
                indent += "  "
            for attribute in PORT_FIELDS:
                print("{}{}  {}".format(indent, port_label(attribute),
                                        port_attr(attrs.get(attribute)) or "无法确认"))
    print("  整机功耗  {}".format(report.power_reading or "未采集或无法确认"))
    for line in report.power_details:
        print("    " + line)
    print("  CPU 温度{}".format("  " + report.socket_count if report.socket_count else ""))
    if not report.temperatures:
        print("    未采集或无法确认")
    for temperature in report.temperatures:
        reading = "{:g} °C".format(temperature.value) if temperature.value is not None else "未读取到"
        print("    {}  {}  {}  {}".format(temperature.label, reading, temperature.state, temperature.source))
    count = fan_count(report)
    confirmed = len(installed_fans(report))
    fans = "{} 个".format(count) if count is not None else (
        "确认 {} 个，其余未知".format(confirmed) if confirmed else "数量未确认")
    print("  风扇  " + fans)
    for fan in report.fans:
        print("    " + "  ".join(fan))
    count = report.supply_count()
    installed = sum(supply.installed == "已安装" for supply in report.supplies)
    supply_text = "{} 个".format(count) if count is not None else (
        "确认 {} 个，其余未知".format(installed) if installed else "未采集或无法确认")
    print("  电源模块  " + supply_text)
    for supply in report.supplies:
        print("    " + "  ".join(supply))


def format_size(size, binary=False):
    """以便于阅读的单位展示归一化后的容量。"""
    base = 1024 if binary else 1000
    units = ("B", "KiB", "MiB", "GiB", "TiB", "PiB", "EiB") if binary else (
        "B", "KB", "MB", "GB", "TB", "PB", "EB")
    for exponent in range(len(units) - 1, -1, -1):
        if size >= base ** exponent or exponent == 0:
            value = format(size / base ** exponent, "f")
            if "." in value:
                value = value.rstrip("0").rstrip(".")
            return value + " " + units[exponent]


def format_specs(specs, binary=False):
    """展示一组盘型/内存规格及每种规格的数量。"""
    return " + ".join("{}{} ×{}".format(kind + " " if kind else "", format_size(size, binary), count)
                      for (kind, size), count in sorted(specs.items())) or "0"


def format_mix(values, unit, binary=False):
    """展示容量构成，保留相同容量的数量。"""
    return " + ".join("{} × {} {}".format(format_size(size, binary), count, unit)
                      for size, count in values) or "0 " + unit


def compare_values(label, rows, output, format_value=str, describe=None, *, indent="  ", aligned=False):
    """比较可比的链路或传感器读数，使用明确的批内多数。"""
    known = [(report, value) for report, value in rows if value is not None]
    counts = Counter(value for _, value in known)
    if len(known) >= 3 and len(counts) > 1:
        baseline, count = counts.most_common(1)[0]
        if count * 2 > len(known):
            heading = port_label(label) if aligned else label
            print("{}{}  同批基准 {}（{}/{} 台）".format(
                indent, heading, format_value(baseline), count, len(known)))
            for report, value in known:
                if value == baseline:
                    continue
                detail = describe(report, value, baseline) if describe else ""
                suffix = "，" + detail if detail else ""
                output.warning(report.host, "{}为 {}，同批基准 {}{}".format(
                    label, format_value(value), format_value(baseline), suffix))
            unknown = [report.host for report, value in rows if value is None]
            if unknown:
                print("{}{}  无法确认（{} 台）  {}".format(indent, heading, len(unknown), "、".join(unknown)))
            return
    show_distribution(label, rows, format_value, indent, aligned=aligned)


def show_distribution(label, rows, format_value=str, indent="  ", *, output=None, aligned=False, details=None):
    """实测值分组，混合配置和未确认项按设备列明。"""
    grouped = defaultdict(list)
    unknown = []
    for report, value in rows:
        if value is None:
            unknown.append(report.host)
        else:
            grouped[value].append(report.host)
    groups = sorted(grouped.items(), key=lambda item: (-len(item[1]), format_value(item[0])))
    heading = port_label(label) if aligned else label
    details = details or {}
    if len(groups) == 1:
        value, hosts = groups[0]
        print("{}{}  {}（{} 台）".format(indent, heading, format_value(value), len(hosts)))
        for host in hosts:
            if host in details:
                print("{}  {}  {}".format(indent, host, details[host]))
    elif groups:
        print(indent + heading)
        total = sum(len(hosts) for _, hosts in groups)
        majority = groups[0][0] if len(groups[0][1]) * 2 > total else None
        for value, hosts in groups:
            different = output is not None and value != majority
            emit = output.red if different else print
            marker = "  [差异]" if different else ""
            emit("{}  {}（{} 台）{}".format(indent, format_value(value), len(hosts), marker))
            simple_hosts = [host for host in hosts if host not in details]
            for line in textwrap.wrap("、 ".join(simple_hosts), width=88,
                                      break_long_words=False, break_on_hyphens=False):
                emit(indent + "    " + line)
            for host in hosts:
                if host in details:
                    emit("{}    {}  {}".format(indent, host, details[host]))
    if unknown:
        print("{}{}  无法确认（{} 台）  {}".format(indent, heading, len(unknown), "、".join(unknown)))


def show_presence(label, reports, version, role, unavailable, output):
    """地址按设备汇总，整批没有的可选网络只提示一次。"""
    states = [(report, report.has_address(version, role)) for report in reports]
    configured = sum(value is True for _, value in states)
    missing = [report for report, value in states if value is False]
    unknown = [report.host for report, value in states if value is None] + unavailable
    if not configured and not unknown:
        print("  {}  本批未配置".format(label))
        return

    counts = ((configured, "已配置 {} 台"), (len(missing), "未配置 {} 台"),
              (len(unknown), "无法确认 {} 台"))
    print("  {}  {}".format(label, "，".join(phrase.format(count) for count, phrase in counts if count)))
    if unknown:
        print("    无法确认  " + "、".join(unknown))
    valid = configured + len(missing)
    expected = valid >= 3 and (configured > 0 if version == 6 else configured * 2 > valid)
    if missing and expected:
        for report in missing:
            aliases = [name for name in report.interfaces if named_role(name) == "内网"] if role == "内网" else []
            detail = "，关联接口 " + "、".join(aliases) if aliases else ""
            output.warning(report.host, "未配置 " + label + detail)
    elif missing and configured:
        print("    未配置  " + "、".join(report.host for report in missing))


def show_addresses(reports, unavailable, output):
    """按公网 IPv4、公网 IPv6、内网 IPv4 的顺序统一展示。"""
    print("\n[网卡和地址]")
    for label, version, role in NETWORK_TYPES:
        show_presence(label, reports, version, role, unavailable, output)


def port_attr(value):
    """过滤未知值并统一常见的网卡速率和介质大小写。"""
    if value is None or value.lower() in {"未知", "unknown", "-", "—", "n/a", "not reported"}:
        return None
    match = re.fullmatch(r"(\d+)\s*mb/s", value, re.IGNORECASE)
    return match[1] + " Mb/s" if match and int(match[1]) > 0 else value


def port_label(label):
    """对齐全角冒号，汉字按终端显示宽度计两列。"""
    padded = PORT_LABELS.get(label, label)
    width = sum(2 if unicodedata.east_asian_width(char) in {"W", "F"} else 1 for char in padded)
    return padded + " " * (10 - width) + "："


def connected_members(members):
    """链路状态齐全时返回已连接成员数、成员总数。"""
    states = [attrs.get("链路") for attrs in members]
    if states and all(state in {"已连接", "未连接"} for state in states):
        return states.count("已连接"), len(states)
    return None


def show_network_lines(reports, output):
    """保留每条线路的身份，即使同一物理口承载多条线路。"""
    lines = defaultdict(lambda: defaultdict(set))
    for report in reports:
        for interface in report.interfaces.values():
            for role in line_roles(interface):
                name = line_name(interface.name, role)
                lines[(role, name)][report].update(address for _, address in interface.addresses
                                                    if address_role(address) == role)
    for (role, name), peers in sorted(lines.items()):
        counts = []
        for version in (4, 6) if role == "公网" else (4,):
            counts_by_host = [sum(address.version == version for address in addresses)
                              for addresses in peers.values()]
            count_range = sorted({count for count in counts_by_host if count})
            present = sum(bool(count) for count in counts_by_host)
            if present:
                summary = "IPv{} {} 台".format(version, present)
                if len(count_range) > 1:
                    summary += "（每台 {}～{} 个）".format(count_range[0], count_range[-1])
                elif count_range[0] > 1:
                    summary += "（每台 {} 个）".format(count_range[0])
                counts.append(summary)
        detail = "，".join(counts) if counts else "地址未确认"
        print("  {}线路 {}  {}（{} 台有此接口）".format(role, name, detail, len(peers)))
        if role == "公网" and len(peers) >= 3 and any(address.version == 6 for addresses in peers.values()
                                                      for address in addresses):
            for report, addresses in peers.items():
                if (report.network_complete and report.has_address(6, "公网") is True
                        and all(address.version != 6 for address in addresses)):
                    output.warning(report.host, "公网线路 {} 未配置 IPv6".format(name))


def show_batch_ports(reports, output):
    """一个承载口只输出一次，按相同的业务线路组合比较。"""
    show_network_lines(reports, output)
    grouped = defaultdict(lambda: defaultdict(list))
    for report in reports:
        for group in report.port_groups:
            lines = set()
            for name in group.interfaces or [group.name]:
                interface = report.interfaces.get(name)
                if interface:
                    lines.update((role, line_name(name, role)) for role in line_roles(interface))
            if not lines:
                lines = {(role, line_name(group.name, role)) for role in group.roles}
            title = " / ".join("{} {}".format(*line) for line in sorted(lines))
            grouped[(title, group.kind_title())][report.host].append(group)
    if not grouped:
        print("  对应网卡  未采集或无法确认")
    for (title, kind), by_host in sorted(grouped.items()):
        label = "{}  {}".format(title, kind)
        names = sorted({group.name for groups in by_host.values() for group in groups})
        print("\n  {}（{}）".format(label, "、".join(names)))
        peers = [report for report in reports if report.host in by_host]
        if kind == "虚拟接口":
            print("    {}  底层网卡状态未采集或无法确认".format(port_label("链路")))
            continue
        if kind == "Bond":
            for attribute, getter in (("成员数", lambda group: len(group.ports) or None),
                                      ("模式", lambda group: group.mode)):
                rows = []
                for report in peers:
                    groups = by_host[report.host]
                    values = [getter(group) for group in groups]
                    rows.append((report, tuple(sorted(values)) if values and all(value is not None for value in values) else None))
                compare_values(attribute, rows, output,
                               lambda value: " / ".join(map(str, value)),
                               lambda report, current, baseline: label + " " + "、".join(
                                   group.name for group in by_host[report.host]), indent="    ", aligned=True)
            link_rows = []
            for report in peers:
                members = [attrs for group in by_host[report.host] for attrs in group.ports.values()]
                link_rows.append((report, connected_members(members)))
            show_distribution("已连接成员", link_rows, lambda pair: "{}/{} 个".format(*pair),
                              "    ", aligned=True)
        for attribute in PORT_FIELDS[1:]:
            observations = {}
            for host, groups in by_host.items():
                observations[host] = {(group.name, port): port_attr(attrs.get(attribute))
                                      for group in groups for port, attrs in group.ports.items()}
            rows = []
            for report in peers:
                values = list(observations.get(report.host, {}).values())
                sample = tuple(sorted(set(values))) if values and all(value is not None for value in values) else None
                rows.append((report, sample))

            def identify(report, actual, reference):
                """指出哪个成员或物理口出现与基准不同的参数。"""
                ports = observations[report.host]
                details = ["{} {} {}".format(group, port, value) if group != port else "{} {}".format(port, value)
                           for (group, port), value in ports.items() if value and value not in reference]
                if not details:
                    details = ["{} {}".format(port, value) for (_, port), value in ports.items() if value]
                return label + " " + "、".join(details)

            if attribute == "介质":
                details = {}
                if kind == "Bond":
                    for report, values in rows:
                        if values and len(values) > 1:
                            ports = observations[report.host]
                            details[report.host] = "、".join("{} {}".format(port, value)
                                                           for (_, port), value in ports.items())
                show_distribution(attribute, rows, " / ".join, "    ",
                                  output=output, aligned=True, details=details)
            else:
                compare_values(attribute, rows, output, " / ".join, identify, indent="    ", aligned=True)


def show_absolute_findings(report, options, output):
    """报告有直接证据的异常，适用于任何台数。"""
    host = report.host
    if report.smt and report.smt.startswith("未开启"):
        output.warning(host, "超线程" + report.smt)
    if report.root_rows and not any(row.mount == "/" for row in report.root_rows):
        output.warning(host, "系统盘报告中未找到根挂载点 /")
    for issue in report.swap_issues:
        output.warning(host, "SWAP  " + issue)
    _, issue = mount_check(report, options.proclog_paths)
    if issue:
        output.warning(host, issue)
    for group in report.port_groups:
        for port, attrs in group.ports.items():
            if attrs.get("链路") == "未连接":
                label = group.name + " 成员 " + port if group.kind == "bond" else port
                output.warning(host, "{} {} 链路未连接".format(group.label(), label))
    for temperature in report.temperatures:
        if sensor_alarm(temperature.state):
            details = "，" + temperature.detail if temperature.detail else ""
            reading = "{:g} °C".format(temperature.value) if temperature.value is not None else "读数未知"
            output.warning(host, "{} 温度 {}，{}{}".format(temperature.label, reading, temperature.state, details))
    for fan in report.fans:
        speed = re.fullmatch("(" + NUMBER + r")\s*RPM", fan.reading, re.IGNORECASE)
        if fan.state != "未安装" and (sensor_alarm(fan.state) or (speed and float(speed[1]) == 0)):
            output.warning(host, "风扇 {}  {}，状态 {}".format(fan.label, fan.reading, fan.state))
    if report.supply_count() == 0:
        output.warning(host, "电源模块未确认有已安装的电源（已报告槽位均为空）")
    for supply in report.supplies:
        if supply.installed == "已安装" and ("AC lost" in supply.ac or supply.ac.startswith("未通电")):
            output.warning(host, "{} 已安装，输入电源丢失（{}）".format(supply.label, supply.ac))


def temperature_kind(source):
    """温度只在同种传感器读数间比较，例如 Tctl 与封装温度分别处理。"""
    if source.startswith("BMC"):
        return "BMC"
    if source.startswith("控制温度"):
        return "控制温度"
    if source.startswith("最高核心"):
        return "最高核心"
    if source.startswith("最高CCD"):
        return "最高 CCD"
    return source.split(" / ", 1)[0]


def show_samples(label, samples, threshold, unit, output):
    """功耗和温度只在有效样本达到三份后使用其余设备的均值。"""
    if not samples:
        print("  {}  未采集或无法确认".format(label))
        return
    values = [value for _, value in samples]
    detail = "，批内均值 {:g} {}".format(round(sum(values) / len(values), 2), unit)
    print("  {}  {} 台，{:g}～{:g} {}{}".format(label, len(values), min(values), max(values), unit, detail))
    if len(values) < 3 or threshold is None:
        print("    " + ("有效样本不足 3 台" if len(values) < 3 else "未设置偏差阈值") + "，展示实测值")
        for report, reading in samples:
            print("    {}  {:g} {}".format(report.host, reading, unit))
        return
    total = sum(values)
    for report, reading in samples:
        average = (total - reading) / (len(values) - 1)
        delta = reading - average
        if delta > threshold:
            output.warning(report.host, "{} {:g} {}，其余设备均值 {:.1f} {}，高 {:.1f} {}（阈值 {:g} {}）"
                           .format(label, reading, unit, average, unit, delta, unit, threshold, unit))


def show_energy(reports, options, output):
    """批量输出整机功耗、限制信息及每个 CPU 插槽的温度。"""
    print("\n[功耗与 CPU 温度]")
    show_samples("整机功耗", [(report, report.watts) for report in reports if report.watts is not None],
                 options.power_delta_w, "W", output)
    temperatures = defaultdict(list)
    known_sockets = set()
    for report in reports:
        if report.watts is None:
            print("    {}  整机功耗 {}".format(report.host, report.power_reading or "未采集或无法确认"))
        for detail in report.power_details:
            if detail.startswith(("整机配置的功耗上限:", "整机 DCMI 限制状态:", "功耗传感器:", "整机功耗限制:")):
                print("    {}  {}".format(report.host, detail))
        for reading in report.temperatures:
            if re.fullmatch(r"CPU\d+", reading.label) and reading.value is not None:
                temperatures[(reading.label, temperature_kind(reading.source))].append((report, reading.value))
                known_sockets.add(report.host)
            elif reading.value is not None:
                print("    {}  {} {:g} °C，{}（归属未确认）".format(
                    report.host, reading.label, reading.value, reading.state))
            else:
                print("    {}  {} 温度未读取到".format(report.host, reading.label))
    for (label, kind), samples in sorted(temperatures.items()):
        show_samples("{} 温度（{}）".format(label, kind), samples, options.temp_delta_c, "°C", output)
    unavailable = [report.host for report in reports if report.host not in known_sockets and not report.temperatures]
    if unavailable:
        print("  CPU 温度  未采集或无法确认  " + "、".join(unavailable))


def dimm_layout(report):
    """只有位置完整且唯一时，才返回可比较的 DIMM 插槽布局。"""
    layout = {row[0]: normalize_size(row[1], binary=True) for row in report.dimms
              if not re.search(r"未知|unknown|not specified|^[-—]$", row[0], re.IGNORECASE)}
    return tuple(sorted(layout.items())) if layout and len(layout) == len(report.dimms) else ()


def dimm_mix(report):
    """提取已安装内存条的容量组合。"""
    if not report.dimms:
        return None
    return tuple(sorted(Counter(normalize_size(row[1], binary=True) for row in report.dimms).items()))


def show_memory(reports, output):
    """实测 DIMM 组合分组，只有可比布局一致时给出待核对槽位。"""
    rows = [(report, dimm_mix(report)) for report in reports]
    show_distribution("内存（DIMM）", rows, lambda items: format_mix(items, "根", True), output=output)
    fallback = [(report, normalize_size(report.memory, binary=True) if report.memory else None)
                for report, value in rows if value is None]
    if fallback:
        show_distribution("系统可见内存（无 DIMM 明细）", fallback,
                          lambda size: format_size(size, binary=True), output=output)

    layouts = {report: dimm_layout(report) for report in reports}
    peers = defaultdict(Counter)
    for report, layout in layouts.items():
        if report.cpu is not None and layout:
            peers[(report.cpu, report.smt)][layout] += 1
    for report, layout in layouts.items():
        if not layout or report.cpu is None:
            continue
        installed = set(layout)
        candidates = [reference for reference, count in peers[(report.cpu, report.smt)].items()
                      if count >= 2 and installed < set(reference)]
        if len(candidates) == 1:
            missing = sorted(set(candidates[0]) - installed)
            print("    {}  较同类设备少 {}，槽位待核对".format(
                report.host, "、".join(name for name, _ in missing)))


def disk_mix(sizes):
    """将可比较的盘容量归为容量与数量的组合。"""
    return tuple(sorted(Counter(normalize_size(size) for size in sizes).items()))


def show_disks(reports, output):
    """系统盘和数据盘各自按实测组合分组，避免长行与重复告警。"""
    system_rows = []
    data_rows = []
    for report in reports:
        system_sizes = {row.name: row.size for row in report.root_rows if row.kind == "disk"}
        system = (disk_mix(system_sizes[name] for name in set(report.root_disks))
                  if report.root_disks and all(name in system_sizes for name in report.root_disks) else None)
        data = disk_mix(report.data_disks.values()) if report.data_disks is not None and not report.partial_data else None
        system_rows.append((report, system))
        data_rows.append((report, data))

    def format_disks(items):
        """同容量的硬盘只列一次，混合容量额外显示总数量。"""
        value = format_mix(items, "块")
        if len(items) > 1:
            return "{} 块，{}".format(sum(count for _, count in items), value)
        return value

    show_distribution("系统盘", system_rows, format_disks, output=output)
    show_distribution("数据盘", data_rows, format_disks, output=output)
    peers = defaultdict(Counter)
    signatures = {report: (report.cpu, report.smt, dimm_mix(report)) for report in reports}
    for report, data in data_rows:
        if data is not None and report.cpu is not None and report.dimms:
            peers[signatures[report]][data] += 1
    for report, data in data_rows:
        if data is None:
            continue
        actual = Counter(dict(data))
        candidates = []
        for reference, count in peers[signatures[report]].items():
            expected = Counter(dict(reference))
            if count >= 2 and expected != actual and not actual - expected:
                candidates.append(expected - actual)
        if len(candidates) == 1:
            missing = format_mix(sorted(candidates[0].items()), "块")
            print("    {}  较同类设备少 {}，待核对".format(report.host, missing))

    legacy = [(report, tuple(sorted(report.disk_specs.items()))) for report, data in data_rows
              if data is None and report.disk_specs]
    if legacy:
        show_distribution("整盘规格（数据盘未单独采集）", legacy,
                          lambda specs: format_specs(dict(specs)), output=output)


def show_batch_mounts(reports, allowed):
    """按实际路径和盘位置汇总，挂载路径异常由设备告警区显示。"""
    by_path = defaultdict(lambda: defaultdict(list))
    unconfirmed = []
    for report in reports:
        mounts, issue = mount_check(report, allowed)
        for mount in mounts:
            location = mount.location if mount.location in {"系统盘", "非系统盘"} else None
            by_path[mount.path][location].append(report.host)
        if not mounts and not issue:
            unconfirmed.append(report.host)

    for path in allowed:
        if path not in by_path:
            continue
        locations = by_path[path]
        count = sum(map(len, locations.values()))
        parts = ["{} 台".format(count)]
        for location in ("系统盘", "非系统盘"):
            if location in locations:
                number = len(locations[location])
                parts.append("均位于" + location if number == count else "{} 台位于{}".format(number, location))
        unknown = locations.get(None, [])
        if unknown:
            parts.append("{} 台位置无法确认".format(len(unknown)))
        print("  日志挂载  {} 路径符合要求（{}）".format(path, "，".join(parts)))
        if unknown:
            print("    位置无法确认  " + "、".join(unknown))
    if not by_path:
        print("  日志挂载  0 台路径符合要求")
    if unconfirmed:
        print("  日志挂载  未采集或无法确认（{} 台）  {}".format(len(unconfirmed), "、".join(unconfirmed)))

    used = sum(report.data_used for report in reports)
    if used:
        print("  数据盘使用  已有分区或挂载（{} 台）".format(used))


def show_batch(reports, options, unavailable, output):
    """对固定规格、网络拓扑、传感器数量和读数做批量比较。"""
    print("\n[CPU、内存和存储]")
    show_distribution("逻辑 CPU", [(r, r.cpu) for r in reports],
                      lambda n: "{} 核".format(n), output=output)
    show_memory(reports, output)
    show_disks(reports, output)
    show_distribution("SWAP", [(report, report.swap_status) for report in reports])
    show_batch_mounts(reports, options.proclog_paths)

    show_addresses(reports, unavailable, output)
    show_batch_ports(reports, output)
    show_energy(reports, options, output)

    print("\n[风扇与电源]")
    for source in sorted({report.fan_source or "来源未知" for report in reports if report.fans}):
        peers = [report for report in reports if (report.fan_source or "来源未知") == source]
        compare_values("可确认的风扇数量（{}）".format(source),
                       [(r, fan_count(r)) for r in peers],
                       output, lambda n: "{} 个".format(n),
                       lambda _, current, base: "{} {} 个有安装证据的风扇".format(
                           "少" if current < base else "多", abs(current - base)))
    missing_fans = [report.host for report in reports if not report.fans]
    if missing_fans:
        print("  风扇  未采集或无法确认  " + "、".join(missing_fans))
    for report in reports:
        if report.fans and fan_count(report) is None:
            unknown = set(report.fans) - set(installed_fans(report))
            print("  {}  风扇安装状态无法确认  {}".format(report.host, "、".join(
                sorted(fan.label for fan in unknown if fan.state != "未安装"))))
    compare_values("电源安装数量", [(r, r.supply_count()) for r in reports], output, lambda n: "{} 个".format(n))
    for report in reports:
        installed = sum(supply.installed == "已安装" for supply in report.supplies)
        if installed and report.supply_count() is None:
            print("  {}  确认安装 {} 个电源，其余未知".format(report.host, installed))


def lan_endpoints(reports):
    """以网卡区块的内网地址和掩码作为应测名单，不依赖扫描成功。"""
    endpoints = set()
    unknown_prefixes = set()
    for report in reports:
        for interface in report.interfaces.values():
            vlan = re.search(r"\.(\d+)$", interface.name)
            for value, address in interface.addresses:
                if address.version != 4 or address_role(address) != "内网":
                    continue
                try:
                    network = ipaddress.IPv4Interface(value).network if "/" in value else None
                except ValueError:
                    network = None
                if network is None:
                    observed = {prefix for name, source, prefix, _ in report.scans
                                if name == interface.name and source == address and address in prefix}
                    if len(observed) == 1:
                        network = observed.pop()
                if network is None:
                    unknown_prefixes.add((report.host, interface.name, address))
                    continue
                endpoints.add(LanEndpoint(report.host, interface.name, address, network,
                                             int(vlan[1]) if vlan else None))
    order = lambda endpoint: (endpoint.host, endpoint.interface, endpoint.address, endpoint.network)
    return sorted(endpoints, key=order), sorted(unknown_prefixes)


def same_lan(left, right):
    """按双方的直连网段配对，已知属于不同 VLAN 的地址分开。"""
    if left.vlan is not None and right.vlan is not None and left.vlan != right.vlan:
        return False
    return left.address in right.network and right.address in left.network


def show_public_connectivity(reports, output):
    """公网按设备计数，兼顾设备的多条业务线路。"""
    any_results = False
    for kind, version, role in NETWORK_TYPES[:2]:
        totals = Counter()
        losses = []
        incomplete = []
        for report in reports:
            observed = [ping for ping in report.pings if ping.kind == kind]
            missing = [probe for probe in observed if probe.loss is None]
            failed = [probe for probe in observed if probe.loss]
            expected = {(interface.name, str(address) if version == 6 else "")
                        for interface in report.interfaces.values() for _, address in interface.addresses
                        if address.version == version and address_role(address) == role}
            covered = {(probe.interface, str(probe.source) if version == 6 and probe.source else "")
                       for probe in observed}
            if len(expected) == 1 and not any(interface for interface, _ in covered) and observed:
                covered = expected
            absent = expected - covered
            incomplete.extend((report.host, "{} → {} 未返回统计".format(probe.endpoint(), probe.target))
                              for probe in missing)
            incomplete.extend((report.host, "{} 无探测结果".format(" ".join(filter(None, endpoint))))
                              for endpoint in sorted(absent))
            if failed:
                totals["丢包"] += 1
                losses.extend((report.host, probe) for probe in failed)
            elif missing or absent:
                totals["结果不完整"] += 1
            elif observed:
                totals["零丢包"] += 1
        if totals:
            any_results = True
            print("  {}  {}".format(kind, "，".join("{} 台{}".format(totals[state], state)
                                                      for state in ("零丢包", "丢包", "结果不完整")
                                                      if totals[state])))
            for host, probe in losses:
                output.warning(host, "{}  {} → {}  {:g}% 丢包".format(
                    kind, probe.endpoint(), probe.target, probe.loss))
            for host, detail in incomplete:
                print("    {}  {}".format(host, detail))
    return any_results


def show_lan_connectivity(reports, output):
    """按内网地址逐方向核对同批设备，将发现扫描及其他目标分别展示。"""
    endpoints, unknown_prefixes = lan_endpoints(reports)
    by_address = defaultdict(list)
    for endpoint in endpoints:
        by_address[endpoint.address].append(endpoint)
    ambiguous = {address for address, peers in by_address.items()
                 if any(left.host != right.host and same_lan(left, right)
                        for index, left in enumerate(peers) for right in peers[index + 1:])}
    eligible = [endpoint for endpoint in endpoints if endpoint.address not in ambiguous]
    by_host = defaultdict(list)
    for endpoint in eligible:
        by_host[endpoint.host].append(endpoint)

    results = defaultdict(list)
    extras = defaultdict(list)
    for report in reports:
        own_addresses = {address for interface in report.interfaces.values()
                         for _, address in interface.addresses}
        for probe in report.pings:
            if probe.kind != "内网 IPv4" or probe.target in own_addresses or probe.target == probe.source:
                continue
            possible = [source for source in by_host[report.host]
                        if (not probe.interface or probe.interface == source.interface)
                        and (probe.source == source.address or
                             probe.source is None and probe.target in source.network)]
            if len(possible) == 1:
                results[(possible[0], probe.target)].append(probe)
            else:
                extras[(report.host, probe.endpoint(), probe.target)].append(probe)

    totals = Counter()
    failures = []
    incomplete = []
    missing_directions = defaultdict(list)
    handled = set()
    for source in eligible:
        for target in eligible:
            if target.host == source.host or not same_lan(source, target):
                continue
            key = (source, target.address)
            if key in handled:
                continue
            handled.add(key)
            probes = results.get(key, ())
            losses = [probe.loss for probe in probes if probe.loss is not None]
            detail = "{} {} → {}（{}）".format(source.interface, source.address, target.address, target.host)
            if losses and max(losses) > 0:
                loss = max(losses)
                totals["丢包"] += 1
                reason = "无响应（100% 丢包）" if all(value == 100 for value in losses) else "{:g}% 丢包".format(loss)
                if len(set(losses)) > 1:
                    reason = "最高 {:g}% 丢包".format(loss)
                failures.append((source.host, detail + "  " + reason))
            elif losses:
                totals["零丢包"] += 1
            else:
                totals["缺少结果"] += 1
                reason = "已发起，未返回 Ping 统计" if probes else "缺少探测结果"
                incomplete.append((source.host, detail + "  " + reason))
                missing_directions[source.host].append((source, target.address))

    for (source, target), probes in results.items():
        if (source, target) not in handled:
            extras[(source.host, "{} {}".format(source.interface, source.address), target)].extend(probes)

    if totals:
        total = sum(totals.values())
        parts = ["{}/{} 条零丢包".format(totals["零丢包"], total)]
        parts.extend("{} 条{}".format(totals[state], state) for state in ("丢包", "缺少结果") if totals[state])
        print("  内网互通  " + "，".join(parts))
        for host, message in failures:
            output.warning(host, "内网 IPv4  " + message)
        for host, message in incomplete:
            print("    {}  {}".format(host, message))
    elif endpoints or unknown_prefixes:
        print("  内网互通  本批没有可核对的同网段对端")
    elif extras:
        print("  内网互通  缺少网卡区块中的内网地址和掩码，无法核对应测设备")

    missing_addresses = [report.host for report in reports if report.has_address(4, "内网") is None]
    if (endpoints or unknown_prefixes) and missing_addresses:
        print("    内网地址无法确认  " + "、".join(missing_addresses))
    for host, interface, address in unknown_prefixes:
        print("    {}  {} {} 缺少可识别的内网掩码".format(host, interface, address))
    for address in sorted(ambiguous):
        hosts = "、".join(sorted({endpoint.host for endpoint in by_address[address]}))
        output.warning(hosts, "内网地址 {} 重复，相关方向无法核对".format(address))

    if extras:
        by_target = defaultdict(Counter)
        extra_losses = []
        for (host, endpoint, target), probes in extras.items():
            losses = [probe.loss for probe in probes if probe.loss is not None]
            counts = by_target[target]
            if losses and max(losses) > 0:
                counts["丢包"] += 1
                extra_losses.append((host, "{} → {}  {:g}% 丢包".format(endpoint, target, max(losses))))
            else:
                counts["零丢包" if losses else "缺少结果"] += 1
        summaries = []
        for target, counts in sorted(by_target.items()):
            parts = ["{}/{} 条零丢包".format(counts["零丢包"], sum(counts.values()))]
            parts.extend("{} 条{}".format(counts[state], state)
                         for state in ("丢包", "缺少结果") if counts[state])
            summaries.append("{}（{}）".format(target, "，".join(parts)))
        if len(summaries) == 1:
            print("  其他内网目标  " + summaries[0])
        else:
            print("  其他内网目标")
            for summary in summaries:
                print("    " + summary)
        for host, message in extra_losses:
            output.warning(host, "其他内网目标  " + message)

    scan_notes = defaultdict(set)
    for report in reports:
        missing = missing_directions.get(report.host, ())
        for interface, address, prefix, state in report.scans:
            # 应测方向缺少结果且落在本次扫描范围内时，扫描状态才有助于定位。
            if state != "已扫描" and any((not interface or source.interface == interface)
                                         and (address is None or source.address == address)
                                         and target in prefix
                                         for source, target in missing):
                scan_notes[(prefix, state)].add(report.host)
    for (prefix, state), hosts in sorted(scan_notes.items()):
        print("    网段发现  {} {}（{} 台）  {}".format(prefix, state, len(hosts), "、".join(sorted(hosts))))

    return bool(endpoints or unknown_prefixes or extras or scan_notes)


def show_connectivity(reports, output):
    """分别报告公网设备、内网有向探测及网段发现。"""
    print("\n[IP 连通性]")
    public_results = show_public_connectivity(reports, output)
    lan_results = show_lan_connectivity(reports, output)
    if not public_results and not lan_results:
        print("  无可汇总的探测结果")


def nonnegative(value):
    """参数接受有限且非负的偏差阈值。"""
    try:
        number = float(value)
    except ValueError:
        raise argparse.ArgumentTypeError("需要非负数字")
    if not math.isfinite(number) or number < 0:
        raise argparse.ArgumentTypeError("需要非负有限数字")
    return number


def absolute_mount(value):
    """显式指定的替代挂载路径需要是绝对路径。"""
    if not value.startswith("/") or value.rstrip("/") == "":
        raise argparse.ArgumentTypeError("请输入非根目录的绝对挂载路径")
    return value.rstrip("/")


def main():
    """读取本批文件并按回传规模选择报告形式。"""
    parser = argparse.ArgumentParser(description="汇总 check_system.sh 回传的物理机巡检报告")
    parser.add_argument("--system-dir", type=Path, default=DEFAULT_DIR, help="回传文件目录，默认 remote_host/system")
    parser.add_argument("--proclog-path", action="append", type=absolute_mount, default=[],
                        help="额外允许的日志挂载路径，可重复指定")
    parser.add_argument("--power-delta-w", type=nonnegative, help="比同批其余设备均值高出多少瓦时标红")
    parser.add_argument("--temp-delta-c", type=nonnegative, help="比同批其余设备均值高出多少摄氏度时标红")
    parser.add_argument("--no-color", action="store_true", help="禁用终端红色")
    options = parser.parse_args()
    options.proclog_paths = list(dict.fromkeys(["/data/proclog"] + options.proclog_path))
    output = Output(sys.stdout.isatty() and not options.no_color)
    failures = []
    reports = []
    try:
        files = sorted(path for path in options.system_dir.iterdir() if path.name.endswith(SUFFIX))
    except OSError as error:
        print("无法读取巡检目录 {}（{}）".format(options.system_dir, error.strerror), file=sys.stderr)
        return 2
    if not files:
        print("未找到 {}/*{}".format(options.system_dir, SUFFIX), file=sys.stderr)
        return 2
    for path in files:
        host = path.name[:-len(SUFFIX)]
        if not path.is_file():
            failures.append((host, "不是巡检文件"))
            continue
        try:
            text = path.read_text(encoding="utf-8-sig")
        except (OSError, UnicodeError) as error:
            failures.append((host, "无法读取（{}）".format(error)))
            continue
        if not text.strip():
            failures.append((host, "报告为空"))
            continue
        report = Report(host, text)
        if not (report.sections.keys() - {"header"}):
            failures.append((host, "没有识别到巡检区块"))
            continue
        reports.append(report)
    detailed = len(reports) < 3
    print("物理机巡检汇总  共 {} 份报告，{} 份可用".format(len(files), len(reports)))
    for host, error in failures:
        print("  {}  {}".format(host, error))
    if not reports:
        return 2
    unavailable = [host for host, _ in failures]
    if detailed:
        for report in reports:
            show_host(report, options.proclog_paths)
            show_absolute_findings(report, options, output)
        show_addresses(reports, unavailable, output)
    else:
        show_batch(reports, options, unavailable, output)
        print("\n[设备状态告警]")
        for report in reports:
            show_absolute_findings(report, options, output)
    if len(reports) == len(files) and all(report.supply_count() == 1 for report in reports):
        print("\n电源模块  {}".format("整批设备均为单电源。" if len(reports) > 1 else "该设备为单电源。"))
    show_connectivity(reports, output)
    return 0


if __name__ == "__main__":
    sys.exit(main())
