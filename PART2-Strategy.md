# AfriPay DevOps Strategy — Case Study Response
**Candidate:** Ariel Mnang'at
**Role:** DevOps Engineer, M-PESA Africa
**Date:** April 2026

---

## Introduction

AfriPay is operating in a fragile state: manual deployments, plaintext secrets, no monitoring, and infrastructure that buckles under predictable load. None of these are unsolvable problems — but they need to be fixed in the right order. This document outlines a clear, practical strategy for each issue, designed for a small team operating across 6 markets with real cost and connectivity constraints.

---

## Question 1: Deployments & Rollbacks

### 1. How would you automate deployments across all 6 markets?

**Approach: GitHub Actions + AWS ECS (Fargate) with per-market environments**

The core problem is that SSH-based deployments are manual, error-prone, and untrackable. The fix is a pipeline where no human ever SSHes into a server to deploy — code merges to `main`, the pipeline takes over.

**Tool choice: GitHub Actions + ECS Fargate**

- GitHub Actions is free for public repos and well-supported, keeping costs proportional (AfriPay processes sub-$1 transactions — a $500/month Jenkins server makes no sense).
- ECS Fargate removes the need to manage EC2 instances. Each market gets its own ECS service and cluster, all managed from one set of Terraform configs with environment-specific variable files.

**Per-market deployment structure:**

```
.github/workflows/
  deploy-kenya.yml
  deploy-tanzania.yml
  deploy-lesotho.yml
  ...
```

Each market workflow is triggered by a merge to `main` and targets its own ECS cluster. They share the same pipeline logic — only the cluster name and region differ. A matrix strategy in GitHub Actions can reduce this to a single workflow file with a market parameter.

**Handling unreliable connectivity (Lesotho, DRC, Mozambique):**

ECS pulls container images from ECR. If internet is flaky in a market, the ECS task may fail to pull the image. Mitigation:

- Use ECR in the same AWS region as the ECS cluster (keeps traffic within AWS backbone, more reliable than public internet).
- Set `deployment_minimum_healthy_percent = 100` — if a new task fails to start, ECS keeps the old one running. The deployment fails gracefully rather than taking down the service.
- Add retry logic in the GitHub Actions step that monitors deployment stability.

**Assumption:** Each market runs on AWS infrastructure in the nearest available region (af-south-1 for Southern Africa, eu-west-1 as fallback for others). In reality, M-Pesa would likely have existing cloud arrangements per market.

---

### 2. How would you ensure rollback in under 5 minutes?

**Solution: Immutable image tags + GitHub Actions `workflow_dispatch` rollback job**

Every Docker image is tagged with the commit SHA (e.g. `sha-abc1234`). These tags are immutable in ECR — they cannot be overwritten. This means every deployed version is always recoverable.

**Rollback process:**

1. Engineer notices a problem (ideally from alerting, not Twitter).
2. They go to GitHub → Actions → "AfriPay CI/CD" → "Run workflow".
3. They enter the last known-good SHA tag in the `rollback_tag` field.
4. The workflow registers a new ECS task definition pointing to the old image and calls `aws ecs update-service`.
5. ECS does a rolling swap — new tasks with old image replace broken tasks.
6. `aws ecs wait services-stable` confirms the rollback is complete.

**Target time: under 5 minutes.** ECS rolling deployments with Fargate typically complete in 2–3 minutes for a small service.

The previous Tanzania incident (3 hours of USSD downtime, manual redeploy from scratch) would have been a 3-minute rollback with this setup.

---

## Question 2: Secrets Management

### 3. What are the specific risks of storing secrets in plaintext config files?

Storing database passwords and API keys as plaintext on production servers creates several concrete risks:

**Credential exposure via server compromise.** If an attacker gains any access to the server — through an unpatched vulnerability, a misconfigured port, or a phishing attack on an engineer — they immediately have every credential needed to access the database, call third-party APIs, and move laterally across systems. There is no second barrier.

**Insider threat and accidental leakage.** Any engineer with SSH access to any server can read all credentials. If a config file is accidentally committed to Git, copied into a ticket, or pasted into a Slack message, the credentials are compromised. Rotation becomes a manual scramble across 6 markets.

**No audit trail.** There is no record of who accessed which credentials, or when. For a financial platform subject to central bank compliance requirements, this is a regulatory risk, not just a security one.

**No rotation mechanism.** Rotating a plaintext credential means SSHing into every server in every market and editing files manually — the same error-prone process that caused the Tanzania incident. In practice, credentials never get rotated.

**Blast radius is unlimited.** A single compromised server exposes credentials that may unlock the database, payment APIs, and third-party integrations across all 6 markets simultaneously.

---

### 4. What tool or approach would you use, and how would it work in practice?

**Tool: AWS Secrets Manager, with secrets injected into ECS tasks at runtime**

**How it works:**

