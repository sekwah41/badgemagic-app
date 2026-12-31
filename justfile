# Second-generation USB-C badge with two buttons and KEY2 at the top.
build_dir := "build-wch-key2-top-flicker"
toolchain := justfile_directory() / "../wch-toolchain/riscv-wch-gcc/bin/riscv32-wch-elf-"

default:
    @just --list

build:
    make -j4 PREFIX="{{toolchain}}" CPU='-march=rv32imac_zicsr -mabi=ilp32 -msmall-data-limit=8' KEY_COUNT=2 LED_T_PB6=1 KEY1_ACTIVE_LOW=1 SWAP_KEYS=1 BUILD_DIR="{{build_dir}}"

# Connect one matching badge and hold KEY2 to enter USB ISP mode.
flash: build
    wchisp -r 60 flash "{{build_dir}}/badgemagic-ch582.bin"

# Connect matching badges in USB ISP mode; builds once, flashes and verifies all.
# Use `just flash-all --dry-run` to list badges without writing to them.
[positional-arguments]
flash-all *args: build
    python3 tools/flash_all.py "{{build_dir}}/badgemagic-ch582.bin" "$@"
