//! Turns what a server sends for one rectangle into pixels (RFC 6143, section 7.7).
//! Everything here comes from the server, so every length is checked before it is used.

use std::io::Read;

use miniz_oxide::inflate::stream::{InflateState, inflate};
use miniz_oxide::{DataFormat, MZFlush, MZStatus};

use super::{End, broken};

/// One pixel as 0x00RRGGBB.
pub(super) type Pixel = u32;

pub(super) fn u8_(from: &mut impl Read) -> Result<u8, End> {
    let mut b = [0];
    from.read_exact(&mut b)?;
    Ok(b[0])
}
pub(super) fn u16_(from: &mut impl Read) -> Result<u16, End> {
    let mut b = [0; 2];
    from.read_exact(&mut b)?;
    Ok(u16::from_be_bytes(b))
}
pub(super) fn u32_(from: &mut impl Read) -> Result<u32, End> {
    let mut b = [0; 4];
    from.read_exact(&mut b)?;
    Ok(u32::from_be_bytes(b))
}
/// Grows with what really arrives, so a large number alone takes no memory.
pub(super) fn bytes(from: &mut impl Read, count: usize) -> Result<Vec<u8>, End> {
    let mut out = Vec::new();
    from.take(count as u64).read_to_end(&mut out)?;
    if out.len() == count { Ok(out) } else { Err(std::io::Error::from(std::io::ErrorKind::UnexpectedEof).into()) }
}

fn pixel(from: &mut impl Read) -> Result<Pixel, End> {
    let mut b = [0; 4];
    from.read_exact(&mut b)?;
    Ok(u32::from_le_bytes(b) & 0xff_ffff)
}

/// Sends three bytes for a pixel.
fn small_pixel(from: &mut impl Read) -> Result<Pixel, End> {
    let mut b = [0; 3];
    from.read_exact(&mut b)?;
    Ok(u32::from_le_bytes([b[0], b[1], b[2], 0]))
}

/// A rectangle on its way into the picture.
pub(super) struct Patch {
    pub width: usize,
    pub height: usize,
    pub pixels: Vec<Pixel>,
}

impl Patch {
    fn new(width: usize, height: usize) -> Self {
        Self { width, height, pixels: vec![0; width * height] }
    }

    fn fill(&mut self, x: usize, y: usize, w: usize, h: usize, color: Pixel) -> Result<(), End> {
        if x + w > self.width || y + h > self.height {
            return Err(broken());
        }
        for row in self.pixels.chunks_exact_mut(self.width).skip(y).take(h) {
            row[x..x + w].fill(color);
        }
        Ok(())
    }

    /// Row by row within a tile.
    fn tile(&mut self, x: usize, y: usize, w: usize, h: usize, mut next: impl FnMut() -> Result<Pixel, End>) -> Result<(), End> {
        for row in y..y + h {
            for p in &mut self.pixels[row * self.width + x..][..w] {
                *p = next()?;
            }
        }
        Ok(())
    }
}

fn tiles(width: usize, height: usize, side: usize) -> impl Iterator<Item = (usize, usize, usize, usize)> {
    (0..height).step_by(side).flat_map(move |y| (0..width).step_by(side).map(move |x| (x, y, side.min(width - x), side.min(height - y))))
}

pub(super) fn raw(from: &mut impl Read, width: usize, height: usize) -> Result<Patch, End> {
    let data = bytes(from, width * height * 4)?;
    let pixels = data.as_chunks::<4>().0.iter().map(|b| u32::from_le_bytes(*b) & 0xff_ffff).collect();
    Ok(Patch { width, height, pixels })
}

pub(super) fn rre(from: &mut impl Read, width: usize, height: usize) -> Result<Patch, End> {
    let mut patch = Patch::new(width, height);
    let count = u32_(from)?;
    // More than one for each pixel is pointless and only costs time.
    if count as usize > width * height {
        return Err(broken());
    }
    let back = pixel(from)?;
    patch.pixels.fill(back);
    for _ in 0..count {
        let color = pixel(from)?;
        let [x, y, w, h] = [u16_(from)?, u16_(from)?, u16_(from)?, u16_(from)?].map(usize::from);
        patch.fill(x, y, w, h, color)?;
    }
    Ok(patch)
}

