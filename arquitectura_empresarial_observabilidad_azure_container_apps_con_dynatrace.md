# Arquitectura Empresarial: Observabilidad End-to-End de Azure Container Apps (ACA) con Dynatrace

## 1. Resumen Ejecutivo

Esta arquitectura establece el estándar empresarial para implementar observabilidad integral (**métricas, logs y trazas distribuidas**) sobre **Azure Container Apps (ACA)** utilizando **Dynatrace** como plataforma central de monitoreo y análisis.

Dado que Azure Container Apps abstrae el plano de control de Kubernetes (eliminando el acceso privilegiado a los nodos subyacentes para desplegar DaemonSets tradicionales), la solución adopta un enfoque **Cloud-Native y Serverless-friendly**. Combina la instrumentación a nivel de aplicación/contenedor (**OpenTelemetry SDK** o **Dynatrace OneAgent** embebido), el **OpenTelemetry Collector gestionado en el entorno de ACA** (o centralizado en AKS), y la telemetría de plataforma de **Azure Monitor** para lograr visibilidad continua (*W3C Trace Context*) sin comprometer la seguridad ni la portabilidad.

---

## 2. Diagrama de Arquitectura y Flujos de Telemetría

La solución se articula en **tres flujos especializados** que convergen en Dynatrace:

```text
                [Ingress ACA (Envoy) / Dapr / Event Triggers (KEDA)]
                                        │
                                        ▼
                ┌───────────────────────────────────────────────┐
                │      Azure Container Apps Environment         │
                │  ┌─────────────────────────────────────────┐  │
                │  │  Container App (Microservicio / Job)    │  │
                │  │  + OpenTelemetry SDK / OneAgent Runtime │  │
                │  └────────────────────┬────────────────────┘  │
                └───────────────────────┼───────────────────────┘
                                        │
          ┌─────────────────────────────┼─────────────────────────────┐
          │ (1) Métricas                │ (2) Console & System Logs   │ (3) Trazas & Métricas App
          │     Azure Monitor           │     (Log Analytics / EH)    │     (W3C / OTLP)
          ▼                             ▼                             ▼
[Azure Monitor API]           [Azure Event Hubs]          [OTel Collector (ACA / AKS)]
          │                             │                             │
          │ (Conector Nativo)           ▼                             ▼
          │                    [Dynatrace Log Forwarder]   [Dynatrace ActiveGate / OTLP API]
          │                    (Container App / AKS Job)              │
          │                             │                             │
          └─────────────────────────────┼─────────────────────────────┘
                                        ▼
                        ┌───────────────────────────────┐
                        │      Dynatrace Platform       │
                        │ (Métricas + Logs + PurePath)  │
                        └───────────────────────────────┘
```

---

## 3. Componentes de la Arquitectura

| Pilar | Componente en Azure | Mecanismo de Recolección / Transporte | Destino en Dynatrace |
| :--- | :--- | :--- | :--- |
| **Métricas de Plataforma y Escalado** | **Azure Monitor Metrics** (`Microsoft.App/containerApps` y `managedEnvironments`) | Conector nativo **Azure Monitor Integration** en Dynatrace (autenticado vía Service Principal / Federated Identity). | **Azure Infrastructure Monitoring** (Réplicas activas, CPU/Memoria por contenedor, peticiones HTTP, eventos de escalado KEDA). |
| **Trazas Distribuidas y Métricas de Código** | **OpenTelemetry SDK** (o **Dynatrace OneAgent** inyectado en imagen/volumen) + **Dapr Tracing** (si aplica) | Exportación vía **OTLP (gRPC/HTTP)** hacia el **OpenTelemetry Collector** del entorno ACA (o directo al endpoint OTLP de Dynatrace). | **Distributed Traces (PurePath)** + **Service Flow** (latencia por endpoint, correlación con APIM, Service Bus y bases de datos). |
| **Logs de Contenedor y Sistema** | **ACA Diagnostic Settings** (`ContainerAppConsoleLogs`, `ContainerAppSystemLogs`) | **Azure Event Hubs** + **Dynatrace Azure Log Forwarder** (desplegado como Container App o en AKS con Managed Identity). | **Dynatrace Log Management & Analytics** (`/api/v2/logs/ingest` en Grail / DQL). |

---

## 4. Diseño Detallado por Pilar de Observabilidad

### 4.1. Métricas de Plataforma y Escalado KEDA (Azure Monitor)

* **Objetivo:** Monitorear el consumo de recursos por réplica, el comportamiento del autoescalado basado en eventos (KEDA) y la disponibilidad del *Container Apps Environment*.
* **Configuración:**
  1. Asignar el rol RBAC **Monitoring Reader** a la identidad de integración de Dynatrace sobre el Resource Group o suscripción de ACA.
  2. Habilitar los proveedores `Microsoft.App/containerApps` y `Microsoft.App/managedEnvironments` en la configuración de nube de Dynatrace.
  3. Monitorear métricas críticas: `Replicas`, `CpuPercentage`, `MemoryPercentage`, `Requests` y `RestartCount`.

### 4.2. Trazas Distribuidas (OpenTelemetry & Integración con Dapr)

Dado que ACA no permite instalar un *DaemonSet* en el host subyacente, existen dos patrones empresariales validados para trazas:

