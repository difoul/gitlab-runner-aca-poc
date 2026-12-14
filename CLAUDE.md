# CLAUDE.md — PoC runners GitLab éphémères sur Azure Container Apps Jobs

Langue de travail : **français** (réponses, commentaires de code, README).

## Contexte

- **GitLab est on-prem** et **ne doit pas être exposé sur Internet**. Les runners tournent dans Azure
  (Azure Container Apps), qui joint GitLab par le réseau privé (VPN/ExpressRoute, DNS interne).
- **Objectif sécurité :** aucun mot de passe ni secret de service principal. Les jobs CI s'authentifient
  sur Azure avec l'**identité managée user-assigned** du runner.
- **Écartés :** les service principals avec secret. La fédération OIDC GitLab → Entra ID avait été écartée
  car elle semblait exiger d'exposer GitLab ; **ce n'est plus le cas** (voir « Fédération OIDC sans exposer
  GitLab » ci-dessous). Le choix entre identité managée du runner et OIDC **n'est pas encore tranché**.
- Les deux Container Apps « runners » existantes ne sont qu'un PoC de connectivité. On est en **greenfield**.

## Objectif de CE dépôt (PoC)

Prouver qu'un job GitLab en attente **démarre un conteneur à la demande** :

```
job GitLab "pending" → KEDA (règle de scale du Container Apps Job) interroge l'API GitLab
→ exécution du Container Apps Job → `gitlab-runner run-single --max-builds 1`
→ job exécuté avec l'identité managée → conteneur détruit
```

Critères de réussite (voir README §4) :
- aucune exécution au repos ;
- 1 job = 1 exécution ;
- `parallel: 3` donne ~3 exécutions ;
- `az login --identity` fonctionne dans le job ;
- délai pending → running mesuré.

## Contenu

