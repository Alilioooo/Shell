# 项目名称
描述脚本集合的用途，例如：用于系统检查和网卡配置的实用脚本。

---

## 脚本说明

### 1. `changeCard.sh`
- **作用**: Centos7通用的网卡配置脚本，设备上线后，挂载执行此脚本，根据网卡检索顺序，将万兆网卡按排序更改为Wan和Lan。
- **适用系统**: Centos7/Debian

### 2. `check_system.sh`
- **作用**: 检查 CentOS/Debain 系统的信息，包括硬件、网络和操作系统等。
- **适用系统**: CentOS/Debain 系列。
---

## 使用方法
1. 下载脚本到本地：
   ```bash
   git clone https://github.com/Alilioooo/shell.git
   cd  shell
   ```

---

# Linux 服务器巡检与网卡配置

| 脚本 | 用途 | 运行位置 |
| --- | --- | --- |
| [changeCard.sh](changeCard.sh) | 按检索顺序将万兆网卡重命名为 Wan 和 Lan | CentOS 7 / Debian 设备 |
| [check_system.sh](check_system.sh) | 采集系统、硬件、网络及传感器信息 | CentOS / Debian 设备 |
| [check_physical.py](script/check_physical.py) | 读取已回传的巡检报告，汇总规格、告警和 Ping 结果 | Ansible 控制端，Python 3.6 及以上，仅依赖标准库 |

## 下载

```bash
git clone https://github.com/Alilioooo/Shell.git
cd Shell
```

## 采集报告

在每台被巡检设备上执行完整检查，将标准输出保存为 UTF-8 文本。例如：

```bash
bash check_system.sh > "$(hostname)-system.txt"
```

将同一批设备的报告回传到控制端项目根目录下的 `remote_host/system/`。每台设备使用唯一文件名，例如 `node01-system.txt`。汇总脚本以文件名前缀作为设备名，只读取指定目录下的 `*-system.txt`，不递归查找。不同批次请分目录存放。

## 汇总物理机巡检结果

在控制端项目根目录运行：

```bash
python3 script/check_physical.py
```

有 1～2 份可用报告时，逐台显示硬件、挂载、网卡和传感器明细。达到 3 份时，按实测规格分组，列出差异和设备告警。无法确认的项目单独列出。

公网 Ping 按设备统计。内网检查依据同批报告中的内网 IPv4 地址和掩码核对同网段设备，分别统计 A → B 和 B → A。已知 VLAN 不同的接口不配对。缺少探测结果与实测丢包分开显示。汇总过程不会主动发送 Ping。

### 可选参数

| 参数 | 说明 |
| --- | --- |
| `--system-dir DIR` | 指定报告目录，默认使用 `remote_host/system` |
| `--proclog-path PATH` | 在默认的 `/data/proclog` 之外允许其他绝对挂载路径，可重复指定 |
| `--power-delta-w W` | 设置整机功耗偏高阈值，单位为瓦 |
| `--temp-delta-c C` | 设置 CPU 温度偏高阈值，单位为摄氏度 |
| `--no-color` | 禁用终端红色高亮，保留文字标记 |

例如，允许额外挂载路径 `/srv/proclog`，将功耗和温度偏差阈值分别设为 50 W 和 10 °C：

```bash
python3 script/check_physical.py --system-dir ./remote_host/system \
  --proclog-path /srv/proclog --power-delta-w 50 --temp-delta-c 10
```

默认不启用偏差告警。设置阈值后，至少需要 3 个有效样本，读数高于其余样本均值且差值超过阈值才告警。CPU 温度按插槽和传感器类型分别比较。

**退出码**：至少有一份可用报告时返回 `0`，即使存在告警或部分文件读取失败。参数错误、目录不可读、没有匹配文件或没有可用报告时返回 `2`。

## 仓库更新规则

除非用户明确要求覆盖，否则所有更新默认只新增。保留已有文件和原文，在原文末尾追加内容，或新建文件。“更新”“补充”“上传”均不代表允许覆盖、改写或删除已有内容。

## 系统盘 SWAP 检查

`script/check_physical.py` 从“系统盘及分区”表自动检查 SWAP，无需额外参数。每个 SWAP 设备都要启用，且容量为 **32G**。容量按采集脚本显示的十进制单位比较，`32G` 和 `32.0G` 等价。多个设备逐个检查，不合并容量。

| 分区表记录 | 检查结果 |
| --- | --- |
| `/dev/sdd5  32.0G  swap  part  [SWAP]` | 已启用，容量符合要求 |
| `/dev/sdd5  31M  swap  part  [SWAP]` | 已启用，容量不符，实际 31M，要求 32G |
| `/dev/sdd5  32G  swap  part` | 容量符合要求，缺少 `[SWAP]` 启用标记，触发告警 |

能识别根挂载点 `/` 却找不到 SWAP 时，脚本报告系统盘缺少 SWAP。缺少系统盘明细时显示“无法确认”。批量汇总按设备统计，具体异常列在“设备状态告警”中。

检查只读取报告，不修改分区或启停 SWAP，也不检查交换文件和开机配置。
