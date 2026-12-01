# Arquitectura Empresarial: Observabilidad End-to-End de Azure Functions con Dynatrace

## 1. Resumen Ejecutivo

Esta arquitectura establece el estándar empresarial para implementar observabilidad integral (**métricas, logs y trazas distribuidas**) sobre **Azure Functions** utilizando **Dynatrace** como plataforma central de monitoreo y análisis.

Dado que Azure Functions opera bajo modelos *serverless* o de escalado dinámico (*Consumption, Flex Consumption, Elastic Premium o App Service Plan*), el diseño combina la **instrumentación nativa en tiempo de ejecución** (OneAgent / OpenTelemetry SDK) con la **telemetría de plataforma de Azure Monitor**. Esto garantiza visibilidad continua (*W3C Trace Context*) desde los disparadores (*HTTP, Service Bus, Event Grid, Timer*) hasta los servicios downstream y bases de datos, sin comprometer los tiempos de arranque (*Cold Starts*) ni exponer credenciales estáticas.

---

## 2. Diagrama de Arquitectura y Flujos de Telemetría

La solución se organiza en **tres flujos desacoplados** que convergen en Dynatrace:

```text
              [Triggers: HTTP / Service Bus / Event Grid / Timer]
                                       │
                                       ▼
                ┌─────────────────────────────────────────────┐
                │               Azure Functions               │
                │  ┌───────────────────────────────────────┐  │
                │  │  Código / Runtime (.NET, Node, Python) │  │
                │  │  + OneAgent Site Extension / OTel SDK │  │
                │  └───────────────────┬───────────────────┘  │
                └──────────────────────┼──────────────────────┘
                                       │
         ┌─────────────────────────────┼─────────────────────────────┐
         │ (1) Métricas                │ (2) Diagnostic Logs         │ (3) Trazas & Métricas App
         │     Azure Monitor           │     (FunctionAppLogs)       │     (W3C / OTLP / OneAgent)
         ▼                             ▼                             ▼
[Azure Monitor API]           [Azure Event Hubs]          [Dynatrace ActiveGate / OTLP API]
         │                             │                             │
         │ (Conector Nativo)           ▼                             │
         │                    [Dynatrace Log Forwarder]              │
         │                    (Contenedor en AKS / ACA)              │
         │                             │                             │
         └─────────────────────────────┼─────────────────────────────┘
                                       ▼
                        ┌─────────────────────────────┐
                        │     Dynatrace Platform      │
                        │ (Métricas + Logs + PurePath)│
                        └─────────────────────────────┘
```

---

## 3. Componentes de la Arquitectura

| Pilar | Componente en Azure | Mecanismo de Recolección / Transporte | Destino en Dynatrace |
| :--- | :--- | :--- | :--- |
| **Métricas de Plataforma** | **Azure Monitor Metrics** (`Microsoft.Web/sites` - Function App) | Conector nativo **Azure Monitor Integration** en Dynatrace (autenticado vía Service Principal / Federated Identity). | **Azure Infrastructure Monitoring** (Ejecuciones, errores de función, memoria, conexiones HTTP, escalado de instancias). |
| **Trazas Distribuidas y Métricas de Código** | **Dynatrace OneAgent Site Extension** o **OpenTelemetry SDK** (según lenguaje y plan de hosting) | Envío directo cifrado hacia **Dynatrace ActiveGate** o endpoint **OTLP** (`/api/v2/otlp/v1/traces`) con propagación **W3C** (`traceparent`). | **Distributed Traces (PurePath)** + **Service Flow** (latencia por invocación, dependencias SQL/Storage/Service Bus, excepciones). |
| **Logs de Ejecución y Plataforma** | **Azure Monitor Diagnostic Settings** (`FunctionAppLogs`) | **Azure Event Hubs** + **Dynatrace Azure Log Forwarder** (alojado en AKS o Azure Container Apps con Workload Identity). | **Dynatrace Log Management & Analytics** (`/api/v2/logs/ingest` en Grail / DQL). |

---

## 4. Estrategia de Instrumentación según Plan de Hosting y Lenguaje

La elección del mecanismo de instrumentación de trazas depende del plan de hospedaje de la Function App:

### 4.1. Planes Dedicated (App Service Plan) y Elastic Premium (Windows / Linux)
* **Mecanismo Recomendado:** **Dynatrace OneAgent** (vía *Site Extension* en Windows o integración nativa en contenedor Linux / variables de entorno).
* **Ventajas:** Instrumentación automática sin modificar el código fuente (*zero-code instrumentation*), captura profunda de llamadas a bases de datos, mensajería y métricas de runtime (GC, hilos, CPU) con impacto mínimo en el *Cold Start*.

### 4.2. Planes Consumption / Flex Consumption o Arquitecturas Cloud-Native Estandarizadas
* **Mecanismo Recomendado:** **OpenTelemetry SDK** nativo del lenguaje (.NET, Node.js, Python, Java) exportando vía **OTLP/HTTP** hacia un **OpenTelemetry Collector** o directamente al endpoint OTLP de Dynatrace.
* **Ventajas:** Elimina la sobrecarga de descarga del binario de OneAgent durante el arranque en frío (*Cold Start*) de instancias efímeras y unifica el estándar de telemetría con microservicios en AKS.

