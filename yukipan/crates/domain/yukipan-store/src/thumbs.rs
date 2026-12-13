//! 图床缩略图 (图片墙加载优化): 长边 640, webp q80, 落 `public/thumbs/<uuid>.webp`。
//!
//! 生成是尽力而为: 解码失败 (坏图、avif — 未引 avif 解码器) 不阻塞挂图主流程,
//! 仅 warn 日志, thumb 缺失时 API 回 thumb_url=null 由前端回退原图。

use std::io::{Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};

use chrono::{DateTime, FixedOffset, NaiveDateTime, Utc};
use tokio::task::spawn_blocking;
use tracing::warn;

use crate::BlobStore;

/// 图片文件静态元信息探测结果（像素宽高 + EXIF 拍摄时间）。
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct ImageProbe {
    pub width: Option<i32>,
    pub height: Option<i32>,
    pub taken_at: Option<DateTime<Utc>>,
}

/// 异步探测图片像素尺寸（仅读文件头）与 JPEG EXIF 拍摄时间；失败静默回 None，不阻塞主流程。
pub async fn probe_image_meta(source: &Path) -> ImageProbe {
    let path = source.to_path_buf();
    spawn_blocking(move || probe_image_meta_sync(&path))
        .await
        .unwrap_or_default()
}

fn probe_image_meta_sync(source: &Path) -> ImageProbe {
    let dims = image::io::Reader::open(source)
        .ok()
        .and_then(|r| r.with_guessed_format().ok())
        .and_then(|r| r.into_dimensions().ok());
    let exif = parse_jpeg_exif(source);
    // EXIF Orientation 5..=8 旋转了 90°/270°, 显示宽高需互换
    let swap_xy = matches!(exif.orientation, Some(5..=8));
    let (width, height) = match dims {
        Some((w, h)) if w > 0 && h > 0 => {
            let (dw, dh) = if swap_xy { (h, w) } else { (w, h) };
            (i32::try_from(dw).ok(), i32::try_from(dh).ok())
        }
        _ => (None, None),
    };
    ImageProbe {
        width,
        height,
        taken_at: exif.taken_at,
    }
}

#[derive(Debug, Default, Clone, Copy)]
struct ExifQuick {
    taken_at: Option<DateTime<Utc>>,
    orientation: Option<u16>,
}

/// 轻量纯 Rust JPEG EXIF 解析器（Orientation 0x0112 + DateTimeOriginal 0x9003 / DateTime 0x0132），
/// 仅读取文件前部 APP1 段（最多 256KB），零三方依赖且支持 II/MM 端序与 OffsetTimeOriginal。
fn parse_jpeg_exif(path: &Path) -> ExifQuick {
    let Ok(mut f) = std::fs::File::open(path) else {
        return ExifQuick::default();
    };
    let mut soi = [0u8; 2];
    if f.read_exact(&mut soi).is_err() || soi != [0xFF, 0xD8] {
        return ExifQuick::default();
    }

    for _ in 0..64 {
        let mut marker = [0u8; 2];
        if f.read_exact(&mut marker).is_err() {
            return ExifQuick::default();
        }
        while marker[0] == 0xFF && marker[1] == 0xFF {
            marker[0] = marker[1];
            let mut b = [0u8; 1];
            if f.read_exact(&mut b).is_err() {
                return ExifQuick::default();
            }
            marker[1] = b[0];
        }
        if marker[0] != 0xFF {
            return ExifQuick::default();
        }
        let code = marker[1];
        if code == 0xDA || code == 0xD9 {
            return ExifQuick::default();
        }
        let mut len_bytes = [0u8; 2];
        if f.read_exact(&mut len_bytes).is_err() {
            return ExifQuick::default();
        }
        let seg_len = u16::from_be_bytes(len_bytes) as usize;
        if seg_len < 2 {
            return ExifQuick::default();
        }
        let payload_len = seg_len - 2;
        if code == 0xE1 && (14..=256 * 1024).contains(&payload_len) {
            let mut buf = vec![0u8; payload_len];
            if f.read_exact(&mut buf).is_err() {
                return ExifQuick::default();
            }
            if buf.starts_with(b"Exif\0\0") {
                return parse_tiff_exif(&buf[6..]);
            }
        } else if f.seek(SeekFrom::Current(payload_len as i64)).is_err() {
            return ExifQuick::default();
        }
    }
    ExifQuick::default()
}

