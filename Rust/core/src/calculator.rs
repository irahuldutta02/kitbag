//! Simple arithmetic: + − × ÷ ^ %, brackets, signs and decimals. Bad input gives `None`.

/// How deeply brackets and signs may nest before the input is refused, to protect the stack.
const MAX_DEPTH: usize = 256;

#[uniffi::export]
pub fn calculate(text: String) -> Option<f64> {
    let chars: Vec<char> = text
        .chars()
        .filter(|c| !c.is_whitespace() && *c != ',')
        .map(|c| match c {
            '×' => '*',
            '÷' => '/',
            '−' => '-',
            c => c,
        })
        .collect();
    let mut p = Parser { c: &chars, i: 0, depth: 0 };
    let v = p.expression()?;
    (p.i == chars.len() && v.is_finite()).then_some(v)
}

/// Whole numbers without ".0", others with at most ten decimals, and tiny ones in scientific
/// notation rather than a misleading "0".
#[uniffi::export]
pub fn format_number(v: f64) -> String {
    if v == v.round() {
        return if v.abs() < 1e15 { format!("{}", v as i64) } else { format!("{v}") };
    }
    if v.abs() < 1e-9 {
        // Like C's %.10g: ten significant digits, no trailing zeros, two-digit exponent.
        let s = format!("{v:.9e}");
        let (digits, exp) = s.split_once('e').unwrap_or((&s, "0"));
        let digits = digits.trim_end_matches('0').trim_end_matches('.');
        let exp: i32 = exp.parse().unwrap_or(0);
        return format!("{digits}e{}{:02}", if exp < 0 { '-' } else { '+' }, exp.abs());
    }
    format!("{v:.10}").trim_end_matches('0').trim_end_matches('.').to_string()
}

/// The answer to something typed in the launcher, if it reads as a sum (not just a number or a word).
pub fn answer(query: &str) -> Option<String> {
    let has_digit = query.chars().any(|c| c.is_ascii_digit());
    let operators = ['+', '-', '*', '/', '^', '%', '×', '÷', '−', '('];
    // A leading sign alone ("-5") is a number, not a sum.
    let has_operator = query.trim().chars().skip(1).any(|c| operators.contains(&c));
    if !has_digit || !(has_operator || query.trim_start().starts_with('(')) {
        return None;
    }
    // "18% of 2400"
    calculate(query.to_lowercase().replace("% of ", "% * ")).map(format_number)
}

struct Parser<'a> {
    c: &'a [char],
    i: usize,
    depth: usize,
}

impl Parser<'_> {
    fn peek(&self) -> Option<char> {
        self.c.get(self.i).copied()
    }

    fn eat(&mut self, ch: char) -> bool {
        let hit = self.peek() == Some(ch);
        if hit {
            self.i += 1;
        }
        hit
    }

    fn expression(&mut self) -> Option<f64> {
        let mut v = self.term()?;
        loop {
            if self.eat('+') {
                v += self.term()?;
            } else if self.eat('-') {
                v -= self.term()?;
            } else {
                return Some(v);
            }
        }
    }

    fn term(&mut self) -> Option<f64> {
        let mut v = self.unary()?;
        loop {
            if self.eat('*') {
                v *= self.unary()?;
            } else if self.eat('/') {
                let r = self.unary()?;
                if r == 0.0 {
                    return None;
                }
                v /= r;
            } else {
                return Some(v);
            }
        }
    }

    /// A sign applies after a power is worked out: -2^2 is -4, while 2^-2 is 0.25.
    fn unary(&mut self) -> Option<f64> {
        if self.depth >= MAX_DEPTH {
            return None;
        }
        self.depth += 1;
        let v = if self.eat('-') {
            self.unary().map(|v| -v)
        } else if self.eat('+') {
            self.unary()
        } else {
            self.power()
        };
        self.depth -= 1;
        v
    }

    fn power(&mut self) -> Option<f64> {
        let base = self.postfix()?;
        if self.eat('^') {
            return Some(base.powf(self.unary()?)); // right associative
        }
        Some(base)
    }

    fn postfix(&mut self) -> Option<f64> {
        let mut v = self.primary()?;
        while self.eat('%') {
            v /= 100.0;
        }
        Some(v)
    }

    fn primary(&mut self) -> Option<f64> {
        if self.eat('(') {
            let v = self.expression()?;
            return self.eat(')').then_some(v);
        }
        let start = self.i;
        while self.peek().is_some_and(|c| c.is_ascii_digit() || c == '.') {
            self.i += 1;
        }
        if self.i == start {
            return None;
        }
        // Scientific notation such as 1e-11, which is how very small results are shown.
        if matches!(self.peek(), Some('e' | 'E')) {
            let mut j = self.i + 1;
            if matches!(self.c.get(j), Some('-' | '+')) {
                j += 1;
            }
            if self.c.get(j).is_some_and(char::is_ascii_digit) {
                while self.c.get(j).is_some_and(char::is_ascii_digit) {
                    j += 1;
                }
                self.i = j;
            }
        }
        self.c[start..self.i].iter().collect::<String>().parse().ok()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn eval(s: &str) -> Option<String> {
        calculate(s.into()).map(format_number)
    }

    #[test]
    fn works_out_sums() {
        for (q, a) in [
            ("1+2*3", "7"), ("(1+2)×3", "9"), ("10÷4", "2.5"), ("-2^2", "-4"), ("2^-2", "0.25"),
            ("2^3^2", "512"), ("50%", "0.5"), ("200*10%", "20"), ("1,000 + 1", "1001"),
            ("0.1+0.2", "0.3"), ("1e-11", "1e-11"), ("1/3", "0.3333333333"), (".5+1.", "1.5"),
            ("10^20", "100000000000000000000"), ("−3+5", "2"),
        ] {
            assert_eq!(eval(q).as_deref(), Some(a), "{q}");
        }
    }

    #[test]
    fn refuses_bad_input() {
        for q in ["", "1+", "(1", "1/0", "abc", "1..2", "2(3)", "9^9999"] {
            assert_eq!(eval(q), None, "{q}");
        }
        assert_eq!(calculate("(".repeat(100_000)), None);
        assert_eq!(calculate("-".repeat(100_000) + "1"), None);
    }

    #[test]
    fn launcher_answers_only_sums() {
        assert_eq!(answer("2+2").as_deref(), Some("4"));
        assert_eq!(answer("18% of 2400").as_deref(), Some("432"));
        for q in ["42", "-5", "safari", "c++", "2 fast"] {
            assert_eq!(answer(q), None, "{q}");
        }
    }
}
