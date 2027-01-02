//! Makes PNGs much smaller the way pngquant does: the picture is reduced to a palette of at most
//! 256 colors (with dithering so gradients stay smooth), keeping transparency.

use std::{fs, io::BufWriter, path::Path};

#[derive(Debug, thiserror::Error, uniffi::Error)]
pub enum FileError {
    #[error("The picture couldn't be read.")]
    BadPicture,
    #[error("{message}")]
    Failed { message: String },
}

/// When Swift code called from here fails in a way of its own.
impl From<uniffi::UnexpectedUniFFICallbackError> for FileError {
    fn from(e: uniffi::UnexpectedUniFFICallbackError) -> Self {
        FileError::of(e.reason)
    }
}

impl FileError {
    fn of(e: impl std::fmt::Display) -> Self {
        FileError::Failed { message: e.to_string() }
    }
}

type Rgba = [u8; 4];

/// Writes `pixels` (RGBA, premultiplied, 8 bits each, sRGB) as a PNG with at most `colors` colors.
#[uniffi::export]
pub fn write_palette_png(
    mut pixels: Vec<u8>, width: u32, height: u32, colors: u32, path: String,
) -> Result<(), FileError> {
    let (w, h) = (width as usize, height as usize);
    if w == 0 || h == 0 || w.checked_mul(h).and_then(|n| n.checked_mul(4)) != Some(pixels.len()) {
        return Err(FileError::BadPicture);
    }
    // Straight (not premultiplied) colors; note whether anything is see-through.
    let (mut has_clear, mut has_alpha) = (false, false);
    for p in pixels.as_chunks_mut::<4>().0 {
        let a = u32::from(p[3]);
        has_clear |= a == 0;
        has_alpha |= a < 255;
        if a > 0 && a < 255 {
            for c in &mut p[..3] {
                *c = (u32::from(*c) * 255 / a).min(255) as u8;
            }
        }
    }
    let count = (colors.min(256) as usize).saturating_sub(has_clear.into()).max(2);
    let mut palette = make_palette(&pixels, count);
    if has_clear {
        palette.insert(0, [0; 4]);
    }
    let indices = map_pixels(&pixels, w, h, &palette, has_clear);
    drop(pixels);

    // Written next to the target and moved into place, so a failure never leaves half a file.
    let target = Path::new(&path);
    let scratch = target.with_file_name(format!(
        ".kitbag-{}-{}",
        std::process::id(),
        target.file_name().unwrap_or_default().to_string_lossy()
    ));
    let done = encode(&scratch, width, height, &palette, &indices, has_alpha)
        .and_then(|()| fs::rename(&scratch, target).map_err(FileError::of));
    if done.is_err() {
        let _ = fs::remove_file(&scratch);
    }
    done
}

fn encode(
    path: &Path, w: u32, h: u32, palette: &[Rgba], indices: &[u8], has_alpha: bool,
) -> Result<(), FileError> {
    let file = BufWriter::new(fs::File::create(path).map_err(FileError::of)?);
    let mut e = png::Encoder::new(file, w, h);
    e.set_color(png::ColorType::Indexed);
    e.set_depth(png::BitDepth::Eight);
    e.set_source_srgb(png::SrgbRenderingIntent::Perceptual);
    e.set_palette(palette.iter().flat_map(|p| [p[0], p[1], p[2]]).collect::<Vec<u8>>());
    if has_alpha {
        let solid_tail = palette.iter().rev().take_while(|p| p[3] == 255).count();
        let alphas: Vec<u8> = palette[..palette.len() - solid_tail].iter().map(|p| p[3]).collect();
        if !alphas.is_empty() {
            e.set_trns(alphas);
        }
    }
    e.set_compression(png::Compression::High);
    e.set_filter(png::Filter::NoFilter); // filters don't help palette pictures
    let mut writer = e.write_header().map_err(FileError::of)?;
    writer.write_image_data(indices).map_err(FileError::of)?;
    writer.finish().map_err(FileError::of)
}

/// Colors and alpha share one lookup key: 5-5-5 bits of color, then 4 bits of alpha (fully opaque on
/// its own, the translucent range in eight steps), so a faint shadow and a nearly solid edge never
/// share a palette entry.
const KEYS: usize = 1 << 19;

fn key(c: [u8; 4]) -> usize {
    let [r, g, b, a] = c.map(usize::from);
    let alpha = if a == 255 { 0 } else { 1 + (a >> 5) };
    (r >> 3) | ((g >> 3) << 5) | ((b >> 3) << 10) | (alpha << 15)
}

/// A group of similar colors: their exact average and how many pixels have them.
struct Bin {
    color: [u64; 4],
    sum: [u64; 4],
    n: u64,
}

