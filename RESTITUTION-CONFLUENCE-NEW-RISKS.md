# Secretless Azure deployments from GitLab CI: PoC debrief (new risks only)

| | |
|---|---|
| **Goal** | GitLab CI pipelines deploy to Azure **without any secret** |
| **Approach** | Azure **managed identities**, two ways of using them tested with PoCs |
| **Status** | Both PoCs work. Large-scale guardrails (Azure Policies) are designed, not yet tested |
| **Date** | December 2026 |

> **In one sentence:** both solutions remove secrets from pipelines. **Solution A** binds the Azure identity
> to the **runner**; **Solution B** binds it to the **GitLab project and branch**, checked by Microsoft Entra ID.
> B gives stronger isolation and is the recommended direction.

---

## 1. Why these PoCs

**The problem.** The usual way for a pipeline to deploy to Azure is a **service principal secret** stored in a
GitLab CI/CD variable. This secret:

- can be read or leaked by any job of the project (masking does not stop a job from sending it elsewhere);
- works **from anywhere**, even outside the company, until someone rotates it;
- expires, and must then be rotated in every project (or pipelines break);
- is not linked to a project or a branch.

**The goal.** No secret in pipelines. Jobs get Azure access through **managed identities**: Azure manages the
credential, nothing is stored in GitLab. Once logged in, a job can also read the application's other secrets
from **Key Vault** with the same identity.

**Constraints.**

- GitLab is **on-premises** and **must not be exposed** to the Internet.
- A project **must not deploy into another application's scope** (one subscription per application and environment).
- Low cost when no CI is running.

> **Scope of the security analysis.** This page lists only the risks that each solution **adds** compared with
> our current on-premises runners. Risks that already exist with any GitLab runner (malicious job, runner token,
> shared caches, GitLab branch and merge rules) are covered by our **hardened runner images** and existing GitLab
> governance, and are not repeated here. Tenant-wide Azure risks that do not depend on these solutions (for
> example backdoors on any managed identity through federated credentials) are followed separately with the
> security team.

```mermaid
flowchart LR
    subgraph optB["Solution B"]
        direction LR
        GB["GitLab signs a token<br/>project + branch"] --> JB["Job"] --> EB["Entra ID checks<br/>project + branch"] --> AZB["Azure"]
    end
    subgraph optA["Solution A"]
        direction LR
        RA["Runner on Azure<br/>+ managed identity"] --> JA["Job"] --> EA["Azure"]
    end
    subgraph before["Today: secret in GitLab"]
        direction LR
        VAR["CI/CD variable<br/>client secret"] --> J0["Any job"]
        J0 --> E0["Azure"]
        LEAK["Anyone with the secret,<br/>anywhere"] -.-> E0
    end
```

---

## 2. Solution A: managed identity attached to the runner

### 2.1 In short

The managed identity is **attached to the Azure compute** that runs the GitLab runner. Every job running on
that runner can get an Azure token from the compute, with no secret. To keep a fresh environment per job and
no idle cost, runners are hosted on **Azure Container Apps Jobs**: one container per CI job, destroyed after
the job.

### 2.2 How it works

```mermaid
flowchart LR
    GL["GitLab<br/>(on-prem)"]
    subgraph azure["Azure"]
        TRIG["Trigger<br/>watches pending jobs"]
        C["Container<br/>runs 1 CI job"]
        MI["Managed identity<br/>of the runner"]
        TGT[("Application<br/>subscription")]
    end
    TRIG -- "1. a job is pending" --> GL
    TRIG -- "2. start a container" --> C
    C -- "3. take the job" --> GL
    MI -. attached .-> C
    C -- "4. az login --identity" --> TGT
```

1. A trigger (KEDA, built into Container Apps) checks GitLab every 30 s for pending jobs.
2. For each pending job, Azure starts **one container**.
3. The container takes the job, runs it, then is **destroyed**. Nothing runs at rest.
4. The job logs in to Azure with the **runner's managed identity**.

**One runner (and one identity) per application and per environment**, because whoever can run a job on a
runner gets its identity.

### 2.3 Limits

| Limit | Impact |
|---|---|
| Isolation depends on the **runner**, not on the project or branch | One runner per application and environment; GitLab settings (locked, protected runners) carry the isolation |
| Runner must run **on Azure** | No on-prem or shared runners for Azure deployments |
| **No Docker builds** in jobs (Container Apps forbids privileged containers) | Build images with ACR Tasks (`az acr build`) or another builder |
| The trigger must **trust GitLab's certificate**: internal CA not supported | **Open issue**: public certificate on GitLab's API URL, or another KEDA setting to test |
| **Group runners**: GitLab has no API to count pending jobs of a group | A small counter service is needed |
| Max 4 vCPU / 8 GiB per container (serverless profile) | Larger jobs need a dedicated profile |