### 4.3. Correlación Asíncrona (Event-Driven)
* Para funciones disparadas por **Azure Service Bus**, **Event Hubs** o **Event Grid**, se habilita la propagación del contexto **W3C (`traceparent` / `tracestate`)** dentro de las propiedades del mensaje (`ApplicationProperties`). Esto permite que Dynatrace una el productor (ej. APIM o microservicio en AKS) con la ejecución asíncrona de la Azure Function en un único *PurePath* continuo.

---

## 5. Diseño Detallado por Pilar de Observabilidad

### 5.1. Métricas de Plataforma (Azure Monitor)
1. Asignar el rol RBAC **Monitoring Reader** a la identidad de integración de Dynatrace sobre el Resource Group o suscripción de las Function Apps.
2. En Dynatrace (**Settings** $\rightarrow$ **Cloud and virtualization** $\rightarrow$ **Azure**), asegurar que el proveedor `Microsoft.Web/sites` esté activo.
3. Monitorear indicadores clave: `FunctionExecutionCount`, `FunctionExecutionUnits`, `Http5xx`, `MemoryWorkingSet` y conteo de instancias activas.

### 5.2. Logs de Aplicación y Host (`FunctionAppLogs`)
1. **Desacoplar de Application Insights (para evitar doble cobro):** Redirigir los logs estructurados directamente desde **Diagnostic Settings** (`FunctionAppLogs`) hacia un **Azure Event Hubs Namespace**.
2. **Ingesta en Dynatrace:** El contenedor **Dynatrace Azure Log Forwarder** (desplegado en AKS con **Workload Identity / OIDC**) consume los eventos de Event Hubs y los ingiere en Dynatrace Grail.
3. **Enriquecimiento Contextual:** Inyectar `trace_id` y `span_id` en el formato de salida del logger de la aplicación (ej. `ILogger` en .NET o `pino`/`winston` en Node.js) para correlacionar automáticamente cada línea de log con su traza distribuida en Dynatrace.

### 5.3. Trazas Distribuidas
1. Configurar las variables de entorno de la Function App mediante referencias a **Azure Key Vault** (`@Microsoft.KeyVault(...)`):
   * `DT_TENANT` / `DT_CONNECTION_POINT` (apuntando al **ActiveGate** privado).
   * `DT_API_TOKEN` (con permisos mínimos `openTelemetryTrace.ingest` / `InstallerDownload`).
2. Ajustar el muestreo (*Sampling*) en el archivo `host.json` de Azure Functions para controlar el volumen en funciones de altísima frecuencia (ej. procesamiento de streams de Event Hubs).

---

## 6. Seguridad, Redes y Optimización de Costos (DDUs)

* **Conectividad Privada (VNet Integration):**
  * Las Function Apps integradas en una VNet deben enrutar el tráfico de telemetría hacia un **Dynatrace ActiveGate** desplegado dentro de la red privada en Azure, evitando que las trazas salgan a internet público.
  * El tráfico hacia **Azure Event Hubs** y **Azure Key Vault** debe resolverse mediante **Private Endpoints**.
* **Gestión de Secretos:** Prohibido almacenar tokens de Dynatrace o cadenas de conexión en texto plano dentro de los *Application Settings*; utilizar exclusivamente **System/User-Assigned Managed Identity** para acceder a Key Vault y Event Hubs.
* **Control de Costos (DDUs):**
  * Configurar niveles de log (`logLevel` en `host.json`) en `Warning` o `Error` para librerías de sistema (`Host.Results`, `Host.Aggregator`), reservando `Information` únicamente para la lógica de negocio crítica.
  * Filtrar métricas innecesarias en la integración de Azure Monitor para evitar ingesta redundante cuando OneAgent ya reporta métricas del proceso.

---

## 7. Checklist de Implementación

1. **\[Seguridad / Key Vault\]** Almacenar el API Token de Dynatrace en **Azure Key Vault** y otorgar el rol *Key Vault Secrets User* a la Managed Identity de la Function App.
2. **\[Logs / Event Hubs\]** Crear el Event Hub de logs y activar **Diagnostic Settings** (`FunctionAppLogs`) en cada Function App.
3. **\[Instrumentación\]** Instalar la extensión **Dynatrace OneAgent** (planes Premium/Dedicated) o configurar el exportador **OpenTelemetry OTLP** (planes Consumption/Flex) con propagación **W3C**.
4. **\[Métricas / Azure Monitor\]** Validar que la suscripción esté conectada en Dynatrace con el rol *Monitoring Reader* sobre `Microsoft.Web/sites`.
5. **\[Validación\]** Invocar la función (HTTP y disparador asíncrono) y verificar en Dynatrace:
   * Detección del proceso/servicio de la Function App y sus métricas de infraestructura.
   * Trazabilidad *end-to-end* (*PurePath*) conectando el origen (APIM / Service Bus) con la ejecución de la función y sus llamadas salientes.
   * Consulta de registros `FunctionAppLogs` en **Logs & Events** correlacionados con `trace_id`.