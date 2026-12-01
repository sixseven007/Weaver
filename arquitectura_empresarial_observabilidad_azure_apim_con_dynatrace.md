# Arquitectura Empresarial: Observabilidad End-to-End de Azure API Management (APIM) con Dynatrace

## 1. Resumen Ejecutivo

Esta arquitectura establece el estándar empresarial para implementar observabilidad integral (**métricas, logs y trazas distribuidas**) sobre **Azure API Management (APIM)** utilizando **Dynatrace** como plataforma central de monitoreo y análisis.

El diseño desacopla la recolección de telemetría según su naturaleza para optimizar costos de ingesta (DDUs), garantizar trazabilidad distribuida continua (*W3C Trace Context*) desde el Gateway de APIs hasta los microservicios en **Azure Kubernetes Service (AKS)** o **Azure Functions**, y cumplir con estándares de seguridad empresarial mediante aislamiento de red y gestión sin credenciales estáticas.

---

## 2. Diagrama de Arquitectura y Flujos de Telemetría

La solución se estructura en **tres flujos especializados** que convergen en Dynatrace:

```text
                        [Cliente / Consumidor API]
                                    │
                                    ▼
                    ┌───────────────────────────────┐
                    │   Azure API Management (APIM) │
                    └───────┬───────┬───────┬───────┘
                            │       │       │
        (1) Métricas        │       │       │ (3) Trazas (W3C / OTLP)
            Azure Monitor   │       │       │     + Headers traceparent
                            │       │       ▼
                            │       │   [OpenTelemetry Collector (AKS)]
                            │       │       │ (Enmascaramiento PII / Sampling)
                            │       │       ▼
                            │       │   [Microservicios Backend (AKS / Functions)]
                            │       │       │ (Instrumentados con OneAgent / OTel)
                            │       │       │
        (2) Diagnostic Logs │       │       │
            (GatewayLogs)   │       ▼       │
                            │   [Azure Event Hubs]
                            │       │
                            │       ▼
                            │   [Dynatrace Log Forwarder (AKS)]
                            │       │
                            ▼       ▼       ▼
                    ┌───────────────────────────────┐
                    │      Dynatrace Platform       │
                    │  (Métricas + Logs + PurePath) │
                    └───────────────────────────────┘
```

---

## 3. Componentes de la Arquitectura

| Pilar | Componente en Azure | Componente de Transporte / Procesamiento | Endpoint / Destino en Dynatrace |
| :--- | :--- | :--- | :--- |
| **Métricas de Plataforma** | **Azure Monitor Metrics** (`Microsoft.ApiManagement/service`) | Integración nativa **Azure Monitor** en Dynatrace (autenticada vía Service Principal / Federated Identity). | **Azure Infrastructure Monitoring** (Métricas de latencia, capacidad, errores HTTP y estado de nodos). |
| **Logs de Gateway y Auditoría** | **Azure Monitor Diagnostic Settings** (`GatewayLogs`, `AuditLogs`, `WebSocketConnectionLogs`) | **Azure Event Hubs** + **Dynatrace Azure Log Forwarder** (desplegado como contenedor en AKS con Workload Identity). | **Dynatrace Log Management & Analytics** (`/api/v2/logs/ingest` vía Grail / DQL). |
| **Trazas Distribuidas** | **APIM OpenTelemetry Logger** + Propagación de contexto **W3C** (`traceparent`, `tracestate`) | **OpenTelemetry Collector** desplegado en AKS (actúa como gateway de filtrado, *tail/head sampling* y redacción de datos sensibles). | **Dynatrace OTLP Ingest API** (`/api/v2/otlp/v1/traces`) + correlación nativa con **OneAgent** en backends. |

---

## 4. Diseño Detallado por Pilar de Observabilidad

### 4.1. Métricas de Plataforma (Azure Monitor)

* **Objetivo:** Monitorear la salud operativa del servicio APIM (uso de CPU/memoria del gateway, capacidad escalada, tiempo total de respuesta, errores `4xx`/`5xx` y disponibilidad de backends).
* **Configuración:**
  1. Asignar el rol RBAC **Monitoring Reader** a la identidad de integración de Dynatrace sobre el Resource Group o suscripción de APIM.
  2. Habilitar el proveedor `Microsoft.ApiManagement/service` en la integración de nube de Dynatrace.
  3. Configurar alertas basadas en línea base de IA (*Davis AI*) sobre degradación de latencia (`Duration`) y aumento anómalo de códigos `500/502/503`.

### 4.2. Trazas Distribuidas (OpenTelemetry & W3C Trace Context)

