from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[1]


class PrebuiltKvmRecipeTests(unittest.TestCase):
    def read(self, name):
        return (ROOT / name).read_text(encoding="utf-8")

    def test_installer_is_prebuilt_only_no_on_host_build(self):
        # The installer must never build kvm.ko on the user's host: no build mode, no
        # free-space guard, no deb-src/--ksrc. The module is always a CI-built prebuilt.
        setup = self.read("deploy/realpc-setup.sh")
        for gone in ('KVM_BUILD', 'kvm_autoselect_build', '--kvm-build', '--kvm-prebuilt',
                     '--ksrc', 'CFG_MIN_FREE_MB', 'build_install_module'):
            self.assertNotIn(gone, setup, f"{gone!r} should be gone (prebuilt-only)")
        self.assertIn('install_selected_module(){ prebuilt_install_module; }', setup)
        # A missing prebuilt for the running kernel is a hard error pointing at the CI matrix.
        self.assertIn('no_prebuilt_for_kernel(){', setup)
        self.assertEqual(setup.count('no_prebuilt_for_kernel "$rel"'), 3)
        self.assertIn('add $rel to the build matrix', setup)

    def test_modes_are_install_update_configvm_check_rollback(self):
        setup = self.read("deploy/realpc-setup.sh")
        # normal/strong/all are gone as user-facing modes; install/update replace them.
        self.assertIn('install) do_install ;;', setup)
        self.assertIn('update) do_update ;;', setup)
        self.assertIn('Mode must be check, install, update, configvm or rollback', setup)
        for gone in ('install_normal', 'install_strong(', 'normal) install_normal',
                     'strong) install_strong', 'Mode all needs'):
            self.assertNotIn(gone, setup)
        # Internal recorded mode stays "strong" for state/rollback back-compat.
        self.assertIn('record_install_state strong', setup)

    def test_install_update_integrate_vmid_skin_and_reboot(self):
        setup = self.read("deploy/realpc-setup.sh")
        # --vmid makes install/update stop, skin (cloak+pin) and (re)start the VM in one run.
        self.assertIn('skin_vm(){', setup)
        self.assertIn('CLOAK=1; PIN=1; SKIP_DISK_SIZE=1', setup)
        self.assertIn('qm stop "$VMID"', setup)
        # --reboot auto|manual; manual never starts the VM on a stock (staged) module.
        self.assertIn('--reboot) REBOOT_MODE=', setup)
        self.assertIn('"$REBOOT_MODE" == auto || "$REBOOT_MODE" == manual', setup)
        self.assertIn('REBOOT REQUIRED', setup)
        self.assertIn('if [[ "$REBOOT_MODE" == auto ]]; then', setup)

    def test_backup_journal_is_pruned_after_success(self):
        setup = self.read("deploy/realpc-setup.sh")
        self.assertIn('prune_backups(){', setup)
        self.assertEqual(setup.count('\n  prune_backups\n'), 2)  # do_install + do_update
        self.assertIn('previous-downloads', setup)
        self.assertIn('CFG_BACKUP_KEEP', setup)

    def test_prebuilt_abi_is_fail_closed(self):
        setup = self.read("deploy/realpc-setup.sh")
        for marker in (
            'REALPC_CONFIG_SHA256',
            'REALPC_MODULE_SYMVERS_SHA256',
            'REALPC_MODULE_SHA256',
            'REALPC_VERMAGIC',
        ):
            self.assertIn(marker, setup)
        self.assertIn('verify_prebuilt_module "$WORKDIR/$kvm_asset" "$WORKDIR/$kvm_info"', setup)

    def test_prebuilt_path_installs_running_kernel_headers_before_abi_check(self):
        # A host without the running kernel's headers has no Module.symvers; the installer
        # must fetch the matching headers (not skip the ABI check) before verifying.
        setup = self.read("deploy/realpc-setup.sh")
        self.assertIn("ensure_running_kernel_build_tree", setup)
        self.assertIn("proxmox-headers-$rel", setup)
        # The headers step must run inside verify_prebuilt_assets (the single chokepoint both
        # install_strong and prebuilt_install_module reach) BEFORE verify_prebuilt_module reads
        # Module.symvers -- otherwise the first verify, called early in install_strong, fails.
        verify = setup.split("verify_prebuilt_assets()", 1)[1].split("\n}", 1)[0]
        self.assertIn("ensure_running_kernel_build_tree", verify)
        self.assertLess(verify.index("ensure_running_kernel_build_tree"),
                        verify.index("verify_prebuilt_module"))

    def test_foreign_installed_kvm_is_replaced_not_refused(self):
        # A kvm.ko from another build (different vermagic) already on the host must NOT block
        # installation: the running-kernel + config/Module.symvers ABI hashes are the safety
        # gate, so a mismatch against the installed module is a warning and we replace it.
        setup = self.read("deploy/realpc-setup.sh")
        self.assertIn('[[ "$new_vm" == "$current_vm" ]]', setup)
        self.assertNotIn('die "Prebuilt KVM vermagic differs from the installed kvm.ko"', setup)
        # The running-kernel vermagic check and ABI hashes still fail closed.
        self.assertIn('does not match running kernel', setup)
        installer = self.read("kernel/install-kvm.sh")
        self.assertNotIn('REFUSING: vermagic differs from the installed kvm.ko', installer)
        self.assertIn('REFUSING: wrong kernel release', installer)

    def test_container_builds_offline_from_vendored_tree(self):
        # container-kvm.sh builds one kernel's module OFFLINE from vendor/<KREL>/tree -- no
        # kernel source fetch, no pinned commits, no deb download here.
        ci = self.read("ci/container-kvm.sh")
        self.assertIn(': "${KREL:?', ci)
        self.assertIn('vendor/$KREL/tree', ci)
        self.assertIn('REALPC_VENDOR_DIR="$PWD/vendor"', ci)
        self.assertIn('bash kernel/build-kvm.sh', ci)
        self.assertIn('kvm-$KREL.ko', ci)
        self.assertIn('REALPC_CONFIG_SHA256=%s', ci)
        self.assertNotIn('apt-get source', ci)       # no source fetch in the build container
        self.assertNotIn('REALPC_FORCE_GIT', ci)

    def test_vendor_workflow_pins_signed_packages_and_patched_sources(self):
        # The one-time vendoring (not the build) is where the signed-package pins live.
        vend = self.read("ci/vendor-kernel.sh")
        self.assertIn('proxmox-kernel-$KREL=$PKGVER', vend)
        self.assertIn('proxmox-headers-$KREL=$PKGVER', vend)
        self.assertIn('136673be77aba35dcce385b28737689ad64fd785a797e57897589aed08db6e45', vend)
        self.assertIn('proxmox-archive-keyring-trixie.gpg', vend)
        # Patched kvm sources come from immutable git (the Proxmox repo has no deb-src), with the
        # Proxmox patch series applied. 6.5 lives in the bookworm suite; its commit is discovered.
        self.assertIn('git.proxmox.com/git/pve-kernel.git', vend)
        self.assertIn('fetch_exact_commit', vend)
        self.assertIn('patches/kernel/', vend)
        self.assertIn('discover_pve_commit', vend)
        self.assertIn('SUITE=bookworm', vend)
        self.assertIn('arch/x86/kvm', vend)
        self.assertIn('virt/kvm', vend)
        self.assertIn('/tree', vend)
        # Vendoring is the 'vendor' task of build.yml (so it is dispatchable from the default branch).
        wf = self.read(".github/workflows/build.yml")
        self.assertIn("task == 'vendor'", wf)
        self.assertIn('ci/vendor-kernel.sh', wf)
        self.assertIn('7.0.14-6-pve', wf)
        self.assertIn('6.5.13-6-pve', wf)
        self.assertIn('lfs: true', wf)

    def test_build_matrix_builds_offline_per_kernel(self):
        build = self.read(".github/workflows/build.yml")
        self.assertNotIn("- 'kernel/**'", build)
        self.assertIn('krel: [7.0.14-6-pve, 6.5.13-6-pve]', build)
        self.assertIn('lfs: true', build)
        self.assertIn('vendor/${{ matrix.krel }}/tree', build)
        self.assertIn('debian:trixie bash ci/container-kvm.sh', build)
        self.assertIn('name: out-kvm-${{ matrix.krel }}', build)

    def test_release_accepts_one_or_more_prebuilt_modules(self):
        release = self.read(".github/workflows/release.yml")
        self.assertIn('kvm=(dist/kvm-*.ko)', release)
        self.assertIn('kvm_info=(dist/kvm-*.modinfo)', release)
        self.assertIn('Expected at least one prebuilt KVM module', release)
        self.assertIn('"${#kvm[@]}" -eq "${#kvm_info[@]}"', release)
        self.assertIn('"${kvm[@]}" "${kvm_info[@]}"', release)

    def test_kernel_builder_offline_branch_and_fallback(self):
        build = self.read("kernel/build-kvm.sh")
        self.assertIn('KREL=${KREL:-$(uname -r)}', build)
        self.assertIn('REALPC_VENDOR_DIR', build)
        self.assertIn('$REALPC_VENDOR_DIR/$KREL/tree', build)
        self.assertIn('KERNEL_CONFIG', build)
        self.assertIn('MODULE_SYMVERS', build)
        # The pinned-git fetch stays only as a fallback for a not-yet-vendored kernel.
        self.assertIn('d4439e71d7865ecaa01a48033f96ff8ac1df16f8', build)
        self.assertIn('660d1f05673c4e02cc3c2c056afc0dc14c0075f0', build)


if __name__ == '__main__':
    unittest.main()
