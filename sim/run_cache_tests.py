"""Run standalone cache RTL tests from the repository root."""

from pathlib import Path
import shutil
import subprocess
import sys


ROOT = Path(__file__).resolve().parents[1]


def main():
    for tool in ("iverilog", "vvp"):
        if not shutil.which(tool):
            print(f"Missing {tool}; install Icarus Verilog or add it to PATH.")
            return 1

    build = ROOT / "build" / "sim"
    build.mkdir(parents=True, exist_ok=True)
    output = build / "mshr_table_tb.vvp"

    subprocess.run(
        [
            "iverilog", "-g2012", "-s", "mshr_table_tb", "-o", str(output),
            "rtl/cache/cache_pkg.sv",
            "rtl/cache/mshr_table.sv",
            "tb/unit/mshr_table_tb.sv",
        ],
        cwd=ROOT,
        check=True,
    )
    subprocess.run(["vvp", str(output)], cwd=ROOT, check=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
