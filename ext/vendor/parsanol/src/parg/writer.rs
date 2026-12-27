//! The reverse writer's engine half (issue #906, leg 3): emission
//! templates keyed by the bound attribute, rendered over the model's
//! value map — the contract lutaml/lutaml#1577 ships as
//! `GrammarLens#write`, so a runtime hands the engine its map and its
//! templates instead of porting the writer.
//!
//! The map's order is the output's order (the JSON text's own, under the
//! workspace's `preserve_order`) — the same order the Ruby lens renders
//! the model's `to_hash` in. A value with no template is REFUSED rather
//! than skipped: writing it would silently drop it and break GetPut
//! (serialize, parse again, the same model).
//!
//! ```
//! use parsanol::parg::writer::render_templates;
//! use std::collections::BTreeMap;
//!
//! let templates: BTreeMap<String, String> = [
//!     ("sections".to_string(), "[{name}]\n".to_string()),
//!     ("settings".to_string(), "{key} = {value}\n".to_string()),
//! ]
//! .into_iter()
//! .collect();
//! let values = serde_json::json!({
//!     "sections": [{ "name": "core" }],
//!     "settings": [{ "key": "port", "value": "8080" }]
//! });
//! assert_eq!(
//!     render_templates(&values, &templates).unwrap(),
//!     "[core]\nport = 8080\n"
//! );
//! ```

use std::collections::BTreeMap;
use std::fmt;

use serde_json::Value;

/// The refusal of a write that would not round-trip.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum WriterError {
    /// The value map is not a JSON object.
    NotAnObject,
    /// A bound attribute has no emission template.
    MissingTemplate {
        /// The attribute whose value would be dropped.
        attribute: String,
    },
    /// A template names a field the item's captures do not carry.
    AbsentField {
        /// The attribute whose template asks for the field.
        attribute: String,
        /// The field the captures lack.
        field: String,
    },
    /// The JSON text of a value map or a template map did not decode.
    InvalidJson(String),
}

impl fmt::Display for WriterError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            WriterError::NotAnObject => {
                write!(f, "the values to write must be a JSON object")
            }
            WriterError::MissingTemplate { attribute } => {
                write!(f, "no emission template for the attribute '{attribute}'")
            }
            WriterError::AbsentField { attribute, field } => write!(
                f,
                "the emission template for '{attribute}' references the absent field '{field}'"
            ),
            WriterError::InvalidJson(message) => write!(f, "{message}"),
        }
    }
}

impl std::error::Error for WriterError {}

/// Render a value map through the emission templates keyed by its
/// attributes, in the map's own order.
///
/// Per attribute: `null` emits nothing, an array renders the template
/// once per item (an object item interpolates its own fields, a scalar
/// item is the field `value`), an object renders once over its fields,
/// and a scalar renders once as `value`. A `{field}` whose capture is
/// present but null renders empty; one the captures do not carry raises
/// [`WriterError::AbsentField`]. A `{...}` that is not a field name
/// stays literal.
pub fn render_templates(
    values: &Value,
    templates: &BTreeMap<String, String>,
) -> Result<String, WriterError> {
    let map = values.as_object().ok_or(WriterError::NotAnObject)?;
    let mut out = String::new();
    for (attribute, value) in map {
        let template = templates
            .get(attribute)
            .ok_or_else(|| WriterError::MissingTemplate {
                attribute: attribute.clone(),
            })?;
        out.push_str(&render_value(template, value, attribute)?);
    }
    Ok(out)
}

/// [`render_templates`] at the JSON-text boundary: the value map and the
/// template map (`{"attribute": "{field} ..."}`) as JSON text — one
/// decoder behind the C ABI and the wasm export.
pub fn render_templates_json(
    values_json: &str,
    templates_json: &str,
) -> Result<String, WriterError> {
    let values: Value = decode_json(values_json, "values")?;
    let templates: BTreeMap<String, String> = decode_json(templates_json, "templates")?;
    render_templates(&values, &templates)
}

fn decode_json<T: serde::de::DeserializeOwned>(json: &str, name: &str) -> Result<T, WriterError> {
    serde_json::from_str(json)
        .map_err(|error| WriterError::InvalidJson(format!("{name} are not valid JSON: {error}")))
}

fn render_value(template: &str, value: &Value, attribute: &str) -> Result<String, WriterError> {
    match value {
        Value::Null => Ok(String::new()),
        Value::Array(items) => items
            .iter()
            .map(|item| render_item(template, item, attribute))
            .collect(),
        Value::Object(_) => interpolate(template, attribute, |field| value.get(field)),
        scalar => interpolate(template, attribute, |field| scalar_field(field, scalar)),
    }
}