pub(super) fn hextile(from: &mut impl Read, width: usize, height: usize) -> Result<Patch, End> {
    let mut patch = Patch::new(width, height);
    let (mut back, mut front) = (0, 0);
    for (x, y, w, h) in tiles(width, height, 16) {
        let kind = u8_(from)?;
        if kind & 1 != 0 {
            patch.tile(x, y, w, h, || pixel(from))?;
            continue;
        }
        if kind & 2 != 0 {
            back = pixel(from)?;
        }
        if kind & 4 != 0 {
            front = pixel(from)?;
        }
        patch.fill(x, y, w, h, back)?;
        if kind & 8 != 0 {
            for _ in 0..u8_(from)? {
                let color = if kind & 16 != 0 { pixel(from)? } else { front };
                let (place, size) = (u8_(from)?, u8_(from)?);
                let [dx, dy, sw, sh] = [place >> 4, place & 15, size >> 4, size & 15].map(usize::from);
                if dx + sw + 1 > w || dy + sh + 1 > h {
                    return Err(broken());
                }
                patch.fill(x + dx, y + dy, sw + 1, sh + 1, color)?;
            }
        }
    }
    Ok(patch)
}

/// The compressed stream of ZRLE, which goes on from one rectangle to the next.
pub(super) struct Unzip(Box<InflateState>);

impl Unzip {
    pub fn new() -> Self {
        Self(InflateState::new_boxed(DataFormat::Zlib))
    }

    /// - `max`: more than this can't be right.
    fn all(&mut self, mut data: &[u8], max: usize) -> Result<Vec<u8>, End> {
        let (mut out, mut buffer) = (Vec::new(), vec![0; 64 * 1024]);
        loop {
            let step = inflate(&mut self.0, data, &mut buffer, MZFlush::None);
            data = &data[step.bytes_consumed..];
            out.extend_from_slice(&buffer[..step.bytes_written]);
            if out.len() > max {
                return Err(broken());
            }
            match step.status {
                Ok(MZStatus::Ok) if step.bytes_consumed > 0 || step.bytes_written > 0 => {}
                // Nothing left to do until the next rectangle.
                Ok(MZStatus::Ok) | Err(miniz_oxide::MZError::Buf) if data.is_empty() => return Ok(out),
                _ => return Err(broken()),
            }
        }
    }
}

pub(super) fn zrle(from: &mut impl Read, unzip: &mut Unzip, width: usize, height: usize) -> Result<Patch, End> {
    let mut patch = Patch::new(width, height);
    let tile_count = width.div_ceil(64) * height.div_ceil(64);
    // Every pixel on its own with a length, and a full palette for every tile.
    let max = width * height * 4 + tile_count * (1 + 127 * 3);
    let size = u32_(from)? as usize;
    if size > max + max / 100 + 1024 {
        return Err(broken());
    }
    let data = unzip.all(&bytes(from, size)?, max)?;
    let mut data = &data[..];
    for (x, y, w, h) in tiles(width, height, 64) {
        let kind = u8_(&mut data)?;
        let colors = usize::from(if kind & 0x80 != 0 { kind & 0x7f } else { kind });
        let mut palette = [0; 127];
        match kind {
            0 => patch.tile(x, y, w, h, || small_pixel(&mut data))?,
            1 => {
                let color = small_pixel(&mut data)?;
                patch.fill(x, y, w, h, color)?;
            }
            2..=16 => {
                for c in &mut palette[..colors] {
                    *c = small_pixel(&mut data)?;
                }
                let bits = if colors == 2 {
                    1
                } else if colors <= 4 {
                    2
                } else {
                    4
                };
                for row in 0..h {
                    let (mut byte, mut left) = (0u8, 0);
                    patch.tile(x, y + row, w, 1, || {
                        if left == 0 {
                            (byte, left) = (u8_(&mut data)?, 8);
                        }
                        left -= bits;
                        let index = usize::from(byte >> left) & ((1 << bits) - 1);
                        if index < colors { Ok(palette[index]) } else { Err(broken()) }
                    })?;
                }
            }
            128 | 130.. => {
                for c in &mut palette[..colors] {
                    *c = small_pixel(&mut data)?;
                }
                let (mut color, mut left) = (0, 0usize);
                patch.tile(x, y, w, h, || {
                    if left == 0 {
                        let mut long = true;
                        color = if colors == 0 {
                            small_pixel(&mut data)?
                        } else {
                            let index = u8_(&mut data)?;
                            long = index & 0x80 != 0;
                            *palette[..colors].get(usize::from(index & 0x7f)).ok_or_else(broken)?
                        };
                        left = 1;
                        while long {
                            let more = u8_(&mut data)?;
                            left += usize::from(more);
                            long = more == 255;
                            if left > 64 * 64 {
                                return Err(broken());
                            }
                        }
                    }
                    left -= 1;
                    Ok(color)
                })?;
                if left != 0 {
                    return Err(broken());
                }
            }
            17..=127 | 129 => return Err(broken()),
        }
    }
    if data.is_empty() { Ok(patch) } else { Err(broken()) }
}
