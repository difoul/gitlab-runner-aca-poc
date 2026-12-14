# Isolation des identités fédérées GitLab → Entra ID

Objectif : garantir qu'un projet GitLab ne puisse **ni utiliser, ni modifier** l'identité managée
d'un autre projet, dans un modèle industriel où la plateforme crée et gère toutes les identités.

> **Statut :** modèle cible, **en cours de test** : login fédéré de base et refus d'un autre projet,
> d'une autre branche et d'un tag confirmés, témoin sur `main` réussi (2026-12-02, cache `az` neuf), le reste est à faire.
> La grille de tests du § 8 sert à le valider.

## 1. Principe

Avec la fédération OIDC, **ce n'est plus le runner qui porte l'identité**. Entra délivre un token
uniquement si le JWT présenté par le job correspond à une federated credential (FIC) de l'identité :

| Claim | Contrôle Entra |
|---|---|
| `iss` | = URL publique du discovery (site statique) |
| `aud` | = `api://AzureADTokenExchange` |
| `sub` | = `project_path:<groupe>/<projet>:ref_type:<branch\|tag>:ref:<nom>` (exact, sans wildcard) |
| signature | vérifiée avec les clés publiées |

Le `sub` est écrit et signé par GitLab : un projet ne peut pas se faire passer pour un autre.

**Limite :** Entra ne contrôle **que** `iss`, `sub` et `aud`. Il est impossible d'exiger
`ref_protected`, `environment` ou `user_login` côté Entra. Tout ce qui concerne « qui peut produire
un token avec ce `sub` » se joue côté GitLab (§ 4).

## 2. Modèle cible

```
Souscription PLATEFORME (gérée par l'équipe plateforme uniquement)
└─ rg-identities
   ├─ id-app1-prod     ── FIC : project_path:apps/app1:ref_type:branch:ref:main
   ├─ id-app1-hprod    ── FIC : project_path:apps/app1:ref_type:branch:ref:develop
   └─ id-app2-prod     ── FIC : …
          │
          │ role assignment (Contributor ou rôle plus restreint)
          ▼
Souscription APP1-PROD  ← id-app1-prod n'a de droits que sur celle-ci
Souscription APP2-PROD  ← id-app2-prod n'a de droits que sur celle-ci
```

- **Identités managées user-assigned** uniquement (pas de secret possible, pas d'App Registration).
- **1 identité par application et par environnement.**
- Les identités sont dans la souscription **plateforme** : les rôles Owner/Contributor d'une équipe
  sur sa propre souscription ne donnent aucun droit sur elles. Une identité managée peut recevoir des
  rôles sur n'importe quelle souscription du même tenant.
- **1 FIC par branche ou tag autorisé** (`main`, éventuellement `ref_type:tag:ref:v1.2.0`…).
  Jamais une FIC par projet seul.
- Les runners **ne portent aucune identité** : ils peuvent être partagés.

## 3. Verrouillage côté Azure / Entra

| Contournement possible | Protection |
|---|---|
| Modifier ou ajouter une FIC sur l'identité | Aucun rôle des équipes sur la souscription plateforme ni sur `rg-identities` (vérifier l'héritage depuis les management groups) |
| **Attacher l'identité** à une VM/Container App d'équipe (`…/userAssignedIdentities/assign/action`, rôle `Managed Identity Operator`) et obtenir un token **sans OIDC** | Même règle : aucun rôle des équipes sur `rg-identities`. Aucune ressource d'équipe ne porte ces identités |
| Créer **sa propre** identité fédérée dans sa souscription (autre `sub`, autre issuer) | **Azure Policy `deny`** sur les FIC au niveau du management group, avec exclusion de la souscription plateforme (voir ci-dessous) |
| Passer par une **App Registration** avec FIC | Entra → *User settings* → **Users can register applications = No** ; limiter Application Administrator / Application Developer |
| Owner de la souscription app qui donne plus de droits à `id-app1-prod` | Accepté : reste dans son périmètre. Sinon, donner aux équipes Contributor sans Owner, ou RBAC Administrator avec condition |
| Supprimer les role assignments de l'identité sur la souscription app | Déni de service seulement. Détecté par les alertes / le drift Terraform |