fn render_item(template: &str, item: &Value, attribute: &str) -> Result<String, WriterError> {
    match item {
        Value::Object(_) => interpolate(template, attribute, |field| item.get(field)),
        scalar => interpolate(template, attribute, |field| scalar_field(field, scalar)),
    }
}

/// A scalar's one field: `value`.
fn scalar_field<'a>(field: &str, scalar: &'a Value) -> Option<&'a Value> {
    (field == "value").then_some(scalar)
}

fn interpolate<'a>(
    template: &str,
    attribute: &str,
    lookup: impl Fn(&str) -> Option<&'a Value>,
) -> Result<String, WriterError> {
    let mut out = String::with_capacity(template.len());
    let mut cursor = 0;
    while let Some(open) = template[cursor..].find('{') {
        let start = cursor + open;
        out.push_str(&template[cursor..start]);
        let Some(close) = template[start..].find('}') else {
            out.push_str(&template[start..]);
            return Ok(out);
        };
        let field = &template[start + 1..start + close];
        if is_field_name(field) {
            let value = lookup(field).ok_or_else(|| WriterError::AbsentField {
                attribute: attribute.to_string(),
                field: field.to_string(),
            })?;
            push_scalar(&mut out, value);
            cursor = start + close + 1;
        } else {
            // Not a field: emit the brace and rescan inside it, so
            // `{{field}}` renders `{<value>}` like Ruby's gsub.
            out.push('{');
            cursor = start + 1;
        }
    }
    out.push_str(&template[cursor..]);
    Ok(out)
}

/// Ruby's `\w`: a template field name is an ASCII word.
fn is_field_name(name: &str) -> bool {
    !name.is_empty()
        && name
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || byte == b'_')
}

/// A capture's spelling: text as itself, numbers and booleans as spelled,
/// null empty. A nested container has no spelling and emits nothing (the
/// derive and render paths' rule).
fn push_scalar(out: &mut String, value: &Value) {
    match value {
        Value::String(text) => out.push_str(text),
        Value::Number(number) => out.push_str(&number.to_string()),
        Value::Bool(true) => out.push_str("true"),
        Value::Bool(false) => out.push_str("false"),
        _ => {}
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn templates(pairs: &[(&str, &str)]) -> BTreeMap<String, String> {
        pairs
            .iter()
            .map(|(key, template)| (key.to_string(), template.to_string()))
            .collect()
    }

    #[test]
    fn the_map_order_is_the_output_order() {
        let templates = templates(&[("b", "B<{value}>"), ("a", "A<{value}>")]);
        let values = serde_json::json!({ "b": 1, "a": 2 });
        assert_eq!(render_templates(&values, &templates).unwrap(), "B<1>A<2>");
    }

    #[test]
    fn a_present_null_renders_empty_and_an_absent_field_raises() {
        let templates = templates(&[("greeting", "hi {name}")]);
        let values = serde_json::json!({ "greeting": { "name": null } });
        assert_eq!(
            render_templates(&values, &templates).unwrap(),
            "hi ",
            "a capture that is present but null renders empty"
        );

        let values = serde_json::json!({ "greeting": { "title": "Dr" } });
        assert_eq!(
            render_templates(&values, &templates),
            Err(WriterError::AbsentField {
                attribute: "greeting".to_string(),
                field: "name".to_string()
            })
        );
    }

    #[test]
    fn every_key_needs_a_template_even_a_null_one() {
        let templates = templates(&[("a", "x")]);
        let values = serde_json::json!({ "a": "text", "orphan": null });
        assert_eq!(
            render_templates(&values, &templates),
            Err(WriterError::MissingTemplate {
                attribute: "orphan".to_string()
            })
        );
    }

    #[test]
    fn braces_that_are_not_fields_stay_literal() {
        let templates = templates(&[("t", "{{name}} {} {a-b} {name}")]);
        let values = serde_json::json!({ "t": { "name": "x" } });
        assert_eq!(
            render_templates(&values, &templates).unwrap(),
            "{x} {} {a-b} x"
        );
    }

    #[test]
    fn a_value_map_that_is_not_an_object_is_refused() {
        let templates = templates(&[]);
        assert_eq!(
            render_templates(&serde_json::json!([]), &templates),
            Err(WriterError::NotAnObject)
        );
        assert!(matches!(
            render_templates_json("[] 1", "{}"),
            Err(WriterError::InvalidJson(_))
        ));
        assert!(matches!(
            render_templates_json("{}", r#"{"a": 1}"#),
            Err(WriterError::InvalidJson(_))
        ));
    }
}
