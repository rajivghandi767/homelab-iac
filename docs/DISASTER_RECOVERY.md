# Disaster Recovery & Restores

This infrastructure treats the Target Node as ephemeral. In the event of total hardware failure, data loss, or corruption, the system can be fully recovered from encrypted remote GCS backups.

## 💾 Automated Backup Pipeline

A root-level cron job executes `backup_volumes.sh` weekly. This pipeline ensures zero-data loss through the following mechanisms:
1. **Serialization:** Multi-volume services are grouped so each container is gracefully stopped once while `tar | pigz | age` streams compressed, asymmetrically encrypted archives directly across all 4 CPU cores without staging unencrypted tarballs on disk.

2. **Logical Dumps:** Executes a `pg_dumpall` on the central Postgres engine to capture all application schemas and data.

3. **Asymmetric Encryption (`age`):** Archives are encrypted on the Raspberry Pi using **only** the public X25519 recipient (`backup_age_recipient` in `config.yml`). The private decryption identity (`backup_age_identity`) lives exclusively in Ansible Vault and never touches the Pi.

4. **Least-Privilege Offsite Replication:** Encrypted `.tar.gz.age` archives are uploaded once per run to a unique timestamped prefix (`gs://<bucket>/YYYY-MM-DD_HHMMSS/`) using a write-only GCS Service Account (`homelab-backup-uploader`, `roles/storage.objectCreator`). Even if the Pi were compromised, it cannot read, list, overwrite, or delete historical backups.

5. **Alerting:** Pushes a final status payload (Success/Failure) directly to a dedicated Discord channel, providing operational peace of mind without requiring manual log audits.

---

## ⚖️ Backup Architecture & Practical Tradeoffs

The backup and recovery topology is designed around two core priorities: zero-trust credential hygiene and minimal cloud operating costs:

* **Asymmetric Encryption + Split GCS IAM:** The Raspberry Pi holds only a public `age` recipient (`age1...`) and a write-only `roles/storage.objectCreator` service account (`homelab-backup-uploader`). Decryption and bucket reads require `backup_age_identity` and the read-only `roles/storage.objectViewer` service account (`homelab-backup-restorer`), both encrypted inside Ansible Vault and materialized only into ephemeral `0600` tempfiles on the Control Node during `restore.yml` (guaranteed deleted in `always:`).
* **Zero-Trust Push Restore:** The restore playbook auto-discovers the newest timestamped backup prefix in GCS (or uses `-e backup_prefix=YYYY-MM-DD_HHMMSS`), streams encrypted archives to an ephemeral directory on the Control Node for local `age` decryption, pushes unencrypted payloads to the Target Node over SSH, and removes all temporary files in an `always:` block.
* **Cold Storage vs. Hot Standby:** Backups use weekly compressed volume archives and logical dumps (`pg_dumpall`) uploaded to GCS. This keeps cloud hosting costs minimal and eliminates the continuous CPU, memory, and bandwidth overhead of streaming replication.
* **Streaming Multi-Core Compression:** Volume backups pipe `docker run ... alpine tar -cf - | pigz | age` directly on the host, avoiding mid-backup `apk add` downloads, halving tmpfs staging footprint, and minimizing container stop windows.

---

## 🚨 Emergency Restore Scenario: The "Total Loss" Protocol

**Scenario:** The Target Node has suffered complete drive failure, AND your local Control Node (Mac) was lost, stolen, or destroyed. You are operating from a **Brand New Control Node**.

### Phase 1: Bootstrap the New Control Node
You must first recreate the control environment.
```bash
# 1. Install CLI tools (Note: Google Cloud CLI is distributed as a Homebrew Cask)
brew install terraform uv age
brew install --cask gcloud-cli

# 2. Install required Python dependencies (Ansible + GCP auth) and Ansible collections
uv sync
uv run ansible-galaxy collection install -r ansible/requirements.yml
```

### Phase 2: Secret Zero Recovery (Ansible Vault Password)
Because this repository stores encrypted secrets directly in version control (`ansible/group_vars/all/secrets.yml`), disaster recovery does not require manually regenerating or re-downloading cloud credentials. Supplying your single Ansible Vault master password unlocks the entire fleet:

1. **Recreate the Ansible Vault Password File:** Ansible looks for your master password at a specific local path (`~/.ansible_vault_pass`). Retrieve your master password from your external password manager and inject it:
```bash
   echo "YOUR_ACTUAL_OLD_ANSIBLE_VAULT_PASSWORD" > ~/.ansible_vault_pass
   chmod 600 ~/.ansible_vault_pass
   ```

2. **Automated Ephemeral Credentials:** When you execute `restore.yml` in Phase 3, Ansible automatically decrypts `secrets.yml` and materializes `gcs_restorer_sa_key_json` (read-only GCS SA) and `backup_age_identity` (private decryption key) inside an ephemeral `0700` temp directory on the Control Node, deleting them unconditionally in `always:`.

### Phase 3: Execute the Zero-Trust Restore Playbook
The restore process is governed by a **Zero-Trust Strategy**. To protect the Target Node from handling decryption keys or bucket-read credentials directly, all downloads and `age` decryption occur locally on your Control Node before data is securely pushed to the server over SSH.

1. **Run the Restore Playbook:**
```bash
   cd ansible
   uv run ansible-playbook -i inventory/hosts.ini restore.yml
   # Or target a specific snapshot:
   uv run ansible-playbook -i inventory/hosts.ini restore.yml -e backup_prefix=2026-12-09_000000
   ```
   **What Happens Automatically:**
   * Ansible authenticates with GCS using `homelab-backup-restorer` (`roles/storage.objectViewer`), auto-discovers the newest `YYYY-MM-DD_HHMMSS` backup prefix, and pulls the encrypted `.tar.gz.age` files into an ephemeral local staging directory.

   * The archives are locally decrypted using `age` and your Vault-stored `backup_age_identity`.

   * Unencrypted archives are pushed to the Target Node over SSH.

   * Docker ephemeral containers (`alpine`) mount the volumes and extract the raw data directly into the named volumes.

   * The Control Node unconditionally deletes the ephemeral staging directory, keys, and decrypted archives in `always:`.

### Phase 4: Tier 3.5 Database Rehydration
Once the raw volumes are in place, boot the infrastructure:
```bash
uv run ansible-playbook -i inventory/hosts.ini deploy.yml
```
During execution, the `deploy.yml` playbook will pause at the **Tier 3.5** block. It will explicitly wait for the newly booted Postgres container to accept connections, pipe the logical SQL dump back into the database, and only then proceed to boot the applications (GitHub Actions Runners, Portainer, etc.) that rely on that data.

### Phase 5: Post-Restore Actions
1. **Unseal Vault:** Because Vault has been modernized to use **GCP KMS Auto-Unseal**, it will automatically decrypt its master key and unseal itself upon container boot. No manual unseal or CI pipeline execution is required!

2. **Verify Integrity:** Check Grafana dashboards and ensure all Cloudflare proxies are successfully routing traffic to the applications.