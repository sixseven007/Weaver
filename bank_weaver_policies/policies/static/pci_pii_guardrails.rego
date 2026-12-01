# ==============================================================================
# OpenTelemetry Weaver - Política Estática PCI-DSS v4.0 y Privacidad (PII)
# ==============================================================================
# Ejecución en CI/CD (Pull Requests sobre el registro):
#   weaver registry check -r ./ --policy ./policies/pci_pii_guardrails.rego --future
#
# Propósito:
#   1. Prohibir la definición de atributos de datos prohibidos por PCI-DSS (PAN, CVV, PIN, Track)
#      o secretos/PII en texto plano (contraseñas, tokens, DNI/RUC/email crudos).
#   2. Exigir anotaciones obligatorias de gobierno de seguridad (data_classification, pii,
#      pci_dss_scope, redaction_strategy) en todos los atributos corporativos del banco.
#   3. Exigir que todo atributo marcado con pii=true declare una estrategia de redacción
#      o seudonimización válida (prohibido almacenar PII en claro en el diccionario).
# ==============================================================================

package after_resolution

import rego.v1

# Prefijos de atributos gobernados por el banco (excluye upstream otel/mainframe)
is_bank_managed_attr(name) if {
	startswith(name, "bank.")
}

is_bank_managed_attr(name) if {
	startswith(name, "audit.")
}

is_bank_managed_attr(name) if {
	name in {"log.category", "data.classification"}
}

# Clasificaciones de datos válidas en el banco
valid_classifications := {"public", "internal", "confidential", "restricted_pci"}

# Estrategias de redacción/seudonimización permitidas para campos PII
valid_pii_redaction_strategies := {
	"sha256_hash",
	"hmac_sha256",
	"mask_keep_last_4",
	"tokenize_vault",
	"drop",
}

# Excepciones explícitas de PII permitida únicamente en pistas de auditoría (PCI-DSS Req. 10.2.2)
audit_pii_exceptions := {
	"bank.audit.origin.ip",
}

# Palabras clave prohibidas en nombres de atributos (PCI-DSS / Credenciales / PII cruda)
forbidden_name_patterns := [
	"(^|[._])(pan|card_number|credit_card_number|primary_account_number)($|[._])",
	"(^|[._])(cvv|cvc|cvv2|cid|security_code|track1|track2|pin_block|card_pin)($|[._])",
	"(^|[._])(password|passwd|pwd|secret|private_key|access_token|refresh_token|jwt|bearer|api_key)($|[._])",
	"(^|[._])(raw_dni|raw_ruc|raw_ssn|raw_document|national_id_number|full_name|email_address|phone_number)($|[._])",
	"(^|[._])(iban|cci|full_account_number)($|[._])",
]

# ------------------------------------------------------------------------------
# REGLA 1: Bloquear nombres de atributos prohibidos (PCI-DSS / Secretos / PII cruda)
# ------------------------------------------------------------------------------
deny contains finding if {
	group := input.groups[_]
	attr := group.attributes[_]
	is_bank_managed_attr(attr.name)
	pattern := forbidden_name_patterns[_]
	regex.match(pattern, lower(attr.name))

	finding := {
		"id": "bank_forbidden_sensitive_attribute_name",
		"level": "violation",
		"context": {
			"group_id": group.id,
			"attribute_name": attr.name,
			"matched_pattern": pattern,
		},
		"message": sprintf(
			"El atributo '%s' (grupo '%s') está prohibido por la política bancaria PCI-DSS/PII. Utilice variantes seudonimizadas (*_hash), tokenizadas (*_token_id) o enmascaradas (*_masked / *_last4).",
			[attr.name, group.id],
		),
	}
}

# ------------------------------------------------------------------------------
# REGLA 2: Exigir anotación 'data_classification' válida en atributos bancarios
# ------------------------------------------------------------------------------
deny contains finding if {
	group := input.groups[_]
	attr := group.attributes[_]
	is_bank_managed_attr(attr.name)
	classification := object.get(object.get(attr, "annotations", {}), "data_classification", "")
	not classification in valid_classifications

	finding := {
		"id": "bank_missing_or_invalid_data_classification",
		"level": "violation",
		"context": {
			"group_id": group.id,
			"attribute_name": attr.name,
			"current_value": classification,
			"allowed_values": valid_classifications,
		},
		"message": sprintf(
			"El atributo '%s' debe declarar annotations.data_classification con uno de los valores permitidos: public, internal, confidential o restricted_pci.",
			[attr.name],
		),
	}
}

# ------------------------------------------------------------------------------
# REGLA 3: Exigir declaración explícita booleana de 'pii' y 'pci_dss_scope'
# ------------------------------------------------------------------------------
deny contains finding if {
	group := input.groups[_]
	attr := group.attributes[_]
	is_bank_managed_attr(attr.name)
	annotations := object.get(attr, "annotations", {})
	not is_boolean(object.get(annotations, "pii", null))

	finding := {
		"id": "bank_missing_pii_flag",
		"level": "violation",
		"context": {
			"group_id": group.id,
			"attribute_name": attr.name,
		},
		"message": sprintf(
			"El atributo '%s' debe declarar explícitamente annotations.pii (true o false).",
			[attr.name],
		),
	}
}