fn parse_tiff_exif(tiff: &[u8]) -> ExifQuick {
    if tiff.len() < 8 {
        return ExifQuick::default();
    }
    let little = match &tiff[0..2] {
        b"II" => true,
        b"MM" => false,
        _ => return ExifQuick::default(),
    };
    let read_u16 = |off: usize| -> Option<u16> {
        let b: [u8; 2] = tiff.get(off..off + 2)?.try_into().ok()?;
        Some(if little { u16::from_le_bytes(b) } else { u16::from_be_bytes(b) })
    };
    let read_u32 = |off: usize| -> Option<u32> {
        let b: [u8; 4] = tiff.get(off..off + 4)?.try_into().ok()?;
        Some(if little { u32::from_le_bytes(b) } else { u32::from_be_bytes(b) })
    };
    if read_u16(2) != Some(42) {
        return ExifQuick::default();
    }
    let Some(ifd0_off) = read_u32(4).map(|v| v as usize) else {
        return ExifQuick::default();
    };

    let read_ascii = |count: usize, val_field_off: usize| -> Option<String> {
        if count == 0 || count > 64 {
            return None;
        }
        let slice = if count <= 4 {
            tiff.get(val_field_off..val_field_off + count)?
        } else {
            let ptr = read_u32(val_field_off)? as usize;
            tiff.get(ptr..ptr + count)?
        };
        let end = slice.iter().position(|&b| b == 0).unwrap_or(slice.len());
        std::str::from_utf8(&slice[..end]).ok().map(|s| s.trim().to_string())
    };

    let mut exif_ifd_off: Option<usize> = None;
    let mut ifd0_dt: Option<String> = None;
    let mut orientation: Option<u16> = None;

    if let Some(count) = read_u16(ifd0_off) {
        for i in 0..(count as usize).min(128) {
            let entry = ifd0_off + 2 + i * 12;
            let Some(tag) = read_u16(entry) else { break };
            let Some(typ) = read_u16(entry + 2) else { break };
            let Some(cnt) = read_u32(entry + 4) else { break };
            match tag {
                0x0112 if typ == 3 && cnt == 1 => {
                    if let Some(o) = read_u16(entry + 8)
                        && (1..=8).contains(&o)
                    {
                        orientation = Some(o);
                    }
                }
                0x8769 if typ == 4 && cnt == 1 => {
                    exif_ifd_off = read_u32(entry + 8).map(|v| v as usize);
                }
                0x0132 if typ == 2 => {
                    ifd0_dt = read_ascii(cnt as usize, entry + 8);
                }
                _ => {}
            }
        }
    }

    let mut orig_dt: Option<String> = None;
    let mut digit_dt: Option<String> = None;
    let mut tz_offset: Option<String> = None;

    if let Some(exif_off) = exif_ifd_off
        && let Some(count) = read_u16(exif_off)
    {
        for i in 0..(count as usize).min(256) {
            let entry = exif_off + 2 + i * 12;
            let Some(tag) = read_u16(entry) else { break };
            let Some(typ) = read_u16(entry + 2) else { break };
            let Some(cnt) = read_u32(entry + 4) else { break };
            if typ != 2 {
                continue;
            }
            match tag {
                0x9003 => orig_dt = read_ascii(cnt as usize, entry + 8),
                0x9004 => digit_dt = read_ascii(cnt as usize, entry + 8),
                0x9011 => tz_offset = read_ascii(cnt as usize, entry + 8),
                _ => {}
            }
        }
    }

    let taken_at = orig_dt.or(digit_dt).or(ifd0_dt).and_then(|dt_str| {
        let naive = NaiveDateTime::parse_from_str(&dt_str, "%Y:%m:%d %H:%M:%S").ok()?;
        if let Some(off_str) = tz_offset
            && let Some(offset) = parse_exif_offset(&off_str)
            && let Some(local) = naive.and_local_timezone(offset).single()
        {
            return Some(local.with_timezone(&Utc));
        }
        Some(naive.and_utc())
    });

    ExifQuick {
        taken_at,
        orientation,
    }
}

fn apply_exif_orientation(img: image::DynamicImage, orientation: Option<u16>) -> image::DynamicImage {
    match orientation {
        Some(2) => img.fliph(),
        Some(3) => img.rotate180(),
        Some(4) => img.flipv(),
        Some(5) => img.rotate90().fliph(),
        Some(6) => img.rotate90(),
        Some(7) => img.rotate270().fliph(),
        Some(8) => img.rotate270(),
        _ => img,
    }
}

