#!/usr/bin/env python3
import argparse, os, shutil, subprocess, sys

SIM_DIR = os.path.dirname(os.path.abspath(__file__))
ROOT_DIR = os.path.dirname(SIM_DIR)
RTL_DIR = os.path.join(ROOT_DIR, "rtl")
WORK_DIR = os.path.join(SIM_DIR, "work")


def find_modelsim():
    default_dir = os.environ.get("MODELSIM_BIN", r"E:\Lab_5\modelsim_ase\win32aloem")
    if os.path.isfile(os.path.join(default_dir, "vsim.exe")):
        return default_dir
    which_vsim = shutil.which("vsim")
    if which_vsim:
        return os.path.dirname(which_vsim)
    sys.exit(f"ModelSim not found at '{default_dir}' or on PATH. Set MODELSIM_BIN.")


def run_cmd(cmd, cwd=SIM_DIR):
    print("+", " ".join(cmd), flush=True)
    res = subprocess.run(cmd, cwd=cwd)
    if res.returncode != 0:
        sys.exit(res.returncode)


def execute_tb(top_module, rtl_files, tb_files, wave_signals):
    ap = argparse.ArgumentParser()
    ap.add_argument("--gui", action="store_true", help="Open ModelSim GUI with key waveforms")
    args = ap.parse_args()

    msim = find_modelsim()
    vlib = os.path.join(msim, "vlib.exe")
    vlog = os.path.join(msim, "vlog.exe")
    vsim = os.path.join(msim, "vsim.exe")

    if os.path.exists(WORK_DIR):
        shutil.rmtree(WORK_DIR)
    run_cmd([vlib, "work"])

    all_sv = ([os.path.join(SIM_DIR, "altera_stubs.sv")]
              + [os.path.join(RTL_DIR, f) for f in rtl_files]
              + [os.path.join(SIM_DIR, f) for f in tb_files])
    run_cmd([vlog, "-sv", "+acc"] + all_sv)

    if args.gui:
        do_lines = ["onfinish stop", "configure wave -signalnamewidth 1"]
        for grp, sigs in wave_signals:
            for s in sigs:
                do_lines.append(f"add wave -expand -group {{{grp}}} {s}")
        do_lines += ["run -all", "wave zoom full"]
        do_name = f"wave_{top_module}.do"
        with open(os.path.join(SIM_DIR, do_name), "w") as f:
            f.write("\n".join(do_lines) + "\n")
        run_cmd([vsim, f"work.{top_module}", "-do", do_name])
    else:
        run_cmd([vsim, "-c", f"work.{top_module}", "-do", "run -all; quit -f"])
