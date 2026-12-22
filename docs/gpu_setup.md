# GPU setup: NVIDIA driver, CUDA and IOMMU

For the server's two RTX 4000 Ada cards. Do the first three sections by hand before running the [setup script](server_setup.md#running-the-setup-script): install the driver (the 620 branch, which CUDA 13.5 needs), pin it, and turn on IOMMU passthrough. The GROMACS installer adds the CUDA toolkit; repeat step 2 of [Pins](#pins) after that, so the toolkit is held too.

## Installing the driver

Install the driver together with Ubuntu's prebuilt, signed kernel modules, then reboot:

```bash
sudo apt install linux-modules-nvidia-620-open-generic nvidia-driver-620-open
```

Always name both packages. `nvidia-driver-620-open` needs either the prebuilt modules or `nvidia-dkms-620-open`, and given the driver alone, apt picks DKMS (or, once DKMS is blocked as below, possibly modules for a different kernel). (If the kernel was installed as `linux-generic-hwe-26.04`, use `linux-modules-nvidia-620-open-generic-hwe-26.04`.)

> **Warning: don't install `nvidia-dkms-*`,** directly or with `ubuntu-drivers install --include-dkms`. It builds the same modules that the prebuilt packages already supply. On 2026-12-22 having both left kernel 7.0.0-56 unconfigured after an upgrade; removing `nvidia-dkms-620-open` fixed it. If it happens again, don't reboot until `sudo dpkg --configure -a` finishes cleanly and `/boot/initrd.img-<new version>` exists.

## Pins

The pins below let `sudo apt-get update && sudo apt-get upgrade` update everything else while the kernel, NVIDIA driver and CUDA toolkit stay put. Those three are held as one set: with only the driver held, a new kernel could arrive without matching NVIDIA modules.

1. Block DKMS and NVIDIA's own driver packages (the CUDA repository's `nvidia-open` and `cuda-drivers` conflict with Ubuntu's):

   ```bash
   sudo tee /etc/apt/preferences.d/nvidia-no-dkms.pref >/dev/null <<'EOF'
   Package: nvidia-dkms-* nvidia-open* cuda-drivers*
   Pin: release a=*
   Pin-Priority: -1
   EOF
   apt-cache policy nvidia-dkms-620-open    # "Candidate: (none)"
   ```

2. Hold the installed kernel, NVIDIA and CUDA toolkit packages:

   ```bash
   dpkg-query -W -f='${db:Status-Status} ${binary:Package}\n' \
     | awk '$1=="installed"{print $2}' \
     | grep -E '^linux-(image-|headers-|tools-)?generic(-hwe-[0-9.]+)?$|nvidia.*-620(-|:|$)|^cuda-toolkit' \
     | xargs sudo apt-mark hold
   apt-mark showhold        # kernel metapackages, *nvidia*-620*, cuda-toolkit-*
   apt-get -s upgrade       # dry run: none of these are upgraded
   ```

## Updating the held set

Held packages get no security fixes, so do this at least monthly, and promptly for a serious kernel or NVIDIA advisory:

```bash
apt-mark showhold | xargs sudo apt-mark unhold    # releases every hold, including any you set for other reasons
sudo apt-get update
apt-get -s upgrade --with-new-pkgs                # review: kernel and NVIDIA modules move together, no nvidia-dkms-*
sudo apt-get upgrade --with-new-pkgs
```

