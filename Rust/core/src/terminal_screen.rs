//! The text of a terminal: a grid of cells with the output that has scrolled off above it, driven by
//! the bytes a program prints. It understands the usual escape sequences (colours, moving the cursor,
//! erasing, scrolling regions, the alternate screen), which covers scripts, prompts, progress bars
//! and most command-line tools.

use std::collections::VecDeque;

/// How many lines of earlier output are kept to scroll back to.
const HISTORY: usize = 30_000;

pub const BOLD: u8 = 1;
pub const DIM: u8 = 2;
pub const ITALIC: u8 = 4;
pub const UNDERLINE: u8 = 8;
pub const INVERSE: u8 = 16;
pub const STRIKE: u8 = 32;
pub const HIDDEN: u8 = 64;
/// On the last cell of a row whose text goes on in the next one.
pub const WRAPPED: u8 = 128;

/// None for the terminal's own colour, else 0xRRGGBB.
type Color = Option<Rgb>;

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Rgb(u8, u8, u8);

impl Rgb {
    pub fn number(self) -> u32 {
        u32::from_be_bytes([0, self.0, self.1, self.2])
    }

    /// One of the 256 numbered colours.
    fn indexed(i: u8) -> Self {
        const NAMED: [Rgb; 16] = [
            Rgb(0, 0, 0), Rgb(205, 49, 49), Rgb(13, 188, 121), Rgb(229, 229, 16),
            Rgb(36, 114, 200), Rgb(188, 63, 188), Rgb(17, 168, 205), Rgb(204, 204, 204),
            Rgb(102, 102, 102), Rgb(241, 76, 76), Rgb(35, 209, 139), Rgb(245, 245, 67),
            Rgb(59, 142, 234), Rgb(214, 112, 214), Rgb(41, 184, 219), Rgb(255, 255, 255),
        ];
        let level = |v: u8| if v == 0 { 0 } else { 55 + v * 40 };
        match i {
            0..16 => NAMED[usize::from(i)],
            16..232 => Self(level((i - 16) / 36), level((i - 16) / 6 % 6), level((i - 16) % 6)),
            232.. => { let v = 8 + (i - 232) * 10; Self(v, v, v) }
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Cell {
    pub char: char,
    pub fg: Color,
    pub bg: Color,
    pub flags: u8,
    /// The right half of a double-width character, which is drawn with the cell before it.
    pub spacer: bool,
}

impl Default for Cell {
    fn default() -> Self {
        Self { char: ' ', fg: None, bg: None, flags: 0, spacer: false }
    }
}

type Line = Vec<Cell>;

#[derive(Default)]
enum State {
    #[default]
    Ground,
    Escape,
    Csi,
    Osc,
    OscEscape,
    Skip,
}

pub struct Screen {
    pub cols: usize,
    pub rows: usize,
    pub lines: Vec<Line>,
    pub history: VecDeque<Line>,
    /// Lines that moved into the history; lets a view that is scrolled back stay put.
    pub pushed: usize,
    pub x: usize,
    pub y: usize,
    pub cursor_visible: bool,
    pub application_keys: bool,
    pub bracketed_paste: bool,
    pub alternate: bool,
    /// What the program asked the terminal to answer (where the cursor is and the like).
    pub replies: Vec<u8>,

    wrap_pending: bool,
    auto_wrap: bool,
    pen: Cell,
    top: usize,
    bottom: usize,
    saved: Option<(usize, usize, Cell)>,
    main: Option<(Vec<Line>, usize, usize)>,
    state: State,
    params: Vec<usize>,
    current: Option<usize>,
    marker: u8,
    utf8: Vec<u8>,
    utf8_needed: usize,
}

impl Screen {
    pub fn new(cols: usize, rows: usize) -> Self {
        let (cols, rows) = (cols.max(2), rows.max(1));
        Self {
            cols, rows, lines: vec![vec![Cell::default(); cols]; rows], history: VecDeque::new(), pushed: 0,
            x: 0, y: 0, cursor_visible: true, application_keys: false, bracketed_paste: false, alternate: false,
            replies: vec![], wrap_pending: false, auto_wrap: true, pen: Cell::default(), top: 0, bottom: rows - 1,
            saved: None, main: None, state: State::Ground, params: vec![], current: None, marker: 0, utf8: vec![],
            utf8_needed: 0,
        }
    }

    // Reading

    pub fn total(&self) -> usize {
        self.history.len() + self.rows
    }

    /// A line by its place in the history followed by the screen.
    pub fn line(&self, i: usize) -> Option<&Line> {
        self.history.get(i).or_else(|| self.lines.get(i.checked_sub(self.history.len())?))
    }

    /// Everything printed so far.
    pub fn text(&self) -> String {
        let blank = |l: &&[Cell]| l.iter().all(|c| c.char == ' ');
        let mut all: Vec<&[Cell]> = self.history.iter().chain(&self.lines).map(Vec::as_slice).collect();
        while all.last().is_some_and(blank) {
            all.pop();
        }
        join(&all)
    }

    // Size

    pub fn resize(&mut self, cols: usize, rows: usize) {
        let (cols, rows) = (cols.max(2), rows.max(1));
        if (cols, rows) == (self.cols, self.rows) {
            return;
        }
        self.lines.iter_mut().for_each(|l| fit(l, cols));
        while self.lines.len() > rows {
            // Lines that no longer fit move up into the history (not on the alternate screen).
            if self.y > rows - 1 {
                let line = self.lines.remove(0);
                if !self.alternate {
                    self.remember(line);
                }
                self.y -= 1;
            } else {
                self.lines.pop();
            }
        }
        while self.lines.len() < rows {
            match if self.alternate { None } else { self.history.pop_back() } {
                Some(mut line) => {
                    fit(&mut line, cols);
                    self.lines.insert(0, line);
                    self.y += 1;
                }
                None => self.lines.push(vec![Cell::default(); cols]),
            }
        }
        (self.cols, self.rows, self.top, self.bottom) = (cols, rows, 0, rows - 1);
        self.place(self.y, self.x);
    }

    // Feeding

    pub fn feed(&mut self, bytes: &[u8]) {
        bytes.iter().for_each(|b| self.step(*b));
    }

    fn step(&mut self, b: u8) {
        match self.state {
            State::Ground => self.ground(b),
            State::Escape => self.escape(b),
            State::Csi => self.csi(b),
            State::Osc => match b {
                0x07 => self.state = State::Ground,
                0x1B => self.state = State::OscEscape,
                _ => {}
            },
            State::OscEscape => self.state = if b == b'\\' { State::Ground } else { State::Osc },
            State::Skip => self.state = State::Ground,
        }
    }

    fn ground(&mut self, b: u8) {
        if self.utf8_needed > 0 {
            if b & 0xC0 == 0x80 {
                self.utf8.push(b);
                self.utf8_needed -= 1;
                if self.utf8_needed == 0
                    && let Some(c) = std::str::from_utf8(&self.utf8).ok().and_then(|s| s.chars().next())
                {
                    self.put(c);
                }
                return;
            }
            self.utf8_needed = 0;
        }
        match b {
            0x1B => self.state = State::Escape,
            b'\r' => self.column(0),
            0x0A..=0x0C => self.line_feed(),
            0x08 => self.column(self.x.saturating_sub(1)),
            b'\t' => self.column((self.x / 8 + 1) * 8),
            0x20..0x7F => self.put(b.into()),
            0xC0..0xF8 => {
                self.utf8 = vec![b];
                self.utf8_needed = match b { 0xC0..0xE0 => 1, 0xE0..0xF0 => 2, _ => 3 };
            }
            _ => {}
        }
    }

    fn escape(&mut self, b: u8) {
        self.state = State::Ground;
        match b {
            b'[' => {
                self.state = State::Csi;
                self.params.clear();
                (self.current, self.marker) = (None, 0);
            }
            b']' => self.state = State::Osc,
            b'(' | b')' | b'*' | b'+' | b'#' => self.state = State::Skip,
            b'7' => self.save(),
            b'8' => {
                if let Some((.., pen)) = self.saved {
                    self.pen = pen;
                }
                self.restore();
            }
            b'M' if self.y == self.top => self.scroll_down(),
            b'M' => self.y = self.y.saturating_sub(1),
            b'D' => self.line_feed(),
            b'E' => { self.x = 0; self.line_feed() }
            b'c' => self.reset(),
            _ => {}
        }
    }

    fn csi(&mut self, b: u8) {
        match b {
            b'0'..=b'9' => self.current = Some((self.current.unwrap_or(0) * 10 + usize::from(b - b'0')).min(100_000)),
            b';' | b':' => {
                let n = self.current.take().unwrap_or(0);
                if self.params.len() < 64 {
                    self.params.push(n);
                }
            }
            b'?' | b'>' | b'<' | b'=' => self.marker = b,
            0x40..=0x7E => {
                if self.current.is_some() || !self.params.is_empty() {
                    self.params.push(self.current.unwrap_or(0));
                }
                self.state = State::Ground;
                self.command(b);
            }
            0x1B => self.state = State::Escape,
            _ => {}
        }
    }

    /// A parameter that is at least 1.
    fn p(&self, i: usize) -> usize {
        self.params.get(i).copied().unwrap_or(0).max(1)
    }

    fn command(&mut self, last: u8) {
        let first = self.params.first().copied().unwrap_or(0);
        match self.marker {
            0 => {}
            b'?' => {
                if matches!(last, b'h' | b'l') {
                    for n in self.params.clone() {
                        self.mode(n, last == b'h');
                    }
                }
                return;
            }
            _ => {
                if last == b'c' {
                    self.replies.extend(b"\x1b[>0;0;0c");
                }
                return;
            }
        }
        let (n, x, y) = (self.p(0), self.x, self.y);
        match last {
            b'A' => self.place(y.saturating_sub(n), x),
            b'B' | b'e' => self.place(y + n, x),
            b'C' | b'a' => self.place(y, x + n),
            b'D' => self.place(y, x.saturating_sub(n)),
            b'E' => self.place(y + n, 0),
            b'F' => self.place(y.saturating_sub(n), 0),
            b'G' | b'`' => self.column(n - 1),
            b'H' | b'f' => self.place(n - 1, self.p(1) - 1),
            b'd' => self.place(n - 1, x),
            b'J' => self.erase_display(first),
            b'K' => self.erase_line(first),
            b'L' | b'M' => {
                if (self.top..=self.bottom).contains(&y) {
                    let (from, to) = if last == b'L' { (self.bottom, y) } else { (y, self.bottom) };
                    for _ in 0..n.min(self.bottom - y + 1) {
                        self.lines.remove(from);
                        self.lines.insert(to, self.blank_line());
                    }
                }
            }
            b'@' => {
                let (n, blank) = (n.min(self.cols - x), self.blank());
                let line = &mut self.lines[y];
                line.truncate(line.len() - n);
                line.splice(x..x, std::iter::repeat_n(blank, n));
            }
            b'P' => {
                let (n, blank) = (n.min(self.cols - x), self.blank());
                let line = &mut self.lines[y];
                line.drain(x..x + n);
                line.extend(std::iter::repeat_n(blank, n));
            }
            b'X' => self.erase(x, x + n),
            b'S' => (0..n.min(self.rows)).for_each(|_| self.scroll_up()),
            b'T' => (0..n.min(self.rows)).for_each(|_| self.scroll_down()),
            b'm' => self.style(),
            b'r' => {
                let (top, bottom) = (n - 1, self.params.get(1).copied().filter(|b| *b > 0).unwrap_or(self.rows) - 1);
                let fits = bottom < self.rows && top < bottom;
                (self.top, self.bottom) = if fits { (top, bottom) } else { (0, self.rows - 1) };
                self.place(0, 0);
            }
            b's' => self.save(),
            b'u' => self.restore(),
            b'n' if first == 6 => self.replies.extend(format!("\x1b[{};{}R", y + 1, x + 1).bytes()),
            b'n' if first == 5 => self.replies.extend(b"\x1b[0n"),
            b'c' => self.replies.extend(b"\x1b[?1;2c"),
            _ => {}
        }
    }

    fn mode(&mut self, n: usize, on: bool) {
        match n {
            1 => self.application_keys = on,
            7 => self.auto_wrap = on,
            25 => self.cursor_visible = on,
            2004 => self.bracketed_paste = on,
            47 | 1047 | 1049 => self.set_alternate(on),
            _ => {}
        }
    }

    fn set_alternate(&mut self, on: bool) {
        if on == self.alternate {
            return;
        }
        self.alternate = on;
        if on {
            let empty = vec![vec![Cell::default(); self.cols]; self.rows];
            self.main = Some((std::mem::replace(&mut self.lines, empty), self.x, self.y));
        } else if let Some((lines, x, y)) = self.main.take() {
            self.lines = lines;
            self.lines.iter_mut().for_each(|l| fit(l, self.cols));
            self.lines.resize(self.rows, vec![Cell::default(); self.cols]);
            (self.x, self.y) = (x, y);
        }
        (self.top, self.bottom) = (0, self.rows - 1);
        self.place(self.y, self.x);
    }

    fn style(&mut self) {
        if self.params.is_empty() {
            self.params.push(0);
        }
        let mut params = std::mem::take(&mut self.params).into_iter();
        let pen = &mut self.pen;
        let set = |flags: &mut u8, bits: u8, on: bool| if on { *flags |= bits } else { *flags &= !bits };
        while let Some(n) = params.next() {
            match n {
                0 => *pen = Cell::default(),
                1 => set(&mut pen.flags, BOLD, true),
                2 => set(&mut pen.flags, DIM, true),
                3 => set(&mut pen.flags, ITALIC, true),
                4 => set(&mut pen.flags, UNDERLINE, true),
                7 => set(&mut pen.flags, INVERSE, true),
                8 => set(&mut pen.flags, HIDDEN, true),
                9 => set(&mut pen.flags, STRIKE, true),
                22 => set(&mut pen.flags, BOLD | DIM, false),
                23 => set(&mut pen.flags, ITALIC, false),
                24 => set(&mut pen.flags, UNDERLINE, false),
                27 => set(&mut pen.flags, INVERSE, false),
                28 => set(&mut pen.flags, HIDDEN, false),
                29 => set(&mut pen.flags, STRIKE, false),
                30..=37 => pen.fg = Some(Rgb::indexed(n as u8 - 30)),
                39 => pen.fg = None,
                40..=47 => pen.bg = Some(Rgb::indexed(n as u8 - 40)),
                49 => pen.bg = None,
                90..=97 => pen.fg = Some(Rgb::indexed(n as u8 - 90 + 8)),
                100..=107 => pen.bg = Some(Rgb::indexed(n as u8 - 100 + 8)),
                38 | 48 => {
                    let mut byte = || params.next().map(|v| v.min(255) as u8);
                    let color = match byte() {
                        Some(5) => byte().map(Rgb::indexed),
                        Some(2) => (|| Some(Rgb(byte()?, byte()?, byte()?)))(),
                        _ => None,
                    };
                    if color.is_some() {
                        *(if n == 38 { &mut pen.fg } else { &mut pen.bg }) = color;
                    }
                }
                _ => {}
            }
        }
    }

    // Editing

    fn blank(&self) -> Cell {
        Cell { bg: self.pen.bg, ..Cell::default() }
    }

    fn blank_line(&self) -> Line {
        vec![self.blank(); self.cols]
    }

    fn remember(&mut self, mut line: Line) {
        // Blank space at the end costs memory for nothing.
        while line.last() == Some(&Cell::default()) {
            line.pop();
        }
        line.shrink_to_fit();
        self.history.push_back(line);
        if self.history.len() > HISTORY {
            self.history.pop_front();
        }
        self.pushed += 1;
    }

    /// Before a cell is overwritten: if it is half of a wide character, blanks the other half.
    fn unpair(&mut self, x: usize) {
        let line = &mut self.lines[self.y];
        if line[x].spacer {
            line[x].spacer = false;
            if x > 0 {
                line[x - 1].char = ' ';
            }
        } else if let Some(next) = line.get_mut(x + 1) {
            next.spacer = false;
        }
    }

    fn put(&mut self, c: char) {
        let wide = match width(c) {
            0 => return, // combining marks: the character they belong to is already drawn
            w => w == 2,
        };
        if self.auto_wrap && (self.wrap_pending || wide && self.x == self.cols - 1) {
            self.lines[self.y][self.cols - 1].flags |= WRAPPED;
            self.x = 0;
            self.line_feed();
        } else if wide && self.x == self.cols - 1 {
            return;
        }
        self.wrap_pending = false;
        let x = self.x;
        self.unpair(x);
        self.lines[self.y][x] = Cell { char: c, ..self.pen };
        if wide {
            self.unpair(x + 1);
            self.lines[self.y][x + 1] = Cell { char: ' ', spacer: true, ..self.pen };
        }
        self.x += if wide { 2 } else { 1 };
        if self.x >= self.cols {
            self.x = self.cols - 1;
            self.wrap_pending = true;
        }
    }

    fn line_feed(&mut self) {
        if self.y == self.bottom {
            self.scroll_up();
        } else if self.y < self.rows - 1 {
            self.y += 1;
        }
        self.wrap_pending = false;
    }

    fn scroll_up(&mut self) {
        let line = self.lines.remove(self.top);
        if self.top == 0 && !self.alternate && self.bottom == self.rows - 1 {
            self.remember(line);
        }
        self.lines.insert(self.bottom, self.blank_line());
    }

    fn scroll_down(&mut self) {
        self.lines.remove(self.bottom);
        self.lines.insert(self.top, self.blank_line());
    }

    fn place(&mut self, row: usize, col: usize) {
        (self.y, self.x) = (row.min(self.rows - 1), col.min(self.cols - 1));
        self.wrap_pending = false;
    }

    fn column(&mut self, col: usize) {
        self.place(self.y, col);
    }

    fn save(&mut self) {
        self.saved = Some((self.x, self.y, self.pen));
    }

    fn restore(&mut self) {
        if let Some((x, y, _)) = self.saved {
            self.place(y, x);
        }
    }

    fn erase(&mut self, from: usize, to: usize) {
        let blank = self.blank();
        self.lines[self.y][from..to.min(self.cols)].fill(blank);
    }

    fn erase_line(&mut self, what: usize) {
        match what {
            0 => self.erase(self.x, self.cols),
            1 => self.erase(0, self.x + 1),
            2 => self.lines[self.y] = self.blank_line(),
            _ => {}
        }
    }

    fn erase_display(&mut self, what: usize) {
        let rows = match what {
            0 => self.y + 1..self.rows,
            1 => 0..self.y,
            2 => 0..self.rows,
            3 => return self.history.clear(),
            _ => return,
        };
        for y in rows {
            self.lines[y] = self.blank_line();
        }
        if what < 2 {
            self.erase_line(what);
        }
    }

    fn reset(&mut self) {
        self.set_alternate(false);
        self.pen = Cell::default();
        (self.top, self.bottom) = (0, self.rows - 1);
        (self.auto_wrap, self.cursor_visible) = (true, true);
        (self.application_keys, self.bracketed_paste) = (false, false);
        self.lines = vec![self.blank_line(); self.rows];
        self.place(0, 0);
    }
}

/// A line is never cut when the window gets narrower: what is past the edge is kept (and not drawn),
/// so making the window wide again loses no text.
fn fit(line: &mut Line, width: usize) {
    if line.len() < width {
        line.resize(width, Cell::default());
    }
}

pub fn is_wrapped(line: &[Cell]) -> bool {
    line.iter().any(|c| c.flags & WRAPPED != 0)
}

/// Rows as text. One that was wrapped is joined to the next, so a long line copies as one line.
pub fn join(rows: &[&[Cell]]) -> String {
    let mut out = String::new();
    for (i, row) in rows.iter().enumerate() {
        let text: String = row.iter().filter(|c| !c.spacer).map(|c| c.char).collect();
        if is_wrapped(row) {
            out += &text;
        } else {
            out += text.trim_end_matches(' ');
            if i + 1 < rows.len() {
                out.push('\n');
            }
        }
    }
    out
}

pub fn width(c: char) -> usize {
    match c as u32 {
        0x300..=0x36F | 0x200B | 0x200D | 0xFE00..=0xFE0F => 0,
        0x1100..=0x115F | 0x2E80..=0xA4CF | 0xAC00..=0xD7A3 | 0xF900..=0xFAFF | 0xFE30..=0xFE6F | 0xFF00..=0xFF60
        | 0xFFE0..=0xFFE6 | 0x1F300..=0x1F64F | 0x1F680..=0x1F6FF | 0x1F900..=0x1F9FF | 0x20000..=0x3FFFD => 2,
        _ => 1,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn screen(cols: usize, rows: usize, text: &str) -> Screen {
        let mut s = Screen::new(cols, rows);
        s.feed(text.as_bytes());
        s
    }

    fn row(s: &Screen, y: usize) -> String {
        join(&[&s.lines[y]])
    }

    #[test]
    fn prints_wraps_and_scrolls() {
        let s = screen(5, 2, "one\r\nabcdefg\r\nend");
        assert_eq!(s.text(), "one\nabcdefg\nend");
        assert_eq!((s.history.len(), s.pushed, s.x, s.y), (2, 2, 3, 1));
        let s = screen(6, 2, "日本語é\x1b[1;1Hx");
        assert_eq!(row(&s, 0), "x 本語");
        assert_eq!(row(&s, 1), "é");
        let mut s = Screen::new(10, 2);
        "👍!".bytes().for_each(|b| s.feed(&[b])); // a byte at a time
        assert_eq!((s.text().as_str(), s.x), ("👍!", 3));
        s.feed(b"\xff\xe2A"); // damaged bytes
        assert_eq!(s.text(), "👍!A");
    }

    #[test]
    fn progress_bars_and_editing() {
        assert_eq!(screen(20, 2, "10%\r50%\r100%\x1b[K").text(), "100%");
        assert_eq!(screen(20, 2, "abcdef\x1b[3D\x1b[K").text(), "abc");
        assert_eq!(screen(20, 2, "abcdef\x1b[1;2H\x1b[2P\x1b[1@").text(), "a def");
        assert_eq!(screen(20, 3, "a\r\nb\r\nc\x1b[2;1H\x1b[L").text(), "a\n\nb");
        assert_eq!(screen(20, 3, "a\r\nb\r\nc\x1b[1;1H\x1b[M").text(), "b\nc");
        assert_eq!(screen(20, 3, "a\r\nb\x1b[2J\x1b[Hnew").text(), "new");
        // Only the region between the two lines scrolls, and that isn't history.
        let s = screen(5, 3, "top\x1b[2;3r\x1b[3;1Hx\r\ny\r\nz");
        assert_eq!((s.text().as_str(), s.history.len()), ("top\ny\nz", 0));
    }

    #[test]
    fn colours() {
        let s = screen(20, 1, "\x1b[1;31ma\x1b[38;5;196mb\x1b[48;2;1;2;3mc\x1b[0md\x1b[97;7me");
        let l = &s.lines[0];
        assert_eq!((l[0].fg, l[0].flags), (Some(Rgb(205, 49, 49)), BOLD));
        assert_eq!((l[1].fg, l[2].bg.map(Rgb::number)), (Some(Rgb(255, 0, 0)), Some(0x010203)));
        assert_eq!((l[3], l[4].flags), (Cell { char: 'd', ..Cell::default() }, INVERSE));
        assert_eq!(Rgb::indexed(255), Rgb(238, 238, 238));
    }

    #[test]
    fn full_screen_programs_and_answers() {
        let mut s = screen(10, 2, "shell\x1b[?1049h\x1b[?1h\x1b[Hvim\x1b[6n\x1b[c");
        assert!(s.alternate && s.application_keys);
        assert_eq!(s.replies, b"\x1b[1;4R\x1b[?1;2c");
        s.feed(b"\x1b[?1049l\x1b]0;title\x07!");
        assert_eq!(s.text(), "shell!");
    }

    #[test]
    fn resizing_keeps_text() {
        let mut s = screen(10, 3, "one\r\ntwo\r\nlong line\r\nend");
        s.resize(4, 2);
        s.resize(10, 4);
        assert_eq!(s.text(), "one\ntwo\nlong line\nend");
        assert_eq!((s.y, s.history.len()), (3, 0));
        let mut s = screen(4, 2, "ab");
        s.resize(0, 0);
        s.feed("日日日\x1b[999;999H\x1b[999P\x1b[999@\x1b[999X\x1b[9S\x1b[9T\x1b[9L\x1b[9M".as_bytes());
    }

    /// Whatever a program prints must not crash Kitbag.
    #[test]
    fn survives_anything() {
        let mut s = Screen::new(7, 4);
        let mut seed = 42u32;
        let pieces: [&[u8]; 12] = [b"\x1b[", b"\x1b", b"?", b";", b"1049", b"h", b"l", b"m", "語".as_bytes(), b"\n", b"r", b"999999999"];
        for i in 0..200_000 {
            seed = seed.wrapping_mul(1_664_525).wrapping_add(1_013_904_223);
            let r = (seed >> 16) as usize;
            if r % 3 == 0 { s.feed(pieces[r / 3 % 12]) } else { s.feed(&[(r / 3) as u8]) }
            if i % 500 == 0 {
                s.resize(r % 12, r / 12 % 9);
            }
        }
        s.text();
    }
}
