# Architecture study: secretless Azure authentication for GitLab CI pipelines

**Two managed-identity approaches tested with PoCs, other options assessed on paper**

| | |
|---|---|
| **Goal** | GitLab CI jobs deploy to Azure **without any secret** in pipelines or CI/CD variables (no service principal client secret, no certificate, no password) |
| **Option A** | **Managed identity attached to the runner.** The job uses the identity of the Azure compute it runs on. Tested with ephemeral runners on **Azure Container Apps Jobs** (1 job = 1 container) |
| **Option B** | **Managed identity federated with GitLab (OIDC).** The job exchanges its GitLab-signed ID token for an Azure token. Tested with a **private GitLab** (only public keys published on a static website) |
| Other options | Workload Identity on AKS, reverse proxy, flexible federated credentials, Vault; other runner hosting (AKS, VMs, VMSS, ACI)… assessed **without PoC** (section 12) |
| Status | Both PoCs work end to end. Azure Policies and several isolation tests are **designed but not yet tested** |
| Date | December 2026 |

---

## 1. Executive summary

- **Goal.** Today, the usual way for a GitLab pipeline to deploy to Azure is a **service principal secret**
  stored in a CI/CD variable. That secret can be read or leaked by any job, works from anywhere until it is
  rotated, and must be rotated in every project. We want to **remove secrets from pipelines**. Both options
  tested rely on **user-assigned managed identities**: Azure manages the credential, nothing is stored in GitLab.
- **Both options reach the goal.** In both PoCs, `az login` works in the job **without any secret**. Once
  logged in, the job can also read the application's other secrets from **Key Vault** with the same identity,
  so GitLab CI/CD variables no longer need to hold secrets at all.
- **Option A: identity attached to the runner.** The runner must run on Azure compute that carries the
  identity. With **Container Apps Jobs**, a pending GitLab job starts a container on demand; the container runs
  exactly one job and is destroyed; nothing runs (or is billed) at rest. Tested and working.
- **Option B: identity federated with GitLab.** GitLab's "non-public instance" workaround, documented for AWS,
  also works with Entra ID: GitLab stays private and only **public keys** are published. Entra issues a token
  only if the job's signed `sub` claim (project + branch/tag) matches exactly. Another project, another
  branch and a tag were all **refused** in tests. The runner can run anywhere.
- **Key difference: what the identity is bound to.**
  - A: bound to the **compute**. **Whoever can run a job on that runner gets the identity**: isolation depends
    on how runners are scoped in GitLab, so we need one runner per application and environment.
  - B: bound to the **GitLab project and branch**, checked by **Entra**. Runners carry no deployment identity
    and can be shared.
- **Secrets that remain (platform side, never in pipelines).** The GitLab runner token, and for A the KEDA
  scaler token, stored in Key Vault. For B, no Azure secret at all: the GitLab ID token is signed per job and
  short-lived.
- **Cost.** Container Apps Jobs make "one runner per application and environment" almost free at rest: you
  pay only for job minutes (≈ **$0.11 per job-hour** for 1 vCPU / 2 GiB in France Central, after a monthly
  free grant). Option B adds almost no Azure cost (a static website, a few cents per month); its cost is
  **operational** (key sync, policies, credential lifecycle).
- **Main risks.**
  - Option A: isolation that depends entirely on GitLab runner scoping, runner token readable by jobs,
    KEDA does not trust the internal CA of GitLab, no native GitLab scaler for group runners.
  - Option B: the static website becomes a **root of trust** (write access = forge tokens for every
    identity), JWKS must be resynchronised on key rotation.
  - Both: the tenant-wide **federated-credential backdoor** risk on managed identities (raised with the
    security team; it exists whatever we choose).
- **Other options (section 12).** None removes secrets better than B. AKS Workload Identity has the same
  granularity as A; a Vault broker brings back short-lived secrets; exposing GitLab through a reverse proxy
  breaks the "GitLab private" rule. GitLab's **immutable `project_id` subject** and Entra **flexible federated
  credentials** (preview) could improve B. For runner hosting, **AKS** is the credible alternative to
  Container Apps Jobs if Docker builds are needed.
- **Recommendation:** **Option B for authentication**, with **Container Apps Jobs** (the compute of
  Option A) for ephemeral execution: one fresh container per job also removes the token-cache leak observed
  on a shared runner. Identities are owned by the platform team in a platform subscription and protected by
  Azure Policies. The choice between A and B is **still open** and is the main decision requested (section 13).

---

## 2. Problem and requirements

### 2.1 Why remove secrets from pipelines

```mermaid
flowchart LR
    subgraph before["Usual approach: service principal secret"]
        direction LR
        VAR["CI/CD variable<br/>AZURE_CLIENT_SECRET"] --> J0["Any job of the project"]
        J0 -- "az login --service-principal -p secret" --> E0["Entra ID"]
        LEAK["Laptop, script, other tool<br/>anywhere on the Internet"] -. "same secret works" .-> E0
    end
    subgraph optA["Option A: identity on the runner"]
        direction LR
        RA["Runner on Azure compute<br/>+ managed identity"] --> JA["Job"]
        JA -- "az login --identity<br/>(no secret)" --> EA["Entra ID"]
    end
    subgraph optB["Option B: federated identity"]
        direction LR
        GB["GitLab signs ID token<br/>(project, branch)"] --> JB["Job"]
        JB -- "az login --federated-token<br/>(no secret)" --> EB["Entra ID<br/>checks project + branch"]
    end
```

| Problem with a secret in CI | Option A | Option B |
|---|---|---|
| Readable by every job and by project maintainers; masking does not stop a job from sending it elsewhere | No secret: the token comes from the compute | No secret: the ID token is generated per job |
| Works **from anywhere**, outside the company, until rotated | Token only obtainable on the runner's compute | Token only for a job of the allowed project and branch |
| Expires (outage) and must be rotated in every project | Nothing to rotate (Azure-managed) | Nothing to rotate on the Azure side |
| Not linked to a project or branch | Linked to the runner | Linked to project + branch (Entra check) |

### 2.2 Requirements

| Requirement | Consequence |
|---|---|
| **No secret in pipelines** (primary goal): no passwords, no service principal secrets or certificates | Jobs authenticate with **managed identities**, either attached to the runner (A) or federated with GitLab (B) |
| GitLab is **on-premises** (Premium) and **must not be exposed** to the Internet | Runners reach GitLab over the private network (VPN/ExpressRoute, internal DNS). No solution where the Internet or Azure calls GitLab |
| A project **must not deploy into another application's scope** | One identity per application and environment, limited to one subscription |
| Fast start, no idle cost (for runners hosted on Azure) | VMSS / fleeting autoscaler rejected (too slow to start); Container Apps Jobs explored |
| Landing zone model | One subscription per application and per environment, created by subscription vending |

### 2.3 Evaluation criteria

All options (explored or not) are assessed against the same criteria. **C2 is the primary goal**; C1 and C3
are hard constraints.