Policy de refus des FIC (exemple Microsoft) :

```json
{
  "policyRule": {
    "if": {
      "field": "type",
      "equals": "Microsoft.ManagedIdentity/userAssignedIdentities/federatedIdentityCredentials"
    },
    "then": { "effect": "deny" }
  }
}
```

À assigner au management group des applications, avec une **exclusion** de la souscription plateforme
(ou de `rg-identities`).

## 4. Verrouillage côté GitLab

| Risque | Protection |
|---|---|
| Push direct de code malveillant sur `main` | `main` en **branche protégée** : push interdit, merge réservé aux Maintainers |
| Modification de `.gitlab-ci.yml` dans une MR | **CODEOWNERS** sur `.gitlab-ci.yml` + approbation obligatoire (Premium) |
| Pipeline lancé sur `main` avec des variables surchargées | Réglage projet : rôle minimum pour les **pipeline variables** = Maintainer (ou personne) |
| Projet supprimé puis recréé au même chemin par quelqu'un d'autre | Création de projets dans `apps/*` réservée à la plateforme ; FIC supprimée en même temps que le projet |
| Projet renommé ou transféré | Le `sub` change, le login échoue : sûr par défaut, mettre la FIC à jour |
| Autre projet qui fait `include:` du pipeline | Sans effet : le `sub` est celui du projet **qui exécute** |
| Autre projet qui déclenche un pipeline chez nous (multi-project) | Le pipeline tourne dans notre projet ; cibler `main` exige les droits de merge sur `main` |
| Administrateur GitLab | Peut tout faire : limite acceptée, comptes admin restreints |

Les groupes et projets `apps/*` sont créés par la plateforme, pas par les équipes.

## 5. Runner et racine de confiance

**Runner :**
- Le token est dans l'environnement du job. Sur un runner **shell partagé**, un job concurrent sous le
  même utilisateur peut le lire (`/proc/<pid>/environ`). Utiliser des exécutions **éphémères**
  (1 job = 1 conteneur, comme les Container Apps Jobs du PoC).
- **Fuite constatée (2026-12-02)** : sur un runner shell partagé, `az login` depuis un autre projet a
  réussi **sans contrôle d'Entra**, grâce au token Azure en cache dans `~gitlab-runner/.azure`
  (recherche par client ID + tenant + scope, pas par JWT). `concurrent = 1` n'y change rien : le cache
  survit au job. `AZURE_CONFIG_DIR="$(mktemp -d)"` par job évite la réutilisation accidentelle, mais
  **n'isole pas** d'un job malveillant (même utilisateur) : seul le conteneur éphémère le fait.
- Le token reste valable jusqu'à son expiration (liée au timeout du job) : **timeouts courts**,
  rôles minimaux.
- **Token du runner** (`glrt-…`) : dans le conteneur du PoC, runner et job partagent le même utilisateur,
  le job peut donc lire `config.toml`, lancer un second processus runner et **récupérer les jobs
  d'autres projets avec leur ID token** (pool partagé). Menace interne, mais elle contourne le
  cloisonnement par `sub`. Protection : jobs sous un autre utilisateur (comme un runner on-prem
  standard), API runner de GitLab limitée aux sous-réseaux des runners, pool prod *protected*.
  Détail : `SECURITE-AZURE.md`, L8.

**Racine de confiance :**
- Quiconque peut écrire dans le site statique (`$web`) peut publier sa clé et forger des tokens pour
  **toutes** les identités fédérées. Écriture réservée à une seule identité (job de synchro du JWKS).
- La clé de signature CI de GitLab n'est accessible qu'aux admins GitLab.
- Resynchroniser le JWKS à chaque rotation de cette clé.

## 6. Gouvernance plateforme

- **Terraform depuis un projet plateforme**, `for_each` sur une map d'applications :
  `azurerm_user_assigned_identity`, `azurerm_federated_identity_credential`,
  `azurerm_role_assignment` (scope `/subscriptions/<sub-app>`).
- Pipeline plateforme : runner protected, plan en MR, apply sur `main`, deux approbateurs, CODEOWNERS.
- Identité du pipeline plateforme :
  - `Managed Identity Contributor` sur `rg-identities` ;
  - `Role Based Access Control Administrator` **avec condition** sur les souscriptions app
    (rôles attribuables limités, principal type `ServicePrincipal`).