/// Median cut.
fn make_palette(px: &[u8], count: usize) -> Vec<Rgba> {
    let mut slots = vec![([0u64; 4], 0u64); KEYS];
    for p in px.as_chunks::<4>().0.iter().filter(|p| p[3] > 0) {
        let (sum, n) = &mut slots[key(*p)];
        *n += 1;
        for c in 0..4 {
            sum[c] += u64::from(p[c]);
        }
    }
    let bins: Vec<Bin> = slots
        .into_iter()
        .filter(|(_, n)| *n > 0)
        .map(|(sum, n)| Bin { color: sum.map(|s| s / n), sum, n })
        .collect();
    if bins.is_empty() {
        return vec![[0, 0, 0, 255]];
    }
    let mut boxes = vec![bins];
    while boxes.len() < count {
        // Split the box holding the most pixels (that can still be split).
        let pixels = |b: &Vec<Bin>| b.iter().map(|x| x.n).sum::<u64>();
        let Some(best) =
            (0..boxes.len()).filter(|i| boxes[*i].len() > 1).max_by_key(|i| pixels(&boxes[*i]))
        else {
            break;
        };
        // Cut across the channel with the widest spread.
        let spread = |c: usize| {
            let values = boxes[best].iter().map(|b| b.color[c]);
            values.clone().max().unwrap_or(0) - values.min().unwrap_or(0)
        };
        let channel = (0..4).rev().max_by_key(|c| spread(*c)).unwrap_or(0);
        let total = pixels(&boxes[best]);
        let group = &mut boxes[best];
        group.sort_by_key(|b| b.color[channel]);
        let mut seen = 0;
        let middle = group.iter().position(|b| {
            seen += b.n;
            seen * 2 >= total
        });
        let cut = (middle.unwrap_or(0) + 1).clamp(1, group.len() - 1);
        let rest = group.split_off(cut);
        boxes.push(rest);
    }
    boxes
        .iter()
        .map(|group| {
            let n: u64 = group.iter().map(|b| b.n).sum();
            std::array::from_fn(|c| (group.iter().map(|b| b.sum[c]).sum::<u64>() / n) as u8)
        })
        .collect()
}

/// Picks a palette entry for every pixel, with Floyd–Steinberg dithering.
fn map_pixels(px: &[u8], w: usize, h: usize, palette: &[Rgba], has_clear: bool) -> Vec<u8> {
    let first = usize::from(has_clear);
    let nearest = |c: [u8; 4]| {
        let distance = |p: &Rgba| {
            let d = |i: usize| (i32::from(c[i]) - i32::from(p[i])).pow(2);
            d(0) * 2 + d(1) * 4 + d(2) * 3 + d(3) * 2
        };
        (first..palette.len()).min_by_key(|i| distance(&palette[*i])).unwrap_or(first) as i16
    };
    let mut out = Vec::with_capacity(w * h);
    let mut cache = vec![-1i16; KEYS];
    // One spare column on each side saves checking for the edges.
    let mut now = vec![[0f32; 3]; w + 2];
    let mut next = now.clone();
    for row in px.chunks_exact(w * 4) {
        for (x, p) in row.as_chunks::<4>().0.iter().enumerate() {
            if p[3] == 0 && has_clear {
                out.push(0);
                continue;
            }
            let e = now[x + 1];
            let mut c = *p;
            for i in 0..3 {
                c[i] = (f32::from(p[i]) + e[i]) as u8; // `as` keeps it within 0...255
            }
            let slot = &mut cache[key(c)];
            if *slot < 0 {
                *slot = nearest(c);
            }
            out.push(*slot as u8);
            let chosen = palette[*slot as usize];
            for i in 0..3 {
                let err = f32::from(c[i]) - f32::from(chosen[i]);
                now[x + 2][i] += err * 7.0 / 16.0;
                next[x][i] += err * 3.0 / 16.0;
                next[x + 1][i] += err * 5.0 / 16.0;
                next[x + 2][i] += err / 16.0;
            }
        }
        std::mem::swap(&mut now, &mut next);
        next.fill([0.0; 3]);
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    fn read(path: &Path) -> (png::OutputInfo, Vec<u8>) {
        let mut d = png::Decoder::new(std::io::BufReader::new(fs::File::open(path).unwrap()));
        d.set_transformations(png::Transformations::EXPAND | png::Transformations::ALPHA);
        let mut r = d.read_info().unwrap();
        let mut buf = vec![0; r.output_buffer_size().unwrap()];
        let info = r.next_frame(&mut buf).unwrap();
        (info, buf)
    }

    #[test]
    fn keeps_colors_and_transparency() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("a.png");
        // Red, half-transparent green (premultiplied), and clear.
        let px: Vec<u8> = (0..64 * 64)
            .flat_map(|i| [[255, 0, 0, 255], [0, 128, 0, 128], [0, 0, 0, 0]][i % 3])
            .collect();
        write_palette_png(px, 64, 64, 256, path.to_string_lossy().into()).unwrap();
        let (info, out) = read(&path);
        assert_eq!((info.width, info.height), (64, 64));
        assert_eq!(&out[..12], [255, 0, 0, 255, 0, 255, 0, 128, 0, 0, 0, 0]);
        assert_eq!(fs::read_dir(dir.path()).unwrap().count(), 1); // no scratch file left
    }

    #[test]
    fn gradient_stays_close_with_few_colors() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("g.png");
        let px: Vec<u8> = (0..200 * 200)
            .flat_map(|i| [(i % 200) as u8, (i / 200) as u8, 90, 255])
            .collect();
        write_palette_png(px.clone(), 200, 200, 64, path.to_string_lossy().into()).unwrap();
        let (_, out) = read(&path);
        let off: u64 = px.iter().zip(&out).map(|(a, b)| u64::from(a.abs_diff(*b))).sum();
        assert!(off / (px.len() as u64) < 8, "average error {}", off / px.len() as u64);
    }

    #[test]
    fn refuses_a_wrong_size_and_leaves_nothing_behind() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("x.png").to_string_lossy().to_string();
        assert!(write_palette_png(vec![0; 5], 2, 2, 256, path.clone()).is_err());
        assert!(write_palette_png(vec![], 0, 0, 256, path).is_err());
        assert!(write_palette_png(vec![9; 16], 2, 2, 256, "/nonexistent/x.png".into()).is_err());
        assert_eq!(fs::read_dir(dir.path()).unwrap().count(), 0);
    }
}