Then repeat step 2 of [Pins](#pins), reboot, and re-run `simpleP2P` ([below](#iommu-passthrough)). When moving to a newer driver branch, change `620` in the install command and in that step's filter.

## IOMMU passthrough

With the kernel's default IOMMU mode (translated DMA), copies directly between the two RTX 4000 Ada cards arrive corrupted: CUDA still reports peer access as available, there's no error, and the kernel log fills with `AMD-Vi: Event logged [IO_PAGE_FAULT ...]` from both GPUs. NVIDIA states that IOMMU-enabled peer-to-peer copies aren't supported on bare-metal Linux and recommends `iommu=pt` ([forum reply from NVIDIA staff](https://forums.developer.nvidia.com/t/issacsim-4-5-not-responding-and-input-output-memory-management-unit-iommu-warning/346191/6), [Maxine/Triton docs](https://docs.nvidia.com/maxine/triton/1.2.0/Appendices/PCIeMultiGPUSystems.html)). Found in Oct 2026: CUDA's `simpleP2P` sample returned `nan`, and GROMACS's multi-rank tests gave energies ~37% off; both passed after this change. Driver or toolkit updates aren't expected to help.

```bash
sudo nano /etc/default/grub          # add iommu=pt inside GRUB_CMDLINE_LINUX_DEFAULT="..."
sudo update-grub && sudo reboot
cat /proc/cmdline                    # includes iommu=pt
sudo dmesg | grep -i 'default domain'   # "Passthrough"
```

Check peer-to-peer with NVIDIA's sample (needs the CUDA toolkit; `tljh-install-gromacs` installs it, or check again after setup step 13):

```bash
git clone --depth 1 https://github.com/NVIDIA/cuda-samples.git ~/cuda-samples
cd ~/cuda-samples/cpp/0_Introduction/simpleP2P && mkdir -p build && cd build
cmake .. -DCMAKE_CUDA_ARCHITECTURES=89 -DCMAKE_CUDA_COMPILER=/usr/local/cuda-13.5/bin/nvcc && make
./simpleP2P                          # "Test passed!"
sudo dmesg | grep -c IO_PAGE_FAULT   # 0
```

Passthrough only stops the IOMMU from checking ordinary device DMA, which matters for VMs with passed-through devices; this server runs none. `tljh-install-gromacs` refuses to build while the GPUs' DMA is translated (`--allow-iommu` overrides it and turns off GROMACS's direct GPU communication instead). Re-check `simpleP2P` after NVIDIA driver upgrades.

## Driver and toolkit versions

`nvidia-smi`'s "CUDA Version" ("CUDA UMD Version" on newer drivers such as R615) is the newest CUDA the *driver* supports, not the installed toolkit. A driver older than the toolkit still runs code compiled ahead of time (GROMACS here), but anything that compiles GPU code at run time (PTX JIT: Numba, CuPy, NVRTC) fails with `CUDA_ERROR_UNSUPPORTED_PTX_VERSION` (error 222). Branches per toolkit are in NVIDIA's [CUDA release notes](https://docs.nvidia.com/cuda/cuda-toolkit-release-notes/index.html) (13.5 → R620, 13.4 → R615, 13.3 → R610, 13.2 → R595); a newer branch also works, and the server's 620.73.04 driver reports CUDA 13.5. `tljh-install-gromacs` warns when the driver is older than the toolkit. After any driver change, reboot and re-check `simpleP2P` and `ctest` in the GROMACS build folder (or reinstall GROMACS).

## Changing the CUDA toolkit version

GROMACS is compiled against the toolkit named in `config/gromacs_build.conf`, so rebuild it after changing `CUDA_VERSION`. Set the new version there (and check the driver branch above), then on the server, in the repo folder:

```bash
sudo install -m 0755 -o root -g root scripts/install_gromacs.sh /usr/local/sbin/tljh-install-gromacs
sudo install -m 0644 -o root -g root config/gromacs_build.conf config/gromacs_cache.cmake /usr/local/etc/tljh/
tljh-install-gromacs --dry-run                              # "CUDA toolkit" shows the new version
sudo cp -a /opt/gromacs/2026.4 /opt/gromacs/2026.4-previous # rollback copy
sudo -E tljh-install-gromacs                                # in tmux; 20-60 minutes
```

The installer always builds from scratch, so an existing install of the same GROMACS version doesn't stop it. It uses the toolkit in `CUDA_HOME` by full path, whatever other versions are installed or `/usr/local/cuda` points to, and installs that toolkit if it's missing (then repeat step 2 of [Pins](#pins)). The old GROMACS is replaced only after the tests pass, but that deletes and rewrites its folder, so make sure nobody is running `gmx` (`pgrep -a gmx`). gmxapi is rebuilt as part of the same run.

Remove an old toolkit only after the new build passes.