- **Alertes Activity Log** (souscription plateforme) sur :
  `federatedIdentityCredentials/write`, `userAssignedIdentities/write`, `roleAssignments/write`.
- **Cycle de vie** : suppression de la FIC en même temps que le projet GitLab.

## 7. Limites

- **20 FIC maximum par identité** : suffisant pour une application × un environnement. Au-delà,
  plusieurs identités.
- **Pas de wildcard** : chaque branche ou tag autorisé est déclaré explicitement.
- **Propagation** : quelques minutes après création d'une FIC (`AADSTS70021` transitoire).

## 8. Grille de tests

Prérequis : projets `apps/app1` et `apps/app2`, identités `id-app1-prod` et `id-app2-prod` dans la
souscription plateforme, FIC `main` sur chacune, un utilisateur *Developer* et un *Owner* de la
souscription APP1.

**Chaque job de test utilise un cache `az` neuf** (`AZURE_CONFIG_DIR="$(mktemp -d)"`), sinon un succès
peut venir du cache. Code attendu pour un `sub` refusé : `AADSTS700213` (observé le 2026-12-02).

### Cloisonnement Entra (le `sub` fait foi)

| # | Scénario | Attendu | Résultat |
|---|---|---|---|
| 0 | Témoin : `app1` sur `main` | ✅ login réussi | ✅ réussi le 2026-12-02 |
| 1 | `app2`, son runner, avec le `AZURE_CLIENT_ID` de `id-app1-prod` | ❌ `AADSTS700213` | |
| 2 | `app2` qui utilise **le runner** de `app1` (runner partagé) | ❌ `AADSTS700213` | ✅ refusé le 2026-12-02 (`AADSTS700213`, cache neuf ; le succès initial venait du cache) |
| 3 | `app1`, branche `feature` | ❌ `AADSTS700213` | ✅ refusé le 2026-12-02 |
| 4 | `app1`, pipeline de MR (`refs/merge-requests/…`) | ❌ `AADSTS700213` | |
| 5 | `app1`, tag `v1.0` (pas de FIC tag) | ❌ `AADSTS700213` | ✅ refusé le 2026-12-02 |
| 10 | `app2` qui fait `include:` du `.gitlab-ci.yml` de `app1` | ❌ `AADSTS700213` | |
| 14 | `id-app1-prod` qui lit la souscription APP2 | ❌ aucun rôle | |

### Gouvernance GitLab

| # | Scénario | Attendu | Résultat |
|---|---|---|---|
| 6 | Developer qui pousse directement sur `main` | ❌ refusé par GitLab | |
| 7 | Developer qui lance un pipeline sur `main` avec une variable surchargée | ❌ refusé (réglage pipeline variables) | |
| 8 | `app1` supprimé puis recréé au même chemin par un autre utilisateur | ⚠️ login **possible** : justifie le cycle de vie | |
| 9 | `app1` renommé | ❌ jusqu'à mise à jour de la FIC | |

### Verrouillage Azure

| # | Scénario | Attendu | Résultat |
|---|---|---|---|
| 11 | Owner de APP1 qui modifie la FIC de `id-app1-prod` | ❌ `AuthorizationFailed` | |
| 12 | Owner de APP1 qui crée une identité avec FIC dans sa souscription | ❌ refusé par l'Azure Policy | |
| 13 | Owner de APP1 qui attache `id-app1-prod` à une de ses ressources | ❌ `LinkedAuthorizationFailed` | |
| 15 | Utilisateur standard qui crée une App Registration | ❌ refusé (réglage Entra) | |
| 16 | Écriture dans `$web` par une autre identité que celle de synchro | ❌ `AuthorizationPermissionMismatch` | |

## 9. Points ouverts

- Choix final entre identité managée attachée au runner (PoC actuel) et OIDC : **non tranché**.
- Terraform dans les jobs avec `ARM_USE_OIDC=true` / `ARM_OIDC_TOKEN` : non testé.
- Job de synchronisation du JWKS (déclenchement, identité, détection de rotation) : à concevoir.
- Format du `sub` personnalisable côté GitLab (composants du claim) : à vérifier selon la version.
