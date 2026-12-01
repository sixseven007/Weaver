# Guía de Despliegue Empresarial: OpenTelemetry Collector (Gateway y Edge) en AKS con Workload Identity y Private Endpoint

## 1. Propósito y Alcance

Esta guía documenta el procedimiento estándar de despliegue (*Runbook*) para la plataforma de gestión y gobierno de logs basada en **OpenTelemetry Collector**, **OpenTelemetry Weaver**, **Dynatrace (Grail)** y **Azure Blob Storage**.

La arquitectura contempla dos clústeres independientes de **Azure Kubernetes Service (AKS)**:
1. **AKS de Observabilidad (`aks-observability-*`):** Aloja el **OTel Collector Gateway**, encargado de la sanitización PII/PCI, validación de esquema y enrutamiento dual (Dynatrace para `WARN`/`ERROR`/`FATAL` técnicos; Azure Blob Storage para retención general).
2. **AKS de Aplicaciones (`aks-apps-*`):** Aloja el **OTel Collector Edge** (`DaemonSet`), encargado de recolectar logs locales (`stdout`/`stderr` enriquecidos por Dynatrace OneAgent y tráfico OTLP local) y descartar `DEBUG`/`TRACE`/`NONE` en el origen.

Toda comunicación hacia **Azure Storage Account** y **Azure Key Vault** se realiza sin credenciales estáticas (**Microsoft Entra Workload Identity / OIDC**) y a través de **Private Endpoints** con resolución **Azure Private DNS**.

---

## 2. Prerrequisitos

### 2.1. Herramientas en la estación de despliegue / Runner CI/CD
* **Azure CLI** (`az` >= 2.60) autenticado con permisos para crear identidades, asignar RBAC y configurar redes/DNS.
* **kubectl** (>= 1.29) y **kubectx** con acceso a ambos clústeres (`aks-observability-*` y `aks-apps-*`).
* **OpenTelemetry Weaver** (`weaver`) para generar y validar las configuraciones desde el repositorio `bank-telemetry-registry/`.

### 2.2. Requisitos de Infraestructura y Red en Azure
* **Clústeres AKS:** `aks-observability` con **OIDC Issuer**, **Workload Identity** y el complemento **Azure Key Vault Provider for Secrets Store CSI Driver** habilitados.
* **Conectividad entre clústeres:** VNet Peering o Azure Private Link Service habilitado entre la VNet de `aks-apps` y la VNet de `aks-observability` (puerto TCP `4317`).
* **Subredes dedicadas:**
  * Subred para el *Internal Load Balancer (ILB)* del Gateway en `aks-observability`.
  * Subred dedicada para **Private Endpoints** (`snet-private-endpoints-*`, ej. `10.20.4.0/24` en Prod / `10.120.4.0/24` en QA).
* **Azure Key Vault:** Secreto `dt-log-ingest-token` (API Token de Dynatrace con permiso mínimo `logs.ingest`) y certificado TLS del Gateway cargados previamente.
* **DNS Corporativo (si aplica):** Si la VNet de AKS utiliza servidores DNS propios (AD / Infoblox) en lugar de Azure DNS (`168.63.129.16`), configurar un *Conditional Forwarder* para `privatelink.blob.core.windows.net` y `privatelink.vaultcore.azure.net` hacia el **Azure DNS Private Resolver**.

---

## 3. Estructura de Archivos de Despliegue

Asegúrate de contar con los manifiestos extraídos del paquete `bank_aks_otel_manifests.zip`:

```text
.
├── kustomize/
│   ├── aks-observability-gateway/
│   │   ├── base/                      # Deployment, ServiceAccount, SecretProviderClass, ILB, NetPol, HPA/PDB
│   │   └── overlays/
│   │       ├── prod/                  # Parches de CIDRs, Workload Identity, Key Vault y Storage Prod
│   │       └── qa/                    # Parches de entorno QA
│   └── aks-apps-edge/
│       ├── base/                      # DaemonSet, RBAC, Service local OTLP, CA placeholder, NetPol
│       └── overlays/
│           ├── prod/                  # FQDN y CIDR del Gateway Prod
│           └── qa/                    # FQDN y CIDR del Gateway QA
├── scripts/
│   ├── setup_aks_workload_identity_and_pe.sh
│   └── verify_private_endpoint_dns.sh
└── weaver-patch/
    └── azureblob-workload-identity-snippet.yaml.j2
```

---

## 4. Fase 1: Aprovisionamiento en Azure (OIDC, Private Endpoint y Private DNS)

Ejecuta el script de aprovisionamiento para configurar la identidad federada, el hardening del Storage Account y el enlace privado.

### 4.1. Ejecución del script
Revisa y ajusta las variables al inicio de `scripts/setup_aks_workload_identity_and_pe.sh` (Resource Groups, nombres de AKS, VNet, subred de Private Endpoints y cuenta de almacenamiento) y ejecútalo:

```bash
chmod +x scripts/setup_aks_workload_identity_and_pe.sh
./scripts/setup_aks_workload_identity_and_pe.sh
```

