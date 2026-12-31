# Second-generation USB-C badge with two buttons and KEY2 at the top.
build_dir := "build-wch-key2-top-flicker"
python := if path_exists(justfile_directory() / ".venv/bin/python3") == "true" { justfile_directory() / ".venv/bin/python3" } else { "python3" }
toolchain := justfile_directory() / "../wch-toolchain/riscv-wch-gcc/bin/riscv32-wch-elf-"

default:
    @just --list

build:
    make -j4 PREFIX="{{toolchain}}" CPU='-march=rv32imac_zicsr -mabi=ilp32 -msmall-data-limit=8' KEY_COUNT=2 LED_T_PB6=1 KEY1_ACTIVE_LOW=1 SWAP_KEYS=1 BUILD_DIR="{{build_dir}}"

# Connect one matching badge and hold KEY2 to enter USB ISP mode.
flash: build
    wchisp -r 60 flash "{{build_dir}}/badgemagic-ch582.bin"

# Reboot connected supported badges into ISP, then flash and verify all.
# Use `just flash-all --dry-run` to list badges without writing to them.
[positional-arguments]
flash-all *args: build
    "{{python}}" tools/flash_all.py "{{build_dir}}/badgemagic-ch582.bin" "$@"

# Enter ISP only (clears the first 4 KiB of firmware); complete a flash afterward.
[positional-arguments]
isp-all *args:
    "{{python}}" tools/usb_isp.py "$@"

# Reset already-flashed badges still in ISP; no build, erase, or firmware write.
[positional-arguments]
reset-all *args:
    "{{python}}" tools/flash_all.py --reset-only "$@"