| # | Criterion | Question |
|---|---|---|
| C1 | **GitLab stays private** | Does Azure (or anyone on the Internet) need to reach GitLab? |
| C2 | **No secret in pipelines** (primary goal) | Does any pipeline, CI/CD variable or job hold a password, client secret or certificate? |
| C3 | **Isolation** | Can a project, a branch or a team use another application's Azure rights? |
| C4 | **Clean execution** | Does each job start in a fresh environment (no leftover tokens, caches, files)? |
| C5 | **Start latency** | Time between "job pending" and "job running" |
| C6 | **Idle cost** | What do we pay when no CI is running? |
| C7 | **Build capabilities** | Docker image builds, large jobs |
| C8 | **Build effort** | Effort to reach production |
| C9 | **Run effort** | Upgrades, patching, rotations, on-call |
| C10 | **Support and maturity** | Officially supported by GitLab / Microsoft, or our own assembly? |

---

## 3. Option A: managed identity attached to the runner (Container Apps Jobs)

### 3.1 Principle

A user-assigned managed identity is **attached to the compute** that runs the GitLab runner. Any job running
there gets an Azure token from the local identity endpoint (`az login --identity`), with no secret. The runner
must therefore run **on Azure compute**. Container Apps Jobs were chosen to get **one fresh container per job**
and **no idle cost**, which makes one runner (and one identity) per application and environment affordable.
Other hosting options are compared in section 12.3.

A Container Apps **Job** of type *Event* has no running replica at rest. Its KEDA scale rule polls the
GitLab API; for each pending job matching the runner's tags, Azure starts **one execution** (one container).
The container registers, runs **one** job with `gitlab-runner run-single --max-builds 1`, then exits.

```mermaid
sequenceDiagram
    autonumber
    participant Dev as Developer
    participant GL as GitLab (on-prem)
    participant KEDA as KEDA scaler (ACA)
    participant JOB as Container Apps Job
    participant C as Execution container
    participant AZ as Azure (Entra + ARM)

    Dev->>GL: push / pipeline
    GL->>GL: job "pending" (tags: azure-poc)
    loop every 30 s
        KEDA->>GL: GET /projects/:id/jobs?scope[]=pending (read_api token)
    end
    KEDA->>JOB: 1 pending job matching tags → 1 execution
    JOB->>C: start container (image from ACR, secrets from Key Vault)
    C->>GL: register (token from env) → unset token → run-single --max-builds 1
    GL-->>C: job payload
    C->>AZ: az login --identity (runner's managed identity)
    C->>GL: logs + artifacts
    C-->>JOB: exit 0 → execution "Succeeded", container destroyed
```

### 3.2 Architecture (PoC)

```mermaid
flowchart LR
    subgraph onprem["On-premises network"]
        GL["GitLab (Premium)<br/>internal CA"]
    end

    subgraph azure["Azure subscription"]
        subgraph cae["Container Apps environment (VNet-integrated)"]
            KEDA["KEDA scale rule<br/>metrics-api"]
            JOB["Container Apps Job<br/>Event trigger, 0 at rest, max N"]
            EXE1["Execution 1<br/>run-single"]
            EXE2["Execution 2<br/>run-single"]
        end
        ACR[("ACR<br/>runner image")]
        KV[("Key Vault (RBAC)<br/>runner token glrt-…<br/>scaler token read_api")]
        MI["User-assigned identity<br/>id-…-runner"]
        LA[("Log Analytics")]
        TARGET["Target resources<br/>(app subscription)"]
    end

    KEDA -- "poll pending jobs<br/>(private network)" --> GL
    KEDA --> JOB
    JOB --> EXE1 & EXE2
    EXE1 & EXE2 -- "fetch job, send logs" --> GL
    JOB -. "pull image (AcrPull)" .-> ACR
    JOB -. "secret refs (Secrets User per secret)" .-> KV
    MI -. attached to .-> JOB
    EXE1 -- "az login --identity" --> TARGET
    cae -.-> LA
```

### 3.3 Design choices (validated in the PoC)

| Topic | Choice | Why |
|---|---|---|
| Trigger | KEDA **`metrics-api`** scaler on the GitLab REST API | KEDA has **no native GitLab scaler** (checked in KEDA 2.20.2 and `main`: only `github-runner` and `forgejo-runner`) |
| Job count | GJSON filter on tags, `targetValue = 1`, `activationTargetValue = 0` | 1 pending job = 1 execution; nothing at rest |
| Runner process | Container command **forced** by the Job: `register` → `unset CI_SERVER_TOKEN` → `exec run-single --max-builds 1` | Corporate images run `gitlab-runner run` (never stops). Token never on the command line (visible in `ps`) |
| Config template | `--template-config` from the image | Jobs get the same settings as the "service" runner (environment, `builds_dir`, pre-build scripts) |
| Identity | **One** user-assigned identity per runner, never a second one | Any job can use any identity attached to the container (`IDENTITY_ENDPOINT`, `--client-id`) |
| Key Vault | `Key Vault Secrets User` **on each secret**, not on the vault | Least privilege |
| Terraform in jobs | `az login --identity`, then `ARM_USE_CLI=true` | The `azurerm` provider's `use_msi` calls `169.254.169.254`, which does **not** answer in Container Apps |
| Retries | `replica_retry_limit = 0` | Azure must not replay a failed CI job |
| Timeouts | Runner `maximum_timeout` = container timeout − 300 s | Leaves time to upload artifacts before the container is killed |
| GitLab URL | Exact `external_url`, **including the sub-path** | Without it, jobs ran but artifact upload returned 404 |
| Scaler token | Project access token `read_api`, `rotation_configuration` | Recreated by `terraform apply` within 7 days of expiry |

### 3.4 Validated results

| Criterion | Result |
|---|---|
| No execution at rest | ✅ |
| 1 job = 1 execution (`parallel: 3` → 3 executions, different hostnames) | ✅ |
| Execution ends cleanly after the job | ✅ (after forcing `run-single`) |
| `az login --identity` inside the job | ✅ |
| Execution with the corporate image and its config template | ✅ |
| Pending → running delay | ≈ polling interval (30 s) + container start; **not formally measured yet** |

### 3.5 Limits found

| Limit | Impact | Status / workaround |
|---|---|---|
| **KEDA does not trust the internal CA** (`x509: certificate signed by unknown authority`) | No trigger without `unsafe_ssl` (diagnostic only) | **Open.** Options: public certificate on GitLab's API URL (Let's Encrypt DNS-01), or KEDA `tls` mode with `ca` + dummy client cert (untested) |
| **Group runners:** no API returns pending jobs for a group (no REST endpoint, no `Group.jobs` in GraphQL; `Query.jobs` is admin-only) | KEDA can only count jobs **per project** | Industrialisation needs a small **central counter service** (section 6.2) |
| Max 100 pending jobs counted per project | Burst cap | Acceptable |
| Jobs with extra tags are counted but not picked | "Empty" executions that stop after `wait_timeout` | Normal, small cost |
| **No privileged containers** in Container Apps | No Docker daemon, no `docker build` in jobs | Use `az acr build` (ACR Tasks) or a rootless builder (to validate) |
| Consumption profile: max 4 vCPU / 8 GiB per container | Heavy builds limited | Dedicated workload profile if needed |
| Shell executor: runner and job share the **same user** in the container, so the runner token in `/tmp/gitlab-runner/config.toml` is readable by the job | A malicious job can steal the runner token and pick jobs of that runner (see 9.2). Standard on-premises installs do not have this issue (service as root, jobs as `gitlab-runner`, `config.toml` readable by root only) | Target: run jobs as a different user (`--user` exists for `gitlab-runner run`, to check for `run-single`) |

