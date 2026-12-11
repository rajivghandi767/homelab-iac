# Homelab Infrastructure as Code (IaC)

Welcome to my infrastructure repository. This project is a fully automated, secure bare-metal homelab built from the ground up using Infrastructure as Code (IaC). It acts as the central hub for hosting my personal applications in a true production-grade environment. I built this to bridge the gap between development and operations, applying real-world DevOps practices, zero-data-loss disaster recovery, and declarative configuration management to my own workloads.

## 🎯 Project Intent & Impact

This project was built to transition a manual home networking setup into a resilient, production-ready environment. Key achievements include:
* **100% Declarative Infrastructure:** Eliminated configuration drift by managing 8+ containerized backend services, DNS records, and cloud storage buckets using **Ansible** and **Terraform**.

* **Zero-Trust Disaster Recovery:** Engineered an automated, asymmetrically encrypted weekly backup pipeline using `pigz`, `age`, and write-only Google Cloud Storage (GCS) service accounts that allows for full bare-metal recovery with zero data loss.

* **FinOps & Resource Efficiency:** Architected an enterprise-grade CI/CD and observability pipeline using 100% Free and Open Source Software (FOSS). The entire cloud footprint operates at near-zero cost (~$0.05 to $1.00/month for GCS encrypted backups, and ~$12/year for the custom domain).