| Fichier | Rôle |
|---|---|
| `versions.tf` | Terraform ≥ 1.9, providers `azurerm ~> 4.0`, `gitlabhq/gitlab ~> 19.0`, `random`, `time`. State **local** (PoC). |
| `variables.tf` | Toutes les entrées (environnement Container Apps et ACR existants, projet GitLab, tags, scaler…). |
| `main.tf` | RG, identité user-assigned, rôles (`AcrPull`, `Key Vault Secrets User` **par secret**), Key Vault RBAC, `time_sleep` pour la propagation RBAC. |
| `gitlab.tf` | `gitlab_user_runner` (runner de **projet**, `locked`, tags, `untagged = false`) et `gitlab_project_access_token` (`read_api`, Reporter) pour KEDA. |
| `container_app_job.tf` | `azurerm_container_app_job` « Event » + règle KEDA `metrics-api` filtrée par tags. |
| `outputs.tf` | Noms, IDs, commande de suivi des exécutions. |
| `image/` | Dockerfile (ubuntu 24.04 + gitlab-runner + az CLI + terraform) et `entrypoint.sh` (même séquence que le Job, pour `docker run` local). Le PoC utilise l'image d'entreprise. |
| `example.gitlab-ci.yml` | Pipeline de test (`parallel: 3`, tags `azure-poc`). |
| `terraform.tfvars.example` | Modèle de variables. Le vrai `terraform.tfvars` n'est **jamais** commité. |
| `RESTITUTION.md` | Étude d'architecture **en anglais**, objectif : **aucun secret dans les pipelines** grâce aux identités managées. Les deux options testées (Container Apps Jobs, OIDC avec GitLab privé), les options non explorées (AKS, VMs, Vault…) avec matrices de comparaison, design, mise en place, industrialisation, coûts (prix France Central de décembre 2026), run, sécurité, diagrammes Mermaid. À mettre à jour si les résultats des tests changent. |
| `RESTITUTION-CONFLUENCE.md` | Version **courte** de la restitution, pour Confluence (anglais) : objectif, solutions A et B (principe, schéma, limites, risques, passage à l'échelle, run, monitoring), comparaison, options non explorées. `RESTITUTION.md` reste la version détaillée. |
| `RESTITUTION-CONFLUENCE-NEW-RISKS.md` | Même version courte, mais avec **seulement les risques ajoutés** par chaque solution par rapport aux runners on-prem actuels (images durcies) : risques runner/job communs et risques du tenant exclus. |
| `oidc-test/README.md` | Guide (portail + CLI) du test de fédération OIDC avec un GitLab non public : VM GitLab CE, site statique, federated credential, pièges rencontrés. Indépendant du Terraform du PoC. |
| `oidc-test/ISOLATION.md` | Modèle d'isolation cible des identités fédérées et grille de tests (colonne « Résultat »). |
| `oidc-test/SECURITE-AZURE.md` | Trous de sécurité côté Azure (identités, rôles, FIC, policies, plateforme), protections, policies JSON et tests. Prévaut sur `ISOLATION.md` pour Azure. Policies **non testées**. |

### Fédération OIDC sans exposer GitLab (validée le 2026-12-01)

Contournement GitLab « [non-public instance](https://docs.gitlab.com/ci/cloud_services/aws/#configure-a-non-public-gitlab-instance) »
(documenté pour AWS) **testé avec succès sur Entra ID** (GitLab CE sur VM Azure, joignable seulement via NSG) :

- Copier `/.well-known/openid-configuration` (avec `issuer` et `jwks_uri` réécrits) et `/oauth/discovery/keys`
  dans le site statique (`$web`) d'un Storage Account **public**, en `application/json`.
- `gitlab_rails['ci_id_tokens_issuer_url'] = '<URL du site statique, sans / final>'` (GitLab **≥ 18.1**, édition Free).
  Valider avec `gitlab-rake ci:validate_id_token_configuration` (exige qu'un job ait déjà tourné).
- Identité managée **user-assigned** + federated credential « Other issuer » : `issuer` = même URL,
  `subject` = valeur exacte du claim `sub` (`project_path:<groupe>/<projet>:ref_type:branch:ref:<branche>`),
  `audience` = `api://AzureADTokenExchange`.
- Job : `id_tokens: AZURE_ID_TOKEN: aud: api://AzureADTokenExchange`, puis
  `az login --service-principal -u $AZURE_CLIENT_ID -t $AZURE_TENANT_ID --federated-token $AZURE_ID_TOKEN`.

Seules des clés **publiques** sont exposées ; Entra ne contacte jamais GitLab. Points à traiter avant la prod :
- le stockage devient la **racine de confiance** (écrire dedans = forger des tokens) : RBAC stricte en écriture ;
- **resynchroniser le JWKS** à chaque rotation de la clé de signature CI de GitLab (sinon tous les logins échouent) ;
- Entra : pas de wildcard sur `subject`, **20 federated credentials max** par identité ;
- une Azure Policy interdisant l'accès public aux Storage Accounts bloque l'approche ;
- **cache `az`** : `az login` réutilise un token en cache (client ID + tenant + scope) sans interroger Entra.
  Sur un runner shell partagé, un autre projet a ainsi réussi son login (constaté le 2026-12-02). Utiliser
  `AZURE_CONFIG_DIR="$(mktemp -d)"` par job, et en production **un conteneur éphémère par job** ;
- tests négatifs : autre projet **refusé** (`AADSTS700213`, cache neuf, 2026-12-02), autre branche
  et tag **refusés**, témoin sur `main` réussi (2026-12-02) ; clés retirées (→ échec) **pas encore fait** ;
- côté Terraform dans les jobs : `ARM_USE_OIDC=true` + `ARM_OIDC_TOKEN` (non testé).

### Déclenchement : scaler `metrics-api` (seul mode)

- KEDA **n'a pas de scaler GitLab natif** (vérifié dans les sources v2.20.2 et `main` : seulement
  `github-runner` et `forgejo-runner`). Ne pas réintroduire de mode `gitlab-runner`.
- L'environnement Container Apps du PoC est en **KEDA 2.20.2**.
- Appel : `GET /api/v4/projects/:id/jobs?scope[]=pending&per_page=100`, en-tête `PRIVATE-TOKEN`
  (`authMode=apiKey`, `method=header`, `keyParamName=PRIVATE-TOKEN`).
- Filtre par tags en GJSON (`local.scaler_value_location`), ex. `#(tag_list.#(=="azure-poc"))#|#`,
  chaîné avec `|` pour plusieurs tags. Testé avec `gjson v1.19.0` (celle de KEDA 2.20.2).
- Paramètres vérifiés dans `pkg/scalers/metrics_api_scaler.go` et
  `pkg/scalers/authentication/authentication_types.go` (v2.20.2).
- CA interne : `ca` exige un certificat client (`cert` + `key`) en mode `tls`, donc inutilisable seul.

## Décisions d'architecture à respecter

1. **Une seule identité par runner.** Ne jamais attacher une deuxième identité (même « technique ») :
   n'importe quel job pourrait l'utiliser via `IDENTITY_ENDPOINT` ou `--client-id`.
2. **Moindre privilège Key Vault** : `Key Vault Secrets User` au scope **du secret**, pas du coffre.
3. **Terraform dans les jobs = session az CLI.** Le provider `azurerm` avec `use_msi` appelle
   `169.254.169.254`, qui ne répond pas dans Container Apps (connection refused). On utilise donc :
   - `az login --identity --client-id $AZURE_CLIENT_ID` ;
   - `ARM_USE_CLI=true` et `ARM_USE_MSI=false` (déjà définies sur le Job) ;
   - **pas de `use_msi`** dans les blocs provider ou backend ;
   - `use_azuread_auth = true` pour le backend.
4. Les variables Azure (`AZURE_CLIENT_ID`, `ARM_*`) sont définies **sur le Container Apps Job**, pas dans les pipelines.
5. `replica_retry_limit = 0` : Azure ne rejoue pas un job CI échoué.
6. Isolation cible : **1 runner + 1 identité par application et par environnement**, limitée à **une souscription**.
   Cloisonnement GitLab : runner de groupe ou de projet verrouillé, runner *protected* en prod,
   CODEOWNERS sur `.gitlab-ci.yml`.

7. **Le Job impose sa commande** (`command`/`args` dans `container_app_job.tf`, via `/bin/sh -c`) :
   `register` (écrit `/tmp/gitlab-runner/config.toml`, éphémère) → `unset CI_SERVER_TOKEN` →
   `exec run-single --config … --runner … --max-builds 1`. Raison : l'image d'entreprise lance
   `gitlab-runner run` (runner permanent) et l'exécution ne s'arrêtait jamais.
   - `runner_template_config` : ajoute `--template-config` (modèle de l'image, comme en mode service ;
     sans lui, les jobs ne trouvaient pas certaines commandes). Sans modèle : `--builds-dir`.
   - `run-single` ne peut pas lire le modèle seul (il prend URL et token dans le fichier).
   - `register` exige `--executor` sur la CLI : `runner_executor` = l'`executor` du modèle.
   - Réglages non secrets en **arguments** (`RUNNER_EXECUTOR` n'était pas lu : « FATAL Missing Executor »).
   - Token : **jamais** en `--token` (visible dans `ps`) ; `register` le lit dans `CI_SERVER_TOKEN`,
     puis la variable est retirée avant `run-single`, car les jobs (exécuteur shell) héritent de
     l'environnement. Il reste lisible dans `/tmp/gitlab-runner/config.toml` (même utilisateur).

8. **`gitlab_url` = `external_url` de GitLab, sous-chemin compris** (`/gitlab` chez nous), sans `/api/v4`.
   Sans le sous-chemin, le runner récupérait ses jobs mais l'upload d'artefacts répondait 404.
9. **Timeout du job < timeout du conteneur** : `maximum_timeout` du runner =
   `replica_timeout_seconds - replica_timeout_margin_seconds` (300 s), pour laisser le temps à l'upload.
10. **Token du scaler** : `rotation_configuration` (recréé dans les 7 jours avant expiration, **seulement
    lors d'un `apply`**). Sans apply régulier, KEDA reçoit des 401 et plus rien ne démarre.

## Points non vérifiés : à confirmer avant de s'appuyer dessus

- `terraform validate` passe (Terraform 1.14, azurerm 4.x ; `rbac_authorization_enabled` utilisé).
  Le déploiement réel fonctionne : déclenchement KEDA, `run-single`, exécution de jobs avec modèle de configuration.
- URL `scope%5B%5D=pending` + filtre GJSON : validés en réel (KEDA déclenche les exécutions).
- **Pas encore testés en réel** (changements du 2026-11-25) : séquence unique `register` → `unset` →
  `run-single` aussi en mode sans modèle ; `rotation_configuration` du token scaler (remplace le token
  au prochain apply) ; marge de timeout (`maximum_timeout` du runner modifié).
- **CA interne : problème confirmé côté KEDA** (`x509: certificate signed by unknown authority`).
  KEDA joint GitLab (réseau et DNS OK) mais ne fait confiance qu'aux CA publiques. `scaler_unsafe_ssl = true`
  ne sert **qu'au diagnostic**. Solution cible à choisir : certificat public sur GitLab (Let's Encrypt
  DNS-01) ou mode `tls` de KEDA avec `ca` et un certificat client factice (`cert`/`key`), pas encore testé.

## Règles de travail

- Après toute modification : `terraform fmt -recursive`, puis `terraform validate`, puis `terraform plan`.
- **Ne jamais lancer `terraform apply` ni `destroy` sans demander.** Idem pour `az ... create/delete` et `az acr build`.
- Ne jamais committer : `terraform.tfstate*`, `terraform.tfvars`, `.terraform/`, ni aucun token
  (`glrt-…`, `glpat-…`). Le state contient le token du runner et le token du scaler.
- Ne pas afficher de secrets dans la sortie (pas de `terraform output -json` brut sur des valeurs sensibles,
  pas d'`echo $CI_SERVER_TOKEN`).
- Fixer les versions dans l'image dès que le PoC fonctionne (gitlab-runner, az, terraform).
- Garder le README à jour à chaque changement de comportement.

## Commandes utiles

```bash
export GITLAB_TOKEN=<PAT api+create_runner>       # pour le provider gitlab
az acr build -r <acr> -t gitlab-runner-azure:0.1.0 ./image
terraform init && terraform validate && terraform plan
az containerapp job execution list -n job-poc-runner -g rg-gitlab-runner-poc -o table
az containerapp job logs show -n job-poc-runner -g rg-gitlab-runner-poc --execution <nom> --container gitlab-runner
```

Les logs KEDA sont dans Log Analytics, table `ContainerAppSystemLogs_CL`.

## Suite prévue (après validation du PoC)

1. **Fabrique de runners** : extraire un module `modules/gitlab-azure-runner`
   (identité, RBAC, runner GitLab, secret, Container Apps Job), appelé en `for_each` sur une map d'applications.
   Runner de **groupe** par application.
2. **Bootstrap** (`bootstrap/`, lancé une fois depuis le poste d'un admin) :
   RG plateforme, Key Vault, ACR, environnements Container Apps prod et hors-prod, et **runner plateforme**.
3. **Runner plateforme** (le plus sensible) :
   - Rôles : `Managed Identity Contributor` + `Container Apps Contributor` sur le RG plateforme,
     `Key Vault Secrets Officer`, et `Role Based Access Control Administrator` **avec condition**
     (rôles attribuables limités à Contributor, AcrPull et Key Vault Secrets User ; principal type `ServicePrincipal`).
   - Token d'accès du groupe GitLab `apps` stocké dans Key Vault.
   - Projet dédié, runner protected, plan en MR, apply sur `main`, deux approbateurs.
4. Backend Terraform distant (`azurerm`, `use_azuread_auth = true`).
5. Tests de cloisonnement : branche non protégée, projet d'une autre application, souscription d'une autre application.