1. **Estándar Recomendado (OpenTelemetry Nativo + OTel Collector en ACA):**
   * Instrumentar los microservicios con **OpenTelemetry SDK** (.NET, Java, Node.js, Python, Go) utilizando propagación estándar **W3C (`traceparent` / `tracestate`)**.
   * Habilitar el **OpenTelemetry Collector gestionado a nivel del Container Apps Environment** (o desplegar un OTel Collector como *Internal Container App* dedicada) apuntando hacia el **Dynatrace ActiveGate** o el endpoint OTLP de Dynatrace (`/api/v2/otlp/v1/traces`).
   * **Si se utiliza Dapr en ACA:** Configurar el componente de telemetría de Dapr (`tracing` en el entorno ACA) apuntando al mismo endpoint **OTLP/OpenTelemetry** para que los *sidecars* de Dapr participen en el mismo *PurePath* al invocar servicios o publicar mensajes en Pub/Sub.
2. **Alternativa Zero-Code (Dynatrace OneAgent Embebido):**
   * Para aplicaciones legadas donde no es viable modificar el código para agregar OpenTelemetry SDK, integrar el binario de **Dynatrace OneAgent** durante la construcción de la imagen Docker (*multi-stage build*) o mediante un *init-container* compartiendo un volumen `emptyDir`, configurando las variables `LD_PRELOAD` y `DT_CONNECTION_POINT`.

### 4.3. Logs de Contenedor y Sistema (`ConsoleLogs` y `SystemLogs`)

* **Objetivo:** Centralizar la salida estándar (`stdout`/`stderr`) de los contenedores y los eventos del plano de control de ACA (arranque de revisiones, fallos de sondas *liveness/readiness*, errores de pull de imagen).
* **Configuración:**
  1. En el **Container Apps Environment**, configurar **Diagnostic Settings** enviando `ContainerAppConsoleLogs` y `ContainerAppSystemLogs` hacia un **Azure Event Hubs Namespace**.
  2. Desplegar el **Dynatrace Azure Log Forwarder** (como una *Container App* dedicada o en AKS) autenticado mediante **User-Assigned Managed Identity (OIDC)** contra Event Hubs.
  3. **Correlación Logs-Trazas:** Estructurar los logs de aplicación en formato **JSON** incluyendo los campos `trace_id` y `span_id` del contexto activo de OpenTelemetry para permitir navegación directa desde una traza fallida hacia sus logs en Dynatrace Grail.

---

## 5. Seguridad, Redes y Optimización de Costos (DDUs)

* **Aislamiento de Red (VNet Integration):**
  * Desplegar el *Container Apps Environment* integrado en una **Virtual Network (VNet)** privada (*Internal environment*).
  * Enrutar el tráfico de trazas OTLP hacia un **Dynatrace ActiveGate** interno dentro de la VNet/AKS, evitando que los contenedores expongan tráfico directo hacia internet.
  * Asegurar **Azure Event Hubs** y **Azure Key Vault** mediante **Private Endpoints**.
* **Gestión de Secretos sin Credenciales Estáticas:**
  * Configurar los secretos de la Container App (como `DT_API_TOKEN` con permisos mínimos `openTelemetryTrace.ingest`) referenciando directamente secretos almacenados en **Azure Key Vault** mediante **Managed Identity** (`keyVaultUrl` + `identity`).
* **Optimización de Costos (DDUs) y Rendimiento:**
  * Configurar filtrado de rutas en el OpenTelemetry Collector para descartar trazas de *health-checks* (`/healthz`, `/readyz`, `/metrics`) generados por las sondas internas de Envoy/Kubernetes en ACA.
  * Evitar activar simultáneamente Log Analytics y Event Hubs para los mismos logs de alto volumen si el objetivo es centralizar el análisis en Dynatrace, reduciendo costos duplicados de ingesta en Azure.

---

## 6. Checklist de Implementación

1. **[Seguridad / Key Vault]** Almacenar el API Token de Dynatrace en **Azure Key Vault** y otorgar el rol *Key Vault Secrets User* a la Managed Identity de la Container App.
2. **[Logs / Event Hubs]** Crear el Event Hub de destino y configurar **Diagnostic Settings** en el *Container Apps Environment* (`ContainerAppConsoleLogs`, `ContainerAppSystemLogs`).
3. **[Trazas / OTel]** Configurar el **OpenTelemetry Collector** (a nivel de entorno ACA o servicio interno) exportando hacia Dynatrace OTLP / ActiveGate, y habilitar propagación **W3C** en los servicios y en Dapr (si aplica).
4. **[Métricas / Azure Monitor]** Verificar que la integración de Azure en Dynatrace tenga permisos de *Monitoring Reader* sobre `Microsoft.App/*`.
5. **[Validación]** Desplegar una revisión de prueba, generar tráfico desde APIM o eventos KEDA y verificar en Dynatrace:
   * Métricas de réplicas, CPU/Memoria y estado de revisiones en la vista de infraestructura Azure.
   * Trazabilidad *end-to-end* (*PurePath*) conectando APIM $\rightarrow$ ACA $\rightarrow$ Bases de Datos / Mensajería.
   * Logs estructurados en **Logs & Events** vinculados mediante `trace_id`.