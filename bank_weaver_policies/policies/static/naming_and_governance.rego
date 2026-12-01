# ==============================================================================
# OpenTelemetry Weaver - Política Estática de Nomenclatura y Gobierno Bancario
# ==============================================================================
# Ejecución en CI/CD:
#   weaver registry check -r ./ --policy ./policies/naming_and_governance.rego --future
#
# Propósito:
#   1. Garantizar nomenclatura snake_case con puntos (sin camelCase ni guiones).
#   2. Asegurar que todo atributo corporativo viva bajo namespaces autorizados
#      y no colisione con atributos reservados de OpenTelemetry o Dynatrace.
#   3. Exigir documentación (brief), estabilidad y ejemplos en atributos string.
#   4. Garantizar que el contrato de auditoría mantenga los 6 campos PCI-DSS Req. 10.2.2.
# ==============================================================================

package after_resolution

import rego.v1

is_bank_group(group_id) if {
	startswith(group_id, "registry.bank.")
}

is_bank_group(group_id) if {
	startswith(group_id, "bank.")
}

# Prefijos autorizados para atributos definidos dentro de grupos del banco
allowed_bank_prefixes := [
	"bank.",
	"audit.",
	"log.category",
	"data.classification",
]

has_allowed_prefix(name) if {
	prefix := allowed_bank_prefixes[_]
	startswith(name, prefix)
}

# Prefijos reservados de Dynatrace que jamás deben definirse manualmente en el registro
reserved_dynatrace_prefixes := [
	"dt.",
	"dynatrace.",
]

# ------------------------------------------------------------------------------
# REGLA 1: Nomenclatura estricta lowercase + snake_case con separador '.'
# ------------------------------------------------------------------------------
deny contains finding if {
	group := input.groups[_]
	is_bank_group(group.id)
	attr := group.attributes[_]
	not regex.match("^[a-z][a-z0-9_]*(\.[a-z][a-z0-9_]*)+$", attr.name)

	finding := {
		"id": "bank_invalid_attribute_naming",
		"level": "violation",
		"context": {
			"group_id": group.id,
			"attribute_name": attr.name,
		},
		"message": sprintf(
			"El atributo '%s' en '%s' incumple la convención de nombres (solo minúsculas, snake_case y segmentos separados por punto, mínimo 2 niveles).",
			[attr.name, group.id],
		),
	}
}

# ------------------------------------------------------------------------------
# REGLA 2: Prohibir colisiones con namespaces reservados de Dynatrace (dt.*)
# ------------------------------------------------------------------------------
deny contains finding if {
	group := input.groups[_]
	is_bank_group(group.id)
	attr := group.attributes[_]
	prefix := reserved_dynatrace_prefixes[_]
	startswith(attr.name, prefix)

	finding := {
		"id": "bank_reserved_dynatrace_namespace",
		"level": "violation",
		"context": {
			"group_id": group.id,
			"attribute_name": attr.name,
		},
		"message": sprintf(
			"El atributo '%s' usa un namespace reservado por Dynatrace ('%s'). Defínalo bajo 'bank.*' o utilice el campo oficial de Dynatrace Semantic Dictionary.",
			[attr.name, prefix],
		),
	}
}

# ------------------------------------------------------------------------------
# REGLA 3: Atributos definidos en grupos registry.bank.* deben usar prefijo autorizado
# ------------------------------------------------------------------------------
deny contains finding if {
	group := input.groups[_]
	startswith(group.id, "registry.bank.")
	attr := group.attributes[_]
	not has_allowed_prefix(attr.name)

	finding := {
		"id": "bank_unauthorized_namespace",
		"level": "violation",
		"context": {
			"group_id": group.id,
			"attribute_name": attr.name,
		},
		"message": sprintf(
			"El atributo '%s' en '%s' está fuera de los namespaces corporativos autorizados (bank.*, audit.*, log.category, data.classification).",
			[attr.name, group.id],
		),
	}
}