---

## 4. Option B: managed identity federated with GitLab (OIDC), GitLab kept private

### 4.1 Principle

Jobs still use a user-assigned managed identity, but they do not take it from the compute they run on: the
identity **trusts GitLab itself**, through federated credentials. The job proves which project and branch it comes from with a token signed by GitLab.

GitLab signs an **ID token** (JWT) for each job. Entra ID exchanges it for an Azure token **if** a
*federated identity credential* (FIC) on the managed identity matches the token's `iss`, `sub` and `aud`.
To validate the signature, Entra downloads the issuer's **discovery document** and **public keys (JWKS)**
from the Internet.

The normal setup requires Entra to reach GitLab. The GitLab "non-public instance" workaround instead:

1. copies GitLab's discovery document and JWKS to a **public static website** (Azure Storage `$web`);
2. sets `gitlab_rails['ci_id_tokens_issuer_url']` (GitLab ≥ 18.1, all tiers) so that the `iss` claim
   points to that website.

**Entra never contacts GitLab.** Only public keys are published.

```mermaid
flowchart LR
    subgraph onprem["Private network"]
        GL["GitLab<br/>signs ID tokens<br/>(private key never leaves)"]
        RUN["Runner / job"]
        SYNC["JWKS sync job"]
    end

    subgraph public["Internet (public, read-only)"]
        WEB[("Storage static website $web<br/>/.well-known/openid-configuration<br/>/oauth/discovery/keys")]
    end

    subgraph entra["Microsoft Entra ID"]
        FIC["Managed identity<br/>+ federated credential<br/>iss / sub / aud"]
    end

    ARM["Azure Resource Manager<br/>app subscription"]

    GL -- "1. ID token (JWT)" --> RUN
    SYNC -- "0. copy discovery + public keys" --> WEB
    RUN -- "2. az login --federated-token" --> FIC
    FIC -- "3. fetch keys, verify signature" --> WEB
    FIC -- "4. access token" --> RUN
    RUN -- "5. deploy" --> ARM
```

### 4.2 Token exchange

```mermaid
sequenceDiagram
    autonumber
    participant J as CI job
    participant GL as GitLab (private)
    participant E as Entra ID
    participant W as Static website (public)
    participant A as Azure ARM

    GL->>J: AZURE_ID_TOKEN (id_tokens, aud = api://AzureADTokenExchange)<br/>iss = static site URL, sub = project_path:grp/app:ref_type:branch:ref:main
    J->>E: client_credentials + client_assertion = ID token
    E->>W: GET /.well-known/openid-configuration, then jwks_uri
    W-->>E: public keys
    E->>E: verify signature + exact match on iss, sub, aud (FIC)
    alt match
        E-->>J: access token for the managed identity
        J->>A: deploy (RBAC of the identity)
    else no match
        E-->>J: AADSTS700213 (subject) / 700211 (issuer) / 700212 (audience)
    end
```

### 4.3 Setup (what was done in the test)

| Step | Detail |
|---|---|
| 1. Test GitLab | GitLab CE on an Azure VM (`Standard_D4s_v5`), reachable only from the tester's IP (NSG) |
| 2. Static website | Storage Account with static website; upload `openid-configuration` (with `issuer` and `jwks_uri` rewritten) and `keys`, both `application/json` |
| 3. GitLab config | `gitlab_rails['ci_id_tokens_issuer_url'] = 'https://<site>'` (no trailing slash), reconfigure; validate with `gitlab-rake ci:validate_id_token_configuration` (needs one job to have run) |
| 4. Identity | User-assigned managed identity + FIC "Other issuer": issuer = site URL, subject = exact `sub`, audience = `api://AzureADTokenExchange` |
| 5. Pipeline | `id_tokens: AZURE_ID_TOKEN: aud: api://AzureADTokenExchange`, then `az login --service-principal -u $AZURE_CLIENT_ID -t $AZURE_TENANT_ID --federated-token $AZURE_ID_TOKEN` |

Full step-by-step guide: `oidc-test/README.md`.

### 4.4 Test results

| # | Scenario | Expected | Result |
|---|---|---|---|
| 0 | Allowed project on `main` | Login OK | ✅ OK |
| 2 | **Another project**, same identity, same (shared) runner | Refused | ✅ Refused, `AADSTS700213` |
| 3 | Allowed project, `feature` branch | Refused | ✅ Refused |
| 5 | Allowed project, tag `v1.0` (no tag FIC) | Refused | ✅ Refused |
| - | Public keys removed from the site | Refused | ⏳ Not tested |
| 4, 10, 14 | MR pipeline, `include:` from another project, cross-subscription read | Refused | ⏳ Not tested |
| 6 to 9 | GitLab governance (push to `main`, overridden variables, project re-created, renamed) | See `oidc-test/ISOLATION.md` | ⏳ Not tested |

**Important finding: Azure CLI token cache.** On a shared *shell* runner, a job from another project
first **succeeded**: `az login` reused a cached Azure token (cache key = client ID + tenant + scope, not
the JWT) and never asked Entra. With a fresh cache, Entra refused it (`AADSTS700213`).
Fix: `AZURE_CONFIG_DIR="$(mktemp -d)"` per job, and in production **one ephemeral container per job**,
which is exactly what Option A provides.

### 4.5 Limits

| Limit | Impact |
|---|---|
| Entra checks **only** `iss`, `sub`, `aud` | Cannot require `ref_protected`, `environment` or user; protected branches, CODEOWNERS and pipeline-variable settings must be enforced in GitLab |
| **Exact match, no wildcard** on `sub` | One FIC per allowed branch or tag |
| **20 FICs max** per identity | Enough for one app × one environment; otherwise several identities |
| FIC propagation | A few minutes after creation (transient errors) |
| **JWKS rotation** | When GitLab rotates its CI signing key, all logins fail until the site is resynchronised |
| Public storage required | An Azure Policy denying public Storage Accounts blocks the approach (needs an exemption or another public host) |
| Terraform in jobs (`ARM_USE_OIDC=true`, `ARM_OIDC_TOKEN`) | Not tested yet; would also remove the IMDS problem of Option A |

---

## 5. Option comparison