### 2.4 New security risks

What changes: the runner now runs **in Azure** and carries an **Azure identity** with deployment rights.

| New risk | Level | Mitigation |
|---|---|---|
| Someone who can **change the runner's Container Apps Job** (image, command, environment) runs any code with the identity, outside any pipeline | High | Only the platform pipeline can modify runner resources; no human write access (PIM for break-glass); alerts on changes |
| Someone who can **push an image** to the registry used by the runners injects code into every job | High | Push restricted to the image build pipeline; runners use a pinned image digest; registry on private endpoint |
| A team **attaches the runner identity** to its own resource (VM, app) and uses it outside CI | High | Identities in a **platform subscription** teams cannot access; Azure Policy denying cross-subscription identity attachment |
| A team **gives more rights** to the identity, or rights on another subscription (for example non-prod identity on prod) | High | Azure Policy: only the platform can assign roles to runner identities |
| **Key Vault** holds the runner and trigger tokens for all applications | Medium | Access per secret, only for the runner's own identity; no human read access; private endpoint |
| New **network flow** from Azure to the on-premises GitLab | Medium | Firewall: only the runners' subnet to GitLab's HTTPS endpoint |
| Trigger with certificate check disabled (`unsafe_ssl`, used only for diagnosis) | Medium | Never in production; public certificate on GitLab's API URL |

### 2.5 Running it at scale

| Building block | What is needed |
|---|---|
| **Factory** (Terraform, run by the platform) | For each application × environment: identity, role assignment on the application subscription, GitLab runner, Container Apps Job, trigger token |
| **Counter service** | To start containers for **group** runners |
| **Platform subscription** | Holds all identities; no access for project teams |
| **Azure Policies** (management group) | No identity attached across subscriptions; only the platform assigns roles to runner identities; no federated credentials |
| **Platform pipeline** | Protected, plan in merge request, apply after two approvals |

### 2.6 Run and maintenance

- Runner image: monthly rebuild, `gitlab-runner` version aligned with GitLab upgrades.
- **Trigger token renewal**: a scheduled Terraform apply before expiry, otherwise **no job starts** anymore.
- Runner tokens: one per application and environment, stored in Key Vault.
- Monthly inventory: identity attachments, roles of runner identities.

### 2.7 Monitoring

- Failed container executions, executions that started without a job.
- Trigger errors (expired token, certificate error) in Log Analytics.
- Delay between "job pending" and "job running".
- Alerts on changes to identities, role assignments, runner job definitions and registry images.

---

## 3. Solution B: managed identity federated with GitLab (OIDC)

### 3.1 In short

Jobs on the runners still use a **user-assigned managed identity** (one per application and environment). What
changes is **how a job gets it**: instead of taking it from the compute it runs on, the job **proves which GitLab
project and branch it comes from**. GitLab gives each job a **signed token** stating its project and branch.
Microsoft Entra ID exchanges it for a token of the identity **only if** they match one of the identity's
*federated credentials*. To check the signature, Entra needs GitLab's **public keys**:
they are copied to a **public static website**, so **GitLab itself stays private**.

### 3.2 How it works

```mermaid
flowchart LR
    subgraph private["Private network"]
        GL["GitLab<br/>signs job tokens"]
        JOB["CI job<br/>(any runner)"]
    end
    subgraph internet["Public"]
        WEB[("Static website<br/>GitLab public keys")]
    end
    subgraph entra["Microsoft Entra ID"]
        ID["Managed identity<br/>allowed: app1 · main"]
    end
    TGT[("Application<br/>subscription")]

    GL -- "0. copy public keys" --> WEB
    GL -- "1. signed token<br/>project + branch" --> JOB
    JOB -- "2. exchange token" --> ID
    ID -- "3. check signature" --> WEB
    ID -- "4. Azure token<br/>if project + branch match" --> JOB
    JOB -- "5. deploy" --> TGT
```

1. GitLab's public keys are copied to a static website on Azure Storage (only public keys, nothing secret).
2. Each job receives a token signed by GitLab, containing its **project and branch**.
3. The job sends it to Entra ID, which checks the signature with the published keys.
4. Entra returns an Azure token **only for the declared project and branch**.

**Tested:** the allowed project on `main` logs in; **another project, another branch and a tag are refused**.

### 3.3 Limits

