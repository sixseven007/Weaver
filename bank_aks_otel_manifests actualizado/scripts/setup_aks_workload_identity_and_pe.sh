#!/usr/bin/env bash
# ==============================================================================
# Bootstrap Empresarial en Azure:
#   1. AKS OIDC Issuer + Workload Identity + User-Assigned Managed Identity (UAMI)
#   2. RBAC mínimo privilegio a nivel de contenedor en Blob Storage y Key Vault
#   3. Hardening del Storage Account (Public Access Disabled + Shared Key Disabled)
#   4. Private Endpoint (group-id: blob) + Private DNS Zone + VNet Link + DNS Group
# ==============================================================================
set -euo pipefail

# --- PARÁMETROS DEL ENTORNO (Ajustar antes de ejecutar) ---
SUBSCRIPTION_ID="<AZURE_SUBSCRIPTION_ID>"
LOCATION="eastus2"

RG_OBS="rg-bank-observability-prod"
AKS_OBS_NAME="aks-observability-prod"

RG_NET="rg-bank-network-prod"
VNET_AKS_OBS="vnet-aks-obs-prod"
SUBNET_PE="snet-private-endpoints-prod"

RG_STORAGE="rg-bank-storage-prod"
STORAGE_ACCOUNT="stbanklogsprod01"
STORAGE_CONTAINER="enterprise-logs-prod"
PE_BLOB_NAME="pe-${STORAGE_ACCOUNT}-blob"
BLOB_PRIVATE_DNS_ZONE="privatelink.blob.core.windows.net"

KEYVAULT_NAME="kv-bank-obs-prod-01"
UAMI_NAME="uami-otel-gateway-prod"
K8S_NAMESPACE="observability-gateway"
K8S_SERVICE_ACCOUNT="otel-collector-gateway-sa"

az account set --subscription "${SUBSCRIPTION_ID}"

echo "[1/9] Habilitando OIDC Issuer y Workload Identity en ${AKS_OBS_NAME}..."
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

echo "[2/9] Creando User-Assigned Managed Identity (${UAMI_NAME})..."
az identity create \
  --name "${UAMI_NAME}" \
  --resource-group "${RG_OBS}" \
  --location "${LOCATION}"

UAMI_CLIENT_ID="$(az identity show --name "${UAMI_NAME}" --resource-group "${RG_OBS}" --query clientId -o tsv)"
UAMI_PRINCIPAL_ID="$(az identity show --name "${UAMI_NAME}" --resource-group "${RG_OBS}" --query principalId -o tsv)"
TENANT_ID="$(az account show --query tenantId -o tsv)"

echo "[3/9] Creando Federated Identity Credential (OIDC -> K8s ServiceAccount)..."
az identity federated-credential create \
  --name "fic-otel-gateway-prod" \
  --identity-name "${UAMI_NAME}" \
  --resource-group "${RG_OBS}" \
  --issuer "${AKS_OIDC_ISSUER}" \
  --subject "system:serviceaccount:${K8S_NAMESPACE}:${K8S_SERVICE_ACCOUNT}" \
  --audience "api://AzureADTokenExchange"

echo "[4/9] Aplicando hardening obligatorio en Storage Account (${STORAGE_ACCOUNT})..."
az storage account update \
  --name "${STORAGE_ACCOUNT}" \
  --resource-group "${RG_STORAGE}" \
  --public-network-access Disabled \
  --allow-shared-key-access false \
  --min-tls-version TLS1_2

STORAGE_ID="$(az storage account show --name "${STORAGE_ACCOUNT}" --resource-group "${RG_STORAGE}" --query id -o tsv)"
CONTAINER_SCOPE="${STORAGE_ID}/blobServices/default/containers/${STORAGE_CONTAINER}"

echo "[5/9] Asignando RBAC mínimo privilegio a nivel de CONTENEDOR en Azure Storage..."
az role assignment create \
  --assignee-object-id "${UAMI_PRINCIPAL_ID}" \
  --assignee-principal-type ServicePrincipal \
  --role "Storage Blob Data Contributor" \
  --scope "${CONTAINER_SCOPE}"

