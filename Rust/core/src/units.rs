//! "10 km in miles", typed in the launcher.

use crate::calculator::{calculate, format_number};

/// (names, factor to the group's base unit). Temperatures are handled on their own.
const GROUPS: &[&[(&[&str], f64)]] = &[
    &[
        (&["m", "meter", "meters", "metre", "metres"], 1.0),
        (&["km", "kilometer", "kilometers", "kilometre", "kilometres"], 1000.0),
        (&["cm", "centimeter", "centimeters", "centimetre", "centimetres"], 0.01),
        (&["mm", "millimeter", "millimeters", "millimetre", "millimetres"], 0.001),
        (&["mi", "mile", "miles"], 1609.344),
        (&["yd", "yard", "yards"], 0.9144),
        (&["ft", "foot", "feet"], 0.3048),
        (&["in", "inch", "inches"], 0.0254),
    ],
    &[
        (&["g", "gram", "grams"], 1.0),
        (&["kg", "kilogram", "kilograms", "kilo", "kilos"], 1000.0),
        (&["mg", "milligram", "milligrams"], 0.001),
        (&["t", "tonne", "tonnes"], 1_000_000.0),
        (&["lb", "lbs", "pound", "pounds"], 453.592_37),
        (&["oz", "ounce", "ounces"], 28.349_523_125),
    ],
    &[
        (&["l", "liter", "liters", "litre", "litres"], 1.0),
        (&["ml", "milliliter", "milliliters", "millilitre", "millilitres"], 0.001),
        (&["gal", "gallon", "gallons"], 3.785_411_784),
        (&["cup", "cups"], 0.236_588_236_5),
    ],
    &[
        (&["b", "byte", "bytes"], 1.0),
        (&["kb"], 1e3),
        (&["mb"], 1e6),
        (&["gb"], 1e9),
        (&["tb"], 1e12),
        (&["kib"], 1024.0),
        (&["mib"], 1_048_576.0),
        (&["gib"], 1_073_741_824.0),
        (&["tib"], 1_099_511_627_776.0),
    ],
    &[
        (&["s", "sec", "second", "seconds"], 1.0),
        (&["ms", "millisecond", "milliseconds"], 0.001),
        (&["min", "minute", "minutes"], 60.0),
        (&["h", "hr", "hour", "hours"], 3600.0),
        (&["day", "days"], 86_400.0),
        (&["week", "weeks"], 604_800.0),
    ],
    &[
        (&["km/h", "kmh", "kph"], 1.0),
        (&["mph"], 1.609_344),
        (&["m/s"], 3.6),
    ],
];

pub fn convert(query: &str) -> Option<String> {
    let q = query.trim().to_lowercase();
    // The last " in " or " to ", so "5 in to cm" reads inches.
    let (left, to) = [" to ", " in ", " as "]
        .iter()
        .filter_map(|w| q.rfind(w).map(|i| (i, w.len())))
        .max()
        .map(|(i, n)| (q[..i].trim(), q[i + n..].trim()))?;
    let split = left.rfind(|c: char| c.is_ascii_digit() || c == ')' || c == '.')? + 1;
    let amount = calculate(left[..split].to_string())?;
    let from = left[split..].trim();
    let value = match (temperature(from), temperature(to)) {
        (Some(a), Some(b)) => {
            let celsius = match a {
                'c' => amount,
                'f' => (amount - 32.0) / 1.8,
                _ => amount - 273.15,
            };
            match b {
                'c' => celsius,
                'f' => celsius * 1.8 + 32.0,
                _ => celsius + 273.15,
            }
        }
        _ => GROUPS.iter().find_map(|g| {
            let factor = |name: &str| g.iter().find(|(names, _)| names.contains(&name)).map(|u| u.1);
            Some(amount * factor(from)? / factor(to)?)
        })?,
    };
    // Six significant-looking decimals are plenty for a conversion.
    let rounded = if value.abs() >= 0.001 { (value * 1e6).round() / 1e6 } else { value };
    Some(format!("{} {to}", format_number(rounded)))
}

fn temperature(unit: &str) -> Option<char> {
    match unit.trim_start_matches('°') {
        "c" | "celsius" => Some('c'),
        "f" | "fahrenheit" => Some('f'),
        "k" | "kelvin" => Some('k'),
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::convert;

    #[test]
    fn converts() {
        for (q, a) in [
            ("10 km in miles", "6.213712 miles"), ("5 in to cm", "12.7 cm"), ("100f to c", "37.777778 c"),
            ("0 C in F", "32 f"), ("2*3 kg to lb", "13.227736 lb"), ("1 GiB in MB", "1073.741824 mb"),
            ("90 min to hours", "1.5 hours"), ("-40 °f to °c", "-40 °c"),
        ] {
            assert_eq!(convert(q).as_deref(), Some(a), "{q}");
        }
        for q in ["10 km in kg", "log in to github", "in to", "5 to 6", "x km in m", ""] {
            assert_eq!(convert(q), None, "{q}");
        }
    }
}
