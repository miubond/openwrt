"""MP716 MT7628AN flash layout and reference digests (offline only)."""

from __future__ import annotations

FLASH_CHIP_BYTES = 8_388_608
ERASE_BLOCK_BYTES = 65_536
FIRMWARE_OFFSET = 0x050000
FIRMWARE_BYTES = 0x007B0000
UBOOT_BYTES = 0x030000
CONFIG_BYTES = 0x010000
FACTORY_BYTES = 0x010000

STOCK_014_UPGRADE_NAME = "HUAYI_ZC-AP_MT7628DA_spi_8M64M_None_014_2024-11-13.bin"
STOCK_014_UPGRADE_SHA256 = "28b9a075a5e298159a0a49b5372659d264a8cf686c8171ef2d7dff8320e02733"
STOCK_014_UPGRADE_SIZE = 6_815_748

PARTITION_DUMP_SHA256 = "56cac090ab7fa2be00a5c5d3970aef484be8303ae76889e16cd297b19436607d"
PARTITION_DUMP_NAME = "factory-mtd-from-device.bin"

# Expected offline artifact basenames (not necessarily in git).
REFERENCE_ARTIFACTS = (
    "mp716-fullflash.bin",
    "mp716-bootloader.bin",
    "mp716-config.bin",
    "mp716-factory.bin",
    "MP716-014-reconstructed-web-candidate-UNVERIFIED.bin",
    STOCK_014_UPGRADE_NAME,
    PARTITION_DUMP_NAME,
)

SEARCH_ROOTS = (
    "mp716-firmware-upgrade/firmware/input",
    "mp716-firmware-upgrade/build",
    "openwrt_system/firmware/staging",
    "../openwrt_system/firmware/staging",
)

STOCK_UIMAGE_NAME = "ZC-AP"
NATIVE_UIMAGE_PREFIX = "MIPS OpenWrt"