fn parse_exif_offset(s: &str) -> Option<FixedOffset> {
    let s = s.trim();
    if s == "Z" || s == "z" {
        return FixedOffset::east_opt(0);
    }
    if s.len() != 6 {
        return None;
    }
    let sign = match s.as_bytes()[0] {
        b'+' => 1,
        b'-' => -1,
        _ => return None,
    };
    if s.as_bytes()[3] != b':' {
        return None;
    }
    let h: i32 = s[1..3].parse().ok()?;
    let m: i32 = s[4..6].parse().ok()?;
    if h > 14 || m >= 60 {
        return None;
    }
    FixedOffset::east_opt(sign * (h * 3600 + m * 60))
}

/// 缩略图长边像素。
pub const THUMB_MAX_EDGE: u32 = 640;
/// webp 编码质量。
const THUMB_QUALITY: u8 = 80;

impl BlobStore {
    /// 缩略图盘上路径: `public/thumbs/<public_name 去扩展名>.webp`。
    pub fn thumb_path(&self, public_name: &str) -> PathBuf {
        self.data_root()
            .join("public/thumbs")
            .join(thumb_file_name(public_name))
    }

    /// 缩略图公开 url (文件存在才给); 不存在返回 None, 前端回退原图。
    pub fn thumb_url(&self, public_name: &str) -> Option<String> {
        self.thumb_path(public_name)
            .is_file()
            .then(|| format!("/public/thumbs/{}", thumb_file_name(public_name)))
    }

    /// 从源文件 (通常是 blob 文件) 生成缩略图。spawn_blocking 里做, 单张有界;
    /// 失败仅 warn 并返回 false。
    pub async fn generate_thumb(&self, source: &Path, public_name: &str) -> bool {
        let source = source.to_path_buf();
        let target = self.thumb_path(public_name);

        let result = match spawn_blocking(move || make_thumb(&source, &target, THUMB_MAX_EDGE)).await {
            Ok(r) => r,
            Err(e) => {
                warn!("生成缩略图线程异常 ({public_name}): {e}");
                return false;
            }
        };
        match result {
            Ok(()) => true,
            Err(e) => {
                warn!("生成缩略图失败 ({public_name}): {e}");
                false
            }
        }
    }

    /// 按 sha256 缓存的轻量私有缩略图路径 (`thumbs_cache/{aa}/{sha256}.webp`, 长边 400px)。
    pub fn private_thumb_path(&self, sha256: &str) -> PathBuf {
        self.data_root()
            .join("thumbs_cache")
            .join(&sha256[..2])
            .join(format!("{sha256}.webp"))
    }

    /// 获取或懒生成按 sha256 共享缓存的私有图片缩略图 (400px webp)。
    /// 供私有存储列表/卡片网格快速预览，避免拉取数 MB 原图。
    pub async fn ensure_private_thumb(&self, sha256: &str) -> Option<PathBuf> {
        let target = self.private_thumb_path(sha256);
        if target.is_file() {
            return Some(target);
        }
        let source = self.blob_file_path(sha256);
        if !source.is_file() {
            return None;
        }
        let target_clone = target.clone();
        let res = spawn_blocking(move || make_thumb(&source, &target_clone, 400)).await;
        match res {
            Ok(Ok(())) => Some(target),
            Ok(Err(e)) => {
                warn!("生成私有缩略图失败 ({sha256}): {e}");
                None
            }
            Err(e) => {
                warn!("生成私有缩略图线程异常 ({sha256}): {e}");
                None
            }
        }
    }

    /// 删缩略图 (删指向时连带); 不存在不算错。
    pub fn remove_thumb(&self, public_name: &str) {
        if let Err(e) = std::fs::remove_file(self.thumb_path(public_name))
            && e.kind() != std::io::ErrorKind::NotFound
        {
            warn!("删缩略图失败 ({public_name}): {e}");
        }
    }

    /// 删私有缩略图缓存 (删无引用 blob 时连带); 不存在不算错。
    pub fn remove_private_thumb(&self, sha256: &str) {
        if sha256.len() < 2 {
            return;
        }
        if let Err(e) = std::fs::remove_file(self.private_thumb_path(sha256))
            && e.kind() != std::io::ErrorKind::NotFound
        {
            warn!("删私有缩略图缓存失败 ({sha256}): {e}");
        }
    }
}

