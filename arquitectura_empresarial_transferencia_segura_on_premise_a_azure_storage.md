# Arquitectura Empresarial: Transferencia Segura de Archivos On-Premise hacia Azure Blob Storage

## 1. Resumen Ejecutivo
Esta arquitectura define el estándar empresarial para migrar y asegurar la transferencia de archivos desde servidores **Linux On-Premise** hacia **Azure Blob Storage**, eliminando credenciales estáticas (*SAS Tokens*, *Account Keys* o certificados locales). 

La solución implementa un modelo **Zero Trust** mediante autenticación moderna basada en **Microsoft Entra ID (OIDC / Managed Identity)** a través de **Azure Arc**, aislamiento del tráfico de datos mediante **Private Endpoints** sobre VPN/ExpressRoute, y control de salida para el plano de identidad mediante **Proxy Corporativo**.

---

## 2. Diagrama de Flujo y Separación de Planos

La arquitectura divide la comunicación en **dos canales independientes** para garantizar que los datos nunca transiten por internet público mientras se mantiene una autenticación centralizada:

```text
[Servidor Linux On-Premise]
   │
   ├── (1) Plano de Identidad (127.0.0.1 - NO_PROXY)
   │        └──▶ [Agente Azure Arc (himdsd)] ──(Proxy HTTPS)──▶ [Entra ID: login.microsoftonline.com]
   │                                                              (Devuelve Token OAuth/OIDC)
   │
   └── (2) Plano de Datos con Token Bearer (azcopy)
            └──▶ [Túnel VPN / ExpressRoute] ──▶ [Private Endpoint (10.x.x.x)] ──▶ [Azure Blob Storage]
                                                   (Public Access: Disabled)
```

---

## 3. Componentes de la Arquitectura

| Capa | Componente | Función y Configuración Clave |
| :--- | :--- | :--- |
| **Cómputo On-Premise** | **Servidor Linux + `azcopy`** | Ejecuta el proceso batch/ETL con un usuario de servicio dedicado (`etluser`) miembro del grupo local `himds`. |
| **Identidad Híbrida** | **Azure Arc (`azcmagent`)** | Provee una *System-Assigned Managed Identity* nativa al servidor Linux. Elimina SAS Tokens, contraseñas y certificados en disco. |
| **Control de Salida** | **Proxy Corporativo** | Enruta únicamente el tráfico de control hacia Entra ID (`login.microsoftonline.com`) y gestión de Arc (`*.his.arc.azure.com`). |
| **Conectividad Privada** | **VPN S2S / ExpressRoute + Private Endpoint** | Transporta el 100% de los datos del archivo hacia una IP privada en Azure (`privatelink.blob.core.windows.net`). |
| **Resolución de Nombres** | **DNS On-Premise + Azure DNS Private Resolver** | Resuelve `*.blob.core.windows.net` hacia la IP privada del Private Endpoint sin salir a internet. |
| **Almacenamiento** | **Azure Blob Storage** | Acceso público bloqueado (*Disabled*), autenticación por Shared Key deshabilitada y control de acceso estricto por RBAC. |
| **Observabilidad** | **Azure Monitor / Diagnostic Settings** | Registra cada subida, identidad que ejecutó la operación, IP origen y errores en Log Analytics. |

---

## 4. Matriz de Comunicación y Reglas de Red

Para que la convivencia entre **Proxy** (identidad) y **Private Endpoint** (datos) opere sin conflictos de enrutamiento, se deben aplicar las siguientes reglas:

1. **Exclusiones Locales en Linux (`NO_PROXY`):**
   * Excluir `127.0.0.1` y `localhost` para que `azcopy` obtenga el token desde el demonio local `himdsd` sin pasar por el proxy.
   * Excluir `.blob.core.windows.net` para que la transferencia de datos se dirija directamente al túnel VPN/ExpressRoute hacia el Private Endpoint.
2. **Allowlist en Proxy Corporativo (Puerto TCP 443):**
   * `login.microsoftonline.com` y `pas.windows.net` (autenticación OIDC / Entra ID).
   * `*.his.arc.azure.com` y `*.guestconfiguration.azure.com` (heartbeat y renovación de identidad de Azure Arc).
3. **Firewall Perimetral / Túnel Privado (Puerto TCP 443):**
   * Permitir tráfico saliente desde la IP del servidor Linux hacia la subred de Azure donde reside la interfaz de red del **Private Endpoint** del Storage Account.

---

