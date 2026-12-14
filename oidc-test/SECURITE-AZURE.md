# Sécurité Azure des identités de runners : trous et protections

Périmètre : **Azure uniquement**. GitLab (branche protégée, CODEOWNERS, cycle de vie des projets) et
l'isolation entre jobs sont traités dans `ISOLATION.md`. Pour Azure, ce fichier prévaut sur `ISOLATION.md`.

## 1. Contexte

- **Souscription plateforme** : contient les identités managées (UAMI) des runners, une par projet et par
  environnement, avec leurs federated credentials (FIC). Les équipes projet n'y ont **aucun accès**.
- **Souscriptions projet** : une par projet et par environnement, utilisées par les équipes.
- Les équipes peuvent attacher des identités managées à leurs ressources.
- Les équipes peuvent attribuer des rôles, avec une **condition** : seulement certains rôles (contrôle et
  data plane, service par service), et seulement à des service principals et identités managées.
  Ni utilisateurs, ni groupes.
- Les jobs se connectent par **OIDC** : les identités des runners ne sont attachées à aucune ressource.

## 2. Légende

| Colonne | Valeurs |
|---|---|
| **Gravité** | Critique : toutes les identités. Haute : autre projet ou prod. Moyenne : limité à la souscription de l'équipe |
| **Preuve** | **D** : documenté par Microsoft. **R** : raisonnement ou connaissance générale, à confirmer. **T** : testé ici |

**Aucune des policies de ce fichier n'a été testée.** Seul le contrôle du Subject par Entra l'a été
(autre projet, autre branche et tag refusés, le 2026-12-02).

## 3. Trous et protections

### 3.1 L'identité elle-même

