//! RFC 8785 (the JSON Canonicalization Scheme) and the canonical gate
//! over it: `sha256(JCS(value tree))`, the identity every runtime
//! reproduces for the same parse (issue #906, leg 2 — the engine half of
//! the gate lutaml/lutaml#1577 pins).
//!
//! The artifact checksum's canonicalizer ([`super::canonical_json`]) is a
//! different contract: it reproduces the compiler's byte-exact payload,
//! floats spelled the Ruby JSON gem's way. This one is the cross-runtime
//! identity, so it follows the RFC exactly — object keys sorted by UTF-16
//! code unit (which is NOT UTF-8 byte order: U+E000..U+FFFF sort after
//! U+10000+ under UTF-16 and before it under UTF-8), no whitespace, and
//! floats in ECMAScript's `Number.prototype.toString` spelling (§3.2.2.3).
//!
//! ```
//! use parsanol::parg::canonical::{canonical_json, canonical_sha256};
//!
//! let value = serde_json::json!({"b": 1, "a": [true, null, "x"]});
//! assert_eq!(canonical_json(&value).unwrap(), r#"{"a":[true,null,"x"],"b":1}"#);
//! assert_eq!(
//!     canonical_sha256(&value).unwrap(),
//!     "54a65415ad370228851a1da4b31b6fd42dc58b19a50d35cae759325f7388ce64"
//! );
//! ```

use std::fmt;
use std::fmt::Write as _;

use serde_json::Value;
use sha2::{Digest, Sha256};

use super::write_canonical_string;

/// A value the canonical form cannot express.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum CanonicalError {
    /// A float with no canonical spelling: NaN and the two infinities
    /// are outside JSON's number range (RFC 8785 §3.2.2.3).
    NonFiniteNumber,
}

impl fmt::Display for CanonicalError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            CanonicalError::NonFiniteNumber => {
                write!(f, "a non-finite float has no canonical JSON spelling")
            }
        }
    }
}

impl std::error::Error for CanonicalError {}

/// The RFC 8785 canonical JSON of a value tree: object keys sorted by
/// UTF-16 code unit at every depth, no insignificant whitespace, strings
/// minimally escaped, integers exact and floats in ECMAScript's
/// `Number.prototype.toString` spelling (`-0.0` canonicalizes to `0`).
pub fn canonical_json(value: &Value) -> Result<String, CanonicalError> {
    let mut out = String::new();
    write_value(value, &mut out)?;
    Ok(out)
}

/// The lowercase hex sha256 of [`canonical_json`]: the canonical gate a
/// runtime checks its own value map against.
pub fn canonical_sha256(value: &Value) -> Result<String, CanonicalError> {
    let json = canonical_json(value)?;
    let digest = Sha256::digest(json.as_bytes());
    let mut hex = String::with_capacity(digest.len() * 2);
    for byte in digest {
        write!(hex, "{byte:02x}").expect("writing to a String cannot fail");
    }
    Ok(hex)
}

fn write_value(value: &Value, out: &mut String) -> Result<(), CanonicalError> {
    match value {
        Value::Null => out.push_str("null"),
        Value::Bool(true) => out.push_str("true"),
        Value::Bool(false) => out.push_str("false"),
        Value::Number(number) => {
            if number.is_f64() {
                out.push_str(&es6_number(number.as_f64().unwrap())?);
            } else {
                out.push_str(&number.to_string());
            }
        }
        Value::String(text) => write_canonical_string(text, out),
        Value::Array(items) => {
            out.push('[');
            for (index, item) in items.iter().enumerate() {
                if index > 0 {
                    out.push(',');
                }
                write_value(item, out)?;
            }
            out.push(']');
        }
        Value::Object(map) => {
            // Sorted explicitly: the map's own order is the feature set's
            // (preserve_order keeps insertion order), never the RFC's.
            let mut keys: Vec<&str> = map.keys().map(String::as_str).collect();
            keys.sort_by(|a, b| a.encode_utf16().cmp(b.encode_utf16()));
            out.push('{');
            for (index, key) in keys.iter().enumerate() {
                if index > 0 {
                    out.push(',');
                }
                write_canonical_string(key, out);
                out.push(':');
                write_value(&map[*key], out)?;
            }
            out.push('}');
        }
    }
    Ok(())
}