* **Objetivo:** Obtener visibilidad *end-to-end* (PurePath) desde que la petición ingresa al gateway de APIM, pasa por las políticas de transformación/autenticación, hasta que es procesada por los pods en AKS o Azure Functions y sus bases de datos.
* **Configuración:**
  1. **Logger OTel en APIM:** Registrar un recurso `logger` de tipo `opentelemetry` apuntando al servicio interno del **OpenTelemetry Collector** en AKS (ej. `http://otel-collector.observability.svc.cluster.local:4318/v1/traces`).
  2. **Protocolo de Correlación:** Configurar obligatoriamente el formato **W3C** en la configuración de diagnóstico de APIM para garantizar que APIM inyecte o propague las cabeceras `traceparent` y `tracestate` hacia los backends.
  3. **Estrategia de Muestreo (*Sampling*):**
     * **Entornos No Productivos (Dev/QA):** `100%` de muestreo para depuración completa.
     * **Entorno Productivo:** Entre `10%` y `25%` en APIM (complementado con *tail-based sampling* en el OTel Collector para capturar el `100%` de las transacciones con errores `5xx` o latencia superior al SLA).

### 4.3. Logs de Gateway y Auditoría (Event Hubs + Log Forwarder)

* **Objetivo:** Centralizar registros detallados de acceso, fallos de políticas, validación JWT, límites de tasa (*rate-limiting*) y auditoría administrativa.
* **Configuración:**
  1. **Diagnostic Settings en APIM:** Configurar el envío continuo de `GatewayLogs` y `AuditLogs` hacia un **Azure Event Hubs Namespace** dedicado (evitando el almacenamiento intermedio en Storage Account para reducir latencia de ingesta).
  2. **Dynatrace Azure Log Forwarder en AKS:** Desplegar el forwarder oficial en AKS utilizando **Microsoft Entra Workload Identity (OIDC)** para leer mensajes desde Event Hubs sin cadenas de conexión estáticas, enviándolos por HTTPS hacia Dynatrace.
  3. **Control de Volumen:** Deshabilitar el registro de cuerpos de petición/respuesta (*payload logging*) en producción por defecto, habilitándolo únicamente bajo demanda o en rutas específicas tras enmascarar campos sensibles.

---

## 5. Seguridad, Gobierno y Optimización de Costos (DDUs)

* **Privacidad y Protección de Datos (PII):** El **OpenTelemetry Collector** debe incluir un procesador `attributes` / `redaction` para eliminar o enmascarar cabeceras sensibles (`Authorization`, `Ocp-Apim-Subscription-Key`, `Cookie`, tokens JWT) antes de exportar los spans hacia Dynatrace SaaS.
* **Aislamiento de Red:**
  * La comunicación entre APIM (integrado en VNet interna o externa) y el **OpenTelemetry Collector** en AKS transita por red privada interna (Internal Load Balancer / Private Link).
  * La salida hacia Dynatrace SaaS (`*.live.dynatrace.com`) se canaliza a través de un **Dynatrace ActiveGate** desplegado en AKS/VNet o mediante salida controlada por **Azure Firewall / NAT Gateway** con IP fija.
* **Gestión de Tokens:** Los API Tokens de Dynatrace con permisos mínimos (`openTelemetryTrace.ingest`, `logs.ingest`, `metrics.ingest`) deben almacenarse exclusivamente en **Azure Key Vault** e inyectarse en AKS mediante el *Secrets Store CSI Driver*.
* **Gobernanza de Costos:**
  * Excluir rutas de *health-check* (`/health`, `/ping`, `/status`) de la generación de trazas y logs en APIM mediante políticas específicas (`<trace source="none" />` o filtros en el OTel Collector) para evitar consumo innecesario de DDUs.

---

## 6. Checklist de Implementación

1. **\[Infraestructura / IaC\]** Desplegar el namespace de **Azure Event Hubs** y configurar **Diagnostic Settings** en APIM (`GatewayLogs`, `AuditLogs`).
2. **\[AKS / Observabilidad\]** Desplegar el **OpenTelemetry Collector** y el **Dynatrace Azure Log Forwarder** en AKS con identidades federadas (OIDC) y secretos montados desde **Azure Key Vault**.
3. **\[APIM\]** Configurar el **Logger OpenTelemetry** (vía Bicep/Terraform/ARM) y habilitar la telemetría con protocolo **W3C** en *All APIs*.
4. **\[Dynatrace\]** Activar la integración de **Azure Monitor** con rol *Monitoring Reader* para la suscripción/grupo de recursos de APIM.
5. **\[Validación\]** Ejecutar pruebas de carga controladas y verificar en Dynatrace:
   * Visualización de la entidad APIM y sus métricas de infraestructura.
   * Continuidad del *Distributed Trace (PurePath)* desde APIM hasta los backends en AKS o Azure Functions.
   * Consulta de registros en **Logs & Events** filtrando por `azure.resource.type = "MICROSOFT.APIMANAGEMENT/SERVICE"`.