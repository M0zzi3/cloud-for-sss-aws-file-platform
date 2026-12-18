# Cloud for SSS - Split-Stack AWS File-Sharing Platform

> **Course Capstone Project (Thomas More - Cloud for SSS)** · **Status:** Completed, Defended & Passed
>
> This umbrella workspace ties together the two independent production repositories that make up the platform, documenting the **end-to-end architecture**, **design rationale**, **phased development roadmap**, and **chronological engineering retrospective** (superseding the retired `ProjectPlan.md`, `roadmap.md`, and `LOGBOOK.md`).

### Component Repositories (Operational Guides & Code)

| Repository                                                                        | Role                                                                                                                                                           | Detailed Operational Docs                                                                                                                                                            |
| :-------------------------------------------------------------------------------- | :------------------------------------------------------------------------------------------------------------------------------------------------------------- | :----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| **[`M0zzi3/cloud-for-sss-infra`](https://github.com/M0zzi3/cloud-for-sss-infra)** | **100% Pure Infrastructure & Config Management** - Terraform (`bootstrap/` + `terraform/`), Keyless SSM Ansible (`ansible/`), Pipelines 1 & 3, FinOps teardown | See [`cloud-for-sss-infra/README.md`](https://github.com/M0zzi3/cloud-for-sss-infra/blob/main/README.md) for repo layout, Day-0 3-step bring-up, variables, and `.trivyignore.yaml`  |
| **[`M0zzi3/cloud-for-sss-app`](https://github.com/M0zzi3/cloud-for-sss-app)**     | **100% Application & Automated Testing** - FastAPI Serverless Upload API, Multi-AZ Web File Browser, 14 offline `pytest`+`moto` tests, Pipeline 2              | See [`cloud-for-sss-app/README.md`](https://github.com/M0zzi3/cloud-for-sss-app/blob/main/README.md) for endpoint specs, DynamoDB schema, local dev/test setup, and Pipeline 2 steps |
| **[`demo/`](./demo/)**                                                            | **Live Presentation Harness** - repeatable end-to-end demo script (`demo_script.sh`) and sample payload (`demo_file.txt`)                                      | Run `./demo/demo_script.sh` against a live deployment                                                                                                                                |

---

## 1. System Overview & Architectural Philosophy

The platform is a **split-stack AWS file-sharing application** built in `eu-west-3` (Paris) that intentionally uses **two distinct cloud architectures** for its write and read paths, coupled only through private shared storage and an immutable release contract:

```mermaid
flowchart TB
    subgraph Clients["External Clients"]
        Uploader["Uploader (API Client)"]
        Browser["User Browser"]
    end

    subgraph WritePath["Write Path - Serverless API (AWS Managed)"]
        APIGW["API Gateway HTTP API v2"]
        Lambda["AWS Lambda (Python 3.12 · FastAPI + Mangum)"]
    end

    subgraph ReadPath["Read Path - Multi-AZ VPC (10.0.0.0/16)"]
        ALB["Public ALB (HTTP :80 · Public Subnets a & b)"]
        ASG["Private ASG (2–3 Ubuntu 24.04 EC2s · Private Subnets a & b)<br/>Nginx :80 -> Uvicorn :8000 · Zero Public IPs · Zero SSH"]
        VPCE["Free VPC Gateway Endpoints (S3 & DynamoDB)"]
    end

    subgraph Shared["Private Storage & Cross-Repo Release Contract"]
        S3Up[("Private S3 Uploads<br/>SSE-S3 · TLS-Only · Block Public Access")]
        DDB[("DynamoDB: cloud-for-sss-files<br/>PAY_PER_REQUEST · SSE · PITR")]
        Contract[("Bootstrap Release Layer ($0/mo)<br/>S3 Artifacts (releases/sha-*) + SSM Pointer")]
    end

    Uploader -->|"HTTPS POST /upload"| APIGW --> Lambda
    Lambda -->|"PutObject / Rollback DeleteObject"| S3Up
    Lambda -->|"PutItem"| DDB

    Browser -->|"HTTP GET / & /download/{id}"| ALB --> ASG
    ASG -->|"Scan / GetItem (Private Backbone)"| VPCE --> DDB
    ASG -->|"302 Redirect (5-min SigV4 URL)"| Browser
    Browser -->|"Direct HTTPS Download"| S3Up
    Contract -.->|"Immutable Release Sync"| Lambda
    Contract -.->|"Keyless SSM Ansible Rollout"| ASG
```

### Key Architectural Decisions & Tradeoffs ("The Why")

| Area                                 | Decision                                                                                                        | Why It Was Chosen                                                                                                                                                                                                        |
| :----------------------------------- | :-------------------------------------------------------------------------------------------------------------- | :----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| **Workload Separation**              | **Serverless API** (API GW + Lambda) vs. **Multi-AZ Compute APP** (ALB + ASG + EC2)                             | Satisfies the split-architecture rubric while matching each workload to its strengths: event-driven scale-to-zero for spiky uploads, and Multi-AZ load-balanced compute for browsing/downloads.                          |
| **Strict Two-Repo Boundary**         | Zero application code in `infra`; zero Terraform/Ansible in `app`                                               | Early in Phase 3C we explicitly removed an inline Terraform `archive_file` Lambda bootstrap zip in favor of a documented 3-step Day-0 order so infrastructure stays 100% pure.                                           |
| **Zero-Secret & Keyless Operations** | **GitHub OIDC** (CI/CD) + **AWS SSM Session Manager** (Ansible & ops)                                           | Eliminates 100% of static IAM keys (empty GitHub Secrets tab) and 100% of SSH keys, bastion hosts, and open port `22` rules.                                                                                             |
| **Private Downloads at Scale**       | Private S3 + locally signed **300-second SigV4 Pre-Signed URLs** (`302 Found`)                                  | Keeps **Block All Public Access** enforced (`403` on direct S3 URLs) while offloading binary download traffic straight to S3 - and signing happens locally in Python with zero outbound network call.                    |
| **Network FinOps vs. Resilience**    | **1 NAT Gateway** + **Free S3 & DynamoDB Gateway Endpoints**                                                    | Saves `~$32/month` vs. dual NAT Gateways on a `$100` educational credit budget while keeping all live DynamoDB reads and S3 traffic on AWS's private Multi-AZ backbone (live APP traffic does not depend on the NAT GW). |
| **Clean Drift Ownership Boundary**   | Lambda `ignore_changes`, ASG `ignore_changes = [desired_capacity]`, no mutable `active_app_version` root output | Allows Pipeline 2 to deploy new `sha-*` app releases and ASG to scale `2 → 3` without causing false-positive drift alerts in Pipeline 3.                                                                                 |
| **Two-Tier FinOps Lifecycle**        | Permanent `$0/mo` `bootstrap/` vs. disposable `~$0.09/hr` `terraform/`                                          | Enables one-click overnight teardown (`infra-destroy.yml` in ~2 min) and repeatable clean-room rebuilds (`infra-deploy.yml` in ~5–9 min) without losing state, OIDC, or built artifacts.                                 |

---

## 2. End-to-End Runtime & Release Flows

1. **Upload Consistency (`POST /upload`):** API Gateway invokes Lambda (`api.main.handler`), which validates fields, caps payloads at `5 MB`, sanitizes filenames against path traversal, writes the binary to private S3, and persists metadata to DynamoDB. If DynamoDB fails, Lambda executes a **compensating S3 `DeleteObject`** rollback so orphaned binaries never accumulate, logs full tracebacks to CloudWatch, and returns a sanitized `502` response.
2. **Browse & Secure Download (`GET /` & `GET /download/{file_id}`):** ALB (`drop_invalid_header_fields = true`) balances HTTP traffic across healthy private EC2 nodes (`eu-west-3a`/`3b`). Nginx proxies to Uvicorn/FastAPI, which scans DynamoDB over the free Gateway Endpoint, renders an autoescaped Jinja2 UI (showing serving node hostname & `APP_VERSION`), and redirects download requests (`302`) to a 5-minute SigV4 regional S3 URL with `Content-Disposition: attachment`.
3. **Cross-Repo Release Contract:** Pushing to `cloud-for-sss-app` `main` runs `14/14` offline `pytest`+`moto` tests, packages immutable `releases/sha-<short-sha>/{api.zip,app.tar.gz}` into S3, updates SSM `/cloud-for-sss/active-app-version`, and performs an **app-only rollout** (updating Lambda + sparse-checking out `ansible/` for rolling `serial: 1` keyless SSM EC2 restarts - never touching Terraform).

---

## 3. Development Lifecycle & Phase Roadmap

Every feature was built incrementally on dedicated branches with atomic Conventional Commits, pull requests, and live AWS/CI verification:

| Phase                           | Repo        | PR(s)                              | What Was Accomplished                                                                                                                                                                                                                                                                                                       |
| :------------------------------ | :---------- | :--------------------------------- | :-------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| **0 - Setup**                   | Local / AWS | -                                  | Verified toolchain (`terraform 1.17.3`, `aws-cli v2`, `ansible`, `session-manager-plugin`, `gh`), set AWS Budgets (`$10/$25/$50`), initialized both GitHub repos.                                                                                                                                                           |
| **1 - Bootstrap**               | `infra`     | PRs #1, #2, #9, #20                | Provisioned 16 permanent `$0/mo` resources: S3 state (`.tflock`) & artifacts buckets, SSM version pointer, and GitHub OIDC provider/role (`M0zzi3`, `refs/heads/main`).                                                                                                                                                     |
| **2A–2B - Upload API**          | `app`       | PRs #1, #2                         | Built FastAPI + Mangum upload API (`POST /upload`, `GET /health`, 5 MB cap, path sanitization, compensating S3 rollback) + offline `pytest`/`moto` harness.                                                                                                                                                                 |
| **3A - Backend & Data**         | `infra`     | PR #3                              | Configured partial S3 remote backend (zero hardcoded account IDs), private uploads S3 (`BucketOwnerEnforced`, SSE-S3, TLS-only, `force_destroy=true`), and DynamoDB `cloud-for-sss-files` (PITR + SSE).                                                                                                                     |
| **3B - VPC & Security**         | `infra`     | PR #4                              | Built Multi-AZ VPC (`10.0.0.0/16`), 2 public + 2 private subnets, 1 NAT GW, free S3/DDB Gateway Endpoints, locked default SG, and chained SGs (`alb-sg` → `app-ec2-sg:80`, zero SSH).                                                                                                                                       |
| **3C - IAM & Serverless**       | `infra`     | PR #5                              | Created least-privilege `lambda-api-role` and `ec2-app-role` (+ instance profile) and pure-infra API GW v2 + Python 3.12 Lambda loading real S3 `api.zip`.                                                                                                                                                                  |
| **3D - Compute APP**            | `infra`     | PR #6                              | Provisioned internet-facing ALB, Target Group (`/health`), Ubuntu 24.04 IMDSv2 Launch Template (encrypted GP3 EBS, minimal SSM User Data), Multi-AZ ASG (`2/2/3`), and 60% CPU scaling.                                                                                                                                     |
| **4A - Keyless Ansible**        | `infra`     | PR #7                              | Built dynamic `amazon.aws.aws_ec2` inventory + keyless `amazon.aws.aws_ssm` transport + idempotent `roles/webapp` (`changed=0` on re-runs, Nginx + Uvicorn + `systemd`).                                                                                                                                                    |
| **4B - Infra CI/CD**            | `infra`     | PR #8                              | Implemented Pipeline 1 (`infra-deploy.yml`: validate gate → OIDC apply → SSM wait → Ansible) and one-click FinOps teardown (`infra-destroy.yml`).                                                                                                                                                                           |
| **5A–5B - Web APP & Downloads** | `app`       | PRs #3, #4                         | Built Jinja2 file browser (`GET /`, `GET /health`) and 5-min SigV4 pre-signed S3 downloads (`GET /download/{file_id}` → `302`), expanding offline test suite to **14 passing tests**.                                                                                                                                       |
| **5C - App CI/CD**              | `app`       | PR #5                              | Implemented Pipeline 2 (`app-deploy.yml`: `pytest` hard gate → Linux py3.12 packaging → S3/SSM update → Day-0 safe app-only Lambda & SSM Ansible rollout).                                                                                                                                                                  |
| **6A - Drift & Security**       | `infra`     | PRs #10, #12, #15                  | Implemented Pipeline 3 (`drift-and-security.yml`) inside a Docker container worker (`public.ecr.aws/ubuntu/ubuntu:24.04`) with Trivy `HIGH`/`CRITICAL` + `terraform plan -detailed-exitcode` + automated GitHub Issues (`drift-alert` / `security-alert`).                                                                  |
| **6B - Docs & Reproducibility** | Both        | Infra PR #14, App PR #6            | Authored complete `README.md` guides in both repos, audited full `git log` for zero secrets/account IDs, and passed full `destroy` → `apply` rebuild + E2E verification.                                                                                                                                                    |
| **7 - Audit Hardening**         | Both        | Infra PRs #16, #18, #20; App PR #7 | Resolved all findings from an independent rubric audit: closed OIDC IAM self-escalation, made Ansible region dynamic + `serial: 1` rolling restarts, pinned Trivy `v0.77.0`, sanitized HTTP `502` responses, eliminated output-only drift, and added `ssmmessages:OpenDataChannel` for AWS's May 2027 SSM lifecycle change. |

---

## 4. Engineering Logbook - Real-World Problems & How We Solved Them

Building and running everything on real AWS surfaced a series of non-obvious operational issues that shaped the final architecture:

1. **Case-Sensitive & Immutable GitHub OIDC `sub` Claims (PRs #2 & #9):**
   AWS IAM OIDC rejected lowercase `m0zzi3`, and later CloudTrail revealed GitHub was issuing immutable ID tokens (`repo:M0zzi3@91277088/cloud-for-sss-infra@1496587924:ref:refs/heads/main`). Supporting both legacy and `@*` patterns strictly locked to `M0zzi3`, both repos, and `refs/heads/main` solved OIDC permanently.
2. **IAM Self-Privilege-Escalation Risk on the OIDC Role (PR #16):**
   An independent security audit flagged that `arn:aws:iam::<acct>:role/cloud-for-sss-*` matched `cloud-for-sss-github-oidc-role` itself. Tightening `ManageScopedProjectIAMRoles` to explicitly enumerate only the 3 managed workload ARNs (`lambda-api-role`, `ec2-app-role`, `ec2-app-profile`) closed the escalation path cleanly.
3. **Python 3.14 Local vs. Python 3.12 Lambda Runtime (App PRs #2 & #4):**
   Local macOS Python 3.14.2 hit `RuntimeError: There is no current event loop` on `mangum==0.19.0` (fixed by upgrading to `mangum==0.22.0`) and `ModuleNotFoundError` on plain `pytest` (fixed via `sys.path` in `tests/conftest.py`), while Pipeline 2 builds Linux `x86_64` Python 3.12 wheels for Lambda.
4. **macOS Ansible `fork()` SIGSEGV & Ubuntu 24.04 Package Changes (PR #7):**
   On macOS Python 3.13, `aws_ec2` initialized `boto3` (Apple CoreFoundation) before `os.fork()`, crashing workers (`A worker was found in a dead state`); snapshotting `ansible-inventory --list --yaml` + `OBJC_DISABLE_INITIALIZE_FORK_SAFETY=YES` solved local runs while Linux CI ran natively. On Ubuntu 24.04 (which dropped APT `awscli`), switching to `python3-boto3`, `amazon.aws.aws_ssm`, `ec2_tags`, and a `.deployed` version marker achieved `changed=0` idempotency.
5. **Docker Hub Anonymous Pull Rate-Limiting in Pipeline 3 (PR #15):**
   Pulling `ubuntu:24.04` from Docker Hub inside GitHub Actions `container:` jobs failed under shared runner IPs. Mirroring via AWS Public ECR (`public.ecr.aws/ubuntu/ubuntu:24.04`) dropped container startup to ~4 seconds with zero rate limits, and pinning Trivy to `v0.77.0` removed floating install scripts.
6. **Eliminating False-Positive Drift After App Rollouts (PRs #10 & #18):**
   Even after adding `lifecycle.ignore_changes` on Lambda, running Pipeline 3 immediately after Pipeline 2 deployed `sha-9475bf6` triggered Issue #17 (`exit 2`, `Changes to Outputs: ~ active_app_version`). Removing mutable `output "active_app_version"` from `terraform/outputs.tf` (and reading SSM directly in Pipeline 1's summary) eliminated post-deploy output drift completely.
7. **AWS Health Lifecycle Notice - `ssmmessages:OpenDataChannel` (PR #20):**
   Proactively added `ssmmessages:OpenDataChannel` scoped to `arn:aws:ssm:${var.aws_region}:${local.account_id}:session/*` to `bootstrap/oidc.tf` ahead of AWS Systems Manager's May 28, 2027 enforcement date.

---

## 5. Verification Highlights & Final Account State

- **Automated Offline Tests:** `14 / 14` passing `pytest` + `moto` tests covering upload validation, 5 MB cap, path traversal, compensating S3 rollback, sanitized `502`s, Mangum v2 events, sorted UI rendering, and 300s SigV4 pre-signed redirects.
- **Live End-to-End & Resilience Proof:** Verified clean `infra-destroy.yml` → `infra-deploy.yml` rebuild from zero, `2/2` healthy private EC2 targets across `eu-west-3a`/`3b`, live `POST /upload` (`201`) → `GET /` → `GET /download/{id}` (`302` → exact bytes) → direct S3 (`403`), live Auto Scaling (`2 → 3 → 2`), live drift detection (manual DynamoDB tag → auto-opened GitHub Issue #13), and clean Pipeline 3 audits (`trivy=0`, `drift=0`).
- **Post-Defense FinOps Cleanup:** Following successful presentation and grading, both `terraform/` and `bootstrap/` were cleanly destroyed and verified at **`$0.00/month`** across all 17 AWS regions, with Pipeline 3's daily cron disabled.