/// ECMAScript's `Number.prototype.toString` spelling of a finite float:
/// the shortest round-trip digits (Rust's `{:e}` already emits exactly
/// those) placed by the ES6 fixed/exponential rules, which is what RFC
/// 8785 §3.2.2.3 names as the canonical number serialization.
fn es6_number(value: f64) -> Result<String, CanonicalError> {
    if !value.is_finite() {
        return Err(CanonicalError::NonFiniteNumber);
    }
    if value == 0.0 {
        // Covers -0.0: ES6 spells it "0" and the RFC pins that.
        return Ok("0".to_string());
    }
    let spelled = format!("{:e}", value.abs());
    let (spelled_digits, exponent) = spelled
        .split_once('e')
        .expect("`{:e}` always carries an exponent");
    let digits: String = spelled_digits.chars().filter(|c| *c != '.').collect();
    let width = digits.len() as i32;
    // ES6's n of `digits × 10^(n - width)`.
    let point = exponent
        .parse::<i32>()
        .expect("the `{:e}` exponent is a decimal integer")
        + 1;
    let body = if width <= point && point <= 21 {
        let zeros = "0".repeat((point - width) as usize);
        format!("{digits}{zeros}")
    } else if point > 0 && point <= 21 {
        format!(
            "{}.{}",
            &digits[..point as usize],
            &digits[point as usize..]
        )
    } else if point > -6 && point <= 0 {
        let zeros = "0".repeat((-point) as usize);
        format!("0.{zeros}{digits}")
    } else {
        let exponent = point - 1;
        let sign = if exponent < 0 { '-' } else { '+' };
        let head = if width == 1 {
            digits.as_str().to_string()
        } else {
            format!("{}.{}", &digits[..1], &digits[1..])
        };
        format!("{head}e{sign}{}", exponent.abs())
    };
    Ok(if value < 0.0 {
        format!("-{body}")
    } else {
        body
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    /// RFC 8785 §3.2.2.3 and the ES6 `Number::toString` boundaries. The
    /// 333333333.33333329 literal keeps the RFC's own digits — it is the
    /// vector that proves the shortest round-trip spelling.
    #[test]
    #[allow(clippy::excessive_precision)]
    fn floats_take_the_ecmascript_spelling() {
        for (value, want) in [
            (100.0, "100"),
            (-0.0, "0"),
            (1.0, "1"),
            (4.5, "4.5"),
            (0.002, "0.002"),
            (1e-7, "1e-7"),
            (1e-6, "0.000001"),
            (0.000001, "0.000001"),
            (1e20, "100000000000000000000"),
            (1e21, "1e+21"),
            (1e30, "1e+30"),
            (1e-27, "1e-27"),
            (333333333.33333329, "333333333.3333333"),
            (-1.5e300, "-1.5e+300"),
            (5e-324, "5e-324"),
        ] {
            assert_eq!(es6_number(value).unwrap(), want, "{value}");
        }
    }

    #[test]
    fn non_finite_floats_are_refused() {
        assert_eq!(es6_number(f64::NAN), Err(CanonicalError::NonFiniteNumber));
        assert_eq!(
            es6_number(f64::INFINITY),
            Err(CanonicalError::NonFiniteNumber)
        );
        assert_eq!(
            es6_number(f64::NEG_INFINITY),
            Err(CanonicalError::NonFiniteNumber)
        );
    }

    #[test]
    fn keys_sort_by_utf16_code_unit() {
        // U+10000 leads with the 0xD800 surrogate, so it sorts BEFORE
        // U+E000 under UTF-16 code units and after it under UTF-8 bytes.
        let value = serde_json::json!({ "\u{E000}": 2, "\u{10000}": 1 });
        assert_eq!(
            canonical_json(&value).unwrap(),
            "{\"\u{10000}\":1,\"\u{E000}\":2}"
        );
    }
}