### 4.2. Qué realiza este paso automáticamente
1. Habilita OIDC Issuer y Workload Identity en `aks-observability`.
2. Crea la *User-Assigned Managed Identity (UAMI)* y su *Federated Identity Credential* vinculada al `ServiceAccount` `otel-collector-gateway-sa` en el namespace `observability-gateway`.
3. Asigna **Storage Blob Data Contributor** estrictamente a nivel del **contenedor** (`enterprise-logs-prod`) y **Key Vault Secrets User** en Key Vault.
4. Aplica hardening al Storage Account: `Public network access = Disabled`, `Allow shared key access = false`, `Minimum TLS version = 1.2`.
5. Crea el **Private Endpoint** (`group-id: blob`), vincula la **Private DNS Zone** (`privatelink.blob.core.windows.net`) a la VNet de `aks-observability` y registra la IP privada automáticamente.

> **Importante:** Guarda los valores impresos al finalizar el script (`UAMI_CLIENT_ID`, `TENANT_ID`, `PE_SUBNET_CIDR` e IP privada del Private Endpoint) para la Fase 2.

---

## 5. Fase 2: Parametrización de Overlays (Kustomize)

Antes de aplicar los manifiestos, reemplaza los placeholders en los archivos del entorno correspondiente (ejemplo para **Producción**):

### 5.1. Clúster AKS de Observabilidad (`kustomize/aks-observability-gateway/overlays/prod/`)
1. **`kustomization.yaml`:**
   * Actualiza `AZURE_STORAGE_ACCOUNT`, `AZURE_STORAGE_CONTAINER`, `DT_ENV_ID` y `PE_SUBNET_CIDR` (ej. `10.20.4.0/24`).
   * Si el clúster requiere proxy saliente para Entra ID y Dynatrace, define `HTTP_PROXY` y `HTTPS_PROXY`. *(La variable `NO_PROXY` en `base/deployment.yaml` ya excluye automáticamente `.blob.core.windows.net`, `.privatelink.blob.core.windows.net`, `.vault.azure.net` y `$(PE_SUBNET_CIDR)`).*
2. **`patch-workload-identity.yaml`:** Inserta el `UAMI_CLIENT_ID` obtenido en la Fase 1.
3. **`patch-secretproviderclass.yaml`:** Inserta el nombre del **Azure Key Vault**, `UAMI_CLIENT_ID` y `TENANT_ID`.
4. **`patch-ilb-subnet.yaml`:** Define el nombre de la subred del *Internal Load Balancer* del Gateway.
5. **`patch-networkpolicy-cidrs.yaml`:**
   * **Ingress:** CIDRs de las subredes de `aks-apps-prod` y OpenShift autorizados a enviar logs al puerto `4317`.
   * **Egress (Private Endpoints):** CIDR exacto de `snet-private-endpoints-prod` (puerto TCP `443`).
   * **Egress (Proxy / ActiveGate):** IP/CIDR del Proxy corporativo o Dynatrace ActiveGate privado (puertos `443`/`8080`).

### 5.2. Clúster AKS de Aplicaciones (`kustomize/aks-apps-edge/overlays/prod/`)
1. **`../base/configmap-ca-placeholder.yaml`:** Reemplaza el contenido por el certificado público (`.crt`) de la Autoridad Certificadora (CA) interna que firmó el certificado TLS del Gateway.
2. **`kustomization.yaml`:** Confirma el nombre del clúster (`K8S_CLUSTER_NAME`) y el FQDN privado del Gateway (`otel-gateway.obs.bank.internal:4317`).
3. **`patch-networkpolicy-gateway-cidr.yaml`:** Especifica el CIDR exacto de la subred ILB donde reside el Gateway en `aks-observability`.

---

## 6. Fase 3: Despliegue en Ambos Clústeres AKS

### 6.1. Desplegar el OTel Collector Gateway (`aks-observability-prod`)
```bash
# 1. Cambiar contexto al clúster de Observabilidad
kubectx aks-observability-prod

# 2. Validar renderizado de Kustomize antes de aplicar
kubectl kustomize kustomize/aks-observability-gateway/overlays/prod > /dev/null

# 3. Aplicar manifiestos
kubectl apply -k kustomize/aks-observability-gateway/overlays/prod

# 4. Verificar rollout del Deployment
kubectl -n observability-gateway rollout status deployment/otel-collector-gateway

# 5. Obtener la IP privada asignada al Internal Load Balancer
kubectl -n observability-gateway get svc otel-collector-gateway-ilb
```
> **Registro DNS Interno:** Crea un registro `A` en tu **Azure Private DNS Zone** interna (`obs.bank.internal`) apuntando `otel-gateway.obs.bank.internal` hacia la `EXTERNAL-IP` privada obtenida en el paso 5.

### 6.2. Desplegar el OTel Collector Edge (`aks-apps-prod`)
```bash
# 1. Cambiar contexto al clúster de Aplicaciones
kubectx aks-apps-prod

# 2. Aplicar manifiestos del DaemonSet Edge
kubectl apply -k kustomize/aks-apps-edge/overlays/prod

# 3. Verificar que el DaemonSet corra en todos los nodos worker
kubectl -n observability-edge rollout status daemonset/otel-collector-edge
kubectl -n observability-edge get pods -o wide
```

