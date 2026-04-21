# AfriPay DevOps — Practical Assessment
**Candidate:** Ariel Mnang'at | **Role:** DevOps Engineer, M-PESA Africa | **April 2026**

---

## Quick Start — Run Locally

```bash
# 1. Clone the repository
git clone https://github.com/arielpoghon/afripay-devops.git
cd afripay-devops

# 2. Set up environment variables
cp .env.example .env
# Edit .env with your local values (no real credentials needed for local dev)

# 3. Start the full stack (app + PostgreSQL + nginx)
docker-compose up --build

# 4. Verify everything is running
curl http://localhost:8000/health
curl http://localhost:8000/ready
curl http://localhost:8000/api/v1/payment/status
```

The app starts on port `8000` (nginx). The Go API and database are on an internal network — not directly exposed to the host.

**Requirements:** Docker 24+ and Docker Compose v2+. No cloud account needed.

---

## Project Structure

```
afripay-devops/
├── app/
│   ├── main.go              # Go API (health, readiness, payment status)
│   ├── Dockerfile           # Multi-stage build — final image < 15MB
│   ├── go.mod
│   └── go.sum
├── nginx/
│   └── default.conf         # Reverse proxy config
├── terraform/
│   └── main.tf              # AWS infrastructure (VPC, ECS, RDS, IAM)
├── .github/
│   └── workflows/
│       └── ci-cd.yml        # Full CI/CD pipeline
├── docker-compose.yml       # Local development stack
├── .env.example             # Environment variable template
├── .gitignore
├── PART2-Strategy.md        # AfriPay case study answers
└── README.md
```

---

## API Endpoints

| Endpoint | Method | Description |
|---|---|---|
| `/health` | GET | Service health + database connectivity check |
| `/ready` | GET | Readiness probe (used by load balancer) |
| `/api/v1/payment/status` | GET | USSD payment gateway status |

---

## CI/CD Pipeline

The pipeline is defined in `.github/workflows/ci-cd.yml` and has 5 stages:

### Stage 1 — Lint & Test (every pull request)
Runs `go vet`, `staticcheck`, and unit tests with the race detector enabled. Enforces a 60% test coverage floor. Pull requests cannot be merged if this stage fails. Goal: catch bugs before they reach main.

### Stage 2 — Build & Push (on merge to main)
Builds the Docker image using the multi-stage Dockerfile. Tags the image with the short commit SHA (e.g. `sha-abc1234`) for full traceability. Runs a Trivy security scan — the build fails if HIGH or CRITICAL CVEs are found. Pushes to Amazon ECR with immutable tags.

### Stage 3 — Deploy to Staging (automatic after Stage 2)
Updates the ECS staging service to the new image using a rolling deployment. Blocks until ECS confirms all tasks are healthy. If the staging deployment fails, the pipeline stops and production is never touched.

### Stage 4 — Deploy to Production (manual approval required)
Pauses for a human to approve in the GitHub UI. After approval, registers a new ECS task definition with the specific SHA tag (never `:latest` in production) and updates the ECS production service. Always deploys a pinned, verified image.

### Stage 5 — Rollback (manually triggered via `workflow_dispatch`)
Takes a `rollback_tag` input (e.g. `sha-abc1234`). Registers a new task definition pointing to the specified old image and updates the ECS service. ECS replaces running tasks with the old image. Target time: under 5 minutes from trigger to healthy service.

---

## Architecture Diagram