/// 缩略图文件名: 公开名去扩展名 + .webp (public_name 是 server 生成的 `<uuid>.<ext>`)。
fn thumb_file_name(public_name: &str) -> String {
    let stem = Path::new(public_name)
        .file_stem()
        .map(|s| s.to_string_lossy().into_owned())
        .unwrap_or_else(|| public_name.to_string());
    format!("{stem}.webp")
}

/// 解码 → 长边缩到 [`THUMB_MAX_EDGE`] → lossy webp q80。先写临时名再 rename,
/// 崩溃不留半截缩略图。blob 文件无扩展名, 必须用 with_guessed_format 按
/// 内容 sniff (image::open 在 0.24 默认按扩展名判格式, 会误判 Unknown)。
/// new_with_quality 在 image 0.25 被移除, 这是 workspace 锁 0.24.9 的原因。
#[allow(deprecated)]
fn make_thumb(source: &Path, target: &Path, max_edge: u32) -> image::ImageResult<()> {
    let orientation = parse_jpeg_exif(source).orientation;
    let img = image::io::Reader::open(source)?
        .with_guessed_format()?
        .decode()?;
    let img = apply_exif_orientation(img, orientation);
    let thumb = img.thumbnail(max_edge, max_edge);
    if let Some(dir) = target.parent() {
        std::fs::create_dir_all(dir)?;
    }
    let staging = target.with_extension(format!("webp.{}.tmp", uuid::Uuid::new_v4()));
    let write_res = (|| -> image::ImageResult<()> {
        let file = std::fs::File::create(&staging)?;
        let mut out = std::io::BufWriter::new(file);
        let encoder = image::codecs::webp::WebPEncoder::new_with_quality(
            &mut out,
            image::codecs::webp::WebPQuality::lossy(THUMB_QUALITY),
        );
        thumb.write_with_encoder(encoder)?;
        std::io::Write::flush(&mut out)?;
        Ok(())
    })();
    if let Err(e) = write_res {
        let _ = std::fs::remove_file(&staging);
        return Err(e);
    }
    if let Err(e) = std::fs::rename(&staging, target) {
        let _ = std::fs::remove_file(&staging);
        return Err(e.into());
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use tempfile::TempDir;

    /// 造一张 1000x500 的 png (save 按扩展名选格式, 这里显式 write_to, 与扩展名无关)。
    fn write_png(path: &Path) {
        let img = image::RgbImage::from_fn(1000, 500, |x, y| {
            image::Rgb([(x % 256) as u8, (y % 256) as u8, 128])
        });
        img.write_to(
            &mut std::io::BufWriter::new(std::fs::File::create(path).unwrap()),
            image::ImageFormat::Png,
        )
        .unwrap();
    }

    #[tokio::test]
    async fn generate_resize_and_remove() {
        let tmp = TempDir::new().unwrap();
        let pool = sqlx::postgres::PgPoolOptions::new()
            .connect_lazy("postgres://127.0.0.1:1/none")
            .unwrap();
        let blobs = BlobStore::new(pool, tmp.path());
        // blob 文件没有扩展名, 测试也按无扩展名来 (防止按扩展名判格式的回归)
        let src = tmp.path().join("src-noext");
        write_png(&src);

        assert!(blobs.generate_thumb(&src, "abcd1234.png").await);
        let thumb = blobs.thumb_path("abcd1234.png");
        assert!(thumb.exists());
        let decoded = image::open(&thumb).unwrap();
        assert_eq!((decoded.width(), decoded.height()), (640, 320));
        assert_eq!(
            blobs.thumb_url("abcd1234.png").as_deref(),
            Some("/public/thumbs/abcd1234.webp")
        );

        blobs.remove_thumb("abcd1234.png");
        assert!(!thumb.exists());
        assert_eq!(blobs.thumb_url("abcd1234.png"), None);
        // 不存在不算错
        blobs.remove_thumb("abcd1234.png");
    }

    #[tokio::test]
    async fn bad_source_does_not_block() {
        let tmp = TempDir::new().unwrap();
        let pool = sqlx::postgres::PgPoolOptions::new()
            .connect_lazy("postgres://127.0.0.1:1/none")
            .unwrap();
        let blobs = BlobStore::new(pool, tmp.path());
        let src = tmp.path().join("bad.png");
        std::fs::write(&src, b"not an image").unwrap();
        assert!(!blobs.generate_thumb(&src, "xyz.png").await);
        assert!(!blobs.thumb_path("xyz.png").exists());
    }
}

#[cfg(test)]
mod repro {
    #[test]
    fn rgbimage_write_to_png_roundtrip() {
        let img = image::RgbImage::from_fn(1000, 500, |x, y| {
            image::Rgb([(x % 256) as u8, (y % 256) as u8, 96])
        });
        let mut buf = std::io::Cursor::new(Vec::new());
        img.write_to(&mut buf, image::ImageFormat::Png).unwrap();
        let bytes = buf.into_inner();
        println!("png bytes: {}, magic: {:?}", bytes.len(), &bytes[..8]);
        let decoded = image::load_from_memory(&bytes).unwrap();
        assert_eq!((decoded.width(), decoded.height()), (1000, 500));
    }

    #[tokio::test]
    async fn probe_png_dimensions_and_exif_datetime() {
        let tmp = tempfile::TempDir::new().unwrap();
        let png = tmp.path().join("sample-noext");
        let img = image::RgbImage::from_fn(320, 200, |_, _| image::Rgb([10, 20, 30]));
        img.write_to(
            &mut std::io::BufWriter::new(std::fs::File::create(&png).unwrap()),
            image::ImageFormat::Png,
        )
        .unwrap();
        let probe = super::probe_image_meta(&png).await;
        assert_eq!(probe.width, Some(320));
        assert_eq!(probe.height, Some(200));
        assert_eq!(probe.taken_at, None);

        // 构造极简小端 TIFF EXIF 载荷测试 Orientation(6) + DateTimeOriginal (0x9003) + OffsetTimeOriginal (+08:00)
        let mut tiff = Vec::new();
        tiff.extend_from_slice(b"II");
        tiff.extend_from_slice(&42u16.to_le_bytes());
        tiff.extend_from_slice(&8u32.to_le_bytes()); // IFD0 at 8
        // IFD0: 2 entries (Orientation=6, ExifIFDPointer at 8+2+24+4 = 38)
        tiff.extend_from_slice(&2u16.to_le_bytes());
        tiff.extend_from_slice(&0x0112u16.to_le_bytes());
        tiff.extend_from_slice(&3u16.to_le_bytes());
        tiff.extend_from_slice(&1u32.to_le_bytes());
        tiff.extend_from_slice(&6u16.to_le_bytes());
        tiff.extend_from_slice(&0u16.to_le_bytes());
        tiff.extend_from_slice(&0x8769u16.to_le_bytes());
        tiff.extend_from_slice(&4u16.to_le_bytes());
        tiff.extend_from_slice(&1u32.to_le_bytes());
        tiff.extend_from_slice(&38u32.to_le_bytes());
        tiff.extend_from_slice(&0u32.to_le_bytes());
        // ExifIFD at 38: 2 entries -> strings start at 38 + 2 + 24 + 4 = 68
        let dt_bytes = b"2025:11:03 14:30:00\0"; // 20 bytes at 68
        let tz_bytes = b"+08:00\0"; // 7 bytes at 88
        tiff.extend_from_slice(&2u16.to_le_bytes());
        tiff.extend_from_slice(&0x9003u16.to_le_bytes());
        tiff.extend_from_slice(&2u16.to_le_bytes());
        tiff.extend_from_slice(&(dt_bytes.len() as u32).to_le_bytes());
        tiff.extend_from_slice(&68u32.to_le_bytes());
        tiff.extend_from_slice(&0x9011u16.to_le_bytes());
        tiff.extend_from_slice(&2u16.to_le_bytes());
        tiff.extend_from_slice(&(tz_bytes.len() as u32).to_le_bytes());
        tiff.extend_from_slice(&88u32.to_le_bytes());
        tiff.extend_from_slice(&0u32.to_le_bytes());
        tiff.extend_from_slice(dt_bytes);
        tiff.extend_from_slice(tz_bytes);

        let exif = super::parse_tiff_exif(&tiff);
        assert_eq!(exif.orientation, Some(6));
        assert_eq!(exif.taken_at.unwrap().to_rfc3339(), "2025-11-03T06:30:00+00:00");

        // 旋转 90° 后横图 320x200 应变为竖图 200x320
        let rotated = super::apply_exif_orientation(image::DynamicImage::ImageRgb8(img), exif.orientation);
        assert_eq!((rotated.width(), rotated.height()), (200, 320));
    }
}
