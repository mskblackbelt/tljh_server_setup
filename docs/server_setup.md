# Server setup

How the JupyterHub server is built: manual base-system steps (sections 1–3), then `scripts/tljh_server_setup.sh` for everything else. Other guides: [GPU driver and CUDA](gpu_setup.md), [running the server](admin_guide.md) (users, limits, network rules, software), [testing checklist](testing.md), [DMZ proxy and HTTPS](dmz_proxy.md) and [Gaussian notes](gaussian_setup_notes.md).

## Base system (before TLJH)

Sections 1–3 are done by hand on the new server before running `scripts/tljh_server_setup.sh`. Section 4 is handled by the script. Hardware: AMD Threadripper PRO 7975WX (32 cores / 64 threads), 128 GB RAM, two NVIDIA RTX 4000 Ada, one 256 GB SSD and two 12 TB HDDs.

Where things live:

| Path | Location | Notes |
| --- | --- | --- |
| `/` (OS, packages), `/opt` (TLJH, conda environments) | SSD, btrfs | No redundancy. Everything here can be rebuilt from this repo's scripts. |
| `/home` | ZFS `tank/home` | Student homes, per-user quotas, back up |
| `/srv` | ZFS `tank/srv` | Shared course data and drop boxes, back up |
| `/scratch` | ZFS `tank/scratch` | Temporary job files, no backups, auto-cleanup |

### 1. Install Ubuntu Server

- Ubuntu Server 26.04.1 LTS on the SSD.
- SSD layout: EFI partition and `/` as **btrfs** (chosen at install time). Use a swap file instead of a swap partition, so it can be resized later.
- The OS, packages, `/opt` (TLJH and conda environments) live on the SSD. Keep it under about 80% full.
- Root on ZFS was considered and not chosen. The Server installer has no ZFS option in its menus. ZFS root is only possible through an autoinstall file (`layout: zfs`), the Desktop installer (marked experimental) or a manual install. On a single SSD, ZFS can detect corruption but has no second copy to repair it from, so it gains little over btrfs here.
- Don't touch the two HDDs during the install. They become the ZFS mirror in step 3.
- Install the NVIDIA driver, pin it with the kernel and CUDA toolkit, and boot with IOMMU passthrough: follow [gpu_setup.md](gpu_setup.md). GROMACS needs all of it.

### 2. Time sync (chrony)