| Limit | Impact |
|---|---|
| Entra checks **only** project, branch/tag and audience | "Protected branch", environment or user cannot be required: GitLab protections are still needed |
| **No wildcard**, max **20** branch/tag declarations per identity | One declaration per allowed branch or tag (enough for `main` + releases) |
| A **public** website is required | Blocked if a policy forbids public storage: exemption needed |
| GitLab key rotation | Keys must be **copied again** at each rotation, otherwise all logins fail |
| GitLab version | 18.1 or later |

### 3.4 New security risks

What changes: Entra ID now **trusts GitLab as an identity provider**, through public keys hosted on a public
website.

| New risk | Level | Mitigation |
|---|---|---|
| **Write access to the static website = forge tokens for every identity** | Critical | Only the key sync identity can write; account keys disabled; no Contributor role on this account; alerts on writes |
| Storage account **deleted, then its name taken** by someone else, who then controls the issuer | Critical | Delete lock; remove all federated credentials before ever retiring the account |
| **Key sync job compromised**: same effect as write access to the website | Critical | Dedicated identity with write access to the website only; protected pipeline; alert when published keys differ from GitLab's |
| A team creates **its own identity trusting the GitLab issuer** (any branch, no platform review) | High | Azure Policy: federated credentials only in the platform subscription and only for approved issuers |
| A team **gives rights** to a federated identity on another subscription | High | Azure Policy: only the platform assigns roles to these identities |
| **Wrong branch declared** (for example a non-protected branch for production) | High | Declarations generated by the factory, reviewed by two people |
| Project **deleted and re-created at the same path** by someone else inherits the access | High | Delete the declaration with the project; test GitLab's immutable project ID subject |
| Website **unavailable**, or keys not re-synchronised after GitLab rotates them: all Azure logins fail | Medium (availability) | Monitoring of the website and of key consistency; automatic sync |
| Public keys and issuer metadata published on the Internet | Low | Only public data; no GitLab host name in the published documents |

### 3.5 Running it at scale

| Building block | What is needed |
|---|---|
| **Factory** (Terraform, run by the platform) | For each application × environment: identity, one federated credential per allowed branch/tag, role assignment on the application subscription |
| **Shared runners** | One pool of ephemeral runners per environment (Container Apps Jobs), **no per-application runner** |
| **Key sync job** | Copies GitLab's public keys to the website and alerts on mismatch |
| **Platform subscription** | Holds identities and the static website; no access for project teams |
| **Azure Policies** (management group) | Federated credentials only in the platform subscription and for the GitLab issuer; only the platform assigns roles; no identity attached across subscriptions |
| **GitLab governance** | Application groups created by the platform, protected branches, CODEOWNERS on `.gitlab-ci.yml` |
| **Platform pipeline** | Protected, plan in merge request, apply after two approvals |

### 3.6 Run and maintenance

- **Key sync**: at each GitLab signing key rotation, plus a daily check.
- Federated credential lifecycle: new release branch/tag, project renamed or deleted (through the factory).
- GitLab upgrades: keep the issuer setting (`ci_id_tokens_issuer_url`).
- Monthly inventory: federated credentials in the tenant, roles of the identities.
- Same runner image and token maintenance as Solution A, but for one shared pool only.

### 3.7 Monitoring

- Failed federated logins in Entra sign-in logs (refused project or branch, key mismatch).
- Static website: availability, and published keys identical to GitLab's.
- Alerts on new or changed federated credentials, and on writes to the website.
- Same runner monitoring as Solution A.

---

## 4. Comparison

```mermaid
flowchart TB
    subgraph B["Solution B: shared runners, Entra decides"]
        direction LR
        PB1["Project app1 · main"] --> RP["Shared runners<br/>(identity obtained per job)"]
        PB2["Project app2 · main"] --> RP
        RP --> EN{"Entra ID<br/>checks project + branch"}
        EN --> SB1[("app1 subscription")]
        EN --> SB2[("app2 subscription")]
    end
    subgraph A["Solution A: one runner per application"]
        direction LR
        PA1["Project app1"] --> RA1["Runner app1<br/>+ identity app1"] --> SA1[("app1 subscription")]
        PA2["Project app2"] --> RA2["Runner app2<br/>+ identity app2"] --> SA2[("app2 subscription")]
    end
```

| | Solution A: identity on the runner | Solution B: federated identity |
|---|---|---|
| Secret in pipelines | **None** | **None** |
| Identity bound to | The runner | The GitLab project + branch |
| Who enforces isolation | GitLab (runner settings) | **Entra ID** (tested) |
| Non-protected branch in production | Blocked only if the runner is *protected* | Blocked: branch not declared |
| Runners | One per application and environment | **Shared** pool |
| Where runners can run | Azure only | Anywhere (Azure recommended, ephemeral) |
| New critical component | Runner resources in Azure (job definition, image registry) | Public static website with GitLab keys |
| Most severe new risk | Changing the runner's job or image (High) | Write access to the website (Critical) |
| Exposure | None | Public keys only; GitLab stays private |
| Main open points | GitLab certificate for the trigger, group runners | Key sync job, Azure Policies to test |
| Build effort | Lower (PoC already deployed in our network) | About one more week (website, key sync, policies) |
| Run effort | Many runners and tokens | Key sync and credential lifecycle, few runners |
| Azure cost | ≈ $0.11 per job-hour (1 vCPU / 2 GiB), nothing at rest; ≈ $75–110 / month fixed (registry, logs, private endpoints) | Same compute cost; website < $1 / month |