1. All credentials are stored in AWS Secrets Manager as versioned, encrypted secrets (e.g. `afripay/production/db-password`, `afripay/production/mpesa-api-key`).

2. The ECS Task Execution Role is granted `secretsmanager:GetSecretValue` permission for specific secret ARNs only — no wildcards. No other role can read these secrets.

3. In the ECS task definition, secrets are referenced by ARN:
   ```json
   "secrets": [{"name": "DB_PASSWORD", "valueFrom": "arn:aws:secretsmanager:..."}]
   ```
   ECS fetches the value at container startup and injects it as an environment variable. The value never touches disk.

4. The application reads `os.Getenv("DB_PASSWORD")` — it never knows or cares where the value came from.

5. Secrets Manager supports automatic rotation via Lambda. Database passwords can rotate on a schedule without any manual intervention or server access.

**Result:** No secrets on any server. No secrets in any config file. No secrets in Git. An engineer SSHing into a server (in a future emergency) finds nothing useful to an attacker.

**For markets with connectivity constraints:** Secrets are fetched once at container startup. If Secrets Manager is momentarily unreachable, the existing running containers are unaffected — only new deployments would fail, and ECS's health check mechanism would keep the old containers alive.

---

## Question 3: Monitoring & Alerting

### 5. What would you set up so the team knows about outages before customers do?

**Layered observability: metrics → logs → alerts → on-call**

**Infrastructure layer — AWS CloudWatch:**
- ECS service health (task count, CPU, memory)
- RDS metrics (connections, latency, free storage)
- ALB metrics (5xx error rate, response time, request count)

**Application layer — structured logging + custom metrics:**
- The Go API emits structured JSON logs to CloudWatch Logs via the `awslogs` driver
- A custom metric tracks USSD transaction success/failure rates per market
- `/health` and `/ready` endpoints are polled by ALB every 30 seconds

**Alerting — CloudWatch Alarms → SNS → PagerDuty/Slack:**
- Any 5xx error rate > 1% for 2 consecutive minutes → page on-call engineer
- USSD response time > 3 seconds (P99) → warning alert to Slack
- ECS task count drops below minimum → immediate page
- RDS connection count > 80% of max → warning (salary date early warning)

**Synthetic monitoring — critical path checks:**
- A CloudWatch Synthetics canary hits `/api/v1/payment/status` every minute from each market's region
- This catches regional outages and CDN/routing issues that internal health checks miss
- If the canary fails 3 times in a row → alert fires

**Assumption:** The team uses Slack for internal communication. PagerDuty or AWS SNS SMS can be used for after-hours escalation given intermittent internet in some markets.

---

### 6. Three specific metrics to monitor for a USSD payment service, and why each matters:

**1. USSD Session Completion Rate (per market)**
The percentage of USSD sessions that successfully complete a transaction vs. those that time out or error. USSD sessions have a hard timeout (typically 180 seconds set by telecoms). If the backend is slow, the session expires before the user can complete payment — they experience a silent failure, no error message, just a dropped session. This metric directly measures whether the service is functional from the user's perspective, not just whether servers are running.

**2. Payment API Response Time — P95 and P99 (not just average)**
Average response time hides the long tail. If 95% of requests complete in 200ms but 5% take 10 seconds, the average looks fine at ~700ms — but those 5% are USSD sessions timing out. P99 latency tells you what the worst-experiencing users are seeing. For a service processing salary payments for workers who depend on M-Pesa, a slow P99 during peak hours is a real-world harm.

**3. Failed Transaction Rate by Market and Error Type**
Breaking down failures by market (Kenya, Tanzania, DRC, etc.) and by error type (DB connection failure, upstream API timeout, validation error) enables fast diagnosis. During the Tanzania incident, 3 hours passed before the team knew what broke. With this metric, the spike in DB connection errors in the Tanzania ECS tasks would have been visible within 2 minutes of the bad deployment, with the exact failure reason.

---

## Question 4: Handling Peak Load

### 7. What would you do to prepare the Kenya environment for salary date traffic spikes?

**Strategy: Predictive scaling + load testing + database connection pooling**

The traffic pattern is fully predictable — the 25th to 31st of every month, every month. This is not a surprise scaling event; it's a scheduled one. The strategy has three parts:

**1. Scheduled Auto-Scaling (pre-warm before the spike):**
Using AWS Application Auto Scaling scheduled actions, scale the Kenya ECS service up proactively:

```
Scale UP:  24th of every month at 22:00 EAT → min tasks: 6, max: 10
Scale DOWN: 1st of every month at 08:00 EAT → min tasks: 2, max: 10
```

This avoids the lag of reactive scaling (CloudWatch alarm → scale out → tasks warm up → healthy → traffic served = 3-5 minutes delay). During salary processing, 3 minutes of degraded service affects thousands of transactions.

CPU-based auto-scaling remains active as a backup for unexpected spikes.