Ubuntu 26.04 uses **chrony** instead of `systemd-timesyncd`. Its default time servers (Canonical's) don't work from this server's subnet: requests on UDP port 123 go out, but no replies come back. Use the campus DNS server instead, which also provides time:

```bash
resolvectl status        # shows the campus DNS server's address
echo "server <campus-dns-server> iburst" | sudo tee /etc/chrony/sources.d/campus.sources
sudo timedatectl set-ntp true
sudo systemctl enable --now chrony
sudo chronyc reload sources
chronyc sources -v       # "^*" beside the campus server, and Reach climbs above 0
```

If `tljh-egress` is blocking connections into campus, its settings need an `allow` line for this server on UDP 123 (see [Blocking connections into campus](admin_guide.md#blocking-connections-into-campus)).

### 3. Storage: ZFS mirror on the HDDs

One pool, `tank`, mirrors both HDDs (about 10.9 TB usable). `tank` is just the pool's name; it's the conventional example name from Sun's original ZFS docs and could be anything. Datasets: `tank/home` (`/home`), `tank/srv` (`/srv`) and `tank/scratch` (`/scratch`); see section 4 for the last two. A mirror protects against a failed drive, not against deletion, so `/home` still needs a separate backup.

1. Install ZFS and find the disks. Always use `/dev/disk/by-id/` paths, because `/dev/sdX` letters can change between boots.

   ```bash
   sudo apt update && sudo apt install zfsutils-linux
   lsblk -o NAME,SIZE,SERIAL,MODEL
   ls -la /dev/disk/by-id/ | grep -v part
   sudo wipefs -a /dev/disk/by-id/<disk1>     # only if a disk has old partitions
   sudo wipefs -a /dev/disk/by-id/<disk2>
   ```

2. Create the mirrored pool. `ashift` sets the smallest block ZFS writes to each disk, as a power of two: 2^12 = 4096 bytes, matching the drives' 4K physical sectors. Many drives report 512-byte sectors for compatibility, so set it by hand. It **can't be changed** after the pool is created.

   ```bash
   sudo zpool create -o ashift=12 tank mirror \
     /dev/disk/by-id/<disk1> /dev/disk/by-id/<disk2>
   zpool status tank
   ```

3. Create the datasets and set the pool defaults. `/home` is mounted at a temporary location until the data is copied over.

   ```bash
   sudo zfs create -o mountpoint=/mnt/newhome tank/home
   sudo zfs create -o mountpoint=/scratch tank/scratch
   sudo zfs set compression=lz4 tank
   sudo zfs set atime=off tank/home
   ```

   You don't need to create `tank/srv` or adjust `tank/scratch` here. Step 1 of `tljh_server_setup.sh` does it (see section 4).

4. Move `/home` onto ZFS. If the server is already in use, stop JupyterHub first and do a final `rsync --delete` pass.

   ```bash
   sudo rsync -aHAX --info=progress2 /home/ /mnt/newhome/
   sudo diff -rq /home /mnt/newhome
   sudo mv /home /home.bak
   sudo zfs set mountpoint=/home tank/home
   sudo zfs mount tank/home
   ```

   If `mv` fails with "Device or resource busy", the btrfs install made `/home` its own subvolume mount. Check with `findmnt /home`. If it shows btrfs, remove the `/home` line from `/etc/fstab`, run `sudo umount /home`, then repeat the steps above.

   Test logins and permissions, and keep `/home.bak` for a few days before you delete it.

5. Per-user home quotas. These are automatic: step 1 of the setup script sets a **default quota** of 10G (`HOME_DEFAULT_QUOTA` at the top of the script) on `tank/home`. It applies to every user without a quota of their own, including accounts created later, so new hub users need no extra step. It needs OpenZFS 2.4 or later; the server has 2.4.1.

   The equivalent by hand, plus per-user changes (by Linux account name, `jupyter-<name>` for hub users):

   ```bash
   sudo zfs set defaultuserquota=10G tank/home          # everyone without their own quota
   sudo zfs set userquota@jupyter-<name>=50G tank/home  # one user gets more (or less)
   sudo zfs set userquota@jupyter-<name>=none tank/home # back to the default
   zfs userspace tank/home                              # usage and quotas
   ```

   The default also applies to admin accounts; give yours a larger quota if you keep big files in your home folder.

### 4. `/srv` and `/scratch` datasets (done by the setup script)

Step 1 of `scripts/tljh_server_setup.sh` creates these datasets, or updates existing ones to match its settings. It's safe to re-run. It never moves or deletes files: if `/srv` or `/scratch` already holds files that aren't on the right dataset, it stops and says what to do. The settings (`ZPOOL`, `SCRATCH_QUOTA`, `SCRATCH_MAX_AGE`, ...) are at the top of the script; change one and re-run to apply it.

| Dataset | Mount | Settings |
| --- | --- | --- |
| `tank/srv` | `/srv` | `acltype=posix xattr=sa` (`tljh-make-dropbox` needs ACLs), `atime=off`, `setuid=off devices=off` |
| `tank/scratch` | `/scratch` | `quota=3T` (so scratch can't fill the pool `/home` is on), `atime=on relatime=on`, `setuid=off devices=off`, `com.sun:auto-snapshot=false` |
| `tank/scratch/g16` | `/scratch/g16` | inherits from `tank/scratch`; `tljh-install-gaussian` sets 3770 permissions and 7-day cleanup |

Both datasets inherit lz4 compression from `tank`. The script also creates `/scratch/users` (1777, sticky like `/tmp`) with a `README.txt`, and the cleanup rule `/etc/tmpfiles.d/tljh-scratch.conf`:

```
d /scratch/users 1777 root root ~14d
```

The daily `systemd-tmpfiles-clean` timer deletes anything inside a user's folder untouched for 14 days. The `~` keeps the per-user folders themselves.

*Why atime is on for scratch:* the cleanup deletes a file only once its access, modify, change and creation times are all older than the limit. With `atime=off`, a file that is read but never written, such as a job input, would be deleted while it's still in use. `relatime` updates the access time at most once a day, so it adds little disk work.

Backups: leave scratch out.
- No snapshots. If you use sanoid, don't give `tank/scratch` a template.
- Don't replicate the whole pool with `zfs send -R tank`, because that includes scratch. Send `tank/home` and `tank/srv` one at a time.

After the script runs, check:

```bash
zfs get -r quota,atime,relatime,acltype,compression,com.sun:auto-snapshot tank/srv tank/scratch
systemctl list-timers systemd-tmpfiles-clean.timer
```

Then do the scratch write test in the [testing checklist](testing.md#setup-and-storage).

## Running the setup script

`scripts/tljh_server_setup.sh` does everything after sections 1–3. It asks its questions first, then runs unattended. Expect 30–60 minutes (mostly TeX Live), plus 20–60 minutes if GROMACS is built. It's safe to re-run; every step checks what's already done.

### Before installing

- [ ] **Repo committed and on the server.** Commit the repo (the setup's notes record its version with `git describe`), then `git clone` it on the server, or copy the whole folder. If you copy from iCloud Drive, make sure every file is downloaded locally first, especially `config/jupyterhub_config.d/`, `templates/pchem/` and `environments/`.
- [ ] **Base system done** (sections 1–3 above): Ubuntu installed, the `tank` pool exists, and `/home` is on it.
- [ ] **Clock correct** (`timedatectl status`). If it isn't synchronized, see section 2. Downloads and certificate checks fail when the clock is far off.
- [ ] **Gaussian 16 (optional):** the Gaussian binary archive (currently the B.01 AVX2 build, `AVX2.zip`) is copied to the server. Note its path; the script asks for it.
- [ ] **GROMACS (optional):** the driver, pins and IOMMU passthrough in [gpu_setup.md](gpu_setup.md) are done, and `nvidia-smi` shows a CUDA version at least as new as `CUDA_VERSION` in `config/gromacs_build.conf`. The script installs the CUDA toolkit itself.
- [ ] **Disk space on the SSD:** `df -h /` shows plenty free. TeX Live, the CUDA toolkit, the conda environments and the GROMACS build all go there; 60 GB or more free is a rough estimate, not a measured figure.
- [ ] **Outbound network:** `curl -I https://<host>` works for tljh.jupyter.org, github.com, pypi.org, conda.anaconda.org and cdn.playwright.dev, and for GROMACS also ftp.gromacs.org, www.fftw.org and developer.download.nvidia.com.
- [ ] **Hub not reachable from outside yet.** Admin names are approved automatically for whoever signs up first, and the hub serves plain HTTP until the DMZ proxy and HTTPS are set up.
- [ ] *(optional)* Snapshot home folders first: `sudo zfs snapshot tank/home@pre-tljh`.

### Running it

From your own admin account (not root), in the repo folder:

```bash
bash scripts/tljh_server_setup.sh
```

It asks for the TLJH admin username(s), a hub password for each admin (typed without echo; blank skips that admin), the path to the Gaussian files (blank skips Gaussian), and whether to build GROMACS, shows a summary, and asks to continue. At the end it prints notes (next steps, storage, admin commands), also saved in `/var/log/tljh_server_setup/latest.txt`.

| Step | What it does |
| --- | --- |
| 1 | Creates or updates the `/srv` and `/scratch` ZFS datasets (section 4) |
| 2 | System packages: curl, git, python3, acl, nftables, full TeX Live |
| 3 | Installs TLJH with the admin account(s). The login method (sign up, admins approve) is written before the hub first starts, so there's no window where anyone can claim an account. On sudo-rs (Ubuntu's default sudo), also replaces TLJH's `exempt_group` sudoers line, which sudo-rs rejects (see Admin commands) |
| 4 | Installs the admin commands (below) in `/usr/local/sbin`, GROMACS build settings in `/usr/local/etc/tljh`, the sudo rule that lets instructors run `tljh-make-dropbox`, and the boot service for `tljh-egress` (off until you turn it on) |
| 5 | `/etc/skel-tljh` (new users' home template, with a `shared` link) and `/srv/shared/lab_data`, `/srv/shared/submissions` |
| 6 | Patches TLJH so new home folders are built from `/etc/skel-tljh` (re-run after TLJH upgrades) |
| 7 | Default limits, idle shutdown, `cron`/`at` limited to root and the admin running the script (`/etc/cron.allow`, `/etc/at.allow`), and the hub config files from `config/jupyterhub_config.d` |
| 8 | Updates conda, mamba and pip in `/opt/tljh/user` (TLJH's own Miniforge is from 2024), then JupyterLab extensions and settings (`environments/base_requirements.txt`, `config/jupyter_config.py`), WebPDF browser |
| 9 | Notebook templates (each folder in `templates/`) |
| 10 | Course kernels (`environments/*.yaml`, listed in `COURSE_KERNELS` at the top of the script) |
| 11 | uv and ty for every user, and pylsp as the JupyterLab language server, via `tljh-install-uv-ty` (see [uv and ty](admin_guide.md#uv-and-ty) and [Python language server](admin_guide.md#python-language-server)) |
| 12 | Gaussian 16 (optional), via `tljh-install-gaussian` |
| 13 | GROMACS with CUDA (optional), via `tljh-install-gromacs` |
| 14 | Reloads the proxy and hub |

### While it runs

- **Run it inside `tmux` or `screen`.** A dropped SSH connection would otherwise kill it partway through (`tmux new -s setup`; reattach with `tmux attach -t setup`).
- **uv and ty, Gaussian and GROMACS can fail without stopping the run** (steps 11 to 13). A failure is logged in `/var/log/tljh_server_setup/failures-<timestamp>.log` and listed at the top of the final notes; re-run just that installer afterwards. You can also skip GROMACS or Gaussian at first and add them later with `sudo -E tljh-install-gromacs` or `sudo tljh-install-gaussian <files>`.
- **If something fails,** fix it and re-run the script. It's safe to re-run, but it repeats the long steps, and step 3 also upgrades TLJH.

### After it finishes

1. Log in as each admin whose password was set during setup; sign up immediately (`/hub/signup`) as any admin that was skipped.
2. Set up HTTPS and the DMZ proxy: [dmz_proxy.md](dmz_proxy.md).
3. Turn on the [campus connection block](admin_guide.md#blocking-connections-into-campus) and the [SSH login rule](admin_guide.md#ssh-logins-to-the-server).
4. Work through the [testing checklist](testing.md).

### Where things are installed

| Path | What | From the repo |
| --- | --- | --- |
| `/opt/tljh/user` | Environment that runs JupyterLab for everyone | `environments/base_requirements.txt` |
| `/opt/tljh/user/envs/<name>` | Course kernels (`pchem2`, `compchem`) | `environments/*.yaml` |
| `/opt/tljh/user/etc/jupyter/` | `jupyter_config.py` (export formats, cell tags), `jupyter_server_config.json` | `config/jupyter_config.py` |
| `/opt/tljh/user/share/jupyter/notebook_templates/` | Notebook templates | `templates/<folder>/` |
| `/opt/tljh/config/jupyterhub_config.d/` | Hub settings: `resource_groups.py`, `playwright.py` (from the repo); `gaussian.py`, `gromacs.py` (written by their installers) | `config/jupyterhub_config.d/` |
| `/opt/tljh/playwright` | Headless Chromium for WebPDF export | |
| `/etc/skel-tljh` | Template for new home folders | |
| `/srv/shared/lab_data` | Course data: instructors write, everyone reads | |
| `/srv/shared/submissions` | Drop boxes, one per instructor/course | |
| `/usr/local/sbin/tljh-*` | Admin commands | `scripts/*.sh` |
| `/usr/local/bin/uv`, `uvx`, `ty` | uv and ty, for every user | `scripts/install_uv_ty.sh` (versions pinned at its top) |
| `/usr/local/etc/tljh/` | GROMACS build settings | `config/gromacs_build.conf`, `config/gromacs_cache.cmake` |
| `/etc/tljh-egress.conf` | Campus ranges, allowed services and SSH accounts for `tljh-egress` (kept on re-runs) | `config/tljh_egress.conf.example` |
| `/opt/gaussian/g16`, `/scratch/g16` | Gaussian 16 and its scratch | |
| `/opt/gromacs/<version>`, `/opt/gromacs/current` | GROMACS | |

### Admin commands

Run any of them with `--help` for details.

| Command | Who | Purpose |
| --- | --- | --- |
| `sudo -E tljh-install-kernel [-d "<label>"] <env-file>` | admins | Add or update a course kernel (`-r` rebuilds from scratch, `--remove <name>` deletes) |
| `sudo tljh-make-dropbox <folder> <instructor>` | admins; instructors for their own folders | Create or repair a submission drop box |
| `sudo tljh-install-gaussian <files>` | admins | Install or replace Gaussian 16 |
| `sudo -E tljh-install-uv-ty [--uv-version V] [--ty-version V]` | admins | Install or upgrade uv and ty (pinned versions, or `latest`); also sets up pylsp in JupyterLab (`--no-lsp` skips that) |
| `sudo -E tljh-install-gromacs` | admins | Build or upgrade GROMACS (`--gmxapi-only` re-adds the Python API to the compchem kernel; `--allow-iommu` builds without IOMMU passthrough, see [gpu_setup.md](gpu_setup.md#iommu-passthrough)) |
| `sudo tljh-egress <command>` | admins | Block new connections from the server into campus (see [Blocking connections into campus](admin_guide.md#blocking-connections-into-campus)) |

**sudo-rs note.** Ubuntu's default `sudo` is now sudo-rs. It ignores `-E` (printing "preserving the entire environment is not supported, '-E' is ignored") and rejects TLJH's `Defaults exempt_group = jupyterhub-admins` line. Step 3 removes that line and installs `/etc/sudoers.d/jupyterhub-admins-path` (`Defaults:%jupyterhub-admins !secure_path`), so hub admins keep their own `PATH` under sudo and `sudo -E pip install ...` in a hub terminal still uses `/opt/tljh/user/bin/pip`. Other users keep `secure_path`. TLJH rewrites its sudoers file on every install or upgrade, so re-run the setup script after upgrading TLJH. To pass a specific variable through, use `sudo --preserve-env=VAR,...`.
