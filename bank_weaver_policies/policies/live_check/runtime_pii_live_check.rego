# ==============================================================================
# OpenTelemetry Weaver - Política en Vivo (Live-Check QA / Pre-Producción)
# ==============================================================================
# Ejecución en QA / Pipelines de pruebas automatizadas:
#   weaver registry live-check #     --registry ./ #     --advice-policies ./policies/runtime_pii_live_check.rego #     --input-source otlp --otlp-grpc-port 4317
#
# Propósito:
#   Auditar logs OTLP reales (OpenShift, Azure Cloud, On-Premise y salida normalizada
#   de Mainframe z/OS) ANTES de llegar a producción para detectar:
#   1. Fugas de PAN (tarjetas), CVV/PIN, JWT/Bearer tokens, secretos o correos en valores/body.
#   2. Violaciones de formato en campos protegidos (bank.account.id_masked, bank.card.*, id_hash).
#   3. Logs DEBUG, TRACE o NONE que escaparon al filtrado del OTel Collector Edge.
#   4. Ausencia de atributos obligatorios de gobierno o auditoría PCI-DSS.
# ==============================================================================

package live_check_advice

import rego.v1

# Helper para construir hallazgos compatibles con Weaver live-check
make_advice(id, level, message, context) := {
	"id": id,
	"level": level,
	"message": message,
	"context": context,
}

# Atributos de valor string extraídos desde muestras de atributo individual
sample_attr_name := input.sample.attribute.name
sample_attr_value := input.sample.attribute.value

# ==============================================================================
# A. VALIDACIONES SOBRE CADA ATRIBUTO EN VIVO (input.sample.attribute)
# ==============================================================================

# 1. Detección de posible número de tarjeta (PAN 13-19 dígitos) en cualquier valor de atributo
deny contains advice if {
	is_string(sample_attr_value)
	# Excluir UUIDs y hashes explícitos (sha256:/hmac_sha256:)
	not startswith(sample_attr_value, "sha256:")
	not startswith(sample_attr_value, "hmac_sha256:")
	not regex.match("^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$", sample_attr_value)
	regex.match("\b(?:\d[ -]*?){13,19}\b", sample_attr_value)

	advice := make_advice(
		"live_pci_pan_leak_detected",
		"violation",
		sprintf("POSIBLE FUGA PCI-DSS: El atributo '%s' contiene una secuencia numérica compatible con un PAN (13-19 dígitos).", [sample_attr_name]),
		{"attribute_name": sample_attr_name},
	)
}

# 2. Detección de tokens JWT o cabeceras Bearer / credenciales en cualquier atributo
deny contains advice if {
	is_string(sample_attr_value)
	regex.match("(?i)(bearer\s+[a-z0-9._-]+|eyJ[A-Za-z0-9\-_=]+\.[A-Za-z0-9\-_=]+\.?[A-Za-z0-9\-_.+/=]*)", sample_attr_value)

	advice := make_advice(
		"live_credential_jwt_leak_detected",
		"violation",
		sprintf("FUGA DE CREDENCIAL: El atributo '%s' contiene un JWT o token Bearer en texto plano.", [sample_attr_name]),
		{"attribute_name": sample_attr_name},
	)
}

# 3. Detección de correos electrónicos PII en atributos no autorizados
deny contains advice if {
	is_string(sample_attr_value)
	regex.match("[a-zA-Z0-9._%+-]+@[a-zA-Z0-9.-]+\.[a-zA-Z]{2,}", sample_attr_value)

	advice := make_advice(
		"live_pii_email_leak_detected",
		"violation",
		sprintf("FUGA PII: El atributo '%s' contiene un correo electrónico en texto plano. Debe enmascararse o eliminarse antes de emitir el log.", [sample_attr_name]),
		{"attribute_name": sample_attr_name},
	)
}

# 4. Detección de claves prohibidas que hayan aparecido dinámicamente (CVV, PIN, password, PAN)
deny contains advice if {
	regex.match("(?i)(^|[._])(pan|cvv|cvc|pin|password|passwd|secret|private_key|track1|track2|dni|ruc)($|[._])", sample_attr_name)

	advice := make_advice(
		"live_forbidden_attribute_emitted",
		"violation",
		sprintf("El servicio emitió el atributo prohibido '%s'. Bloquear pase a producción hasta corregirlo en origen.", [sample_attr_name]),
		{"attribute_name": sample_attr_name},
	)
}

# 5. Validar formato estricto de bank.account.id_masked (****1234)
deny contains advice if {
	sample_attr_name == "bank.account.id_masked"
	is_string(sample_attr_value)
	not regex.match("^\*{4}\d{4}$", sample_attr_value)

	advice := make_advice(
		"live_invalid_masked_account_format",
		"violation",
		"El atributo 'bank.account.id_masked' no cumple el formato obligatorio '****1234'. Riesgo de exposición de número de cuenta completo.",
		{"attribute_name": sample_attr_name},
	)
}

