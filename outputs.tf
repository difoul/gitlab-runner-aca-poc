output "container_app_job_name" {
  value = azurerm_container_app_job.runner.name
}

output "resource_group_name" {
  value = azurerm_resource_group.this.name
}

output "runner_identity_client_id" {
  value = azurerm_user_assigned_identity.runner.client_id
}

output "runner_identity_principal_id" {
  value = azurerm_user_assigned_identity.runner.principal_id
}

output "gitlab_runner_id" {
  value = gitlab_user_runner.this.id
}

output "key_vault_name" {
  value = azurerm_key_vault.this.name
}

output "scaler_value_location" {
  description = "Expression GJSON utilisée par KEDA pour compter les jobs pending portant les tags du runner."
  value       = local.scaler_value_location
}

output "watch_executions" {
  description = "Commande pour suivre les exécutions déclenchées."
  value       = "az containerapp job execution list -n ${azurerm_container_app_job.runner.name} -g ${azurerm_resource_group.this.name} -o table"
}