---

## 7. Fase 4: Verificación y Pruebas de Aceptación

### 7.1. Validación de Private DNS, Conectividad TCP 443 y `NO_PROXY`
Ejecuta el script automatizado desde el contexto de `aks-observability-prod`:

```bash
kubectx aks-observability-prod
chmod +x scripts/verify_private_endpoint_dns.sh
./scripts/verify_private_endpoint_dns.sh observability-gateway stbanklogsprod01
```
**Criterios de éxito:**
* `stbanklogsprod01.blob.core.windows.net` resuelve a una IP privada RFC1918 (ej. `10.20.4.15`) y **no** a una IP pública.
* Prueba TCP al puerto `443` del Private Endpoint exitosa.
* La variable `NO_PROXY` en el pod incluye `.blob.core.windows.net` y el CIDR de Private Endpoints.

### 7.2. Validación de Salud e Ingesta Sin Errores
```bash
# Revisar logs del Gateway (confirmar ausencia de errores 403/AuthorizationFailure o TLS)
kubectl -n observability-gateway logs -l app.kubernetes.io/name=otel-collector-gateway --tail=100

# Revisar logs del Edge en AKS Apps (confirmar conexión TLS establecida al Gateway)
kubectx aks-apps-prod
kubectl -n observability-edge logs -l app.kubernetes.io/name=otel-collector-edge --tail=50
```

### 7.3. Validación Funcional End-to-End
1. **Descarte de ruido:** Emite un log `DEBUG` y uno `NONE` desde un pod de prueba en `aks-apps`. Verifica que **no** aparezcan ni en Dynatrace ni en Azure Storage.
2. **Enrutamiento a Dynatrace:** Emite un log con `severity=ERROR` y `log.category=technical`. Verifica su aparición en **Dynatrace Grail (Logs & Events)** correlacionado con `trace_id` de OneAgent.
3. **Almacenamiento en Azure Storage:** Emite un log `INFO` (`log.category=business` o `audit`). Verifica la creación del archivo comprimido `.json.gz` en el contenedor `enterprise-logs-prod` bajo la ruta particionada `year=YYYY/month=MM/day=DD/hour=HH/`.
4. **Sanitización PII/PCI:** Emite un log de prueba con un patrón de tarjeta o correo electrónico y confirma que llegue enmascarado (`[REDACTED_PAN]`, `[REDACTED_EMAIL]`) y etiquetado con `bank.pii.redacted=true`.

---

## 8. Actualización Continua desde OpenTelemetry Weaver (CI/CD)

Cuando el diccionario corporativo en `bank-telemetry-registry/` evolucione:
1. El pipeline de GitHub Actions (`.github/workflows/weaver-schema-ci.yml`) valida las políticas Rego (`weaver registry check`), detecta cambios incompatibles (`weaver registry diff`) y ejecuta `weaver registry live-check`.
2. El job `generate-and-verify-artifacts` produce los nuevos `otel-collector-gateway.yaml` y `otel-collector-edge.yaml` validados con `otelcol-contrib validate`.
3. Actualiza el contenido de `configmap-gateway.yaml` y `configmap-edge.yaml` en los overlays correspondientes (o sincroniza automáticamente vía ArgoCD) y ejecuta `kubectl apply -k` para aplicar la nueva configuración con *zero-downtime* respetando el `PodDisruptionBudget`.

---

## 9. Solución Rápida de Problemas (*Troubleshooting*)

| Síntoma | Causa Probable | Acción Correctiva |
| :--- | :--- | :--- |
| `403 Public access is not permitted` en logs del Gateway | El pod resolvió la IP pública del Storage Account o el tráfico salió por el Proxy corporativo. | Ejecuta `verify_private_endpoint_dns.sh`. Verifica el enlace de la Private DNS Zone, el Conditional Forwarder en DNS corporativo y la variable `NO_PROXY`. |
| `403 AuthorizationPermissionMismatch` al escribir en Blob | La UAMI no tiene permisos RBAC sobre el contenedor o la propagación tardó. | Confirma el rol `Storage Blob Data Contributor` en el alcance exacto del contenedor y verifica que el pod tenga las variables inyectadas `AZURE_CLIENT_ID` y `AZURE_FEDERATED_TOKEN_FILE`. |
| `x509: certificate signed by unknown authority` en Edge | El ConfigMap de CA interna en `aks-apps-edge` no contiene el certificado raíz del Gateway. | Actualiza `configmap-ca-placeholder.yaml` con la cadena CA correcta y reinicia el `DaemonSet`. |
| `connection timed out` hacia `10.20.4.x:443` | `NetworkPolicy` bloqueando el CIDR real del Private Endpoint o UDR asimétrica hacia Azure Firewall. | Verifica el CIDR en `patch-networkpolicy-cidrs.yaml` y revisa las tablas de rutas (UDR) asociadas a la subred de `aks-observability`. |