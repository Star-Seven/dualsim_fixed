from __future__ import annotations

import hashlib
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO = Path(__file__).parents[1]
APPLY = REPO / "apply.sh"

REQUIRED_VENDOR_FILES = (
    "bin/hw/rild",
    "lib64/libsec-ril.so",
    "lib64/libsecril-client.so",
    "lib64/libSemTelephonyProps.so",
    "lib64/android.hardware.radio@1.5.so",
    "lib64/android.hardware.radio@1.6.so",
    "lib64/android.hardware.radio.config@1.3.so",
    "etc/vintf/manifest.xml",
    "etc/vintf/manifest/vendor.samsung.hardware.radio_manifest_2_31.xml",
    "etc/vintf/manifest/vendor.samsung.hardware.sehradio_manifest_2_31.xml",
    "etc/init/init.vendor.rilchip.rc",
    "etc/init/init.vendor.rilcommon.rc",
    "etc/init/init.baseband.rc",
    "build.prop",
)


class ApplyTest(unittest.TestCase):
    def _rom(self, root: Path) -> Path:
        rom = root / "rom"
        for rel in REQUIRED_VENDOR_FILES:
            path = rom / "vendor" / rel
            path.parent.mkdir(parents=True, exist_ok=True)
            if rel == "etc/vintf/manifest.xml":
                path.write_text("<manifest>radio_manifest_ds.xml</manifest>\n")
            elif rel.startswith("etc/vintf/manifest/vendor."):
                path.write_text("<instance>slot2</instance>\n")
            elif rel == "etc/init/init.vendor.rilchip.rc":
                path.write_text(
                    "service ril-daemon1 /vendor/bin/hw/rild -c 2\n"
                    "    class main\n"
                    "    user radio\n"
                    "    group radio\n"
                    "\n"
                )
            elif rel == "etc/init/init.vendor.rilcommon.rc":
                path.write_text(
                    "on property:ro.vendor.multisim.simslotcount=1\n"
                    "    stop ril-daemon1\n"
                )
            elif rel == "etc/init/init.baseband.rc":
                path.write_text(
                    "on property:ro.vendor.multisim.simslotcount=*\n"
                    "    write /sys/module/modem_ctrl_s5000ap/parameters/ds_detect "
                    "${ro.vendor.multisim.simslotcount}\n"
                )
            elif rel == "build.prop":
                path.write_text("ro.multisim.simslotcount=1\n")
            else:
                path.write_bytes(b"")

        matrix = rom / "system/system/etc/vintf/compatibility_matrix.device.xml"
        matrix.parent.mkdir(parents=True, exist_ok=True)
        matrix.write_text(
            "<compatibility-matrix>\n"
            "  <hal format=\"hidl\">\n"
            "    <name>android.hardware.radio</name>\n"
            "    <interface>\n"
            "      <instance>slot1</instance>\n"
            "      <instance>slot2</instance>\n"
            "    </interface>\n"
            "  </hal>\n"
            "</compatibility-matrix>\n"
        )

        configs = rom / "configs"
        configs.mkdir()
        for name in (
            "fs_config-system",
            "file_context-system",
            "fs_config-vendor",
            "file_context-vendor",
        ):
            (configs / name).write_text("")

        return rom

    def _run(self, rom: Path, *args: str) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            [str(APPLY), *args, str(rom)],
            capture_output=True,
            text=True,
            check=False,
        )

    def test_check_accepts_a_valid_tree_without_writing(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            rom = self._rom(Path(tmp))
            result = self._run(rom, "--check")

            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertFalse((rom / "vendor/bin/secril_config_svc").exists())
            self.assertEqual(
                (rom / "vendor/build.prop").read_text(),
                "ro.multisim.simslotcount=1\n",
            )

    def test_apply_installs_payload_and_patches_init(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            rom = self._rom(Path(tmp))
            result = self._run(rom)

            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(
                hashlib.sha256(
                    (rom / "vendor/bin/secril_config_svc").read_bytes()
                ).hexdigest(),
                "4bfc7dfc18bbe036923a1ac403262e9dad0bb1794f3d457142b40d269ac6a380",
            )
            self.assertEqual(
                hashlib.sha256(
                    (rom / "system/system/bin/zToolD").read_bytes()
                ).hexdigest(),
                "83b64b6c2a344ee9ac0336f2a18078f8b7d4f48be8b1b449acd6721c0935fdcb",
            )
            self.assertIn(
                "ro.multisim.simslotcount=2",
                (rom / "vendor/build.prop").read_text(),
            )
            chip = (rom / "vendor/etc/init/init.vendor.rilchip.rc").read_text()
            self.assertNotIn("service ril-daemon1", chip)
            common = (rom / "vendor/etc/init/init.vendor.rilcommon.rc").read_text()
            self.assertNotIn("stop ril-daemon1", common)
            self.assertIn("ro.telephony.sim_slots.count", common)

            self.assertIn(
                "vendor/bin/secril_config_svc 0 2000 755 capabilities=0x0",
                (rom / "configs/fs_config-vendor").read_text(),
            )
            self.assertIn(
                "/vendor/bin/secril_config_svc u:object_r:vendor_file:s0",
                (rom / "configs/file_context-vendor").read_text(),
            )
            self.assertIn(
                "system/bin/zToolD 0 0 755 capabilities=0x0",
                (rom / "configs/fs_config-system").read_text(),
            )
            self.assertIn(
                "/system/bin/zToolD u:object_r:shell_exec:s0",
                (rom / "configs/file_context-system").read_text(),
            )
            self.assertIn(
                "seclabel u:r:su:s0",
                (rom / "system/system/etc/init/ztoold.rc").read_text(),
            )

    def test_apply_is_idempotent(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            rom = self._rom(Path(tmp))
            self.assertEqual(self._run(rom).returncode, 0)
            self.assertEqual(self._run(rom).returncode, 0)

            common = (rom / "vendor/etc/init/init.vendor.rilcommon.rc").read_text()
            self.assertEqual(common.count("ro.telephony.sim_slots.count"), 1)
            self.assertEqual(
                (rom / "configs/fs_config-system").read_text().count(
                    "system/bin/zToolD "
                ),
                1,
            )

    def test_no_helpers_keeps_the_vendor_only_configuration(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            rom = self._rom(Path(tmp))
            result = self._run(rom, "--no-helpers")

            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertTrue((rom / "vendor/bin/secril_config_svc").is_file())
            self.assertFalse((rom / "system/system/bin/zToolD").exists())
            self.assertFalse((rom / "system/system/etc/init/ztoold.rc").exists())

    def test_dry_run_changes_nothing(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            rom = self._rom(Path(tmp))
            result = self._run(rom, "--dry-run")

            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertFalse((rom / "vendor/bin/secril_config_svc").exists())
            self.assertFalse((rom / "vendor/build.prop.dualsim.bak").exists())
            self.assertEqual(
                (rom / "vendor/build.prop").read_text(),
                "ro.multisim.simslotcount=1\n",
            )

    def test_missing_slot2_aborts(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            rom = self._rom(Path(tmp))
            matrix = rom / "system/system/etc/vintf/compatibility_matrix.device.xml"
            matrix.write_text(matrix.read_text().replace("<instance>slot2</instance>", ""))
            result = self._run(rom)

            self.assertNotEqual(result.returncode, 0)
            self.assertIn("does not declare radio slot2", result.stderr)


if __name__ == "__main__":
    unittest.main()