echo "[6/9] Asignando acceso de lectura a secretos en Azure Key Vault (${KEYVAULT_NAME})..."
KV_ID="$(az keyvault show --name "${KEYVAULT_NAME}" --resource-group "${RG_OBS}" --query id -o tsv)"
az role assignment create \
  --assignee-object-id "${UAMI_PRINCIPAL_ID}" \
  --assignee-principal-type ServicePrincipal \
  --role "Key Vault Secrets User" \
  --scope "${KV_ID}"

echo "[7/9] Creando Private Endpoint (${PE_BLOB_NAME}) hacia Blob Storage en ${SUBNET_PE}..."
SUBNET_PE_ID="$(az network vnet subnet show --resource-group "${RG_NET}" --vnet-name "${VNET_AKS_OBS}" --name "${SUBNET_PE}" --query id -o tsv)"
PE_SUBNET_CIDR="$(az network vnet subnet show --resource-group "${RG_NET}" --vnet-name "${VNET_AKS_OBS}" --name "${SUBNET_PE}" --query "addressPrefix || addressPrefixes[0]" -o tsv)"

az network private-endpoint create \
  --name "${PE_BLOB_NAME}" \
  --resource-group "${RG_STORAGE}" \
  --location "${LOCATION}" \
  --subnet "${SUBNET_PE_ID}" \
  --private-connection-resource-id "${STORAGE_ID}" \
  --group-id blob \
  --connection-name "conn-${PE_BLOB_NAME}"

echo "[8/9] Configurando Private DNS Zone (${BLOB_PRIVATE_DNS_ZONE}) y VNet Link..."
# Si la zona ya existe en el Hub corporativo, omitir la creación y referenciar su ID en el paso 9
az network private-dns zone create \
  --resource-group "${RG_NET}" \
  --name "${BLOB_PRIVATE_DNS_ZONE}"

VNET_ID="$(az network vnet show --resource-group "${RG_NET}" --name "${VNET_AKS_OBS}" --query id -o tsv)"
az network private-dns link vnet create \
  --resource-group "${RG_NET}" \
  --zone-name "${BLOB_PRIVATE_DNS_ZONE}" \
  --name "link-${VNET_AKS_OBS}-blob" \
  --virtual-network "${VNET_ID}" \
  --registration-enabled false

DNS_ZONE_ID="$(az network private-dns zone show --resource-group "${RG_NET}" --name "${BLOB_PRIVATE_DNS_ZONE}" --query id -o tsv)"
az network private-endpoint dns-zone-group create \
  --resource-group "${RG_STORAGE}" \
  --endpoint-name "${PE_BLOB_NAME}" \
  --name "default" \
  --private-dns-zone "${DNS_ZONE_ID}" \
  --zone-name "blob"

PE_PRIVATE_IP="$(az network private-endpoint show \
  --name "${PE_BLOB_NAME}" \
  --resource-group "${RG_STORAGE}" \
  --query "customDnsConfigs[0].ipAddresses[0]" -o tsv)"

echo "[9/9] Resumen de valores para pegar en kustomize/aks-observability-gateway/overlays/prod/:"
echo "      azure.workload.identity/client-id : ${UAMI_CLIENT_ID}"
echo "      azure.workload.identity/tenant-id : ${TENANT_ID}"
echo "      PE_SUBNET_CIDR (NO_PROXY + NetPol): ${PE_SUBNET_CIDR}"
echo "      Private Endpoint IP (Blob)        : ${PE_PRIVATE_IP}"
echo "      Storage Container Scope           : ${CONTAINER_SCOPE}"
echo ""
echo "NOTA DNS CORPORATIVO: Si la VNet usa DNS personalizado (AD/Infoblox en lugar de 168.63.129.16),"
echo "asegura un Conditional Forwarder para '${BLOB_PRIVATE_DNS_ZONE}' hacia Azure DNS Private Resolver."