## 5. Controles de Seguridad en Azure Storage (Hardening)

Para cerrar cualquier brecha residual en la nube, el recurso de almacenamiento debe contar con las siguientes configuraciones obligatorias:

* **Bloqueo de acceso público:** `Public network access = Disabled`. Impide alcanzar el contenedor desde internet, incluso con credenciales válidas.
* **Deshabilitación de llaves estáticas:** `Allow storage account key access = Disabled`. Bloquea el uso de *Account Keys* y *SAS Tokens* firmados con llave; obliga a que toda conexión use **Microsoft Entra ID**.
* **Principio de mínimo privilegio (RBAC):** Asignar el rol **Storage Blob Data Creator** (solo creación de archivos nuevos) o **Storage Blob Data Contributor** (lectura/escritura/sobrescritura) exclusivamente a nivel del **contenedor específico**, nunca a nivel de toda la cuenta de almacenamiento.
* **Cifrado en tránsito y reposo:** Exigir `Minimum TLS version = Version 1.2` y cifrado en reposo (SSE con claves administradas por Microsoft o Customer-Managed Keys en Azure Key Vault).

---

## 6. Implementación en Servidor Linux

### 6.1. Registro en Azure Arc y Permisos Locales
```bash
# 1. Instalar agente de Azure Arc
wget https://aka.ms/azcmagent -O ~/install_linux_azcmagent.sh
bash ~/install_linux_azcmagent.sh --proxy "http://<ip-proxy-corporativo>:<puerto>"

# 2. Conectar servidor a Azure para generar Managed Identity
sudo azcmagent connect \
  --resource-group "<tu-resource-group>" \
  --tenant-id "<tu-tenant-id>" \
  --location "<tu-region-azure>" \
  --subscription-id "<tu-subscription-id>" \
  --proxy "http://<ip-proxy-corporativo>:<puerto>"

# 3. Autorizar al usuario de servicio Linux para solicitar tokens locales
sudo usermod -aG himds <usuario-servicio-linux>
```

### 6.2. Script Estándar de Transferencia (`transfer_to_azure.sh`)
```bash
#!/bin/bash
set -euo pipefail

# --- 1. CONFIGURACIÓN DE RED HÍBRIDA (Proxy para Entra ID / Directo para Private Endpoint) ---
export HTTP_PROXY="http://<ip-proxy-corporativo>:<puerto>"
export HTTPS_PROXY="http://<ip-proxy-corporativo>:<puerto>"
export NO_PROXY="localhost,127.0.0.1,.blob.core.windows.net"

# --- 2. AUTENTICACIÓN SIN SECRETOS (Managed Identity vía Azure Arc) ---
export AZCOPY_AUTO_LOGIN_TYPE="MSI"

# --- 3. PARÁMETROS DE TRANSFERENCIA ---
ARCHIVO_LOCAL="/ruta/nas/origen/archivo_$(date +%Y%m%d).csv"
STORAGE_ACCOUNT="<nombre-storage>"
CONTENEDOR="<nombre-contenedor>"
DESTINO_BLOB="https://${STORAGE_ACCOUNT}.blob.core.windows.net/${CONTENEDOR}/"

# --- 4. VALIDACIÓN Y EJECUCIÓN ---
if [[ ! -f "$ARCHIVO_LOCAL" ]]; then
  echo "[ERROR] Archivo origen no encontrado: $ARCHIVO_LOCAL" >&2
  exit 1
fi

echo "[INFO] Iniciando transferencia segura hacia $DESTINO_BLOB"
azcopy copy "$ARCHIVO_LOCAL" "$DESTINO_BLOB" \
  --overwrite=true \
  --check-md5=FailIfDifferent \
  --log-level=INFO

echo "[OK] Transferencia completada exitosamente."
```

---

## 7. Observabilidad e Integración con AKS

* **Auditoría en Azure:** Activar **Diagnostic Settings** en el Blob Storage enviando los logs `StorageWrite` y `StorageRead` hacia **Log Analytics** para auditar la identidad (`AuthenticationType = OAuth`) y la IP privada de origen (`CallerIpAddress`) de cada operación.
* **Continuidad hacia AKS:** Una vez depositado el archivo en el contenedor privado, **Azure Event Grid** captura el evento `BlobCreated` y dispara el microservicio o *Job* correspondiente en **AKS** (autenticado también mediante **Workload Identity / OIDC**), completando el flujo *end-to-end* sin credenciales estáticas en ningún eslabón de la cadena.