deny contains finding if {
	group := input.groups[_]
	attr := group.attributes[_]
	is_bank_managed_attr(attr.name)
	annotations := object.get(attr, "annotations", {})
	not is_boolean(object.get(annotations, "pci_dss_scope", null))

	finding := {
		"id": "bank_missing_pci_dss_scope_flag",
		"level": "violation",
		"context": {
			"group_id": group.id,
			"attribute_name": attr.name,
		},
		"message": sprintf(
			"El atributo '%s' debe declarar explícitamente annotations.pci_dss_scope (true o false).",
			[attr.name],
		),
	}
}

# ------------------------------------------------------------------------------
# REGLA 4: Todo campo marcado con pii=true debe tener estrategia de protección
# ------------------------------------------------------------------------------
deny contains finding if {
	group := input.groups[_]
	attr := group.attributes[_]
	is_bank_managed_attr(attr.name)
	annotations := object.get(attr, "annotations", {})
	annotations.pii == true
	not attr.name in audit_pii_exceptions
	strategy := object.get(annotations, "redaction_strategy", "none")
	not strategy in valid_pii_redaction_strategies

	finding := {
		"id": "bank_pii_without_redaction_strategy",
		"level": "violation",
		"context": {
			"group_id": group.id,
			"attribute_name": attr.name,
			"redaction_strategy": strategy,
		},
		"message": sprintf(
			"El atributo PII '%s' no puede usar redaction_strategy='%s'. Debe definir una estrategia segura: sha256_hash, hmac_sha256, mask_keep_last_4, tokenize_vault o drop.",
			[attr.name, strategy],
		),
	}
}

# ------------------------------------------------------------------------------
# REGLA 5: Campos PII no pueden clasificarse como 'public' ni 'internal'
# ------------------------------------------------------------------------------
deny contains finding if {
	group := input.groups[_]
	attr := group.attributes[_]
	is_bank_managed_attr(attr.name)
	annotations := object.get(attr, "annotations", {})
	annotations.pii == true
	annotations.data_classification in {"public", "internal"}

	finding := {
		"id": "bank_pii_underclassified",
		"level": "violation",
		"context": {
			"group_id": group.id,
			"attribute_name": attr.name,
			"data_classification": annotations.data_classification,
		},
		"message": sprintf(
			"El atributo '%s' está marcado como pii=true pero tiene data_classification='%s'. Debe ser 'confidential' o 'restricted_pci'.",
			[attr.name, annotations.data_classification],
		),
	}
}

# ------------------------------------------------------------------------------
# REGLA 6: Campos enmascarados (mask_keep_last_4) deben incluir validation_regex
# ------------------------------------------------------------------------------
deny contains finding if {
	group := input.groups[_]
	attr := group.attributes[_]
	is_bank_managed_attr(attr.name)
	annotations := object.get(attr, "annotations", {})
	annotations.redaction_strategy == "mask_keep_last_4"
	not object.get(annotations, "validation_regex", "") != ""

	finding := {
		"id": "bank_masked_attr_missing_regex",
		"level": "violation",
		"context": {
			"group_id": group.id,
			"attribute_name": attr.name,
		},
		"message": sprintf(
			"El atributo '%s' usa mask_keep_last_4 y debe declarar annotations.validation_regex para que live-check y el OTel Collector validen el formato enmascarado.",
			[attr.name],
		),
	}
}

# ------------------------------------------------------------------------------
# REGLA 7: Evitar ejemplos reales de tarjetas (13-19 dígitos) o correos en el YAML
# ------------------------------------------------------------------------------
deny contains finding if {
	group := input.groups[_]
	attr := group.attributes[_]
	is_bank_managed_attr(attr.name)
	example := attr.examples[_]
	is_string(example)
	regex.match("\b(?:\d[ -]*?){13,19}\b", example)

	finding := {
		"id": "bank_pan_pattern_in_schema_example",
		"level": "violation",
		"context": {
			"group_id": group.id,
			"attribute_name": attr.name,
		},
		"message": sprintf(
			"Un ejemplo del atributo '%s' coincide con un patrón de tarjeta PAN (13-19 dígitos). Remuévalo inmediatamente del repositorio.",
			[attr.name],
		),
	}
}

deny contains finding if {
	group := input.groups[_]
	attr := group.attributes[_]
	is_bank_managed_attr(attr.name)
	example := attr.examples[_]
	is_string(example)
	regex.match("[a-zA-Z0-9._%+-]+@[a-zA-Z0-9.-]+\.[a-zA-Z]{2,}", example)

	finding := {
		"id": "bank_email_in_schema_example",
		"level": "violation",
		"context": {
			"group_id": group.id,
			"attribute_name": attr.name,
		},
		"message": sprintf(
			"Un ejemplo del atributo '%s' contiene una dirección de correo electrónico en texto plano. Prohibido registrar PII en ejemplos del catálogo.",
			[attr.name],
		),
	}
}