```
                        ┌─────────────────────────────────────────────────────┐
                        │                  AWS VPC (10.0.0.0/16)              │
                        │                                                      │
   Users (USSD/App)     │   ┌─────────────────┐     ┌─────────────────┐      │
         │              │   │  Public Subnet   │     │  Public Subnet  │      │
         │ HTTPS        │   │  (AZ-1)         │     │  (AZ-2)         │      │
         ▼              │   │                  │     │                 │      │
  ┌─────────────┐       │   │  ┌───────────┐  │     │  ┌──────────┐  │      │
  │  Internet   │──────────▶│  │    ALB    │  │     │  │   ALB    │  │      │
  │  Gateway    │       │   │  │(port 443) │  │     │  │ (port443)│  │      │
  └─────────────┘       │   │  └─────┬─────┘  │     │  └────┬─────┘  │      │
                        │   └────────│────────┘     └───────│────────┘      │
                        │            │                       │               │
                        │            └──────────┬────────────┘               │
                        │                       │ HTTP :8080                 │
                        │   ┌─────────────────  │  ──────────────────┐      │
                        │   │  Private Subnet   │       Private Subnet│      │
                        │   │  (AZ-1)           ▼       (AZ-2)        │      │
                        │   │           ┌────────────┐                │      │
                        │   │           │ ECS Fargate│                │      │
                        │   │  ┌──────┐ │  Tasks     │ ┌──────┐      │      │
                        │   │  │ Task ├─┤ (Go API)   ├─┤ Task │      │      │
                        │   │  └──┬───┘ └────────────┘ └──┬───┘      │      │
                        │   │     │                        │          │      │
                        │   │     └──────────┬─────────────┘          │      │
                        │   │               │ PostgreSQL :5432         │      │
                        │   │               ▼                          │      │
                        │   │       ┌──────────────┐                  │      │
                        │   │       │  RDS Postgres │                  │      │
                        │   │       │  (Primary)    │                  │      │
                        │   │       └──────┬────────┘                  │      │
                        │   │              │ replication               │      │
                        │   │       ┌──────▼────────┐                  │      │
                        │   │       │  RDS Postgres │                  │      │
                        │   │       │  (Read Replica│                  │      │
                        │   │       └───────────────┘                  │      │
                        │   └──────────────────────────────────────────┘      │
                        │                                                      │
                        │  ┌───────────────────┐   ┌────────────────────┐    │
                        │  │  Secrets Manager  │   │  CloudWatch Logs   │    │
                        │  │  (credentials)    │   │  (30-day retention)│    │
                        │  └───────────────────┘   └────────────────────┘    │
                        └─────────────────────────────────────────────────────┘

GitHub Actions Pipeline:
  PR → [Lint & Test] → merge to main →
       [Build & Push to ECR] →
       [Deploy Staging] →
       [Manual Approval] →
       [Deploy Production]
       
  On demand: [Rollback] ← engineer enters SHA tag
```

**Key security properties:**
- Database is in private subnet — zero public access
- App tasks have no public IPs — only reachable via ALB
- All credentials come from Secrets Manager at container startup
- IAM roles use least-privilege — no wildcard permissions anywhere

---

## Terraform Infrastructure

The `terraform/main.tf` provisions:
- **VPC** with public subnets (ALB) and private subnets (ECS + RDS) across 2 AZs
- **ECS Fargate** cluster with auto-scaling (2–10 tasks based on CPU)
- **RDS PostgreSQL 16** in private subnet with encryption at rest
- **Application Load Balancer** in public subnets
- **IAM roles** with least-privilege — execution role can only read specific named secrets
- **Secrets Manager** secrets for all credentials
- **CloudWatch Log Group** with 30-day retention (compliance)
- **Scheduled scaling** for salary date peak traffic (25th–31st of every month)

No cloud account is required to review this — it is code, not deployed infrastructure.

---

## Assumptions

1. **AWS is the cloud provider.** The same architecture applies to Azure (AKS + Key Vault + Azure DevOps) with provider-equivalent resources.
2. **Each of the 6 AfriPay markets gets its own ECS cluster and RDS instance** in the nearest AWS region — required for central bank data residency compliance. Terraform workspaces or separate `tfvars` files handle per-market config.
3. **GitHub Actions is available** and the repository is hosted on GitHub. GitLab CI or Azure Pipelines would be substituted if not.
4. **The pipeline assumes ECR as the container registry.** Docker Hub or ACR are drop-in replacements with minor credential changes.
5. **Staging mirrors production** at ~50% capacity. Load test thresholds are adjusted proportionally.

---

## One Thing I Would Improve with More Time

**Distributed tracing with OpenTelemetry across all 6 markets.**

Right now, if a payment fails in Tanzania, the logs show the error but not the full request path — we can't see if the failure originated in the Go app, the database, or an upstream API call. With OpenTelemetry traces exported to AWS X-Ray (or a self-hosted Jaeger for cost sensitivity), every USSD transaction leaves a trace from ALB → Go API → database → response. During an incident, diagnosis goes from "check logs in every market" to "find the failing span in the trace" — minutes instead of hours.

The Tanzania incident that caused 3 hours of downtime would have been diagnosed and rolled back in under 10 minutes with this in place.