> **Recommendation:** **Solution B** for authentication, with runners on **Container Apps Jobs** (taken from
> Solution A) so that each job gets a fresh container. Identities are owned by the platform team and protected
> by Azure Policies.
>
> **Decisions needed:** A or B; acceptance of the public static website by security; certificate for GitLab's
> API; deployment of the Azure Policies (audit mode first).

---

## 5. Options not explored

These options were assessed on paper only.

| Option | Principle | Pros | Cons | Verdict |
|---|---|---|---|---|
| **OIDC through a reverse proxy** | Expose only GitLab's two key URLs through Application Gateway / Front Door | No key sync; standard GitLab setup | An Internet path to GitLab (against the "GitLab private" rule); proxy and WAF to run | Only if security accepts the exposure |
| **AKS Workload Identity** | Federated identity bound to the Kubernetes service account of the runner | Native, nothing to publish | Same granularity as Solution A (per runner); needs AKS | Good with AKS, but B is still needed for project + branch isolation |
| **Flexible federated credentials** (preview) and **immutable project ID** | Wildcards on branches; subject based on GitLab project ID | Fewer declarations; protects against re-created projects | Preview; issuer URL must look like `gitlab.<name>.com` (custom domain needed) | Test the project ID subject soon; follow the preview |
| **Vault broker** | Vault validates the GitLab token and hands out short-lived Azure credentials | Rules on any claim (protected branch, environment) | Short-lived secrets again; Vault needs high Entra rights; critical system to run | Only if Vault already exists |
| **Service principal with secret** | Current approach | Simple | The problem we want to remove | Rejected |
| **AKS runners** (Kubernetes executor) | One pod per job on an AKS cluster | Official GitLab support, group runners, Docker builds | A cluster to run, ≈ $400 / month per cluster before any job | Best alternative to Container Apps Jobs if Docker builds are needed |
| **Always-on VMs** | Classic runners on VMs | Simple, fast | Paid 24/7 per application; no fresh environment per job | Small scale only |
| **VM scale sets with GitLab autoscaler** | One VM per job | Official, Docker builds | Minutes to start | Rejected (too slow) |
| **Azure Container Instances** | Custom executor starting containers | Pay per use | Our own executor code to write and maintain | Not worth it |
| **Other CI platform** (Azure DevOps, GitLab SaaS) | Managed agents with native identity federation | Nothing to build | Requires moving CI out of our GitLab | Out of scope |

### Authentication options compared

Scale: **++** very good, **+** good, **0** neutral, **−** weak, **−−** blocking.

| Criterion | MI on runner (Solution A) | OIDC static site (Solution B) | OIDC reverse proxy | AKS Workload Identity | Vault broker | SP secret |
|---|---|---|---|---|---|---|
| GitLab stays private | ++ | ++ (public keys only) | − (2 URLs exposed) | ++ | ++ | ++ |
| **No secret in pipelines** | ++ | ++ | ++ | ++ | 0 (short-lived SP secret handed to the job) | −− |
| Isolation granularity | 0 (runner) | ++ (project + ref) | ++ (project + ref) | 0 (service account) | ++ (any claim) | − |
| Shared runners possible | −− | ++ | ++ | −− | ++ | − |
| New critical component | none | static website | reverse proxy | none | Vault | secret store |
| Build effort | ++ | + | 0 | + (with AKS) | −− | ++ |
| Run effort | + | 0 (key sync, credentials) | 0 (proxy, WAF) | + | −− | − (rotation) |
| Support | ++ | + (documented by GitLab for AWS, tested on Entra) | ++ | ++ | + | ++ |

---

## Appendix: detailed documents

| Document | Content |
|---|---|
| `RESTITUTION.md` | Full technical study (design choices, costs, test results, lessons learned) |
| `README.md` | Solution A PoC: deployment and tests |
| `oidc-test/README.md` | Solution B PoC: step-by-step guide |
| `oidc-test/ISOLATION.md` | Isolation model and test grid |
| `oidc-test/SECURITE-AZURE.md` | Detailed Azure security risks, policies and tests |
