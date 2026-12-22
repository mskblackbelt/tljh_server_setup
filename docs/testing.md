# Testing checklist

Work through this after the first run of the setup script, and again after major changes. Use a test student account for anything marked *(student)*, and delete it afterwards. The full list has not been run on the new server yet; items already checked are ticked or say "Confirmed" with the date.

## Setup and storage

- [x] The setup script finishes without errors, and `/var/log/tljh_server_setup/latest.txt` lists everything as installed.
- [ ] `zfs get -r quota,atime,relatime,acltype,compression,com.sun:auto-snapshot tank/srv tank/scratch` matches [the dataset settings](server_setup.md#4-srv-and-scratch-datasets-done-by-the-setup-script), and `systemctl list-timers systemd-tmpfiles-clean.timer` shows the cleanup timer.
- [ ] *(student)* Scratch write test in a JupyterLab terminal: `mkdir -p /scratch/users/$USER && touch /scratch/users/$USER/write-test && ls -l /scratch/users/$USER`. On "Permission denied" or "Read-only file system", check `ls -ld /scratch/users` (should be `drwxrwxrwt root root`) and the user's unit (`systemctl cat jupyter-<name>`).
- [ ] *(student)* A new home folder contains the `shared` link, and `~/shared/lab_data` is readable.
- [ ] Home quota: `zfs get defaultuserquota tank/home` shows 10G (confirmed Dec 2026); *(student)* after first login, `zfs userspace tank/home` lists `jupyter-<name>` with a 10G quota, and writing past it fails: `head -c 11G /dev/urandom > ~/big` stops with "Disk quota exceeded" (random data, because lz4 compression would shrink a file of zeros to almost nothing; takes a few minutes). Delete `~/big` afterwards.

## Accounts, limits and groups

- [ ] Right after installing, `sudo tljh-config show` lists `auth: type: nativeauthenticator.NativeAuthenticator`, and the login page offers "Sign up" (not TLJH's "first use" login).
- [ ] Each admin whose password was set during setup logs in at `/hub/login` with it.
- [ ] Sign up a test student at `/hub/signup`, approve at `/hub/authorize`, log in.
- [ ] Sign-up refuses a 9-character password and a common one (`qwertyuiop`), asks for an email address, and keeps "Create User" greyed out until the acceptable-use box is ticked (its link opens the CUNY policy). Sign-up also refuses the usernames `1student` and `a.b`. The test student's email shows at `/hub/authorize`.
- [ ] Five wrong passwords for the test student, then the right one, still fails; it works again after 10 minutes (or after `sudo tljh-config reload hub`).
- [ ] *(student)* `crontab -l` in a JupyterLab terminal says the user isn't allowed to use cron (if cron is installed: `which crontab`).
- [ ] *(student)* `systemctl show jupyter-<name> -p CPUQuotaPerSecUSec -p MemoryMax` shows `CPUQuotaPerSecUSec=4s` and `MemoryMax=8589934592` (8 GB); `echo $OMP_NUM_THREADS` in a terminal prints 4.
- [ ] Add the test user to `research` on the Admin page, restart their server: limits become 16 CPUs / 32 GB and `OMP_NUM_THREADS` 16.
- [ ] Idle shutdown stops an idle server after about an hour.
- [ ] A long job that prints nothing for over an hour (e.g. a `sleep`-based script in a notebook cell): note whether the idle shutdown kills it.

## GPU access

- [ ] *(student, not in `gpu`)* `ls /dev/nvidia*` finds nothing, and the JupyterLab terminal still works.
- [ ] Add the test user to `gpu`, restart their server: `nvidia-smi` works.

## uv, ty and the language server

- [ ] *(student)* In a hub terminal, `uv --version`, `uvx --version` and `ty --version` work.
- [ ] *(student)* In a scratch folder: `uv venv && uv pip install requests` creates `.venv` in that folder, and the uv cache appears under that user's own `~/.cache/uv`.
- [ ] *(student, after restarting the server)* Open a `.py` file and a notebook: the status bar says "Fully initialized" for the language server, and a deliberate undefined name (`print(not_defined)`) is underlined, while untidy spacing (`x=1`) and `display(1)` in a notebook are not. `np.linsp` + Tab offers `linspace` (after `import numpy as np`; press Tab again if the first try shows nothing). No `.virtual_documents` folder appears in the home folder.
- [ ] `uv self update` fails with a clear message (expected); upgrading is done by the admin.

## Kernels, widgets and exports

- [ ] In "Python (PChem Lab)": nglview, py3Dmol and the IR widget all render.
- [ ] In "Python (CompChem)": `import matmalib` works (and `import gmxapi`, if GROMACS was built).
- [ ] *(student)* Export a notebook as PDF (LaTeX) and as WebPDF; tagged cells are left out.
- [ ] *(student)* The `pchem` templates appear in the Template launcher.

## Drop boxes

- [ ] `sudo tljh-make-dropbox <name>_<course>_<term> jupyter-<instructor>`; as a student, save a file into it; another student can see the name but not open it; the instructor can open it.

## Gaussian 16

- [ ] `tljh-install-gaussian` reports "Test passed" with E(RHF) matching Gaussian's reference (−74.9607232751), and on this AMD server reports `PGI_FASTMATH_CPU=haswell` (see [gaussian_setup_notes.md](gaussian_setup_notes.md)).
- [ ] *(student)* `echo $PGI_FASTMATH_CPU` in a JupyterLab terminal prints `haswell`.
- [ ] *(student)* A small job from a JupyterLab terminal (`g16 < input.com > output.log`) and from a notebook cell (`!g16 ...`) both end with "Normal termination", with the server's GPU and device access restricted (checks that shared memory still works).

## GROMACS

- [ ] `tljh-install-gromacs` completes, including `make check`. Confirmed Dec 2026: 2026.4 builds with CUDA 13.5 (nvcc 13.5.79, driver 620.73.04) and passes `make check` with `iommu=pt`; the same was confirmed with CUDA 13.4 in Oct 2026. `import gmxapi` (0.5.0a1) works in the compchem kernel; a "GLIBCXX" error there would mean the env needs `libstdcxx>=15`.
- [ ] `tljh-install-gromacs` prints "IOMMU check: 2 GPUs, peer-to-peer not blocked", and `make check` passes the multi-rank tests (`MdrunTestsTwoRanks`, `MdrunMpi2RankPmeTests`, `regressiontests/complex`); `sudo dmesg | grep -c IO_PAGE_FAULT` stays at 0.
- [ ] `gmx --version` as a test user shows `GPU support: CUDA`.
- [ ] *(gpu group)* A short GPU run with `gmx mdrun -ntmpi 1 -ntomp $OMP_NUM_THREADS` uses the GPU.
- [ ] Later, with real workloads: benchmark `GMX_SIMD=AVX_512` against `AVX2_256` (set in `config/gromacs_cache.cmake`).

## Network and access

- [ ] HTTPS through the DMZ proxy works from off campus ([dmz_proxy.md](dmz_proxy.md#5-test)). Off-campus access confirmed Dec 2026.
- [ ] `chronyc sources -v` shows Reach above 0 ([Time sync](server_setup.md#2-time-sync-chrony)). Confirmed Dec 2026.
- [ ] With `tljh-egress` blocking: *(student)* `ssh <campus-host>` and `curl -m 5 https://<campus-host>` both fail at once with "No route to host", `curl -I https://pypi.org` works, and a new admin SSH login and the hub through the proxy still work.
- [ ] After `sudo tljh-egress allow-ssh jupyter-<student>`, `ssh <campus-host>` connects for that student but `curl` to it still fails. Remove them again afterwards.
- [ ] With a destination-limited exception (`allow-ssh jupyter-<student> <cluster-ip>`), that student can SSH to the cluster but not to another campus machine.
- [ ] With the SSH login rule in place: a test student with a key in `~/.ssh/authorized_keys` gets "Permission denied", a hub admin's `jupyter-<name>` account is refused too, and a member of `ssh-login` can log in.
- [ ] After a reboot, `sudo tljh-egress status` shows "Now: enforce".
