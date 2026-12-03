# ---------------------------------------------------------------------------
# Runner GitLab de PROJET, verrouillé sur le projet de test.
# Le token (glrt-...) est stocké dans Key Vault, jamais dans une variable CI.
# ---------------------------------------------------------------------------
resource "gitlab_user_runner" "this" {
  runner_type  = "project_type"
  project_id   = var.gitlab_project_id
  description  = "aca-job-${local.name}"
  tag_list     = var.runner_tags
  untagged     = false
  locked       = true
  access_level = var.runner_protected ? "ref_protected" : "not_protected"
  # Le job doit finir AVANT que Container Apps ne tue le conteneur : il faut garder du
  # temps pour le démarrage, l'enregistrement et l'upload des artefacts.
  maximum_timeout = var.replica_timeout_seconds - var.replica_timeout_margin_seconds
}

# ---------------------------------------------------------------------------
# Token en lecture seule utilisé par KEDA pour compter les jobs en attente.
# ---------------------------------------------------------------------------
# rotation_configuration : le provider recrée le token quand on entre dans la fenêtre
# de rotate_before_days avant expiration, MAIS seulement lors d'un `terraform apply`.
# Sans apply régulier (au moins tous les scaler_token_validity_days - 7 jours), le token
# expire, KEDA reçoit des 401 et plus aucune exécution ne démarre.
resource "gitlab_project_access_token" "scaler" {
  project      = tostring(var.gitlab_project_id)
  name         = "keda-scaler-${local.name}"
  scopes       = ["read_api"]
  access_level = "reporter"

  rotation_configuration = {
    expiration_days    = var.scaler_token_validity_days
    rotate_before_days = 7
  }
}