| # | Trou | Impact | Gravité | Protection | Limite restante | Preuve |
|---|---|---|---|---|---|---|
| I1 | L'équipe modifie l'identité ou ajoute une FIC | Son pipeline devient celui d'un autre projet | Haute | RBAC : aucun rôle sur la souscription plateforme | Dépend de I2 | D |
| I2 | Rôle **hérité** d'un management group (Owner, Contributor, Managed Identity Contributor/Operator, rôle personnalisé) | Contourne I1 et I3 | Haute | Contrôle régulier des rôles hérités (§ 5), MG séparé pour la plateforme | Erreur humaine | R |
| I3 | L'équipe attache l'identité à une ressource de **sa** souscription | Token sans GitLab ni Subject | Haute | RBAC (pas d'`assign/action`) **et** policy A | I5 | D (RBAC), R (policy A) |
| I4 | Attachement à une ressource de la **même** souscription que l'identité | La policy A laisse passer | Haute | Souscription **dédiée aux identités**, sans ressource de calcul ; built-in `Allowed resource types` ; runners ailleurs | Administrateurs plateforme | R |
| I5 | Identité référencée hors du bloc `identity` (ex. identité kubelet d'AKS) | Invisible pour la policy A | Haute | RBAC seul | Pas de seconde barrière | R |
| I6 | Identité **déjà attachée** à une ressource | Quiconque y exécute du code obtient un token | Haute | Ne jamais attacher une identité de runner ; inventaire (§ 5) ; identités `deploy` et `runtime` séparées | Après détachement, les tokens émis restent valables ; cache d'environ 24 h | D |
| I7 | Attachement antérieur à la policy A | Non conforme, mais **pas détaché** | Haute | Inventaire avant activation, remédiation manuelle | - | R |

### 3.2 Les attributions de rôles

| # | Trou | Impact | Gravité | Protection | Limite restante | Preuve |
|---|---|---|---|---|---|---|
| R1 | L'équipe donne à l'identité **hors-prod** un rôle sur sa souscription **prod** | Un pipeline hors-prod accède à la prod | Haute | Policy B | - | R |
| R2 | L'équipe donne à l'identité de runner plus de rôles que prévu | La plateforme ne maîtrise plus ses droits | Moyenne | Policy B | - | R |
| R3 | L'équipe APP2 donne un rôle à l'identité d'APP1 sur sa propre souscription | Isolation rompue entre projets | Haute | Policy B | - | R |
| R4 | Le pipeline se donne un rôle **à lui-même** (il a la délégation) | Élévation dans la limite des rôles autorisés | Moyenne | Policy B ; ne pas donner la délégation à l'identité du runner | - | R |
| R5 | Rôle donné à une App Registration ou à l'identité d'une autre équipe | Accès ouvert à un tiers sur la souscription de l'équipe | Moyenne | Condition limitée à des `PrincipalId` précis, ou revue périodique | **Ouvert** : la policy B ne couvre que les identités listées | R |
| R6 | La liste des rôles délégués contient un rôle privilégié (Owner, User Access Administrator, RBAC Administrator, rôle personnalisé avec `roleAssignments/write`) | La condition ne sert plus à rien | Haute | Relire la liste ; condition sur `RoleDefinitionId` par liste d'autorisation | - | D (condition) |
| R7 | Identité de runner trop puissante (Owner) | Le pipeline attribue des rôles | Haute | Contributor ou rôles par service ; délégation avec condition si nécessaire | - | R |
| R8 | Identité créée mais **pas encore** dans la liste de la policy B | Fenêtre sans protection | Moyenne | Même `apply` Terraform : mettre à jour la liste **avant** de donner les rôles | Propagation de la policy | R |
| R9 | Rôles attribués avant la policy B | Non retirés | Moyenne | Inventaire et nettoyage avant activation | - | R |
| R10 | Identité membre d'un **groupe** qui a des rôles | Droits indirects, invisibles pour la policy B | Moyenne | Ne pas mettre d'identité de runner dans un groupe (les équipes ne peuvent pas cibler de groupe) | Admins plateforme et Entra | R |
| R11 | Contributor sur la souscription : attacher une identité **runtime** plus puissante à une ressource, ou exécuter du code là où elle est attachée | Le pipeline ou l'équipe obtient les droits runtime | Moyenne | Identités runtime à droits minimaux, sans rôle hors de leur souscription | Inhérent à Contributor | D (limite de sécurité = la ressource) |

### 3.3 Les federated credentials

| # | Trou | Impact | Gravité | Protection | Limite restante | Preuve |
|---|---|---|---|---|---|---|
| F1 | L'équipe crée **sa propre identité avec une FIC**, puis lui donne des rôles autorisés | Contourne les contrôles GitLab (autre projet, autre issuer) | Moyenne | Policy C (`deny` FIC) sur les souscriptions projet | Exceptions nécessaires pour AKS Workload Identity | D |
| F2 | Exception de F1 trop large : même issuer GitLab pour tous les projets | Un autre projet GitLab redevient possible | Moyenne | Exception **par issuer AKS**, jamais pour l'issuer GitLab | - | R |
| F3 | FIC antérieures à la policy C | Restent actives | Moyenne | Inventaire et suppression | - | R |
| F4 | FIC via une **App Registration** (côté Entra, hors Azure Policy) | Contourne la policy C | Moyenne | Entra : `Users can register applications = No` | À vérifier par un admin Entra | D |
| F5 | Subject mal choisi par la plateforme (mauvais projet, branche non protégée) | Mauvais pipeline autorisé | Haute | Subject généré par Terraform, revue à deux | Entra ne contrôle que `iss`, `sub`, `aud` | D, T (contrôle du Subject) |
| F6 | FIC conservée après suppression du projet GitLab | Un projet recréé au même chemin récupère l'accès | Haute | Supprimer la FIC avec le projet | Test 8 à faire | R |
| F7 | **N'importe quelle UAMI du tenant** (runtime, PoC, identités existantes) reçoit une FIC vers un issuer contrôlé par l'attaquant (son propre site OIDC, un dépôt GitHub personnel) par quiconque a `federatedIdentityCredentials/write`. Rôles built-in concernés (liste `az role definition list`, 2026-12-03) : Owner, Contributor, Managed Identity Contributor, Managed Identity Federated Identity Credential Contributor, Azure Red Hat OpenShift Federated Credential | **Porte dérobée** : tokens obtenus depuis Internet, sans réseau interne ni GitLab, y compris après départ de la personne. Retirer la FIC ne révoque pas les tokens déjà émis (CAE et accès conditionnel ne couvrent pas les identités managées) | Haute | Policy C au **management group racine**, exclusion de la seule souscription des identités ; dans celle-ci, built-in *[Preview] Managed Identity Federated Credentials should be from allowed issuer types* limitée à notre issuer ; inventaire des FIC existantes ; alerte sur `federatedIdentityCredentials/write` (le journal ne contient pas l'issuer : alerter sur l'auteur) | Admins de la souscription des identités (L5) | D (policies, CAE, accès conditionnel), scénario publié (Mollema, Naunheim, Stratus Red Team) |

### 3.4 Les policies et les management groups

| # | Trou | Impact | Gravité | Protection | Limite restante | Preuve |
|---|---|---|---|---|---|---|
| P1 | L'équipe supprime ou exempte la policy | Protection désactivée | Haute | Assigner au **management group** ; aucun droit `policyAssignments`/`policyExemptions` hors de sa souscription | Vérifier qu'un Owner de souscription ne peut pas créer d'exemption | R |
| P2 | Nouvelle souscription **hors** du management group | Aucune policy | Haute | Vending qui place la souscription dans le bon MG ; MG par défaut restrictif | - | R |
| P3 | Souscription déplacée vers un autre MG | Policies perdues | Haute | Aucun droit des équipes sur les MG ; alerte sur le déplacement | - | R |
| P4 | Erreur dans une fonction de policy | **Refus implicite** de déploiements légitimes | Moyenne | `enforcementMode: DoNotEnforce`, puis activation | - | D |
| P5 | Policy évaluée sur la création et la modification seulement | Existant non corrigé | Moyenne | Inventaires I7, R9, F3 | - | R |

### 3.5 La plateforme, les clés et les runners

| # | Trou | Impact | Gravité | Protection | Limite restante | Preuve |
|---|---|---|---|---|---|---|
| L1 | Écriture dans `$web` (clés publiques) | Tokens forgés pour **toutes** les identités | **Critique** | Écriture réservée à l'identité de synchro ; aucun autre rôle data ; alertes | Admins plateforme | R |
| L2 | Accès par **clé de compte** (`listKeys`, inclus dans Contributor) | Contourne le RBAC data de L1 | **Critique** | `allowSharedKeyAccess = false` ; pas de Contributor sur ce compte | - | R |
| L3 | Storage Account **supprimé**, puis nom repris par un tiers | Le tiers contrôle l'issuer : **toutes** les identités | **Critique** | Verrou `CanNotDelete` ; si le compte est abandonné, supprimer d'abord toutes les FIC | Réutilisation du nom à confirmer | R |
| L4 | Pipeline plateforme compromis | Peut modifier identités, rôles et policies | **Critique** | Runner protected, deux approbateurs, rôles avec condition, projet dédié | Risque résiduel | R |
| L5 | Administrateurs humains de la plateforme | Idem L4 | **Critique** | PIM, accès temporaire, alertes | Risque résiduel | R |
| L6 | Identité attachée **au runner** (pull ACR, secret Key Vault) | Utilisable par tous les jobs via `IDENTITY_ENDPOINT` | Moyenne | Droits minimaux (AcrPull, un seul secret) ; jamais de droit de déploiement | Le job peut lire ce que le runner lit | R |
| L7 | Actions sensibles non détectées | Attaque invisible | Moyenne | Alertes Activity Log (§ 5) | - | R |
| L8 | **Token du runner volé par un job** (menace interne : job d'un développeur, dépendance compromise). Runner et job partagent le même utilisateur dans le conteneur : le job lit `config.toml`, lance un second processus runner (dans son conteneur jusqu'au timeout, ou sur un poste, GitLab étant joignable en interne) et récupère les jobs destinés à ce runner | Avec un **pool partagé** (OIDC) : jobs **d'autres projets avec leur ID token signé**, donc leurs identités Azure → contournement de l'isolation par `sub`. Avec un runner par application : jobs de la même application seulement | Moyenne (interne), haute pour l'OIDC en pool partagé | Jobs sous un **autre utilisateur** que le runner (comme une installation on-prem standard : service root, jobs `gitlab-runner`, `config.toml` en 600) ; API runner de GitLab limitée aux sous-réseaux des runners ; pool prod *protected* ; timeouts courts ; alerte sur un *runner manager* inattendu | Le filtrage réseau n'arrête pas le processus lancé depuis le conteneur lui-même ; `--user` à vérifier pour `run-single` | R |

## 4. Policies

À assigner au management group, d'abord en `DoNotEnforce`.

### Policy A : identité et ressource dans la même souscription (I3)

On retire les ID de la souscription courante ; s'il reste `/subscriptions/`, une identité vient d'ailleurs.
Une identité centrale légitime (monitoring) sera aussi bloquée : prévoir les exclusions.

```json
{
  "mode": "Indexed",
  "policyRule": {
    "if": {
      "value": "[replace(toLower(string(coalesce(field('identity.userAssignedIdentities'), createObject()))), concat('/subscriptions/', toLower(subscription().subscriptionId), '/'), '')]",
      "contains": "/subscriptions/"
    },
    "then": { "effect": "deny" }
  }
}
```

### Policy B : seule la plateforme donne des rôles aux identités de runners (R1 à R4)

La souscription d'origine d'une identité n'est pas visible dans un role assignment (seulement son
`principalId`) : on contrôle donc l'appelant.

- `protectedPrincipalIds` : **object ID** (pas client ID) des identités de runners.
- `platformCallerIds` : object ID du pipeline plateforme.

```json
{
  "mode": "All",
  "parameters": {
    "protectedPrincipalIds": { "type": "Array" },
    "platformCallerIds": { "type": "Array" }
  },
  "policyRule": {
    "if": {
      "allOf": [
        { "field": "type", "equals": "Microsoft.Authorization/roleAssignments" },
        { "field": "Microsoft.Authorization/roleAssignments/principalId", "in": "[parameters('protectedPrincipalIds')]" },
        { "value": "[tryGet(requestContext().identity, 'http://schemas.microsoft.com/identity/claims/objectidentifier')]", "notIn": "[parameters('platformCallerIds')]" }
      ]
    },
    "then": { "effect": "deny" }
  }
}
```

### Policy C : pas de FIC hors de la souscription des identités (F1, F7)

Alternative : la built-in `Not allowed resource types`. À assigner au **management group racine**, avec
exclusion de la seule souscription des identités (et des exceptions AKS si besoin). Dans cette
souscription, compléter par la built-in *[Preview] Managed Identity Federated Credentials should be from
allowed issuer types* (effet `Deny`), avec `allowFederatedCredentials = true`, `allowAKS`, `allowGitHub`,
`allowAWS`, `allowGCS` à `false`, et `allowedIssuerExceptions` = l'URL exacte de l'issuer GitLab (sans `/`
final). Elle ne contrôle que l'issuer, pas le Subject.

```json
{
  "mode": "All",
  "policyRule": {
    "if": {
      "field": "type",
      "equals": "Microsoft.ManagedIdentity/userAssignedIdentities/federatedIdentityCredentials"
    },
    "then": { "effect": "deny" }
  }
}
```

## 5. Contrôles récurrents

| Contrôle | Trous | Comment |
|---|---|---|
| Rôles hérités sur l'identité | I1, I2 | `az role assignment list --scope <Resource ID> --include-inherited -o table` |
| Ressources où l'identité est attachée | I6, I7 | Requête Resource Graph ci-dessous (peut ne pas couvrir tous les types) |
| Rôles des identités de runners | R1 à R3, R9 | `az role assignment list --assignee <object ID> --all -o table`, **par souscription** |
| FIC dans les souscriptions projet | F3 | `az identity federated-credential list` sur chaque identité |
| Alertes Activity Log | L7 | `federatedIdentityCredentials/write`, `userAssignedIdentities/write`, `roleAssignments/write`, `policyExemptions/write`, `policyAssignments/delete`, `storageAccounts/listKeys/action`, `storageAccounts/delete` |

```kusto
Resources
| where tostring(identity.userAssignedIdentities) contains "/userAssignedIdentities/<nom de l'identité>"
| project name, type, resourceGroup, subscriptionId
```

## 6. Tests à faire, par priorité

| # | Test | Trous | Attendu | Résultat |
|---|---|---|---|---|
| T1 | Policy B : rôle donné à une identité de runner par un compte hors `platformCallerIds` | R1 à R4 | `RequestDisallowedByPolicy` | |
| T2 | Policy B : même action par le pipeline plateforme | R1 à R4 | Autorisé | |
| T3 | Policy C : création d'une FIC dans une souscription projet | F1 | `RequestDisallowedByPolicy` | |
| T4 | Policy A : identité d'une autre souscription attachée à une VM | I3 | `RequestDisallowedByPolicy` | |
| T5 | Policy A : identité de la même souscription, et ressource sans identité | P4 | Autorisé | |
| T6 | Exemption de policy tentée par un Owner de souscription projet | P1 | Refusé | |
| T7 | Écriture dans `$web` par une autre identité, puis par clé de compte | L1, L2 | Refusé | |

## 7. Ordre de mise en place

1. Souscription dédiée aux identités, sans rôle hérité pour les équipes (I1, I2, I4).
2. Protection du stockage des clés : RBAC, clés de compte désactivées, verrou (L1 à L3).
3. Inventaires de l'existant (I7, R9, F3).
4. Policies A, B et C en `DoNotEnforce`, tests T1 à T6, puis activation.
5. Alertes Activity Log (L7).

## 8. Ce qui reste ouvert

- **R5** : rôle donné à une App Registration ou à l'identité d'une autre équipe.
- **I5** : identité référencée hors du bloc `identity`, protégée par RBAC seul.
- **L4, L5** : compromission de la plateforme, réduite mais pas supprimée.
- **R11** : droits des identités runtime accessibles à qui contrôle la ressource.

## Sources

- [Dirk-jan Mollema : persistance par FIC sur les identités managées](https://dirkjanm.io/persisting-with-federated-credentials-entra-apps-managed-identities/)
- [Thomas Naunheim : détecter et empêcher l'abus des FIC](https://www.cloud-architekt.net/identify-prevent-abuse-uami-fedcreds/)
- [Stratus Red Team : backdoor d'identité managée par FIC](https://stratus-red-team.cloud/attack-techniques/azure/azure.persistence.backdoor-managed-identity-fic/)
- [Built-in « allowed issuer types »](https://github.com/Azure/azure-policy/blob/master/built-in-policies/policyDefinitions/Managed%20Identity/FIC_LimitToWellknownIssuers.json)
- [CAE pour les identités de charge de travail : limites](https://learn.microsoft.com/entra/identity/conditional-access/concept-continuous-access-evaluation-workload#known-limitations)
- [Accès conditionnel pour les identités de charge de travail](https://learn.microsoft.com/entra/identity/conditional-access/workload-identity)

- [Managed identities : FAQ](https://learn.microsoft.com/entra/identity/managed-identities-azure-resources/managed-identities-faq) (droits d'attachement, limite de sécurité, cache)
- [Azure Policy : règles et fonctions](https://learn.microsoft.com/azure/governance/policy/concepts/definition-structure-policy-rule)
- [Bloquer les FIC par policy](https://learn.microsoft.com/entra/workload-id/workload-identity-federation-block-using-azure-policy)
- [Conditions sur la délégation de rôles](https://learn.microsoft.com/azure/role-based-access-control/delegate-role-assignments-examples)
- [Federated credentials : contraintes](https://learn.microsoft.com/entra/workload-id/workload-identity-federation-considerations)
