//! The tools' JSON schemas.
//!
//! Generated from the parameter and output types (docs/rust-style.md, rule 16), with every nested
//! type written in place: clients differ in how well they resolve `$ref`, so a schema with one
//! would work in some and not others. Each schema is an object at the root, as the 2025-06-18 and
//! 2025-11-25 revisions that clients negotiate require. A test walks every published schema.

use std::sync::Arc;

use rmcp::model::JsonObject;
use schemars::JsonSchema;
use schemars::generate::SchemaSettings;

fn generate<T: JsonSchema>(settings: SchemaSettings) -> Arc<JsonObject> {
    let mut settings = settings;
    settings.inline_subschemas = true;
    let schema = settings.into_generator().into_root_schema_for::<T>();
    let mut object = match serde_json::to_value(schema) {
        Ok(serde_json::Value::Object(object)) => object,
        // A schema is always an object; an empty object is the safe fallback that accepts anything.
        _ => JsonObject::new(),
    };
    // The root's title and description are the Rust type's name and doc, noise to the model.
    object.remove("title");
    object.remove("description");
    object.remove("$schema");
    if object.get("type").is_none() {
        object.insert("type".into(), serde_json::Value::String("object".into()));
    }
    let mut value = serde_json::Value::Object(object);
    drop_number_formats(&mut value);
    match value {
        serde_json::Value::Object(object) => Arc::new(object),
        _ => Arc::new(JsonObject::new()),
    }
}

/// Removes the number formats schemars writes (`uint32`, `int64`, `double`): they come from `OpenAPI`,
/// not JSON Schema, and validators such as Claude Code's warn about each one they don't know.
fn drop_number_formats(value: &mut serde_json::Value) {
    match value {
        serde_json::Value::Object(object) => {
            let number_format = object
                .get("format")
                .and_then(serde_json::Value::as_str)
                .is_some_and(|format| {
                    ["int", "uint", "float", "double"]
                        .iter()
                        .any(|kind| format.starts_with(kind))
                });
            if number_format {
                object.remove("format");
            }
            object.values_mut().for_each(drop_number_formats);
        }
        serde_json::Value::Array(items) => items.iter_mut().for_each(drop_number_formats),
        _ => {}
    }
}

/// The input schema for a tool taking `T`: what `T` accepts.
pub fn input<T: JsonSchema>() -> Arc<JsonObject> {
    generate::<T>(SchemaSettings::draft2020_12())
}

/// The output schema for a tool returning `T`: what `T` writes.
pub fn output<T: JsonSchema>() -> Arc<JsonObject> {
    generate::<T>(SchemaSettings::draft2020_12().for_serialize())
}

/// Every problem in a schema that the server's rules forbid: a `$ref` anywhere, a root that isn't
/// an object, a property without a description. Used by the tests.
pub fn problems(schema: &JsonObject) -> Vec<String> {
    let mut found = Vec::new();
    if schema.get("type").and_then(serde_json::Value::as_str) != Some("object") {
        found.push("the root isn't an object".to_owned());
    }
    walk(&serde_json::Value::Object(schema.clone()), "", &mut found);
    found
}

fn walk(value: &serde_json::Value, path: &str, found: &mut Vec<String>) {
    match value {
        serde_json::Value::Object(object) => {
            for (key, child) in object {
                let here = format!("{path}/{key}");
                if key == "$ref" || key == "$defs" || key == "definitions" {
                    found.push(format!("{here} is a reference"));
                }
                if key == "format"
                    && let Some(format) = child.as_str()
                    && !["date-time", "uri", "email"].contains(&format)
                {
                    found.push(format!(
                        "{here} is a format JSON Schema doesn't define: {format}"
                    ));
                }
                if key == "properties"
                    && let Some(properties) = child.as_object()
                {
                    for (name, property) in properties {
                        let described = property
                            .get("description")
                            .is_some_and(|d| d.as_str().is_some_and(|d| !d.is_empty()));
                        if !described {
                            found.push(format!("{here}/{name} has no description"));
                        }
                    }
                }
                walk(child, &here, found);
            }
        }
        serde_json::Value::Array(items) => {
            for (i, item) in items.iter().enumerate() {
                walk(item, &format!("{path}/{i}"), found);
            }
        }
        _ => {}
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A thing.
    #[derive(JsonSchema, serde::Serialize)]
    struct Outer {
        /// Inner.
        inner: Inner,
        /// A list.
        list: Vec<Inner>,
    }

    /// A nested thing.
    #[derive(JsonSchema, serde::Serialize)]
    struct Inner {
        /// A number.
        n: u32,
        /// Another.
        f: f64,
    }

    #[derive(JsonSchema, serde::Serialize)]
    struct Undocumented {
        n: u32,
    }

    #[test]
    fn nested_types_are_written_in_place() {
        let schema = output::<Outer>();
        assert_eq!(problems(&schema), Vec::<String>::new());
        assert!(schema.get("title").is_none());
        let text = serde_json::to_string(&*schema).unwrap();
        assert!(!text.contains("$ref"), "{text}");
        assert!(
            !text.contains("format"),
            "number formats are dropped: {text}"
        );
        assert!(
            text.contains("\"minimum\":0"),
            "a u32 keeps its minimum: {text}"
        );
    }

    #[test]
    fn problems_are_found() {
        let schema = input::<Undocumented>();
        assert_eq!(problems(&schema), ["/properties/n has no description"]);
        let mut with_ref = JsonObject::new();
        with_ref.insert("type".into(), "object".into());
        with_ref.insert(
            "properties".into(),
            serde_json::json!({"a": {"$ref": "#/$defs/A", "description": "a"}}),
        );
        assert_eq!(problems(&with_ref), ["/properties/a/$ref is a reference"]);
    }
}
