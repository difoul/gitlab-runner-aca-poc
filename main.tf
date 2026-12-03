locals {
  name       = "${var.name_prefix}-runner"
  gitlab_url = trimsuffix(var.gitlab_url, "/")
  image      = "${data.azurerm_container_registry.this.login_server}/${var.runner_image}"
}

data "azurerm_client_config" "current" {}

data "azurerm_container_app_environment" "this" {
  name                = var.container_app_environment_name
  resource_group_name = var.container_app_environment_resource_group
}

data "azurerm_container_registry" "this" {
  name                = var.acr_name
  resource_group_name = var.acr_resource_group
}

resource "azurerm_resource_group" "this" {
  name     = var.resource_group_name
  location = var.location
  tags     = var.tags
}

# ---------------------------------------------------------------------------
# Identité du runner : la SEULE identité attachée au Container Apps Job.
# Elle sert à la fois à tirer l'image, lire ses secrets et (en cible) déployer.
# ---------------------------------------------------------------------------
resource "azurerm_user_assigned_identity" "runner" {
  name                = "id-${local.name}"
  location            = azurerm_resource_group.this.location
  resource_group_name = azurerm_resource_group.this.name
  tags                = var.tags
}

resource "azurerm_role_assignment" "runner_acr_pull" {
  scope                            = data.azurerm_container_registry.this.id
  role_definition_name             = "AcrPull"
  principal_id                     = azurerm_user_assigned_identity.runner.principal_id
  principal_type                   = "ServicePrincipal"
  skip_service_principal_aad_check = true
}

# Optionnel : un rôle de test pour valider az login --identity dans les jobs.
resource "azurerm_role_assignment" "runner_test_role" {
  count = var.test_role_scope_id == null ? 0 : 1

  scope                            = var.test_role_scope_id
  role_definition_name             = var.test_role_name
  principal_id                     = azurerm_user_assigned_identity.runner.principal_id
  principal_type                   = "ServicePrincipal"
  skip_service_principal_aad_check = true
}

# ---------------------------------------------------------------------------
# Key Vault (mode RBAC) : token du runner + token du scaler.
# ---------------------------------------------------------------------------
resource "random_string" "kv_suffix" {
  length  = 6
  upper   = false
  special = false
}

resource "azurerm_key_vault" "this" {
  name                       = "kv-${var.name_prefix}-${random_string.kv_suffix.result}"
  location                   = azurerm_resource_group.this.location
  resource_group_name        = azurerm_resource_group.this.name
  tenant_id                  = data.azurerm_client_config.current.tenant_id
  sku_name                   = "standard"
  rbac_authorization_enabled = true
  purge_protection_enabled   = false # PoC : permet de détruire/recréer librement
  soft_delete_retention_days = 7
  tags                       = var.tags
}

# La personne qui lance Terraform doit pouvoir écrire les secrets.
resource "azurerm_role_assignment" "deployer_kv_officer" {
  scope                = azurerm_key_vault.this.id
  role_definition_name = "Key Vault Secrets Officer"
  principal_id         = data.azurerm_client_config.current.object_id
}

# Propagation RBAC avant d'écrire dans le coffre.
resource "time_sleep" "wait_kv_rbac" {
  depends_on      = [azurerm_role_assignment.deployer_kv_officer]
  create_duration = "60s"
}

resource "azurerm_key_vault_secret" "runner_token" {
  name         = "runner-token-${local.name}"
  value        = gitlab_user_runner.this.token
  key_vault_id = azurerm_key_vault.this.id
  content_type = "gitlab-runner-authentication-token"

  depends_on = [time_sleep.wait_kv_rbac]
}

resource "azurerm_key_vault_secret" "scaler_token" {
  name            = "gitlab-api-${local.name}"
  value           = gitlab_project_access_token.scaler.token
  key_vault_id    = azurerm_key_vault.this.id
  content_type    = "gitlab-read-api-token"
  expiration_date = "${gitlab_project_access_token.scaler.expires_at}T00:00:00Z"

  depends_on = [time_sleep.wait_kv_rbac]
}

# Le runner ne lit QUE ses deux secrets (scope = secret, pas le coffre entier).
resource "azurerm_role_assignment" "runner_kv_secrets" {
  for_each = {
    runner = azurerm_key_vault_secret.runner_token.resource_versionless_id
    scaler = azurerm_key_vault_secret.scaler_token.resource_versionless_id
  }

  scope                            = each.value
  role_definition_name             = "Key Vault Secrets User"
  principal_id                     = azurerm_user_assigned_identity.runner.principal_id
  principal_type                   = "ServicePrincipal"
  skip_service_principal_aad_check = true
}

# Propagation RBAC avant que Container Apps ne résolve les références Key Vault
# et ne tire l'image.
resource "time_sleep" "wait_runner_rbac" {
  depends_on = [
    azurerm_role_assignment.runner_acr_pull,
    azurerm_role_assignment.runner_kv_secrets,
  ]
  create_duration = "90s"
}
