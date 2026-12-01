#!/usr/bin/env bash
# ==============================================================================
# Bootstrap Azure Workload Identity (OIDC) para OTel Collector Gateway en AKS
# Sin contraseñas, sin SAS Tokens, sin Account Keys.
# ==============================================================================
set -euo pipefail

# --- PARÁMETROS DEL ENTORNO (Ajustar antes de ejecutar) ---
SUBSCRIPTION_ID="<AZURE_SUBSCRIPTION_ID>"
LOCATION="eastus2"
RG_OBS="rg-bank-observability-prod"
AKS_OBS_NAME="aks-observability-prod"

RG_STORAGE="rg-bank-storage-prod"
STORAGE_ACCOUNT="stbanklogsprod01"
STORAGE_CONTAINER="enterprise-logs-prod"

KEYVAULT_NAME="kv-bank-obs-prod-01"
UAMI_NAME="uami-otel-gateway-prod"
K8S_NAMESPACE="observability-gateway"
K8S_SERVICE_ACCOUNT="otel-collector-gateway-sa"

az account set --subscription "${SUBSCRIPTION_ID}"

echo "[1/6] Habilitando OIDC Issuer y Workload Identity en ${AKS_OBS_NAME}..."
az aks update \
  --resource-group "${RG_OBS}" \
  --name "${AKS_OBS_NAME}" \
  --enable-oidc-issuer \
  --enable-workload-identity

AKS_OIDC_ISSUER="$(az aks show \
  --resource-group "${RG_OBS}" \
  --name "${AKS_OBS_NAME}" \
  --query "oidcIssuerProfile.issuerUrl" -o tsv)"
echo "      OIDC Issuer URL: ${AKS_OIDC_ISSUER}"

echo "[2/6] Creando User-Assigned Managed Identity (${UAMI_NAME})..."
az identity create \
  --name "${UAMI_NAME}" \
  --resource-group "${RG_OBS}" \
  --location "${LOCATION}"

UAMI_CLIENT_ID="$(az identity show --name "${UAMI_NAME}" --resource-group "${RG_OBS}" --query clientId -o tsv)"
UAMI_PRINCIPAL_ID="$(az identity show --name "${UAMI_NAME}" --resource-group "${RG_OBS}" --query principalId -o tsv)"
TENANT_ID="$(az account show --query tenantId -o tsv)"

echo "[3/6] Creando Federated Identity Credential (OIDC -> K8s ServiceAccount)..."
az identity federated-credential create \
  --name "fic-otel-gateway-prod" \
  --identity-name "${UAMI_NAME}" \
  --resource-group "${RG_OBS}" \
  --issuer "${AKS_OIDC_ISSUER}" \
  --subject "system:serviceaccount:${K8S_NAMESPACE}:${K8S_SERVICE_ACCOUNT}" \
  --audience "api://AzureADTokenExchange"

echo "[4/6] Asignando RBAC mínimo privilegio a nivel de CONTENEDOR en Azure Storage..."
STORAGE_ID="$(az storage account show --name "${STORAGE_ACCOUNT}" --resource-group "${RG_STORAGE}" --query id -o tsv)"
CONTAINER_SCOPE="${STORAGE_ID}/blobServices/default/containers/${STORAGE_CONTAINER}"

az role assignment create \
  --assignee-object-id "${UAMI_PRINCIPAL_ID}" \
  --assignee-principal-type ServicePrincipal \
  --role "Storage Blob Data Contributor" \
  --scope "${CONTAINER_SCOPE}"

echo "[5/6] Asignando acceso de lectura a secretos en Azure Key Vault (Token Dynatrace + TLS)..."
KV_ID="$(az keyvault show --name "${KEYVAULT_NAME}" --resource-group "${RG_OBS}" --query id -o tsv)"
az role assignment create \
  --assignee-object-id "${UAMI_PRINCIPAL_ID}" \
  --assignee-principal-type ServicePrincipal \
  --role "Key Vault Secrets User" \
  --scope "${KV_ID}"

echo "[6/6] Resumen para pegar en overlays/prod/patch-*.yaml:"
echo "      azure.workload.identity/client-id : ${UAMI_CLIENT_ID}"
echo "      azure.workload.identity/tenant-id : ${TENANT_ID}"
echo "      Storage Container Scope           : ${CONTAINER_SCOPE}"
