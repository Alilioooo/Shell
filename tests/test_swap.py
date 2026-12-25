# -*- coding: utf-8 -*-
"""物理机巡检的系统盘 SWAP 检查。"""

import subprocess
import sys
import tempfile
import unittest
from pathlib import Path


SCRIPT = Path(__file__).resolve().parents[1] / "script" / "check_physical.py"
SYSTEM = """系统盘及分区：
------------------------------------------------------------
系统盘：/dev/sdd

NAME         SIZE    FSTYPE  TYPE  MOUNTPOINT
/dev/sdd     479.6G          disk
|-/dev/sdd1  200.0G  xfs     part  /
|-/dev/sdd2  1K              part
|-/dev/sdd6  999M    xfs     part  /boot
|-/dev/sdd7  278.5G  xfs     part  /data/proclog
"""
ACTIVE = "|-/dev/sdd5  32.0G  swap  part  [SWAP]\n"


class SwapTest(unittest.TestCase):
    def run_reports(self, **reports):
        with tempfile.TemporaryDirectory() as directory:
            for host, report in reports.items():
                Path(directory, host + "-system.txt").write_text(report, encoding="utf-8")
            return subprocess.check_output(
                [sys.executable, str(SCRIPT), "--system-dir", directory, "--no-color"],
                encoding="utf-8")

    def test_enabled_wrong_size(self):
        result = self.run_reports(node=SYSTEM + ACTIVE.replace("32.0G", "31M"))
        self.assertIn("/dev/sdd5  31M  已启用 [SWAP]", result)
        self.assertIn("异常  node  SWAP  /dev/sdd5 容量不符，实际 31M，要求 32G", result)
        self.assertNotIn("未启用", result)

    def test_inactive(self):
        result = self.run_reports(node=SYSTEM + "|-/dev/sdd5  32G  swap  part\n")
        self.assertIn("异常  node  SWAP  /dev/sdd5 未启用", result)
        self.assertNotIn("容量不符", result)

    def test_multiple_devices(self):
        result = self.run_reports(node=SYSTEM + ACTIVE + "|-/dev/sdd8  64G  swap  part\n")
        self.assertIn("/dev/sdd8 未启用", result)
        self.assertIn("/dev/sdd8 容量不符", result)
        self.assertNotIn("异常  node  SWAP  /dev/sdd5", result)

    def test_missing_and_unknown(self):
        result = self.run_reports(empty=SYSTEM, unknown="系统盘及分区：\n----------\n无法追溯系统盘\n")
        self.assertIn("异常  empty  SWAP  系统盘分区表中未发现 SWAP", result)
        self.assertIn("SWAP  未采集或无法确认", result)
        self.assertNotIn("异常  unknown", result)

    def test_batch(self):
        result = self.run_reports(a=SYSTEM + ACTIVE, b=SYSTEM + ACTIVE.replace("32.0G", "32G"),
                                  c=SYSTEM + ACTIVE.replace("32.0G", "31.9G"),
                                  d="CPU核心：\n----------\nCPU(s): 16\n")
        self.assertIn("已启用且容量为 32G（2 台）", result)
        self.assertIn("异常  c  SWAP  /dev/sdd5 容量不符", result)
        self.assertIn("SWAP  无法确认（1 台）  d", result)


if __name__ == "__main__":
    unittest.main()
