# Running the server

Day-to-day administration: users and limits, connections into campus, SSH logins, and the installed software. The admin commands (`tljh-*`) are listed in [server_setup.md](server_setup.md#admin-commands).

## Users, limits and groups

- **Accounts:** people sign up at `/hub/signup` and an admin approves them at `/hub/authorize` (NativeAuthenticator). Admins are approved automatically. Each hub user `name` gets a Linux account `jupyter-name`, created at first login.
- **Sign-in rules** (set with `tljh-config` in setup step 3; see the [NativeAuthenticator options](https://native-authenticator.readthedocs.io/en/latest/options.html)): passwords need at least 10 characters and can't be a common password (checked at sign-up and password change; existing passwords keep working). Five wrong passwords in a row block that username for 10 minutes; the count lives in the hub's memory, so `sudo tljh-config reload hub` clears a lockout. Sign-up asks for an email address (shown at `/hub/authorize`, to match sign-ups to the class roster) and a tick on the [CUNY Policy on Acceptable Use of Computer Resources](https://www2.hunter.cuny.edu/hr/repository/updated-policies/ComputerUsePolicy.pdf). Usernames must be 2-24 characters of lowercase letters, digits, `_` or `-`, starting with a letter (`username_pattern`; this keeps `jupyter-<name>` within Linux's 32-character limit). The pattern applies at login too, so an existing account that doesn't match is locked out; the setup script warns about any. To change a rule: `sudo tljh-config set auth.NativeAuthenticator.<setting> <value>`, then `sudo tljh-config reload hub`.
- **Admin passwords:** the setup asks for a hub password for each admin (at least 10 characters, not a common password) and stores it as NativeAuthenticator's own approved record (a bcrypt hash; the password itself is never written to disk or put on a command line). Those admins log in at `/hub/login` straight away. An admin skipped there must sign up at `/hub/signup` right after setup, before the hub is reachable from outside: admin usernames are approved automatically, so whoever signs up first under one becomes that admin. Change a password at `/hub/change-password`, or re-run the setup and enter a new one.
- **Scheduled jobs:** `cron` and `at` jobs run outside users' Jupyter servers (and so outside their limits and GPU restriction), so only accounts listed in `/etc/cron.allow` and `/etc/at.allow` may use them: root and the admin who ran the setup script. Add other admins by hand, one username per line.
- **Home quota:** 10 GB per user by default. Give someone more with `sudo zfs set userquota@jupyter-<name>=<size> tank/home`; `zfs userspace tank/home` shows usage. See [Storage](server_setup.md#3-storage-zfs-mirror-on-the-hdds).
- **Idle shutdown:** a server with no activity for 1 hour is stopped. Running kernels are lost; saved files are not.
- **Default limits:** 4 CPUs and 8 GB per user's server (`tljh-config set limits.cpu` / `limits.memory`). CPUs are logical CPUs (threads): the machine has 64 on 32 cores. Limits are ceilings, not reservations. Going over the memory limit kills that user's kernel.
- **Hub groups** (`config/jupyterhub_config.d/resource_groups.py`): members get more, and only the `gpu` group can use the GPU (everyone else's server has no GPU devices). A user in several groups gets the largest CPU and memory of them.

  | Hub group | CPUs | Memory | GPU |
  | --- | --- | --- | --- |
  | (everyone) | 4 | 8 GB | no |
  | `instructors` | 8 | 16 GB | no |
  | `research` | 16 | 32 GB | no |
  | `gpu` | – | – | yes |

  Add members on the Admin page (`/hub/admin`, "Groups") using hub usernames (`jdoe`, not `jupyter-jdoe`). Changes apply when the user's server next starts. To change the limits, edit `resource_groups.py`, re-run the script (or copy the file into `/opt/tljh/config/jupyterhub_config.d/`), then `sudo tljh-config reload hub`.
- **Thread defaults:** `SET_THREAD_DEFAULTS` in `resource_groups.py` sets `OMP_NUM_THREADS` (and Gaussian's default processors and memory) to each server's limits.
- **Instructors (Linux group):** for drop boxes and `lab_data`, instructors also need the Linux group: `sudo usermod -aG jupyterhub-instructors jupyter-<name>`. This is separate from the `instructors` hub group above.

## Blocking connections into campus

Hub users can run any program, so without a block the server is a way around the campus firewall. `tljh-egress` rejects every **new** connection from the server to campus addresses, on all ports, for every account including root. These still work:

- replies to connections opened from outside, such as the reverse proxy and admins' SSH logins
- the internet, and traffic within the server
- campus services listed in the settings (DNS, time server)
- SSH into campus for accounts or groups you list by hand, either anywhere or to one address only

The setup script installs it switched off. Turn it on in this order:

1. Fill in the settings: `sudo nano /etc/tljh-egress.conf`. Add the campus's **public** address ranges (ask the network team; include IPv6 if used), the DMZ proxy's address if it is outside them, and the campus DNS and time servers. Real addresses stay out of this repo.
2. Log without blocking for a few days:

   ```bash
   sudo tljh-egress check
   sudo tljh-egress log
   sudo tljh-egress report        # who would have been blocked, and from what
   ```

   Add an `allow` line for anything the server needs, then `sudo tljh-egress reload`.
3. Block on trial: `sudo tljh-egress enforce`. It goes back to log-only after 10 minutes by itself, and so does a reboot. Meanwhile, open a **new** SSH session and load the hub through the proxy.
4. If both work, keep it: `sudo tljh-egress confirm`.

**SSH exceptions.** The list starts empty; hub admins aren't added automatically. Changes take effect at once, without restarting anyone's server.

```bash
sudo tljh-egress allow-ssh jupyter-<name>                    # anywhere on campus
sudo tljh-egress allow-ssh jupyter-<name> <cluster-ip>       # one machine only
sudo tljh-egress remove-ssh jupyter-<name>                   # removes all of that account's lines
```

To give a class SSH access to one computational cluster, use a Linux group:

```bash
sudo groupadd cluster-users
sudo usermod -aG cluster-users jupyter-<name>                # repeat for each student
sudo tljh-egress allow-ssh @cluster-users <cluster-ip>       # add a port at the end if it isn't 22
```

Members are looked up when the rules load, so run `sudo tljh-egress reload` after changing the group. What those students can reach *from* the cluster is up to the cluster.

**On several servers.** Each server has its own `/etc/tljh-egress.conf`, so one can allow a cluster that another doesn't.

To undo everything: `sudo tljh-egress off` (also after a reboot). `sudo tljh-egress status` shows the current mode.

**Limits.** Anyone with root, including hub admins (they have sudo), can turn it off. Users can still reach the internet, including SSH to outside machines. Connections already open when blocking starts stay open until they end. If the rules can't load at boot, the hub still starts without them; check `systemctl status tljh-egress`.

## SSH logins to the server

By default, any hub user can log in over SSH: hub accounts have no password, but Ubuntu's sshd still accepts a key that the user puts in their own `~/.ssh/authorized_keys`. `config/sshd_tljh_login.conf` limits logins to the Linux group `ssh-login`, whose members you add by hand. Add ordinary login accounts, not hub accounts (`jupyter-<name>`): hub users, hub admins included, work through the hub. SSH from the server *out* to campus is separate; see [Blocking connections into campus](#blocking-connections-into-campus).

The setup script doesn't install this. Do it from an SSH session that you **keep open** until the end. Members first:

```bash
sudo groupadd -f ssh-login
sudo usermod -aG ssh-login <account>          # repeat for each account, your own first
whoami; getent group ssh-login                # your own login must be listed here
```

Then set a 10-minute automatic undo, install the rule and load it:

```bash
sudo systemd-run --unit=ssh-login-undo --on-active=10min sh -c \
  'rm -f /etc/ssh/sshd_config.d/10-tljh-login.conf; systemctl try-reload-or-restart ssh'
sudo install -m 0644 config/sshd_tljh_login.conf /etc/ssh/sshd_config.d/10-tljh-login.conf
sudo sshd -t && sudo systemctl try-reload-or-restart ssh
```

Open a **second** SSH session. If it works, keep the rule with `sudo systemctl stop ssh-login-undo.timer`. If not, wait for the undo.

Later, allow someone with `sudo usermod -aG ssh-login <account>` and remove them with `sudo gpasswd -d <account> ssh-login`. Both count from the next login. To undo everything, delete `/etc/ssh/sshd_config.d/10-tljh-login.conf` and run `sudo systemctl try-reload-or-restart ssh`. Root can't log in over SSH either, unless root is added to `ssh-login`.

## Software

- **Course kernels:** `pchem2` ("Python (PChem Lab)", Python 3.14, psi4, nglview, ir_visuals_widget) and `compchem` ("Python (CompChem)", Python 3.13, matmalib, py3Dmol, Open MPI + mpi4py for gmxapi; gmxapi added by the GROMACS installer, built with the env's `mpicxx`). The default Python kernel stays the TLJH environment.
- **Gaussian 16:** see [gaussian_setup_notes.md](gaussian_setup_notes.md). Every hub user can run `g16` from a terminal or notebook cell.
- **GROMACS 2026.4:** built from source with CUDA by `tljh-install-gromacs`; version and options in `config/gromacs_build.conf` and `config/gromacs_cache.cmake`. `gmx` is on every user's PATH; mdrun counts all 64 logical CPUs, so users should run `gmx mdrun -ntmpi 1 -ntomp $OMP_NUM_THREADS`.
- **uv and ty:** `uv`, `uvx` and `ty` are on every user's PATH, for use in a terminal (details [below](#uv-and-ty)).
- **Python language server:** pylsp, for errors and completions in JupyterLab (details [below](#python-language-server)).
- **Exports:** HTML, LaTeX, Markdown, Notebook, PDF (LaTeX), Python and WebPDF in "Save and Export Notebook As". Cells tagged `remove_cell`/`hide_cell`, `remove_input`/`hide_input` or `remove_output`/`hide_output` are left out of exports.

### uv and ty

`tljh-install-uv-ty` (setup step 11) downloads the uv and ty release archives from github.com, checks each against the SHA-256 file published beside it, and installs `uv`, `uvx` and `ty` in `/usr/local/bin`. The versions are pinned at the top of `scripts/install_uv_ty.sh` (uv 0.13.5, ty 1.5.0 at the time of writing). Read the release notes before moving a pin. To upgrade, edit the pins and re-run the setup or the command, or run `sudo -E tljh-install-uv-ty --uv-version <V> --ty-version <V>` (a version can be `latest`).

- **Environments stay per user.** Everything uv creates is in the user's own home folder and counts against the home quota: project `.venv` folders, the package cache (`~/.cache/uv`), Pythons that uv downloads (`~/.local/share/uv/python`) and `uv tool install` programs (`~/.local/share/uv/tools`, linked from `~/.local/bin`). The cache can get large; `uv cache prune` or `uv cache clean` shrinks it. Nothing is shared except the programs.
- **`uv self update` does not work** for these copies (users cannot write `/usr/local/bin`). Update by re-running the installer.
- **ty is a command-line type checker here,** not part of JupyterLab. To check a script against a course kernel's packages: `ty check --python /opt/tljh/user/envs/pchem2 script.py`.
- **Network.** The installer needs github.com. Users running `uv pip install` or `uv add` need pypi.org (or a mirror) from their servers, and `uv python install` needs whatever host uv downloads Pythons from.

### Python language server

pylsp (`python-lsp-server`) underlines errors and offers completion, hover help and go to definition in JupyterLab's notebooks and `.py` files. The package comes from `environments/base_requirements.txt` (step 8). `tljh-install-uv-ty` (step 11) writes its settings as a `LanguageServerManager.language_servers` entry in `/opt/tljh/user/etc/jupyter/jupyter_server_config.json`, next to the settings step 8 writes, and removes the ty entry that earlier versions put there. Users get changes when their server next starts.

- **What it reports:** undefined names, syntax errors, and unused imports or variables (from pyflakes). Style checks (spacing, line length, docstrings) are off, and stay off if a style checker is installed later. Users can change this for themselves in Settings > Settings Editor > Language Servers.
- **No clutter in home folders.** `requires_documents_on_disk` is false in our entry. pylsp's default would make JupyterLab write a `.virtual_documents` folder in each home. Folders already there can be deleted.
- **It only completes the JupyterLab environment's packages.** pylsp looks in `/opt/tljh/user`, not in the environment of the notebook's kernel, so packages that only a course kernel has get no completion from it. They are not marked as errors. Once the notebook is running, the kernel provides its own completions.
- **The first completion for a large package can come up empty,** because pylsp is still reading the package. Press Tab again.