# 6. Validar formato estricto de bank.card.bin (6 a 8 dígitos) y bank.card.last4 (4 dígitos)
deny contains advice if {
	sample_attr_name == "bank.card.bin"
	is_string(sample_attr_value)
	not regex.match("^\d{6,8}$", sample_attr_value)

	advice := make_advice(
		"live_invalid_card_bin_format",
		"violation",
		"El atributo 'bank.card.bin' debe contener exclusivamente entre 6 y 8 dígitos numéricos.",
		{"attribute_name": sample_attr_name},
	)
}

deny contains advice if {
	sample_attr_name == "bank.card.last4"
	is_string(sample_attr_value)
	not regex.match("^\d{4}$", sample_attr_value)

	advice := make_advice(
		"live_invalid_card_last4_format",
		"violation",
		"El atributo 'bank.card.last4' debe contener exactamente 4 dígitos numéricos.",
		{"attribute_name": sample_attr_name},
	)
}

# 7. Validar que bank.customer.id_hash tenga formato seudonimizado (no DNI/RUC en claro)
deny contains advice if {
	sample_attr_name == "bank.customer.id_hash"
	is_string(sample_attr_value)
	not regex.match("^(hmac_sha256|sha256):[0-9a-f]{64}$", sample_attr_value)

	advice := make_advice(
		"live_unhashed_customer_id",
		"violation",
		"El atributo 'bank.customer.id_hash' no cumple el formato seudonimizado esperado ('hmac_sha256:<64_hex>' o 'sha256:<64_hex>').",
		{"attribute_name": sample_attr_name},
	)
}

# ==============================================================================
# B. VALIDACIONES A NIVEL DE REGISTRO DE LOG COMPLETO (input.sample.log)
# ==============================================================================

# Mapa auxiliar de atributos del log actual
log_attrs[k] := v if {
	attr := input.sample.log.attributes[_]
	k := attr.name
	v := attr.value
}

# 8. Bloquear logs con severidad DEBUG, TRACE o NONE que escaparon al Collector Edge
deny contains advice if {
	sev_num := object.get(input.sample.log, "severity_number", 0)
	sev_num <= 8

	advice := make_advice(
		"live_debug_or_none_log_leaked",
		"violation",
		sprintf("Se recibió un log con severity_number=%d (NONE/TRACE/DEBUG). Debe ser eliminado en el OTel Collector Edge antes del Gateway.", [sev_num]),
		{
			"severity_number": sev_num,
			"severity_text": object.get(input.sample.log, "severity_text", ""),
		},
	)
}

# 9. Verificar presencia de atributos mínimos de gobierno para enrutamiento dual
required_governance_keys := {
	"log.category",
	"data.classification",
	"bank.domain",
	"bank.correlation.id",
	"bank.source.platform",
}

deny contains advice if {
	input.sample.log
	present := {k | log_attrs[k]}
	missing := required_governance_keys - present
	count(missing) > 0

	advice := make_advice(
		"live_missing_governance_attributes",
		"violation",
		sprintf("El log incumple el contrato base del banco (bank.log.governance.base). Faltan los atributos obligatorios: %v", [missing]),
		{"missing_attributes": missing},
	)
}

# 10. Si log.category == "audit", exigir los campos mínimos de PCI-DSS Req. 10.2.2
required_audit_keys := {
	"audit.identity",
	"audit.action",
	"audit.result",
	"bank.audit.resource.type",
	"bank.audit.resource.id",
	"bank.audit.origin.ip",
}

deny contains advice if {
	log_attrs["log.category"] == "audit"
	present := {k | log_attrs[k]}
	missing := required_audit_keys - present
	count(missing) > 0

	advice := make_advice(
		"live_audit_log_missing_pci_fields",
		"violation",
		sprintf("Log de auditoría (log.category=audit) incompleto según PCI-DSS Req. 10.2.2. Faltan: %v", [missing]),
		{"missing_attributes": missing},
	)
}

# 11. Detectar fugas de PAN, JWT o secretos dentro del cuerpo libre del log (body)
deny contains advice if {
	body := input.sample.log.body
	is_string(body)
	regex.match("\b(?:\d[ -]*?){13,19}\b", body)

	advice := make_advice(
		"live_pci_pan_leak_in_log_body",
		"violation",
		"POSIBLE FUGA PCI-DSS EN BODY: El cuerpo del log contiene un patrón compatible con PAN (13-19 dígitos).",
		{"location": "log.body"},
	)
}

deny contains advice if {
	body := input.sample.log.body
	is_string(body)
	regex.match("(?i)(password|passwd|cvv|cvc|api[_-]?key|client_secret)\s*[:=]\s*\S+", body)

	advice := make_advice(
		"live_secret_or_cvv_in_log_body",
		"violation",
		"FUGA CRÍTICA EN BODY: Se detectó un posible secreto, contraseña o CVV dentro del mensaje de log.",
		{"location": "log.body"},
	)
}

# 12. Alerta de mejora si el OTel Collector tuvo que redactar PII en tiempo de ejecución
deny contains advice if {
	log_attrs["bank.pii.redacted"] == true

	advice := make_advice(
		"live_pii_redacted_downstream_warning",
		"improvement",
		"El OTel Collector Gateway tuvo que enmascarar PII en este log. Corrija la aplicación de origen para evitar emitir datos sensibles (Shift-Left).",
		{"remediation": "fix_at_source_application"},
	)
}