* **End-to-End Event Alerting:** Integrated comprehensive Discord webhooks across the entire operational lifecycle. Real-time notifications (Success/Failure) are dispatched for CI/CD builds, app deployments, base container updates, and automated remote backups.
> [!NOTE]
> **CI/CD Evolution:** Hosted applications deploy autonomously via event-driven **GitHub Actions** pipelines (offsite builds on `ubuntu-24.04-arm` followed immediately by serialized edge deployments on self-hosted Raspberry Pi runners using host-level `flock` synchronization), while scheduled data pipelines run autonomously inside dedicated in-app container schedulers (`trivia-scheduler` daily and `prop-ferry-scheduler` Wed/Sun at `02:30 AM` `America/New_York`)—eliminating legacy Jenkins JVM overhead, external cron orchestrators, GitHub `schedule:` queue jitter, and resource lock contention on the Raspberry Pi.
> The legacy Jenkins infrastructure has been preserved for historical context in the [`archive/jenkins-pipeline`](https://github.com/rajivghandi767/homelab-iac/tree/archive/jenkins-pipeline) branch.

## 🚀 Hosted Production Workloads

This infrastructure serves as the live production host for my active full-stack development portfolio. Each application lives in its own dedicated repository and is dynamically provisioned into the environment via the GitHub Actions CI/CD pipeline:

*   **Country Trivia Game:** A full-stack Django/React application integrating Gemini AI to dynamically generate trivia questions and facts. It utilizes custom REST APIs and a dedicated containerized `trivia-scheduler` service for continuous daily data generation.
    *   [Play Live](https://trivia.rajivwallace.com) | [Source Code](https://github.com/rajivghandi767/country-trivia-web)

*   **Prop & Ferry:** A travel search and logistics platform using Django and TypeScript. It utilizes a dedicated containerized `prop-ferry-scheduler` service for scheduled, asynchronous web scraping and route data aggregation, decoupling heavy tasks from the main application thread.
    *   [Live Site](https://prop-ferry.rajivwallace.com) | [Source Code](https://github.com/rajivghandi767/prop-and-ferry)

*   **Silicon Valley Trail:** A state-driven web game powered by a custom Django event engine that orchestrates location tracking, weather systems, and player actions, consumed by a Vite/React frontend.
    *   [Play Live](https://svt.rajivwallace.com) | [Source Code](https://github.com/rajivghandi767/silicon-valley-trail)

*   **Portfolio Website:** A containerized Django/React application featuring a custom backend CMS for blog posts, project showcases, and automated contact routing.
    *   [Live Site](https://rajivwallace.com) | [Source Code](https://github.com/rajivghandi767/portfolio-website)

## 🏛️ Infrastructure Architecture & Resource Constraints

This entire environment runs in production on a single bare-metal Raspberry Pi 4B (8GB RAM). To maintain high availability across multiple distinct applications (Django/React stacks) while operating under strict memory constraints, the homelab enforces a centralized caching and database architecture:

- **Centralized Redis Store:** A single lightweight Redis container handles caching for all applications simultaneously, configured with an absolute memory ceiling of `256MB` and persistence disabled (`--save "" --appendonly no`) to prevent out-of-memory (OOM) cascading failures and eliminate flash storage write thrashing.
- **Centralized PostgreSQL Core:** Rather than spinning up individual database containers for each app, a single highly-optimized PostgreSQL instance serves all workloads. Distinct databases and user roles are dynamically provisioned via initialization scripts to securely isolate application data while minimizing container overhead.
- **Eviction Policy (`allkeys-lru`):** Ensures that stale cache data is aggressively pruned, allowing all applications to dynamically share the Redis memory pool without requiring individual instances.
- **Decoupled Architecture:** By offloading intensive ORM queries and third-party API results to memory, CPU utilization and disk I/O on the Raspberry Pi are kept to an absolute minimum during traffic spikes.

### 📐 Capacity Planning & Sizing Philosophy

The host node actively orchestrates **33 concurrent containers** (applications, schedulers, data layers, edge runners, and observability) within a **~4.3 GiB RAM footprint**, leaving **~3.4 GiB available** for the Linux kernel's buffer/cache and maintaining near-zero swap usage (~77 MiB). Rather than over-allocating resources, the stack is tuned for stability and predictable headroom:

* **Predictable Memory over Raw Thread Count:** Rather than configuring high worker counts that risk memory balloons on ARM hardware, each Django backend is standardized on **2 Gunicorn workers with 2 threads (`gthread`)** (~120–150MB RSS). While this intentionally caps un-cached in-flight concurrency to 4 requests per application, pairing it with Redis cache-aside keeps API latencies at **6–15ms**. By Little's Law ($N = \text{RPS} \times T$), the fleet's 16 combined threads comfortably sustain **250–350 RPS**—supporting **600–1,200 active concurrent users** at typical 2–5s human think times without premature horizontal scaling.
* **Shared Data Multi-Tenancy:** A single PostgreSQL engine and volatile Redis instance serve all applications through isolated schemas, catalogs, and roles (`01-init-users.sh`). This eliminates over 600MB of idle memory compared to running separate database runtimes per app. We accept the shared failure domain because automated weekly backups and off-peak cron maintenance provide a resilient safety net.
* **Storage Tiering & Flash Endurance:** The host uses a dual-drive architecture: a MicroSD card for the core OS boot and an external USB 3.2 drive for volatile container workloads. High-churn I/O—including Docker's `data-root` (`/mnt/dockerdata`), a 4GB swap safety net (`/mnt/media/swapfile`), and rotated container logs (`10m`, 3 files)—is routed away from the MicroSD card, absorbing wear on replaceable external storage to guarantee zero write-exhaustion corruption on the root filesystem.

## 💻 Environment Topology

This infrastructure strictly enforces a separation of concerns using a dual-node architecture model:

* **Control Node (Macbook):** The secure local workstation where development, secret management (via Ansible Vault), and the execution of Terraform/Ansible commands take place. No raw secrets are ever committed to version control (`.gitignore` enforces this).

* **Target Node (Raspberry Pi 4B w/ 8GB RAM):** The bare-metal production server running a headless DietPi/Debian OS. This node executes the containerized workloads and operates on a principle of ephemeral state.

## 📂 Directory Structure

The repository is organized by lifecycle boundaries to prevent state drift and secure secret injection:

```text
📦 homelab-iac/
├── 🗄️ ansible/                 # Core configuration management
│   ├── 🔐 group_vars/          # Encrypted Vault variables and configs
│   ├── 📋 inventory/           # Target Node definitions
│   ├── 🚀 deploy.yml           # Orchestrates the service DAG
│   ├── 🧱 foundation.yml       # Provisions base OS and dependencies
│   └── 🚑 restore.yml          # Zero-trust disaster recovery pipeline
├── 📚 docs/                    # Architectural and operational documentation
├── 📜 scripts/                 # Backup & write-only GCS upload utilities (backup_volumes.sh, gcs_upload.py)
├── 🐳 services/                # Docker Compose definitions (The Stack)
│   ├── 📦 apps/                # External application workloads
│   ├── ⚙️ core/                # GitHub Actions, Nginx, Pihole, Portainer, UniFi, Vault, Watchtower
│   ├── 🗃️ database/            # Postgres, pgAdmin, Redis
│   ├── 🍿 media/               # Jellyfin
│   └── 📈 monitoring/          # Prometheus, Grafana, Alertmanager, cAdvisor, Node & Postgres Exporters
├── ☁️ terraform/               # Cloud provisioning (GCS, Cloudflare)
├── 📦 pyproject.toml           # Control Node Python dependencies (Ansible, GCP Auth)
└── 🔒 uv.lock                  # Deterministic uv lockfile
```

## 🚨 IN CASE OF EMERGENCY (ICE)
If the primary server has catastrophically failed or the Control Node is lost, proceed directly to the **[Disaster Recovery & Restores](docs/DISASTER_RECOVERY.md)** guide for instructions on bootstrapping a new Control Node and executing a zero-data-loss recovery.

## 📖 Documentation Navigation

* **[Architecture & Services Design](docs/ARCHITECTURE.md)** - Details the network segmentation, traffic ingress, and service layers.

* **[Provisioning Guide](docs/PROVISIONING.md)** - Step-by-step instructions for installing dependencies, authenticating Terraform, and deploying a fresh environment.

* **[Disaster Recovery & Restores](docs/DISASTER_RECOVERY.md)** - Emergency playbooks for restoring the environment, including the Total Loss Protocol.

---

## 📬 Let's Connect

**Rajiv Wallace**  
*Self-taught Software Engineer based in NYC (originally from Dominica 🇩🇲). Aviation nerd, Formula One fan, Chelsea FC supporter, and passionate about robust Backend Development and bare-metal DevOps.*

[![LinkedIn](https://img.shields.io/badge/LinkedIn-0A66C2?style=flat-square&logo=linkedin&logoColor=white)](https://www.linkedin.com/in/rajiv-wallace)
[![Email](https://img.shields.io/badge/Email-EA4335?style=flat-square&logo=gmail&logoColor=white)](mailto:dev@rajivwallace.com)
[![Portfolio](https://img.shields.io/badge/Portfolio-000000?style=flat-square&logo=dev.to&logoColor=white)](https://rajivwallace.com)