| Criterion | A. Managed identity on the runner | B. OIDC federation |
|---|---|---|
| Who decides access | **GitLab**: whoever can run a job on the runner | **Entra**: signed `sub` = exact project + branch/tag |
| Isolation granularity | Runner (group or project), protected runner for prod | Project + branch or tag |
| Runners per app/env | **One each** (runner = identity) | **Shared pool** possible (runner carries no deployment identity) |
| Cross-project protection | Depends on runner scoping and GitLab admin | Enforced by Entra (tested) |
| Non-protected branch on prod | Blocked only if the runner is *protected* | Blocked by Entra (no FIC for that branch) |
| **C2 Secret in pipelines** | **None** (identity endpoint of the compute) | **None** (ID token signed per job) |
| Secrets left on the platform side | Runner token + KEDA scaler token (Key Vault), runner token readable inside the job container | Runner token (+ KEDA scaler token if hosted on Container Apps Jobs); **no Azure secret** |
| Exposure | None | Public keys on a static website (no GitLab exposure) |
| New root of trust | None | **Static website** (critical, see 9.3) |
| Effect of a compromised runner | All jobs on it get the identity | Gets only what its current job's token allows, until expiry |
| Terraform in jobs | Via az CLI session (IMDS not reachable in ACA) | `ARM_USE_OIDC` (to test) |
| Works without Container Apps | Needs identity on the compute | Any runner (VM, AKS, ACA, on-prem) |
| Operational extras | Runner token + scaler token rotation | JWKS sync, FIC lifecycle, policies |
| Maturity | PoC deployed in the target network | PoC on an isolated test GitLab |

```mermaid
flowchart TB
    subgraph A["Option A: identity on the runner"]
        direction LR
        PA1["Project app1"] --> RA1["Runner app1-prod<br/>+ identity app1-prod"] --> SA1[("Sub app1-prod")]
        PA2["Project app2"] --> RA2["Runner app2-prod<br/>+ identity app2-prod"] --> SA2[("Sub app2-prod")]
    end
    subgraph B["Option B: OIDC, shared runners"]
        direction LR
        PB1["Project app1<br/>sub = app1:main"] --> RP["Shared ephemeral<br/>runner pool<br/>(no deploy identity)"]
        PB2["Project app2<br/>sub = app2:main"] --> RP
        RP --> EN{"Entra ID<br/>checks sub"}
        EN -- "app1:main" --> SB1[("Sub app1-prod")]
        EN -- "app2:main" --> SB2[("Sub app2-prod")]
    end
```

---

## 6. Target design (recommended: Option B, runners on Container Apps Jobs)

### 6.1 Principles

1. **Compute:** ephemeral Container Apps Jobs (1 job = 1 container), one pool per environment class
   (prod / non-prod) and network zone.
2. **Authentication:** OIDC federation. Runners carry only a minimal **infrastructure** identity
   (AcrPull, read their own runner token). **Never** a deployment right.
3. **Identities:** one user-assigned identity **per application and per environment**, created by the
   platform team in a **platform subscription** that project teams cannot access.
4. **Federated credentials:** one FIC per allowed branch/tag (`main`, release tags), generated by
   Terraform, never a FIC per project only.
5. **Role assignments:** the identity of `app1-prod` has rights only on the `app1-prod` subscription.
   Only the platform can give roles to runner identities (Azure Policy B).
6. **Guardrails:** Azure Policies at management-group level (A, B, C below), activity log alerts,
   recurring inventories.

### 6.2 Target architecture

```mermaid
flowchart TB
    subgraph onprem["On-premises"]
        GL["GitLab Premium<br/>groups apps/* created by platform<br/>protected branches, CODEOWNERS"]
        CNT["Pending-job counter<br/>(per runner / tags)"]
    end

    subgraph platform["Platform subscription (platform team only)"]
        subgraph rgrun["rg-runners"]
            CAEP["ACA environment PROD<br/>Jobs: shared ephemeral runners"]
            CAEN["ACA environment NON-PROD<br/>Jobs: shared ephemeral runners"]
            ACR[("ACR Premium<br/>private endpoint")]
            KV[("Key Vault<br/>runner tokens")]
        end
        subgraph rgid["rg-identities (no compute)"]
            ID1["id-app1-prod<br/>FIC: apps/app1 · main"]
            ID2["id-app1-nonprod<br/>FIC: apps/app1 · develop"]
            ID3["id-app2-prod<br/>FIC: apps/app2 · main"]
        end
        WEB[("Static website $web<br/>OIDC discovery + JWKS<br/>write: sync identity only<br/>CanNotDelete lock")]
        TF["Platform pipeline<br/>Terraform, 2 approvers"]
    end

    subgraph appsubs["Application subscriptions (one per app × env)"]
        S1[("app1-prod")]
        S2[("app1-nonprod")]
        S3[("app2-prod")]
    end

    MG["Management group<br/>Policies A · B · C"]

    CNT -- "metrics-api" --> CAEP & CAEN
    CNT -- "read pending jobs" --> GL
    CAEP & CAEN -- "fetch jobs" --> GL
    CAEP & CAEN -. "federated login" .-> ID1 & ID2 & ID3
    ID1 -- "role" --> S1
    ID2 -- "role" --> S2
    ID3 -- "role" --> S3
    GL -- "JWKS sync" --> WEB
    TF --> rgid & rgrun
    MG -. guards .-> appsubs
```

### 6.3 Subscription vending flow

```mermaid
flowchart LR
    REQ["New app request<br/>(app, envs, branches)"] --> MR["MR in platform repo<br/>map of applications"]
    MR --> REV{"2 approvers"}
    REV --> APPLY["terraform apply (main)"]
    APPLY --> SUB["App subscriptions<br/>placed in the right MG"]
    APPLY --> GRP["GitLab group apps/app<br/>+ settings"]
    APPLY --> UAMI["Identity per env<br/>in rg-identities"]
    APPLY --> FIC["FICs per allowed ref"]
    APPLY --> RBAC["Role assignments<br/>on app subscription"]
    APPLY --> POL["Update Policy B list<br/>(before roles)"]
```

Terraform module `modules/gitlab-azure-identity` (or `gitlab-azure-runner` if Option A alone), called with
`for_each` on a map of applications: `azurerm_user_assigned_identity`,
`azurerm_federated_identity_credential`, `azurerm_role_assignment`, GitLab group and settings.

### 6.4 If Option A is kept alone

Same vending flow, but each application/environment also gets its **own runner** (group runner, locked,
*protected* for prod) and its own Container Apps Job. Requires the **counter service** for group runners
and one KEDA scaler per runner (each polls every 30 s).

---

## 7. Implementation roadmap

| Phase | Content | Effort (rough) |
|---|---|---|
| 0. Decision | Choose A or B, and the runner hosting (section 13) | - |
| 1. Unblock | KEDA ↔ internal CA (public cert or `tls` mode), measure pending → running | S |
| 2. Foundations | `bootstrap/`: platform RG, ACR, Key Vault, ACA environments prod/non-prod, remote Terraform backend (`use_azuread_auth`), platform runner | M |
| 3. Trust root (B) | Production static website: private write, `allowSharedKeyAccess = false`, lock, JWKS sync job + rotation detection | M |
| 4. Guardrails | Policies A, B, C in `DoNotEnforce`, inventories (existing FICs, attachments, roles), then `Deny`; activity log alerts | M |
| 5. Factory | Terraform module + `for_each`, counter service for group runners (if needed) | M–L |
| 6. Tests | Remaining isolation tests (ISOLATION.md § 8, SECURITE-AZURE.md § 6) | S–M |
| 7. Pilot | 1–2 real applications, then generalise | M |

