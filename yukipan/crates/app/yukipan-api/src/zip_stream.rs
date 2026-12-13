//! 零内存缓冲流式 ZIP (STORE, method=0, UTF-8 + Data Descriptor) 打包器。
//!
//! 仅依赖 Cargo.lock 中已有的 `crc32fast`，无需新增外部 crate，保持 workspace `--offline` 可编译。
//! 每个条目边流式读取磁盘文件边算 CRC32，单文件 64 KiB 缓冲，内存占用恒定。

use std::collections::HashSet;
use std::io::Read;
use std::path::PathBuf;

use axum::body::Body;
use axum::http::{HeaderValue, StatusCode, header};
use axum::response::{IntoResponse, Response};
use tokio::sync::mpsc;
use tokio_stream::wrappers::ReceiverStream;

/// 待打入 ZIP 的单条文件描述。
#[derive(Debug, Clone)]
pub struct ZipEntrySpec {
    /// ZIP 内相对路径（使用 `/` 分隔，无前导 `/`）。
    pub archive_path: String,
    /// 磁盘上真实文件路径（通常为 blob 路径或私有文件路径）。
    pub disk_path: PathBuf,
}

/// 生成重名不冲突的 ZIP 内路径。
pub fn dedup_archive_path(raw: &str, seen: &mut HashSet<String>) -> String {
    let clean = raw
        .trim_start_matches('/')
        .replace('\\', "/")
        .replace('\0', "");
    let clean = if clean.is_empty() {
        "file".to_string()
    } else {
        clean
    };
    if seen.insert(clean.clone()) {
        return clean;
    }
    let (dir, name) = match clean.rsplit_once('/') {
        Some((d, n)) => (format!("{d}/"), n),
        None => (String::new(), clean.as_str()),
    };
    let (stem, ext) = match name.rsplit_once('.') {
        Some((s, e)) if !s.is_empty() => (s, format!(".{e}")),
        _ => (name, String::new()),
    };
    let mut n = 1usize;
    loop {
        let cand = format!("{dir}{stem} ({n}){ext}");
        if seen.insert(cand.clone()) {
            return cand;
        }
        n += 1;
    }
}

/// 返回流式 ZIP HTTP 响应（支持中文 UTF-8 文件名与标准浏览器下载）。
pub fn stream_zip_response(download_name: &str, entries: Vec<ZipEntrySpec>) -> Response {
    let (tx, rx) = mpsc::channel::<Result<Vec<u8>, std::io::Error>>(16);
    tokio::task::spawn_blocking(move || {
        write_zip_stream(entries, tx);
    });

    let safe_ascii: String = download_name
        .chars()
        .map(|c| if c.is_ascii_alphanumeric() || matches!(c, '.' | '-' | '_') { c } else { '_' })
        .collect();
    let fallback = if safe_ascii.is_empty() {
        "archive.zip".to_string()
    } else {
        safe_ascii
    };
    let encoded = pct_encode_utf8(download_name);
    let cd = format!("attachment; filename=\"{fallback}\"; filename*=UTF-8''{encoded}");

    let mut resp = (StatusCode::OK, Body::from_stream(ReceiverStream::new(rx))).into_response();
    resp.headers_mut().insert(
        header::CONTENT_TYPE,
        HeaderValue::from_static("application/zip"),
    );
    if let Ok(v) = HeaderValue::from_str(&cd) {
        resp.headers_mut().insert(header::CONTENT_DISPOSITION, v);
    }
    resp.headers_mut().insert(
        header::CACHE_CONTROL,
        HeaderValue::from_static("no-store"),
    );
    resp
}

struct CentralRec {
    name: Vec<u8>,
    crc32: u32,
    size: u32,
    local_offset: u32,
}