**2. Database Connection Pooling with PgBouncer:**
RDS PostgreSQL has a hard limit on concurrent connections (a `db.t3.micro` allows ~85). When 6 ECS tasks each open 10 connections, that's 60 connections at idle — fine. But under salary date load with 10 tasks, each potentially opening more connections under concurrent requests, you can hit the limit fast. PgBouncer as a sidecar or separate service pools connections, presenting a single pool to RDS regardless of how many app tasks are running.

**3. Read Replica for Read-Heavy Queries:**
Salary date traffic often includes many balance-check queries (users checking their account before making payments). Routing read queries to an RDS read replica takes load off the primary, which handles writes (actual transactions).

**Assumption:** The Kenya deployment is on AWS. If on-premise or a different cloud, the same concepts apply with provider-equivalent tools.

---

### 8. How do you test your solution works before the 25th arrives?

**Load testing pipeline that simulates salary date conditions:**

**Tool: k6 (open-source, runs in CI)**

A k6 script simulates the salary date traffic profile: a ramp-up from normal load to 5x normal load over 10 minutes, sustained for 20 minutes, then ramp-down. The script hits the payment endpoints with realistic request patterns.

```javascript
// k6 load test — salary date simulation
export let options = {
  stages: [
    { duration: '5m', target: 50 },   // ramp up
    { duration: '20m', target: 200 },  // salary date peak
    { duration: '5m', target: 0 },     // ramp down
  ],
  thresholds: {
    http_req_duration: ['p(99)<3000'], // 99% of requests under 3 seconds
    http_req_failed: ['rate<0.01'],    // less than 1% errors
  },
};
```

**Test process (run 1 week before the 25th):**
1. Deploy the salary date configuration (scaled up, PgBouncer enabled) to staging.
2. Run the k6 load test against staging.
3. Watch CloudWatch dashboards during the test — does auto-scaling trigger? Does P99 stay under 3s? Do database connections stay below the limit?
4. If thresholds are breached, tune and rerun.
5. One day before the 25th, confirm the scheduled scaling action is active in production.

**Assumption:** Staging is sized to at least 50% of production capacity. A staging environment on `db.t3.micro` and 2 ECS tasks will not give accurate results at full production scale, so load test numbers are adjusted proportionally.

---

## Question 5: My First Priority

### 9. If I could only fix one problem in the first two weeks, which would I pick and why?

**I would fix deployments and rollbacks first.**

This is my explanation:

The Tanzania incident illustrates the highest-severity risk: a bad deployment took down USSD for 3 hours with no rollback path. For a mobile money platform, every minute of USSD downtime is a measurable financial and reputational loss — and USSD serves users without smartphones, often the most financially vulnerable.

Three hours is not an operational inconvenience. It is the kind of incident that generates central bank notices and damages trust in markets where trust in financial services is still being built.

A CI/CD pipeline with automated rollback directly eliminates the root cause of that incident class. With it:
- Bad deployments are caught in staging before reaching production.
- If something does reach production, rollback takes 3–5 minutes, not 3 hours.
- No engineer is scrambling over SSH in a production emergency.

**Why not secrets first?**
Plaintext secrets are a serious risk, but they are a latent one — the damage occurs if and when a breach happens. The deployment problem has already caused a confirmed, documented outage. I fix the problem that has already hurt users before the one that might.

**Why not monitoring first?**
Monitoring tells you something is wrong. But if your only response to "something is wrong" is to SSH in and manually redeploy, fast alerting just means you find out about your 3-hour outage faster. The rollback capability makes monitoring actually actionable.

**Two-week plan:**
- Week 1: Set up GitHub Actions pipeline for one market (Kenya). Establish the pattern.
- Week 2: Extend the same pipeline to the remaining 5 markets. Add the rollback workflow. Document it so every engineer on the team can trigger a rollback without my help.

After this is stable, secrets management is the next two weeks.

---

## Constraints Acknowledged

| Constraint | How addressed |
|---|---|
| USSD availability | Rolling ECS deployments keep old tasks alive until new ones pass health checks. Rollback restores service in < 5 min. |
| Small team | GitHub Actions is managed infrastructure — no pipeline servers to maintain. Terraform makes environments reproducible without manual expertise. |
| Unreliable connectivity | `deployment_minimum_healthy_percent = 100` ensures failed deploys don't kill running services. ECR in-region reduces image pull failures. |
| Compliance (data residency) | Each market's ECS cluster and RDS instance are provisioned in the nearest AWS region. CloudWatch logs stay in-region. |
| Cost sensitivity | Fargate eliminates idle EC2 costs. ECS scales to zero on non-salary dates. `db.t3.micro` is appropriate for low-value transaction volumes. |

---

*All assumptions are stated inline. One thing I would improve with more time: add distributed tracing (AWS X-Ray or OpenTelemetry) across all 6 markets so cross-market request flows are visible during incidents. This would have cut the Tanzania diagnosis time from hours to minutes.*