S ≈ days, M ≈ 1–2 weeks, L ≈ several weeks, for one engineer. Indicative only.

---

## 8. Costs

Prices: Azure **retail list prices, France Central, USD, pay-as-you-go**, retrieved from the Azure Retail
Prices API in December 2026. No discount, no savings plan. Check with the Azure pricing calculator before
committing.

### 8.1 Unit prices

| Item | Price |
|---|---|
| Container Apps, Consumption, vCPU (active) | $0.000024 / vCPU-second |
| Container Apps, Consumption, memory (active) | $0.000003 / GiB-second |
| Free grant (per **subscription**, per month) | 180,000 vCPU-s + 360,000 GiB-s (≈ 50 h of a 1 vCPU / 2 GiB container) |
| Container Apps, Dedicated plan management | $0.10 / hour (only if dedicated workload profiles are used) |
| ACR Premium (needed for private endpoint) | $1.667 / day ≈ $50 / month |
| ACR Basic | $0.167 / day ≈ $5 / month |
| Log Analytics ingestion (Analytics logs) | $2.76 / GB |
| Storage Hot LRS (static website) | ≈ $0.019 / GB / month + operations |
| Private endpoint | ≈ $7–8 / month each (list price, not region-checked) |
| Test VM `Standard_D4s_v5` (Linux) | $0.224 / hour |
| Managed identities, FICs, Azure Policy, RBAC | Free |

### 8.2 Compute cost per job (runners on Container Apps Jobs, both options)

Runner container **1 vCPU / 2 GiB**: $0.000024 + 2 × $0.000003 = **$0.00003 / second**
= **$0.0018 / minute** = **$0.108 / hour**.

Assumption: average job **5 min**, plus **1 min overhead** (start, register, empty executions)
= 6 billed minutes per job.

| Monthly volume | Billed minutes | Cost after free grant |
|---|---|---|
| 2,000 jobs | 12,000 | ≈ **$16** |
| 20,000 jobs | 120,000 | ≈ **$211** |
| 100,000 jobs | 600,000 | ≈ **$1,075** |

Bigger containers scale linearly (2 vCPU / 4 GiB ≈ ×2).

**Comparison with always-on VM runners:** one `D4s_v5` = $0.224 × 730 h ≈ **$164 / month**, used or not.
With one dedicated runner per application and environment (the isolation model of Option A), 50 apps ×
2 environments = 100 VMs ≈ **$16,400 / month**. With Container Apps Jobs, the same isolation costs nothing
at rest: only job minutes are paid.

### 8.3 Fixed platform costs (monthly, estimate)

| Item | Option A | Option B on Container Apps Jobs |
|---|---|---|
| ACA environments (Consumption profile, no fixed fee) | $0 | $0 |
| ACR Premium | ≈ $50 | ≈ $50 |
| Key Vault (operations) | < $5 | < $5 |
| Private endpoints (ACR, Key Vault, Storage) | ≈ $15–25 | ≈ $15–25 |
| Log Analytics (runner + KEDA logs, 2–10 GB) | ≈ $6–28 | ≈ $6–28 |
| Static website (OIDC) | - | < $1 |
| **Total fixed** | **≈ $75–110** | **≈ $75–110** |

Per additional application: **≈ $0 fixed** in both options (identity, FIC, idle Job and secrets are free
or negligible). Network (hub, firewall, ExpressRoute) is assumed to exist and is not included.

### 8.4 Build cost

Option B adds about **one week** of work to Option A (static site hardening, JWKS sync, FIC module,
policies), and **removes** per-app runners, per-app scalers and the counter service per group runner
if a shared pool is used.

---

## 9. Security

### 9.1 Trust boundaries

```mermaid
flowchart LR
    subgraph T1["Trust: GitLab admins"]
        GLK["CI signing key<br/>(private)"]
    end
    subgraph T2["Trust: platform team"]
        WEB["Static website<br/>(public keys)"]
        IDS["Identities + FICs"]
        POL["Policies, role assignments"]
    end
    subgraph T3["Trust: project teams"]
        CODE["Code, .gitlab-ci.yml<br/>(protected branches, CODEOWNERS)"]
        SUBS["Own subscription<br/>(delegated roles with condition)"]
    end
    ENTRA["Entra ID"]

    GLK -- "signs sub" --> CODE
    WEB -- "keys" --> ENTRA
    IDS -- "FIC iss/sub/aud" --> ENTRA
    ENTRA -- "token" --> SUBS
    CODE -. "cannot modify" .-x IDS
    SUBS -. "cannot assign identities<br/>or give roles to them" .-x IDS
```

### 9.2 Main risks and protections

Full table (38 items, with evidence level): `oidc-test/SECURITE-AZURE.md`.