fn write_zip_stream(entries: Vec<ZipEntrySpec>, tx: mpsc::Sender<Result<Vec<u8>, std::io::Error>>) {
    const FLAGS: u16 = 0x0808; // bit 3 (data descriptor) + bit 11 (UTF-8 filename)
    const METHOD_STORE: u16 = 0;

    let mut offset: u64 = 0;
    let mut central: Vec<CentralRec> = Vec::with_capacity(entries.len());
    let mut buf = vec![0u8; 64 * 1024];

    for spec in entries {
        let Ok(mut file) = std::fs::File::open(&spec.disk_path) else {
            continue;
        };
        let Ok(meta) = file.metadata() else {
            continue;
        };
        if !meta.is_file() {
            continue;
        }
        // 标准 ZIP32 上限检查：超过 4 GiB 跳过以防偏移溢出
        if offset.saturating_add(meta.len()).saturating_add(1024) >= u32::MAX as u64 {
            break;
        }
        let name_bytes = spec.archive_path.as_bytes().to_vec();
        if name_bytes.len() > u16::MAX as usize {
            continue;
        }
        let local_offset = offset as u32;

        // 1. Local file header (30 bytes + name)
        let mut lfh = Vec::with_capacity(30 + name_bytes.len());
        lfh.extend_from_slice(&0x0403_4b50u32.to_le_bytes()); // signature
        lfh.extend_from_slice(&20u16.to_le_bytes()); // version needed (2.0)
        lfh.extend_from_slice(&FLAGS.to_le_bytes());
        lfh.extend_from_slice(&METHOD_STORE.to_le_bytes());
        lfh.extend_from_slice(&0u16.to_le_bytes()); // mod time
        lfh.extend_from_slice(&0x5821u16.to_le_bytes()); // mod date (2024-01-01)
        lfh.extend_from_slice(&0u32.to_le_bytes()); // crc32 (in data descriptor)
        lfh.extend_from_slice(&0u32.to_le_bytes()); // comp size
        lfh.extend_from_slice(&0u32.to_le_bytes()); // uncomp size
        lfh.extend_from_slice(&(name_bytes.len() as u16).to_le_bytes());
        lfh.extend_from_slice(&0u16.to_le_bytes()); // extra len
        lfh.extend_from_slice(&name_bytes);

        offset += lfh.len() as u64;
        if tx.blocking_send(Ok(lfh)).is_err() {
            return;
        }

        // 2. File data chunks + streaming CRC32
        let mut hasher = crc32fast::Hasher::new();
        let mut written: u64 = 0;
        loop {
            match file.read(&mut buf) {
                Ok(0) => break,
                Ok(n) => {
                    hasher.update(&buf[..n]);
                    written += n as u64;
                    offset += n as u64;
                    if tx.blocking_send(Ok(buf[..n].to_vec())).is_err() {
                        return;
                    }
                }
                Err(e) => {
                    let _ = tx.blocking_send(Err(e));
                    return;
                }
            }
        }
        let crc = hasher.finalize();
        let size32 = written as u32;

        // 3. Data descriptor (16 bytes with PK78 signature)
        let mut dd = Vec::with_capacity(16);
        dd.extend_from_slice(&0x0807_4b50u32.to_le_bytes());
        dd.extend_from_slice(&crc.to_le_bytes());
        dd.extend_from_slice(&size32.to_le_bytes());
        dd.extend_from_slice(&size32.to_le_bytes());
        offset += dd.len() as u64;
        if tx.blocking_send(Ok(dd)).is_err() {
            return;
        }

        central.push(CentralRec {
            name: name_bytes,
            crc32: crc,
            size: size32,
            local_offset,
        });
    }

    // 4. Central Directory + EOCD
    let cd_offset = offset as u32;
    let mut cd_buf = Vec::new();
    for rec in &central {
        cd_buf.extend_from_slice(&0x0201_4b50u32.to_le_bytes()); // central header sig
        cd_buf.extend_from_slice(&20u16.to_le_bytes()); // version made by
        cd_buf.extend_from_slice(&20u16.to_le_bytes()); // version needed
        cd_buf.extend_from_slice(&FLAGS.to_le_bytes());
        cd_buf.extend_from_slice(&METHOD_STORE.to_le_bytes());
        cd_buf.extend_from_slice(&0u16.to_le_bytes()); // mod time
        cd_buf.extend_from_slice(&0x5821u16.to_le_bytes()); // mod date
        cd_buf.extend_from_slice(&rec.crc32.to_le_bytes());
        cd_buf.extend_from_slice(&rec.size.to_le_bytes());
        cd_buf.extend_from_slice(&rec.size.to_le_bytes());
        cd_buf.extend_from_slice(&(rec.name.len() as u16).to_le_bytes());
        cd_buf.extend_from_slice(&0u16.to_le_bytes()); // extra len
        cd_buf.extend_from_slice(&0u16.to_le_bytes()); // comment len
        cd_buf.extend_from_slice(&0u16.to_le_bytes()); // disk start
        cd_buf.extend_from_slice(&0u16.to_le_bytes()); // internal attrs
        cd_buf.extend_from_slice(&0u32.to_le_bytes()); // external attrs
        cd_buf.extend_from_slice(&rec.local_offset.to_le_bytes());
        cd_buf.extend_from_slice(&rec.name);
    }
    let cd_size = cd_buf.len() as u32;
    let count = (central.len().min(u16::MAX as usize)) as u16;

    // End of Central Directory (22 bytes)
    cd_buf.extend_from_slice(&0x0605_4b50u32.to_le_bytes());
    cd_buf.extend_from_slice(&0u16.to_le_bytes()); // disk num
    cd_buf.extend_from_slice(&0u16.to_le_bytes()); // cd disk
    cd_buf.extend_from_slice(&count.to_le_bytes());
    cd_buf.extend_from_slice(&count.to_le_bytes());
    cd_buf.extend_from_slice(&cd_size.to_le_bytes());
    cd_buf.extend_from_slice(&cd_offset.to_le_bytes());
    cd_buf.extend_from_slice(&0u16.to_le_bytes()); // comment len

    let _ = tx.blocking_send(Ok(cd_buf));
}

fn pct_encode_utf8(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for b in s.as_bytes() {
        if b.is_ascii_alphanumeric() || matches!(b, b'-' | b'.' | b'_' | b'~') {
            out.push(*b as char);
        } else {
            out.push_str(&format!("%{b:02X}"));
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn streaming_zip_writes_valid_structure() {
        let tmp = tempfile::TempDir::new().unwrap();
        let f1 = tmp.path().join("a.txt");
        let f2 = tmp.path().join("b.txt");
        std::fs::write(&f1, b"hello yukipan").unwrap();
        std::fs::write(&f2, b"second file").unwrap();

        let resp = stream_zip_response(
            "测试包.zip",
            vec![
                ZipEntrySpec {
                    archive_path: "中文/a.txt".into(),
                    disk_path: f1,
                },
                ZipEntrySpec {
                    archive_path: "b.txt".into(),
                    disk_path: f2,
                },
            ],
        );
        let bytes = axum::body::to_bytes(resp.into_body(), usize::MAX)
            .await
            .unwrap();
        assert!(bytes.starts_with(b"PK\x03\x04"));
        // EOCD 末尾 22 字节应以 PK\x05\x06 开头且包含 2 个条目
        let eocd = &bytes[bytes.len() - 22..];
        assert_eq!(&eocd[0..4], b"PK\x05\x06");
        assert_eq!(u16::from_le_bytes([eocd[8], eocd[9]]), 2);
    }
}
