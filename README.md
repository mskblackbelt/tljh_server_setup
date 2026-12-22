# Setup information for The Littlest JupyterHub (for Physical Chemistry)

This repository contains the setup scripts and files for creating a bare metal installation of [The Littlest JupyterHub](https://tljh.jupyter.org/) along with templates and Conda environments designed for use in the physical chemistry lab at Hunter College. The lab guides for that course [are also available](https://github.com/mskblackbelt/Chem357).

The server serves undergraduate lab courses (PChem, CompChem) and light research work, with per-user limits, course kernels, Gaussian 16, GROMACS (GPU), uv and ty, and pylsp as the JupyterLab language server.

## Documentation

See the [`docs`](docs/) folder:

- [`docs/server_setup.md`](docs/server_setup.md): building the server, from the base system (Ubuntu, time sync, ZFS storage) through running the setup script and what gets installed where.
- [`docs/gpu_setup.md`](docs/gpu_setup.md): the NVIDIA driver, CUDA toolkit, IOMMU setting and package pins.
- [`docs/admin_guide.md`](docs/admin_guide.md): running the server: users, limits and hub groups, blocking connections into campus, SSH logins, and software.
- [`docs/testing.md`](docs/testing.md): the testing checklist.
- [`docs/dmz_proxy.md`](docs/dmz_proxy.md): the nginx reverse proxy in the DMZ that serves one or more hubs over HTTPS, and each hub's TLJH HTTPS settings.
- [`docs/gaussian_setup_notes.md`](docs/gaussian_setup_notes.md): decisions and test results behind the Gaussian 16 install.

## Quick start

On a prepared server (sections 1–3 of `docs/server_setup.md`), from your own admin account:

```bash
bash scripts/tljh_server_setup.sh
```

## Repository layout

| Folder | Contents |
| --- | --- |
| `scripts/` | `tljh_server_setup.sh` and the admin commands it installs (`tljh-install-kernel`, `tljh-make-dropbox`, `tljh-install-gaussian`, `tljh-install-gromacs`, `tljh-install-uv-ty`, `tljh-egress`) |
| `config/` | Jupyter export settings (`jupyter_config.py`), hub settings (`jupyterhub_config.d/`), GROMACS build settings, settings template and boot service for `tljh-egress` (blocks connections into campus), SSH login rule (`sshd_tljh_login.conf`), DMZ nginx proxy template (`nginx/`; the real config goes in the gitignored `nginx/local/`) |
| `environments/` | Packages for the JupyterLab environment (`base_requirements.txt`) and the course kernels (`*_env.yaml`) |
| `templates/` | Notebook and LaTeX report templates, one folder per course |
| `docs/` | Documentation (above) |
| `sample_reports/` | Example student reports |