| Risk | Severity | Protection | Applies to |
|---|---|---|---|
| Write access to the static website = forge tokens for **all** identities | **Critical** | Write only for the sync identity, `allowSharedKeyAccess = false`, no Contributor on the account, alerts | B |
| Storage account deleted and its name re-registered by a third party | **Critical** | `CanNotDelete` lock; remove all FICs before ever retiring the issuer | B |
| Platform pipeline or admins compromised | **Critical** | Protected runner, 2 approvers, conditional RBAC delegation, PIM | A, B |
| **Any user-assigned identity in the tenant** can get a FIC to an attacker's issuer (backdoor, works from the Internet, not covered by Conditional Access / CAE / ID Protection) | High | Policy C (deny FICs outside the identities subscription) + built-in "allowed issuers" policy, inventory, alerts. **Raised to the security team** | Tenant-wide, **independent of the option** |
| Team attaches a runner identity to its own VM | High | No `assign/action` for teams on `rg-identities` + Policy A | A, B |
| Team gives a runner identity rights on another subscription (e.g. non-prod → prod) | High | Policy B: only the platform can assign roles to runner identities | A, B |
| Job on any branch gets the identity | High | A: protected runner. B: FIC only for `main` / release tags | A, B |
| Another project uses the identity | High | A: runner scoping. B: Entra `sub` check (tested) | A, B |
| Cached Azure token reused by another job | High | Ephemeral container per job (ACA Jobs), `AZURE_CONFIG_DIR` per job | A, B |
| **Runner token stolen by a job** (insider: developer's job or compromised dependency). The job starts a second runner process with the token (in its own container until the timeout, or on a laptop, since GitLab is reachable internally) and picks up jobs meant for that runner. **A:** jobs of the same app/env only. **B with a shared pool:** other projects' jobs **with their signed ID tokens**, hence their Azure identities: bypasses project isolation | Medium (insider only) | Jobs as a separate user (token unreadable, as on-prem); GitLab runner API (`/api/v4/jobs/request`) limited to runner subnets (does not stop case 1); *protected* prod pool; short timeouts; alert on unexpected runner managers | A, B (impact much higher in B) |
| KEDA with `unsafe_ssl` | Medium | Diagnostic only; public cert or KEDA `tls` mode | A, B |
| Policy deleted or exempted by a subscription owner | High | Assign at management group, no `policyExemptions` rights for teams | A, B |
| Pre-existing FICs, attachments, roles not removed by new policies | Medium | Inventories before enabling policies | A, B |

### 9.3 Azure Policies (designed, not tested)

Policies are named A, B, C in `oidc-test/SECURITE-AZURE.md`; the letters are **not related** to Options A and B.

| Policy | Rule | Scope |
|---|---|---|
| **A** | Deny attaching a user-assigned identity from **another subscription** to a resource | App subscriptions MG |
| **B** | Deny role assignments to runner identities unless the caller is the platform pipeline | App subscriptions MG |
| **C** | Deny `federatedIdentityCredentials` + built-in *allowed issuers* with the GitLab issuer as exception | Root MG, identities subscription excluded |

All start in `enforcementMode: DoNotEnforce`, then `Deny` after inventory and tests (T1–T7).
JSON definitions: `oidc-test/SECURITE-AZURE.md` § 4.

### 9.4 GitLab-side controls (both options)

- `main` protected: no direct push, merge by Maintainers only.
- CODEOWNERS + required approval on `.gitlab-ci.yml`.
- Pipeline variables: minimum role Maintainer (or nobody).
- Groups and projects under `apps/*` created by the platform only; FIC deleted with the project
  (a re-created project at the same path would otherwise get access).
- Short job timeouts (the Azure token stays valid until it expires).

---

## 10. Run and maintenance

| Task | Frequency | A | B | Notes |
|---|---|---|---|---|
| Runner image (gitlab-runner, az CLI, terraform) rebuild and pin versions | Monthly + GitLab upgrades | ✅ | ✅ | `gitlab-runner` must stay compatible with the GitLab server version |
| Scaler token rotation | `terraform apply` within 7 days of expiry | ✅ | ✅ | **Without a regular apply, KEDA gets 401 and nothing starts** → scheduled apply |
| Runner tokens | On runner recreation | ✅ (one per app) | ✅ (one per pool) | Stored in Key Vault |
| JWKS resynchronisation | On every GitLab CI key rotation (+ periodic check) | - | ✅ | Otherwise **all** logins fail. Automate with a sync job and an alert on mismatch |
| GitLab upgrades | GitLab release cycle | ✅ | ✅ | B needs GitLab ≥ 18.1 and `ci_id_tokens_issuer_url` kept in `gitlab.rb` |
| FIC lifecycle (new branch/tag, project renamed/deleted) | On change | - | ✅ | Through the vending MR |
| Policy B list of protected identities | Each new identity | ✅ | ✅ | Same apply, **before** roles |
| Inventories (FICs, identity attachments, roles on runner identities) | Monthly | ✅ | ✅ | Resource Graph query in SECURITE-AZURE.md § 5 |
| Activity log alerts review | Continuous | ✅ | ✅ | `federatedIdentityCredentials/write`, `userAssignedIdentities/write`, `roleAssignments/write` |
| KEDA version | Managed by Azure | ✅ | ✅ | Recheck `metrics-api` parameters after platform upgrades |

### 10.1 Monitoring

- Executions: `az containerapp job execution list`, failed executions, executions without job.
- KEDA errors (401, x509, timeouts): Log Analytics, `ContainerAppSystemLogs_CL`.
- Pending → running latency (GitLab job `queued_duration`).
- Entra sign-in logs for managed identities (federated logins and failures `AADSTS7002xx`).
- Static website: availability and content hash vs GitLab's JWKS.

---

## 11. Lessons learned

| Lesson | Detail |
|---|---|
| KEDA has no GitLab scaler | `metrics-api` + GJSON works; group runners need a counter service |
| Force the runner command | Corporate images run a permanent runner; the Job must run `run-single --max-builds 1` |
| `external_url` with sub-path | Missing sub-path breaks only artifact upload (404) |
| No IMDS in Container Apps | `use_msi` fails; use an az CLI session (A) or OIDC (B) for Terraform |
| Internal CA | KEDA trusts only public CAs; plan a public certificate on the GitLab API URL |
| Azure CLI cache | Tokens are reused without asking Entra; **never** share `~/.azure` between jobs |
| Base64url decoding in jobs | No padding + `pipefail` made a debug step fail the job |
| Exact FIC values | Audience typo → `AADSTS700212`; `sub` is case-sensitive and exact |
| A federated identity is still usable through IMDS | If attached to a resource, anyone running code there gets a token: the boundary is the resource it is attached to |

---

## 12. Other options (not explored)

These options were **not tested**. They are assessed on paper against the criteria of section 2.1, from
documentation and from what the two PoCs taught us. Figures are list prices (France Central, Dec. 2026) or
marked as estimates.

The goal (no secret in pipelines) is reached through the **authentication mechanism**, so authentication
alternatives come first (12.1, 12.2). Runner hosting alternatives (12.3, 12.4) matter mainly for Option A.
The two axes are independent: most hosting options can be combined with most authentication options.

```mermaid
flowchart LR
    Q["GitLab CI to Azure<br/>without secrets"] --> IDN["Authentication<br/>how jobs get Azure rights"]
    Q --> CMP["Runner hosting<br/>where jobs run"]

    CMP --> K1["K1 · Container Apps Jobs + KEDA<br/>(explored, Option A)"]
    CMP --> K2["K2 · AKS + Kubernetes executor"]
    CMP --> K3["K3 · Always-on VMs"]
    CMP --> K4["K4 · VMSS + GitLab autoscaler"]
    CMP --> K5["K5 · ACI / custom executor"]
    CMP --> K6["K6 · Change CI platform"]

    IDN --> I1["I1 · Managed identity on the runner<br/>(explored, Option A)"]
    IDN --> I2["I2 · GitLab OIDC, static website<br/>(explored, Option B)"]
    IDN --> I3["I3 · GitLab OIDC, reverse proxy"]
    IDN --> I4["I4 · AKS Workload Identity"]
    IDN --> I5["I5 · Flexible FIC + immutable subject<br/>(variant of I2)"]
    IDN --> I6["I6 · Vault broker"]
    IDN --> I7["I7 · Service principal + secret"]

    classDef explored fill:#d4edda,stroke:#2e7d32;
    classDef rejected fill:#f8d7da,stroke:#c62828;
    class K1,I1,I2 explored;
    class I7 rejected;
```

### 12.1 Other ways to authenticate without a secret

These options address the goal directly. I1 (Option A) and I2 (Option B) are described in sections 3 and 4.

#### I3. GitLab OIDC with the discovery endpoints exposed through a reverse proxy

Publish **only** `/.well-known/openid-configuration` and `/oauth/discovery/keys` from GitLab through a
reverse proxy (Application Gateway with WAF, or Front Door + Private Link), instead of copying them to a
static website.

| Pros | Cons |
|---|---|
| Keys always in sync: **no JWKS sync job**, no outage on key rotation | An **Internet path to GitLab infrastructure** exists, even if limited to two URLs: conflicts with the "GitLab not exposed" rule (C1) |
| No static website to protect as a root of trust | Proxy rules become critical: a misconfiguration can expose more of GitLab |
| Standard GitLab setup (no `ci_id_tokens_issuer_url`) | Proxy, WAF, certificates and public DNS to operate (C9), ≈ $300+ / month for Application Gateway WAF v2 (estimate) |

**Fit:** only if the security team accepts this narrow exposure. The static website (I2) gives the same
result without any inbound path.

#### I4. AKS Workload Identity

The AKS cluster has its own OIDC issuer, hosted by Microsoft. A FIC trusts the **Kubernetes service account**
(`system:serviceaccount:<namespace>:<sa>`) of the runner's job pods.

| Pros | Cons |
|---|---|
| Native, documented, no GitLab change, no static website | Entra checks the **service account**, not the GitLab project or branch: **same granularity as I1** (whoever runs a job on that runner gets the identity) |
| Issuer hosted and rotated by Microsoft | One runner (namespace + service account) per app and environment to keep isolation |
| Works with any Azure SDK (no IMDS needed) | Only with K2 (AKS) |

**Fit:** good with AKS, but for **project + branch** isolation, GitLab OIDC (I2) is still needed. Both can
coexist: Workload Identity for runner infrastructure, GitLab OIDC for deployments.

#### I5. Flexible federated credentials and immutable subject (variants of I2)

Two recent features could remove limits found in Option B:

| Feature | What it brings | Caveats |
|---|---|---|
| GitLab **immutable subject**: `ci_id_token_sub_claim_components = ["project_id", "ref_type", "ref"]` (Projects API) | `sub` = `project_id:<id>:…`: a project **deleted and re-created** at the same path, or renamed, no longer matches (test 8 of ISOLATION.md) | To check on our GitLab version; FICs must use numeric IDs |
| Entra **flexible FIC** (preview): `claimsMatchingExpression` with `matches` (wildcards) and `eq` on `sub` and `project_id` | One FIC for `release-*` tags or several branches: fewer FICs (20 max per identity) | **Preview.** Supported GitLab issuer URLs follow the pattern `https://gitlab.<name>.com` (or `.ca`): our static website URL does **not** match, a custom domain would be needed (HTTPS custom domain on a static website requires Front Door / CDN). Still no check on `ref_protected` |

**Fit:** test the immutable subject soon (cheap, closes a known gap). Follow flexible FICs until GA and
check the issuer URL constraint.

#### I6. Vault (or another broker) in front of Azure

An internal secrets broker (for example HashiCorp Vault) validates the GitLab ID token **internally** (no
public keys needed) and gives the job Azure credentials.

| Pros | Cons |
|---|---|
| Nothing published on the Internet (C1) | Vault's Azure secrets engine issues **service principal secrets** (short-lived, but secrets) (C2) |
| Rich policies on any claim: `ref_protected`, `environment`, `user_login`… | Vault needs **high Entra privileges** to create service principals or manage their secrets: a new critical target |
| Central audit of who got what | A critical system to run in HA (unseal, backups, upgrades), licence if Enterprise (C9) |

**Fit:** only if the company already runs Vault for CI. Not worth introducing for this need alone.

#### I7. Service principal with secret or certificate

Rejected by requirement C2: secret storage, rotation, and theft risk. Listed for completeness.

### 12.2 Authentication comparison

| Criterion | I1 MI on runner (explored) | I2 OIDC static site (explored) | I3 OIDC reverse proxy | I4 AKS Workload Identity | I6 Vault broker | I7 SP secret |
|---|---|---|---|---|---|---|
| C1 GitLab private | ++ | ++ (public keys only) | − (2 URLs exposed) | ++ | ++ | ++ |
| **C2 No secret in pipelines** | ++ | ++ | ++ | ++ | 0 (short-lived SP secret handed to the job) | −− |
| C3 Isolation granularity | 0 (runner) | ++ (project + ref) | ++ (project + ref) | 0 (service account) | ++ (any claim) | − |
| Shared runners possible | −− | ++ | ++ | −− | ++ | − |
| New critical component | none | static website | reverse proxy | none | Vault | secret store |
| C8 Build effort | ++ | + | 0 | + (with AKS) | −− | ++ |
| C9 Run effort | + | 0 (JWKS sync, FICs) | 0 (proxy, WAF) | + | −− | − (rotation) |
| C10 Support | ++ | + (documented by GitLab for AWS, tested on Entra) | ++ | ++ | + | ++ |

### 12.3 Runner hosting options

Hosting matters mostly for **Option A**, where the identity comes from the compute: the runner must run on
Azure compute that carries a managed identity. With **Option B**, the runner can run anywhere; hosting is then
chosen for clean execution, cost and build capabilities.

#### K2. AKS with the GitLab Runner Kubernetes executor

```mermaid
flowchart LR
    GL["GitLab (on-prem)"]
    subgraph aks["AKS cluster (private, per environment class)"]
        subgraph sys["System node pool (always on)"]
            MGR["Runner manager pod(s)<br/>Helm chart gitlab-runner<br/>one per app group / namespace"]
        end
        subgraph usr["User node pool (autoscaled, 0..N)"]
            P1["Job pod app1"]
            P2["Job pod app2"]
        end
    end
    ENTRA["Entra ID"]
    SUB[("App subscriptions")]

    MGR -- "long polling<br/>(native, group runners OK)" --> GL
    MGR -- "creates 1 pod per job" --> P1 & P2
    P1 & P2 -- "Workload Identity (I4)<br/>or GitLab OIDC (I2)" --> ENTRA
    ENTRA --> SUB
```

**Principle.** The official GitLab Runner Helm chart runs a **runner manager** in the cluster. It polls GitLab
itself and creates **one pod per job**. The cluster autoscaler (or node auto-provisioning) adds nodes
when pods are pending.

| Pros | Cons |
|---|---|
| **Officially supported** executor and Helm chart (C10) | **A cluster to run** (C9): upgrades every few months, node images, add-ons, network policies, admission control |
| The runner manager polls GitLab natively: **group and instance runners work**, no KEDA, no counter service | **Fixed cost** (C6): system node pool always on, plus Standard tier for the SLA (see below) |
| 1 job = 1 pod (C4), resource requests per job, large nodes possible (C7) | Node scale-up adds **1 to 3 min** when no node is free (C5); warm nodes cost money |
| **Docker builds** possible: rootless BuildKit, or a dedicated privileged node pool (C7) | Isolation between jobs of different apps on the same node is weaker than separate containers in ACA (shared kernel, privileged pods are dangerous) |
| Workload Identity native, no IMDS problem | Workload Identity checks the **Kubernetes service account**, not the GitLab project (see I4) |
| Same model as other teams if the company already runs AKS | Skills needed: Kubernetes, Helm, AKS security baseline |

Fixed cost, rough estimate per cluster: 2 system nodes `D4s_v5` (2 × $0.224 × 730 h ≈ **$330 / month**) +
AKS Standard tier (≈ $0.10 / hour ≈ **$73 / month**, list price to verify), so **≈ $400 / month per cluster**
before any job; prod and non-prod clusters ≈ **$800 / month**. Job nodes are paid only while running, but per
node, not per job.

**Fit:** the strongest alternative if Docker builds in CI are a requirement, or if an AKS platform (and team)
already exists. Otherwise, Container Apps Jobs gives the same "1 job = 1 container" result with no cluster
to operate.

#### K3. Always-on VMs (Docker or shell executor)

| Pros | Cons |
|---|---|
| Simplest, best known, fastest start (C5) | **Idle cost** (C6): ≈ $164 / month per `D4s_v5`, × apps × environments for isolation |
| Docker builds with the Docker executor (C7) | **No clean execution** with shell executor (C4): we saw the `az` token cache leak between projects |
| Official, mature (C10) | OS patching, disk clean-up, runner upgrades on every VM (C9) |

**Fit:** small scale or a few special jobs (GPU, licences). Not for per-app isolation at scale.

#### K4. VMSS with the GitLab Runner autoscaler (docker-autoscaler + Azure fleeting plugin)

| Pros | Cons |
|---|---|
| Official GitLab autoscaling model, Docker builds (C7) | **Slow start** (C5): VM boot takes minutes; this is why it was rejected |
| Scale to zero possible (C6) | Warm pool (idle VMs) to hide latency costs money |
| One VM per job possible (`max_use_count = 1`) (C4) | VM images to build and patch (C9) |

**Fit:** heavy jobs that need a full VM. Already rejected for general use.

#### K5. Azure Container Instances, or a custom executor

| Pros | Cons |
|---|---|
| Per-second billing, scale to zero (C6) | **No official GitLab executor** for ACI or Container Apps: a *custom executor* means our own code for prepare / run / cleanup (C8, C10) |
| Native group runners (the runner manager polls GitLab) | Remote script execution in the container is the hard part; no maintained implementation known |
| | Same limits as ACA: no privileged containers (C7) |

**Fit:** not worth it. Container Apps Jobs + KEDA gives the same result with far less code.

#### K6. Change of CI platform (Azure DevOps Managed DevOps Pools, GitLab-hosted runners)

| Pros | Cons |
|---|---|
| Managed DevOps Pools: Microsoft-managed agents in our VNet, native workload identity federation, no runner to build | Only for **Azure Pipelines**: means migrating CI out of GitLab |
| GitLab-hosted runners: nothing to run | Need **GitLab.com or GitLab Dedicated**; our GitLab is on-prem and private |

**Fit:** out of scope. Listed for completeness.

### 12.4 Runner hosting comparison

Scale: **++** very good, **+** good, **0** neutral, **−** weak, **−−** blocking or very weak.

| Criterion | K1 ACA Jobs (explored) | K2 AKS | K3 Always-on VMs | K4 VMSS autoscaler | K5 ACI custom |
|---|---|---|---|---|---|
| C4 Clean execution | ++ | ++ | −− | + | ++ |
| C5 Start latency | + (≈ 30 s poll + start) | + (seconds, minutes if new node) | ++ | −− | 0 |
| C6 Idle cost | ++ ($0) | − (≈ $400 / cluster) | −− | + | ++ |
| C7 Docker builds | −− | + | ++ | ++ | −− |
| C7 Large jobs | 0 (4 vCPU / 8 GiB, more with dedicated profiles) | ++ | ++ | ++ | 0 |
| Group runners | − (counter service) | ++ | ++ | ++ | ++ |
| C8 Build effort | ++ (PoC done) | − | ++ | 0 | −− |
| C9 Run effort | + | −− | − | − | − |
| C10 Support | 0 (KEDA `metrics-api` + `run-single`: our assembly) | ++ | ++ | + | −− |

### 12.5 Combinations worth keeping

| Combination | When to choose it |
|---|---|
| **K1 + I2** (ACA Jobs + GitLab OIDC), recommended | No Docker builds in CI (or done with ACR Tasks), no existing AKS platform. Lowest fixed cost, finest isolation |
| **K2 + I2** (AKS + GitLab OIDC) | Docker builds needed, or an AKS platform and team already exist. Same isolation, higher fixed and run cost |
| **K1 + I1** (ACA Jobs + MI on runner, current PoC) | If OIDC is not accepted (public website refused). One runner per app and environment, isolation by GitLab runner scoping |
| **K2 + I4** (AKS + Workload Identity only) | Simplest on AKS, but isolation only per runner, like K1 + I1 |
| K1 or K2 + **I5** | Evolution of I2 once tested (immutable subject) or GA (flexible FIC) |

---

## 13. Decisions requested

1. **Authentication model** (how pipelines get Azure rights without secrets): managed identity on the runner (A)
   or managed identity federated with GitLab (B, recommended)?
2. **Runner hosting:** Container Apps Jobs (explored) or AKS (section 12.3)? Mainly driven by the need for
   Docker builds in CI and by whether an AKS platform and team already exist.
3. **Public static website** for OIDC keys: acceptable for security (exemption from the "no public
   storage" policy if any)?
4. **GitLab certificate:** public certificate on the GitLab API URL for KEDA, or KEDA `tls` mode?
5. **Guardrails:** approval to deploy Policies A, B, C at management-group level (first in audit mode).
6. **Security team:** follow-up of the tenant-wide federated-credential risk (independent of this project).

## 14. Next steps

1. Fix KEDA ↔ internal CA, measure start latency.
2. Remaining tests: removed keys, MR pipeline, `include:`, GitLab governance (6–9), policies T1–T7.
3. Test Terraform with `ARM_USE_OIDC=true` / `ARM_OIDC_TOKEN` inside a Container Apps job.
4. Design and test the JWKS sync job.
5. Test GitLab's immutable subject (`project_id`) with a standard FIC (section 12.1, I5).
6. Build the vending module and run a pilot with one or two applications.

---

## Appendix: repository content

| Path | Content |
|---|---|
| `*.tf`, `image/` | Option A PoC (Terraform + runner image) |
| `README.md` | Option A deployment and test guide (French) |
| `oidc-test/README.md` | Option B step-by-step test guide (French) |
| `oidc-test/ISOLATION.md` | Isolation model and test grid (French) |
| `oidc-test/SECURITE-AZURE.md` | Detailed Azure security holes, policies, tests (French) |

## References

- GitLab, non-public instance: https://docs.gitlab.com/ci/cloud_services/aws/#configure-a-non-public-gitlab-instance
- Azure Container Apps billing: https://learn.microsoft.com/azure/container-apps/billing
- Workload identity federation considerations: https://learn.microsoft.com/entra/workload-id/workload-identity-federation-considerations
- Blocking FICs with Azure Policy: https://learn.microsoft.com/entra/workload-id/workload-identity-federation-block-using-azure-policy
- Dirk-jan Mollema, persisting with federated credentials: https://dirkjanm.io/persisting-with-federated-credentials-entra-apps-managed-identities/
- Thomas Naunheim, abuse of UAMI federated credentials: https://www.cloud-architekt.net/identify-prevent-abuse-uami-fedcreds/
