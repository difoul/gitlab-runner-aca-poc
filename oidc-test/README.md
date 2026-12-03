# Test : fédération OIDC GitLab → Entra ID avec un GitLab non public

Objectif : vérifier que le contournement GitLab
« [Configure a non-public GitLab instance](https://docs.gitlab.com/ci/cloud_services/aws/#configure-a-non-public-gitlab-instance) »
(documenté pour AWS) fonctionne avec **Entra ID**.

Principe : GitLab reste privé. Seuls le document de discovery OIDC et les clés publiques sont
publiés dans un emplacement statique public (site statique d'un Storage Account). GitLab signe ses
ID tokens CI avec un `iss` égal à l'URL de ce site (`ci_id_tokens_issuer_url`, GitLab ≥ 18.1, édition Free).
Entra ne contacte que l'issuer, jamais GitLab.

> **Statut : validé le 2026-12-01** (GitLab CE auto-hébergé sur VM Azure, non joignable depuis
> Internet). `iss` = URL du stockage, `ci:validate_id_token_configuration` OK, `az login --federated-token`
> OK avec une identité managée user-assigned. Test depuis un autre projet
> (2026-12-02) : login refusé avec un cache `az` neuf ; un premier succès venait du **cache az**
> (voir « Pièges »). Autre branche et tag : refusés aussi ;
> témoin sur `main` : réussi.
> Autres tests négatifs (§ 8) pas encore faits.

## Architecture du test

```
Ton poste ──(NSG : ton IP seule)──► VM GitLab CE + gitlab-runner (shell, SANS identité managée)
                                        │ job : ID token (iss = URL du stockage)
                                        ▼
Entra ID ◄── az login --federated-token
   │ récupère le discovery + les clés publiques
   ▼
Storage Account (site statique PUBLIC) : 2 fichiers JSON
```

- GitLab n'est joignable que depuis ton IP (NSG), ce qui simule l'instance on-prem non exposée.
- La VM n'a **aucune identité managée** : si `az login` réussit, c'est forcément par fédération.

## 1. Créer la VM (≈ 0,20 $/h, à désallouer après le test)

```bash
RG=rg-gitlab-oidc-test; LOC=francecentral
az group create -n $RG -l $LOC
az vm create -g $RG -n vm-gitlab --image Ubuntu2404 --size Standard_D4s_v5 \
  --os-disk-size-gb 64 --admin-username azureuser --generate-ssh-keys \
  --public-ip-sku Standard --nsg-rule NONE
MYIP=$(curl -s https://ifconfig.me)
az network nsg rule create -g $RG --nsg-name vm-gitlabNSG -n allow-me --priority 100 \
  --source-address-prefixes $MYIP/32 --destination-port-ranges 22 80 --access Allow --protocol Tcp
```

GitLab recommande au minimum 4 vCPU et 8 Go de RAM. Le D4s_v5 en a 16 Go.

## 2. Installer GitLab CE (sur la VM)

```bash
curl -fsSL https://packages.gitlab.com/install/repositories/gitlab/gitlab-ce/script.deb.sh | sudo bash
sudo EXTERNAL_URL="http://<IP_PUBLIQUE>" apt-get install -y gitlab-ce
sudo cat /etc/gitlab/initial_root_password   # supprimé automatiquement après 24 h
```

Le HTTP suffit : le claim `iss` pointera vers le stockage, qui est en HTTPS. Let's Encrypt ne
fonctionnerait pas, la VM n'étant pas joignable depuis Internet.

Vérifier la version (≥ 18.1 requise) : `sudo gitlab-rake gitlab:env:info | grep -i version`.

### Première connexion

1. Ouvrir `http://<IP_PUBLIQUE>` depuis ton poste (seule ton IP est autorisée par le NSG).
2. Utilisateur : `root`. Mot de passe : champ `Password:` de `/etc/gitlab/initial_root_password`.
3. Changer le mot de passe : avatar → **Edit profile** → **Password**.

Mot de passe perdu ou fichier expiré (supprimé 24 h après l'installation) :

```bash
sudo gitlab-rake "gitlab:password:reset[root]"
```

Page injoignable : vérifier que ton IP n'a pas changé (`curl -s https://ifconfig.me`) et mettre à
jour la règle NSG `allow-me`. Après l'installation, GitLab peut mettre 2 à 3 minutes à démarrer
(erreur 502 en attendant).

## 3. Publier le discovery et les clés dans un site statique

Depuis ton poste (rôle **Storage Blob Data Contributor** requis sur le compte pour `--auth-mode login`) :

```bash
SA=stoidc$RANDOM
az storage account create -g $RG -n $SA --sku Standard_LRS --kind StorageV2
az storage blob service-properties update --account-name $SA --static-website --auth-mode login
ISSUER=$(az storage account show -n $SA --query primaryEndpoints.web -o tsv | sed 's:/$::')
echo $ISSUER    # ex. https://stoidcXXXX.z28.web.core.windows.net (sans slash final)
```

Sur la VM, récupérer les fichiers et réécrire l'issuer (`jq` requis) :

```bash
ISSUER=https://stoidcXXXX.z28.web.core.windows.net
curl -s http://localhost/oauth/discovery/keys > keys
curl -s http://localhost/.well-known/openid-configuration \
 | jq --arg u "$ISSUER" '.issuer=$u | .jwks_uri=$u+"/oauth/discovery/keys"' > openid-configuration
```

Copier les deux fichiers sur ton poste (`scp`), puis les publier :

```bash
for f in "openid-configuration:.well-known/openid-configuration" "keys:oauth/discovery/keys"; do
  az storage blob upload --account-name $SA -c '$web' -f "${f%%:*}" -n "${f#*:}" \
    --content-type application/json --auth-mode login --overwrite
done
curl -s $ISSUER/.well-known/openid-configuration | jq .issuer   # doit renvoyer $ISSUER
curl -s $ISSUER/oauth/discovery/keys | jq '.keys[].kid'
```

## 4. Configurer l'issuer dans GitLab

Dans `/etc/gitlab/gitlab.rb` :

```ruby
gitlab_rails['ci_id_tokens_issuer_url'] = 'https://stoidcXXXX.z28.web.core.windows.net'
```

Puis :

```bash
sudo gitlab-ctl reconfigure
sudo gitlab-rake ci:validate_id_token_configuration
```

La valeur doit être **strictement identique** (slash final compris) au champ `issuer` publié et à
l'`issuer` de la federated credential.

## 5. Installer le runner sur la même VM (exécuteur shell, avec az CLI)

1. Dans l'interface GitLab : créer le projet `root/oidc-test`, puis un runner de projet avec le tag
   `oidc-test`. On obtient un token `glrt-…`.
2. Installer et enregistrer le runner :

```bash
curl -fsSL https://packages.gitlab.com/install/repositories/runner/gitlab-runner/script.deb.sh | sudo bash
sudo apt-get install -y gitlab-runner
curl -sL https://aka.ms/InstallAzureCLIDeb | sudo bash
sudo gitlab-runner register --non-interactive \
  --url http://localhost --clone-url http://localhost \
  --token glrt-xxx --executor shell
sudo gitlab-runner verify
```

Utiliser `localhost` et non l'IP publique : depuis la VM, l'appel à sa propre IP publique a pour
source cette IP, que le NSG bloque (seule ton IP est autorisée). `--clone-url` évite le même
blocage au clonage.

Note : `gitlab-rake ci:validate_id_token_configuration` (étape 4) exige qu'au moins un job CI ait
déjà tourné (« No CI jobs found »). La relancer après le premier pipeline.

## 6. Créer l'identité et la federated credential

```bash
az identity create -g $RG -n id-oidc-test
az identity federated-credential create -g $RG --identity-name id-oidc-test -n gitlab-main \
  --issuer "$ISSUER" \
  --subject "project_path:root/oidc-test:ref_type:branch:ref:main" \
  --audiences api://AzureADTokenExchange
az role assignment create \
  --assignee-object-id $(az identity show -g $RG -n id-oidc-test --query principalId -o tsv) \
  --assignee-principal-type ServicePrincipal --role Reader \
  --scope $(az group show -n $RG --query id -o tsv)
```

Contraintes Entra : pas de wildcard, `subject` exact, 20 federated credentials maximum par
identité, propagation de quelques minutes (`AADSTS70021` possible juste après la création).

## 7. Pipeline de test (`.gitlab-ci.yml`)

Déclarer `AZURE_CLIENT_ID` (client ID de `id-oidc-test`) et `AZURE_TENANT_ID` comme variables CI
du projet. Elles ne sont pas secrètes.

```yaml
oidc-test:
  tags: [oidc-test]
  id_tokens:
    AZURE_ID_TOKEN:
      aud: api://AzureADTokenExchange
  script:
    - export AZURE_CONFIG_DIR="$(mktemp -d)"   # cache az propre au job, sinon le test est faussé
    - trap 'rm -rf "$AZURE_CONFIG_DIR"' EXIT
    - az login --service-principal -u "$AZURE_CLIENT_ID" -t "$AZURE_TENANT_ID" --federated-token "$AZURE_ID_TOKEN"
    - az group list -o table
```

## Pièges rencontrés pendant le test

| Symptôme | Cause | Correction |
|---|---|---|
| `jq: parse error: Invalid numeric literal` | `curl -i` : en-têtes HTTP dans la sortie (ou dans les fichiers publiés) | `curl -s` sans `-i`, regénérer les fichiers |
| `gitlab-runner verify` échoue | Le runner appelle l'IP publique de la VM, bloquée par le NSG | `--url http://localhost --clone-url http://localhost` |
| Rake « No CI jobs found » | Aucun job n'a encore tourné | Lancer un pipeline, puis relancer la tâche |
| `iss` = IP de GitLab | `ci_id_tokens_issuer_url` non appliqué | Vérifier `gitlab.rb`, `reconfigure`, version ≥ 18.1 |
| Job en échec (`exit status 1`) sans message après décodage du JWT | `base64 -d` échoue (pas de padding) + `pipefail` | `{ base64 -d 2>/dev/null \|\| true; }` |
| `az: command not found` | Azure CLI absent pour l'utilisateur `gitlab-runner` | `curl -sL https://aka.ms/InstallAzureCLIDeb \| sudo bash` |
| `AADSTS700212 … assertion audience` | `aud` du token ≠ audience de la federated credential (faute de frappe) | `api://AzureADTokenExchange` des deux côtés |
| Un **autre projet** réussit `az login` avec la même identité | Cache : `az login` réutilise le token en cache (clé : client ID + tenant + scope, pas le JWT) dans `~gitlab-runner/.azure`, commun à tous les jobs du runner shell (lu dans le code d'az 2.83.0). Entra n'est pas interrogé | `AZURE_CONFIG_DIR="$(mktemp -d)"` par job (§ 7) ; en production, un conteneur éphémère par job |

Afficher les claims (`iss`, `sub`, `aud`) sans afficher le token :

```yaml
check-claims:
  tags: [oidc-test]
  id_tokens:
    AZURE_ID_TOKEN:
      aud: api://AzureADTokenExchange
  script:
    - echo "$AZURE_ID_TOKEN" | cut -d. -f2 | tr '_-' '/+' | { base64 -d 2>/dev/null || true; } | grep -oE '"(iss|sub|aud)":"[^"]*"'
```

Le `subject` de la federated credential = valeur exacte du `sub` (`project_path:<chemin du projet>:ref_type:branch:ref:<branche>`).

## 8. Résultats attendus

| Test | Attendu |
|---|---|
| Pipeline sur `main` | ✅ `az login` réussit et `rg-gitlab-oidc-test` s'affiche |
| Pipeline sur une autre branche ou un autre projet (cache `az` neuf) | ❌ `AADSTS700213` (aucune credential ne correspond au subject) |
| Federated credential avec issuer = `http://<IP_PUBLIQUE>` | ❌ `AADSTS501661` : Entra ne joint pas GitLab, ce qui confirme qu'il n'est pas public |
| Fichier `keys` supprimé du stockage | ❌ échec : c'est bien le stockage qui porte la confiance |

## Points d'attention (pour une mise en production)

- **Racine de confiance** : quiconque peut écrire dans le stockage peut publier sa propre clé et
  forger des tokens. RBAC stricte, écriture réservée à une seule identité (pipeline de synchro).
- **Rotation des clés** : si la clé de signature CI de GitLab change, le JWKS public doit être
  resynchronisé, sinon tous les logins échouent. Prévoir un job de synchro.
- **Accès public** : le site statique doit être public (Entra doit le joindre). Une Azure Policy
  interdisant l'accès public aux Storage Accounts bloquerait cette approche.
- **Terraform dans les jobs** : `ARM_USE_OIDC=true` et `ARM_OIDC_TOKEN=$AZURE_ID_TOKEN`.

## Nettoyage

```bash
az group delete -n rg-gitlab-oidc-test
```