# ------------------------------------------------------------------------------
# REGLA 4: Exigir descripción (brief) de al menos 15 caracteres y estabilidad declarada
# ------------------------------------------------------------------------------
deny contains finding if {
	group := input.groups[_]
	startswith(group.id, "registry.bank.")
	attr := group.attributes[_]
	brief := trim_space(object.get(attr, "brief", ""))
	count(brief) < 15

	finding := {
		"id": "bank_insufficient_attribute_brief",
		"level": "violation",
		"context": {
			"group_id": group.id,
			"attribute_name": attr.name,
		},
		"message": sprintf(
			"El atributo '%s' debe incluir una descripción (brief) clara de al menos 15 caracteres para el catálogo corporativo.",
			[attr.name],
		),
	}
}

deny contains finding if {
	group := input.groups[_]
	startswith(group.id, "registry.bank.")
	attr := group.attributes[_]
	not object.get(attr, "stability", "") in {"stable", "development", "experimental", "deprecated"}

	finding := {
		"id": "bank_missing_stability",
		"level": "violation",
		"context": {
			"group_id": group.id,
			"attribute_name": attr.name,
		},
		"message": sprintf(
			"El atributo '%s' debe declarar su nivel de stability (ej. stable o development).",
			[attr.name],
		),
	}
}

# ------------------------------------------------------------------------------
# REGLA 5: Todos los atributos string deben declarar al menos un ejemplo válido
# ------------------------------------------------------------------------------
deny contains finding if {
	group := input.groups[_]
	startswith(group.id, "registry.bank.")
	attr := group.attributes[_]
	attr.type == "string"
	count(object.get(attr, "examples", [])) == 0

	finding := {
		"id": "bank_string_attribute_missing_examples",
		"level": "violation",
		"context": {
			"group_id": group.id,
			"attribute_name": attr.name,
		},
		"message": sprintf(
			"El atributo string '%s' debe proporcionar al menos un ejemplo ficticio (sin PII) en el campo examples.",
			[attr.name],
		),
	}
}

# ------------------------------------------------------------------------------
# REGLA 6: Integridad del contrato regulatorio PCI-DSS (bank.log.audit.regulatory)
# ------------------------------------------------------------------------------
required_pci_audit_attrs := {
	"audit.identity",
	"audit.action",
	"audit.result",
	"bank.audit.resource.type",
	"bank.audit.resource.id",
	"bank.audit.origin.ip",
	"bank.audit.retention.years",
}

deny contains finding if {
	group := input.groups[_]
	group.id == "bank.log.audit.regulatory"
	defined_names := {a.name | a := group.attributes[_]}
	missing := required_pci_audit_attrs - defined_names
	count(missing) > 0

	finding := {
		"id": "bank_audit_contract_incomplete_pci_req10",
		"level": "violation",
		"context": {
			"group_id": group.id,
			"missing_attributes": missing,
		},
		"message": sprintf(
			"El contrato 'bank.log.audit.regulatory' no puede perder los atributos obligatorios de PCI-DSS Req. 10.2.2 / 10.5.1. Faltantes: %v",
			[missing],
		),
	}
}

# ------------------------------------------------------------------------------
# REGLA 7: Sugerencia de mejora si un atributo de auditoría no referencia pci_dss_req
# ------------------------------------------------------------------------------
deny contains finding if {
	group := input.groups[_]
	group.id == "registry.bank.audit"
	attr := group.attributes[_]
	annotations := object.get(attr, "annotations", {})
	annotations.pci_dss_scope == true
	not object.get(annotations, "pci_dss_req", "") != ""

	finding := {
		"id": "bank_audit_missing_pci_req_reference",
		"level": "improvement",
		"context": {
			"group_id": group.id,
			"attribute_name": attr.name,
		},
		"message": sprintf(
			"Recomendación: agregue annotations.pci_dss_req (ej. '10.2.2') al atributo de auditoría '%s' para facilitar evidencias de auditoría externa.",
			[attr.name],
		),
	}
}
