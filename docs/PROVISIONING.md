# Initial Provisioning Guide

This guide details the steps to deploy the infrastructure from scratch. It assumes you are operating from the designated **Control Node** and targeting the bare-metal **Target Node**.

## 1. Control Node Prerequisites

Ensure the Control Node has the necessary IaC binaries and runtime dependencies installed:
```bash
# 1. Install CLI tools (Note: Google Cloud CLI is distributed as a Homebrew Cask)
brew install terraform uv age
brew install --cask gcloud-cli

# 2. Install required Python dependencies (Ansible + GCP auth) and Ansible collections
uv sync
uv run ansible-galaxy collection install -r ansible/requirements.yml
```

## 2. Infrastructure Deployment (Terraform)

Terraform is responsible for configuring Cloudflare DNS records and provisioning the Google Cloud Storage (GCS) buckets used for backups.

1. **Authenticate with GCP:** Ensure your local shell is authenticated to read from the GCP Secret Manager.
```bash
   gcloud auth application-default login
   ```
2. **Initialize and Apply:**
```bash
   cd terraform
   terraform init
   terraform plan
   terraform apply
   ```

## 3. Configuration Management (Ansible)

Ansible provisions the base OS packages on the Target Node, establishes the strict directory scaffolding, dynamically generates `.env` and service configuration files from Jinja2 templates (e.g., `alertmanager.yml.j2`, `vault.hcl.j2`), and boots the Docker network.

1. **Populate Secrets:** Ensure `ansible/group_vars/all/secrets.yml` is populated and encrypted via `ansible-vault`. Ensure your vault password is saved locally at `~/.ansible_vault_pass`.

2. **Provision the Foundation:** This installs base OS packages (`age`, `curl`, `rsync`, `python3-docker`, `pigz`), configures the Docker daemon and bridge networks, and enforces host directory permissions via `foundation.yml` (assuming Docker is already installed on the Target Node).
```bash
   cd ansible
   uv run ansible-playbook -i inventory/hosts.ini foundation.yml
   ```
3. **Deploy the Stack:** This boots the containers in their required DAG order via `deploy.yml`.
```bash
   uv run ansible-playbook -i inventory/hosts.ini deploy.yml
   ```

## 4. Runner Authentication (GitHub Actions)

Application deployments run event-driven on push to `main` within each repository (`ci.yml` $\rightarrow$ `deploy.yml`), while scheduled data pipelines execute internally inside `trivia-scheduler` and `prop-ferry-scheduler` containers:

1. **GitHub App Installation:** Ensure your dedicated GitHub App is installed across all application repositories (`portfolio-website`, `silicon-valley-trail`, `prop-and-ferry`, `country-trivia-web`) with `Actions: Read and write` and `Contents: Read` permissions so the self-hosted runner containers can register cleanly.
2. **Runner Verification:** Verify on the Target Node that self-hosted runners (`pi-portfolio`, `pi-svt`, `pi-prop-ferry`, `pi-trivia`) report online in GitHub repository settings.

---

## ⚖️ Provisioning Design & Security Posture

* **Git-less Push Architecture:** The Target Node does not have git access, repository clones, or long-lived personal access tokens. Ansible renders Jinja2 templates locally on the Control Node and pushes configurations over SSH (`rsync`). Only the `root`-locked `/opt/homelab-iac/services/core/gha-runners/.env` (`0600`) holds the GitHub App ID and private key used by the ephemeral runner containers to mint short-lived installation tokens.
* **Flash Storage Wear Mitigation:** Running continuous server workloads on a MicroSD card risks premature flash failure from swap thrashing and log accumulation. The `foundation.yml` playbook moves the 4GB swapfile to external USB 3.2 storage (`/mnt/media/swapfile`), points Docker's `data-root` to `/mnt/dockerdata`, and enforces strict container log rotation (`10m`, 3 files). We deliberately accept wear on cheap, replaceable external storage to protect the core OS boot filesystem.
* **Least-Privilege File Permissions (`0600`):** Sensitive files rendered by Ansible are locked down to `mode: 0600` with minimal ownership—`.env` files are owned by `root`, while container-mounted secrets are scoped directly to their service container UID (`gcp-kms.json` → UID `100` for Vault, `init-mongo.js` → UID `999` for MongoDB, `alertmanager.yml` → UID `65534` for Alertmanager)—preventing unrelated containers and processes from reading host secrets.