//! 图床域 (文档第 3、6 章): 相册、图片指向、标签、富元数据与多维检索。
//!
//! 图床没有目录树, 列表以库为准; 盘上的公开文件 (public/images/<public_name>)
//! 与指向行的生命周期由 API 层组合维护。这些方法全是纯库操作, 挂在 [`Store`] 上。

use chrono::{DateTime, NaiveDate, Utc};
use uuid::Uuid;

use crate::{Result, Store, StoreError, sql_safe};

/// 默认相册名 (上传/秒传/分享不指定相册时落入, 懒建)。
pub const DEFAULT_ALBUM_NAME: &str = "默认相册";

/// 相册视图 (管理侧)。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Album {
    pub id: Uuid,
    pub user_id: Uuid,
    pub name: String,
    pub description: String,
    pub cover_image_id: Option<Uuid>,
    pub sort_order: i32,
    pub is_default: bool,
}

/// 相册摘要 (公开列表用): 带图片数、简介、排序与封面公开名。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AlbumSummary {
    pub id: Uuid,
    pub name: String,
    pub description: String,
    pub cover_image_id: Option<Uuid>,
    pub sort_order: i32,
    pub is_default: bool,
    pub image_count: u64,
    /// 封面图的 public_name (优先自定义封面, 否则册里最新一张), 空册为 None。
    pub cover: Option<String>,
}

/// 相册元数据修改载荷。
#[derive(Debug, Clone, Default)]
pub struct AlbumMetaPatch {
    pub name: Option<String>,
    pub description: Option<String>,
    /// `None`: 不改; `Some(None)`: 清除自定义封面恢复自动最新图; `Some(Some(id))`: 指定封面图。
    pub cover_image_id: Option<Option<Uuid>>,
    pub sort_order: Option<i32>,
    /// `Some(true)`: 将该相册设为默认相册。
    pub set_default: Option<bool>,
}

/// 删除相册策略。
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum AlbumDeleteMode {
    /// 仅当相册为空时删除（含空默认相册）；非空报 `AlbumNotEmpty`。
    EmptyOnly,
    /// 将相册内图片迁移至目标相册（None 表示默认相册）后再删相册。
    MoveToAlbum(Option<Uuid>),
    /// 删除相册并连同移除本册全部图床指向（私有区不受影响）。
    DeleteImages,
}

/// 标签摘要 (公开列表用): 带使用次数。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TagSummary {
    pub id: Uuid,
    pub name: String,
    pub count: u64,
}

/// 时间线月份桶 (YYYY-MM + 数量)。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct MonthBucket {
    pub month: String,
    pub count: u64,
}

/// 画幅方向筛选。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ImageOrientation {
    Landscape,
    Portrait,
    Square,
}

impl ImageOrientation {
    pub fn parse(raw: &str) -> Option<Self> {
        match raw.trim().to_ascii_lowercase().as_str() {
            "landscape" => Some(Self::Landscape),
            "portrait" => Some(Self::Portrait),
            "square" => Some(Self::Square),
            _ => None,
        }
    }

    fn as_sql_tag(self) -> &'static str {
        match self {
            Self::Landscape => "landscape",
            Self::Portrait => "portrait",
            Self::Square => "square",
        }
    }
}

/// 图片排序方式。
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub enum ImageSort {
    #[default]
    Newest,
    Oldest,
    Taken,
    Size,
    Title,
}

impl ImageSort {
    pub fn parse(raw: &str) -> Self {
        match raw.trim().to_ascii_lowercase().as_str() {
            "oldest" => Self::Oldest,
            "taken" => Self::Taken,
            "size" => Self::Size,
            "title" => Self::Title,
            _ => Self::Newest,
        }
    }

    fn order_by_sql(self) -> &'static str {
        match self {
            Self::Newest => "i.created_at DESC, i.id DESC",
            Self::Oldest => "i.created_at ASC, i.id ASC",
            Self::Taken => "COALESCE(i.taken_at, i.created_at) DESC, i.id DESC",
            Self::Size => "b.size DESC, i.created_at DESC, i.id DESC",
            Self::Title => {
                "LOWER(CASE WHEN i.title <> '' THEN i.title ELSE i.orig_name END) ASC, i.created_at DESC, i.id DESC"
            }
        }
    }
}

/// 图片墙多维查询条件。
#[derive(Debug, Clone, Default)]
pub struct ImageListFilter {
    pub album_id: Option<Uuid>,
    pub tag_norms: Vec<String>,
    pub q: Option<String>,
    pub favorite: Option<bool>,
    pub orientation: Option<ImageOrientation>,
    pub month: Option<String>,
    pub sort: ImageSort,
}

/// 单图元数据局部更新载荷。
#[derive(Debug, Clone, Default)]
pub struct ImageMetaPatch {
    pub title: Option<String>,
    pub description: Option<String>,
    /// `None`: 不改; `Some(None)`: 清空拍摄时间; `Some(Some(dt))`: 设置拍摄时间。
    pub taken_at: Option<Option<DateTime<Utc>>>,
    pub is_favorite: Option<bool>,
    pub album_id: Option<Uuid>,
}

/// 多选批量元数据修改载荷。
#[derive(Debug, Clone, Default)]
pub struct BatchImagePatch {
    pub is_favorite: Option<bool>,
    pub album_id: Option<Uuid>,
    pub add_tags: Option<Vec<String>>,
    pub remove_tags: Option<Vec<String>>,
    pub title_prefix: Option<String>,
}

/// 图片指向 (墙上的一张图)。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ImageRef {
    pub id: Uuid,
    pub album_id: Uuid,
    pub album_name: String,
    pub public_name: String,
    pub orig_name: String,
    pub title: String,
    pub description: String,
    pub taken_at: Option<DateTime<Utc>>,
    pub width: Option<i32>,
    pub height: Option<i32>,
    pub is_favorite: bool,
    pub sha256: String,
    pub size: u64,
    pub tags: Vec<String>,
    pub created_at: DateTime<Utc>,
}

/// 标签名规范化: trim + 折叠内部空白 + 小写 (文档第 6 章「名字规范化后唯一」)。
pub fn normalize_tag_name(name: &str) -> String {
    name.split_whitespace().collect::<Vec<_>>().join(" ").to_lowercase()
}

/// `YYYY-MM` 解析为半开区间 `[start, next_month_start)` (UTC)。
pub fn parse_month_range(ym: &str) -> Option<(DateTime<Utc>, DateTime<Utc>)> {
    let trimmed = ym.trim();
    let (y_str, m_str) = trimmed.split_once('-')?;
    if y_str.len() != 4 || m_str.len() != 2 {
        return None;
    }
    let y: i32 = y_str.parse().ok()?;
    let m: u32 = m_str.parse().ok()?;
    let start_date = NaiveDate::from_ymd_opt(y, m, 1)?;
    let (ny, nm) = if m == 12 { (y + 1, 1) } else { (y, m + 1) };
    let end_date = NaiveDate::from_ymd_opt(ny, nm, 1)?;
    let start = start_date.and_hms_opt(0, 0, 0)?.and_utc();
    let end = end_date.and_hms_opt(0, 0, 0)?.and_utc();
    Some((start, end))
}

fn escape_like(raw: &str) -> String {
    let mut out = String::with_capacity(raw.len());
    for ch in raw.chars() {
        match ch {
            '\\' | '%' | '_' => {
                out.push('\\');
                out.push(ch);
            }
            _ => out.push(ch),
        }
    }
    out
}

/// image_refs 联查的公共 SELECT (相册名、大小、富元数据、标签数组)。
const IMAGE_SELECT: &str = "
    SELECT i.id, i.album_id, a.name, i.public_name, i.orig_name,
           i.title, i.description, i.taken_at, i.width, i.height, i.is_favorite,
           i.sha256, b.size,
           COALESCE((SELECT array_agg(t.name ORDER BY t.name)
                     FROM image_tags it JOIN tags t ON t.id = it.tag_id
                     WHERE it.image_id = i.id), '{}'),
           i.created_at
    FROM image_refs i
    JOIN albums a ON a.id = i.album_id
    JOIN blobs b ON b.sha256 = i.sha256";

type ImageRow = (
    Uuid,
    Uuid,
    String,
    String,
    String,
    String,
    String,
    Option<DateTime<Utc>>,
    Option<i32>,
    Option<i32>,
    bool,
    String,
    i64,
    Vec<String>,
    DateTime<Utc>,
);

fn row_to_image(r: ImageRow) -> ImageRef {
    ImageRef {
        id: r.0,
        album_id: r.1,
        album_name: r.2,
        public_name: r.3,
        orig_name: r.4,
        title: r.5,
        description: r.6,
        taken_at: r.7,
        width: r.8,
        height: r.9,
        is_favorite: r.10,
        sha256: r.11,
        size: r.12 as u64,
        tags: r.13,
        created_at: r.14,
    }
}

impl Store {
    /// 建相册。重名报 [`StoreError::AlbumNameTaken`]。
    pub async fn create_album(&self, user_id: Uuid, name: &str) -> Result<Album> {
        let row = sqlx::query_as::<_, (Uuid, Uuid, String, String, Option<Uuid>, i32, bool)>(
            "INSERT INTO albums (user_id, name) VALUES ($1, $2)
             RETURNING id, user_id, name, description, cover_image_id, sort_order, is_default",
        )
        .bind(user_id)
        .bind(name)
        .fetch_one(&self.pool)
        .await
        .map_err(|e| {
            if let sqlx::Error::Database(db) = &e
                && db.is_unique_violation()
            {
                return StoreError::AlbumNameTaken;
            }
            StoreError::Db(e)
        })?;
        Ok(Album {
            id: row.0,
            user_id: row.1,
            name: row.2,
            description: row.3,
            cover_image_id: row.4,
            sort_order: row.5,
            is_default: row.6,
        })
    }

    /// 取默认相册, 没有就懒建 (首次上传/分享时)。
    pub async fn ensure_default_album(&self, user_id: Uuid) -> Result<Album> {
        if let Some(a) = self.find_album(user_id, true).await? {
            return Ok(a);
        }
        sqlx::query(
            "INSERT INTO albums (user_id, name, is_default) VALUES ($1, $2, true)
             ON CONFLICT (user_id, name) DO NOTHING",
        )
        .bind(user_id)
        .bind(DEFAULT_ALBUM_NAME)
        .execute(&self.pool)
        .await?;
        let album = self
            .find_album_by_name(user_id, DEFAULT_ALBUM_NAME)
            .await?
            .expect("刚插入或并发插入的默认相册必然存在");
        if album.is_default {
            return Ok(album);
        }
        let row = sqlx::query_as::<_, (Uuid, Uuid, String, String, Option<Uuid>, i32, bool)>(
            "UPDATE albums SET is_default = true WHERE id = $1
             RETURNING id, user_id, name, description, cover_image_id, sort_order, is_default",
        )
        .bind(album.id)
        .fetch_one(&self.pool)
        .await?;
        Ok(Album {
            id: row.0,
            user_id: row.1,
            name: row.2,
            description: row.3,
            cover_image_id: row.4,
            sort_order: row.5,
            is_default: row.6,
        })
    }

    async fn find_album(&self, user_id: Uuid, is_default: bool) -> Result<Option<Album>> {
        let row = sqlx::query_as::<_, (Uuid, Uuid, String, String, Option<Uuid>, i32, bool)>(
            "SELECT id, user_id, name, description, cover_image_id, sort_order, is_default FROM albums
             WHERE user_id = $1 AND is_default = $2 LIMIT 1",
        )
        .bind(user_id)
        .bind(is_default)
        .fetch_optional(&self.pool)
        .await?;
        Ok(row.map(|r| Album {
            id: r.0,
            user_id: r.1,
            name: r.2,
            description: r.3,
            cover_image_id: r.4,
            sort_order: r.5,
            is_default: r.6,
        }))
    }

    pub async fn find_album_by_name(&self, user_id: Uuid, name: &str) -> Result<Option<Album>> {
        let row = sqlx::query_as::<_, (Uuid, Uuid, String, String, Option<Uuid>, i32, bool)>(
            "SELECT id, user_id, name, description, cover_image_id, sort_order, is_default FROM albums
             WHERE user_id = $1 AND name = $2",
        )
        .bind(user_id)
        .bind(name)
        .fetch_optional(&self.pool)
        .await?;
        Ok(row.map(|r| Album {
            id: r.0,
            user_id: r.1,
            name: r.2,
            description: r.3,
            cover_image_id: r.4,
            sort_order: r.5,
            is_default: r.6,
        }))
    }

    /// 按名查找或新建相册，返回 `(album, created)`。
    pub async fn find_or_create_album(&self, user_id: Uuid, name: &str) -> Result<(Album, bool)> {
        if let Some(a) = self.find_album_by_name(user_id, name).await? {
            return Ok((a, false));
        }
        match self.create_album(user_id, name).await {
            Ok(a) => Ok((a, true)),
            Err(StoreError::AlbumNameTaken) => {
                let a = self
                    .find_album_by_name(user_id, name)
                    .await?
                    .expect("并发冲突后同名相册必然存在");
                Ok((a, false))
            }
            Err(e) => Err(e),
        }
    }

    /// 按 id 取单个相册摘要（图片数、简介、排序与封面）。
    pub async fn get_album_summary(&self, album_id: Uuid) -> Result<Option<AlbumSummary>> {
        let row = sqlx::query_as::<
            _,
            (Uuid, String, String, Option<Uuid>, i32, bool, i64, Option<String>),
        >(
            "SELECT a.id, a.name, a.description, a.cover_image_id, a.sort_order, a.is_default, COUNT(i.id),
                    COALESCE(
                        (SELECT ic.public_name FROM image_refs ic
                         WHERE ic.id = a.cover_image_id AND ic.album_id = a.id),
                        (SELECT i2.public_name FROM image_refs i2
                         WHERE i2.album_id = a.id ORDER BY i2.created_at DESC LIMIT 1)
                    )
             FROM albums a LEFT JOIN image_refs i ON i.album_id = a.id
             WHERE a.id = $1
             GROUP BY a.id",
        )
        .bind(album_id)
        .fetch_optional(&self.pool)
        .await?;
        Ok(row.map(|r| AlbumSummary {
            id: r.0,
            name: r.1,
            description: r.2,
            cover_image_id: r.3,
            sort_order: r.4,
            is_default: r.5,
            image_count: r.6 as u64,
            cover: r.7,
        }))
    }

    /// 修改相册元数据（改名、简介、自定义封面、排序权重、设为默认），限本人。
    pub async fn update_album(
        &self,
        user_id: Uuid,
        album_id: Uuid,
        patch: &AlbumMetaPatch,
    ) -> Result<AlbumSummary> {
        let row = sqlx::query_as::<_, (String, String, Option<Uuid>, i32)>(
            "SELECT name, description, cover_image_id, sort_order
             FROM albums WHERE id = $1 AND user_id = $2",
        )
        .bind(album_id)
        .bind(user_id)
        .fetch_optional(&self.pool)
        .await?;
        let Some((cur_name, cur_desc, cur_cover, cur_order)) = row else {
            return Err(StoreError::AlbumNotFound);
        };

        let next_name = patch
            .name
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .unwrap_or(&cur_name);
        let next_desc = patch
            .description
            .as_deref()
            .map(str::trim)
            .unwrap_or(&cur_desc);
        let next_order = patch.sort_order.unwrap_or(cur_order);
        let next_cover = match patch.cover_image_id {
            Some(Some(img_id)) => {
                // 校验该图片确实位于本相册内
                let ok: bool = sqlx::query_scalar(
                    "SELECT EXISTS(SELECT 1 FROM image_refs WHERE id = $1 AND album_id = $2)",
                )
                .bind(img_id)
                .bind(album_id)
                .fetch_one(&self.pool)
                .await?;
                if !ok {
                    return Err(StoreError::ImageNotFound);
                }
                Some(img_id)
            }
            Some(None) => None,
            None => cur_cover,
        };

        let mut tx = self.pool.begin().await?;
        if patch.set_default == Some(true) {
            sqlx::query("UPDATE albums SET is_default = false WHERE user_id = $1 AND is_default = true AND id <> $2")
                .bind(user_id)
                .bind(album_id)
                .execute(&mut *tx)
                .await?;
            sqlx::query("UPDATE albums SET is_default = true WHERE id = $1 AND user_id = $2")
                .bind(album_id)
                .bind(user_id)
                .execute(&mut *tx)
                .await?;
        }
        sqlx::query(
            "UPDATE albums
             SET name = $3, description = $4, cover_image_id = $5, sort_order = $6
             WHERE id = $1 AND user_id = $2",
        )
        .bind(album_id)
        .bind(user_id)
        .bind(next_name)
        .bind(next_desc)
        .bind(next_cover)
        .bind(next_order)
        .execute(&mut *tx)
        .await
        .map_err(|e| {
            if let sqlx::Error::Database(db) = &e
                && db.is_unique_violation()
            {
                return StoreError::AlbumNameTaken;
            }
            StoreError::Db(e)
        })?;
        tx.commit().await?;

        Ok(self
            .get_album_summary(album_id)
            .await?
            .expect("刚更新的相册必然存在"))
    }

    /// 列出指定相册内全部图片的原始文件名 (重名预检用, 限本人)。
    pub async fn list_album_orig_names(&self, user_id: Uuid, album_id: Uuid) -> Result<Vec<String>> {
        if !self.album_owned(user_id, album_id).await? {
            return Err(StoreError::AlbumNotFound);
        }
        let rows: Vec<(String,)> =
            sqlx::query_as("SELECT orig_name FROM image_refs WHERE album_id = $1 ORDER BY created_at DESC")
                .bind(album_id)
                .fetch_all(&self.pool)
                .await?;
        Ok(rows.into_iter().map(|(n,)| n).collect())
    }

    /// 列出某相册内全部 `(orig_name, sha256)` 供流式打包 ZIP 下载使用。
    pub async fn list_images_in_album_for_zip(&self, album_id: Uuid) -> Result<Vec<(String, String)>> {
        let rows: Vec<(String, String)> = sqlx::query_as(
            "SELECT orig_name, sha256 FROM image_refs WHERE album_id = $1 ORDER BY created_at ASC, id ASC",
        )
        .bind(album_id)
        .fetch_all(&self.pool)
        .await?;
        Ok(rows)
    }

    /// 按 sha256 反查当前用户图床中所有引用该内容的图片 `(image_id, album_id, album_name, orig_name)`。
    pub async fn find_image_refs_by_sha256(
        &self,
        user_id: Uuid,
        sha256: &str,
    ) -> Result<Vec<(Uuid, Uuid, String, String)>> {
        let rows: Vec<(Uuid, Uuid, String, String)> = sqlx::query_as(
            "SELECT i.id, i.album_id, a.name, i.orig_name
             FROM image_refs i JOIN albums a ON a.id = i.album_id
             WHERE a.user_id = $1 AND i.sha256 = $2
             ORDER BY i.created_at DESC",
        )
        .bind(user_id)
        .bind(sha256)
        .fetch_all(&self.pool)
        .await?;
        Ok(rows)
    }

    /// 批量按 hash 查当前用户在图床中已存在的图片 `(sha256, album_id, album_name, orig_name)`。
    pub async fn find_images_by_hashes(
        &self,
        user_id: Uuid,
        hashes: &[String],
    ) -> Result<Vec<(String, Uuid, String, String)>> {
        if hashes.is_empty() {
            return Ok(Vec::new());
        }
        let rows: Vec<(String, Uuid, String, String)> = sqlx::query_as(
            "SELECT i.sha256, i.album_id, a.name, i.orig_name
             FROM image_refs i
             JOIN albums a ON a.id = i.album_id
             WHERE a.user_id = $1 AND i.sha256 = ANY($2)
             ORDER BY i.created_at DESC",
        )
        .bind(user_id)
        .bind(hashes)
        .fetch_all(&self.pool)
        .await?;
        Ok(rows)
    }

    /// 公开: 全部相册 (按自定义 sort_order 降序、默认相册置顶、创建时间升序), 带图片数与封面。
    pub async fn list_albums(&self) -> Result<Vec<AlbumSummary>> {
        let rows = sqlx::query_as::<
            _,
            (Uuid, String, String, Option<Uuid>, i32, bool, i64, Option<String>),
        >(
            "SELECT a.id, a.name, a.description, a.cover_image_id, a.sort_order, a.is_default, COUNT(i.id),
                    COALESCE(
                        (SELECT ic.public_name FROM image_refs ic
                         WHERE ic.id = a.cover_image_id AND ic.album_id = a.id),
                        (SELECT i2.public_name FROM image_refs i2
                         WHERE i2.album_id = a.id ORDER BY i2.created_at DESC LIMIT 1)
                    )
             FROM albums a LEFT JOIN image_refs i ON i.album_id = a.id
             GROUP BY a.id
             ORDER BY a.sort_order DESC, a.is_default DESC, a.created_at ASC",
        )
        .fetch_all(&self.pool)
        .await?;
        Ok(rows
            .into_iter()
            .map(|r| AlbumSummary {
                id: r.0,
                name: r.1,
                description: r.2,
                cover_image_id: r.3,
                sort_order: r.4,
                is_default: r.5,
                image_count: r.6 as u64,
                cover: r.7,
            })
            .collect())
    }

    /// 删空相册 (兼容接口): 空默认相册同样允许删除；非空报 [`StoreError::AlbumNotEmpty`]。
    pub async fn delete_album(&self, user_id: Uuid, album_id: Uuid) -> Result<()> {
        self.delete_album_with_mode(user_id, album_id, AlbumDeleteMode::EmptyOnly)
            .await?;
        Ok(())
    }

    /// 按指定策略删除相册 (限本人)，返回因 `DeleteImages` 需要清盘/减账的图片指向列表。
    pub async fn delete_album_with_mode(
        &self,
        user_id: Uuid,
        album_id: Uuid,
        mode: AlbumDeleteMode,
    ) -> Result<Vec<ImageRef>> {
        if !self.album_owned(user_id, album_id).await? {
            return Err(StoreError::AlbumNotFound);
        }

        match mode {
            AlbumDeleteMode::EmptyOnly => {
                let deleted = sqlx::query(
                    "DELETE FROM albums
                     WHERE id = $1 AND user_id = $2
                       AND NOT EXISTS (SELECT 1 FROM image_refs WHERE album_id = albums.id)",
                )
                .bind(album_id)
                .bind(user_id)
                .execute(&self.pool)
                .await?
                .rows_affected();
                if deleted == 0 {
                    return Err(StoreError::AlbumNotEmpty);
                }
                Ok(Vec::new())
            }
            AlbumDeleteMode::MoveToAlbum(target_opt) => {
                let target_id = match target_opt {
                    Some(tid) if tid != album_id => {
                        if !self.album_owned(user_id, tid).await? {
                            return Err(StoreError::AlbumNotFound);
                        }
                        tid
                    }
                    Some(_) => return Err(StoreError::AlbumNotFound),
                    None => {
                        let def = self.ensure_default_album(user_id).await?;
                        if def.id == album_id {
                            return Err(StoreError::DefaultAlbumForbidden);
                        }
                        def.id
                    }
                };
                let mut tx = self.pool.begin().await?;
                sqlx::query("UPDATE image_refs SET album_id = $2 WHERE album_id = $1")
                    .bind(album_id)
                    .bind(target_id)
                    .execute(&mut *tx)
                    .await?;
                sqlx::query("DELETE FROM albums WHERE id = $1 AND user_id = $2")
                    .bind(album_id)
                    .bind(user_id)
                    .execute(&mut *tx)
                    .await?;
                tx.commit().await?;
                Ok(Vec::new())
            }
            AlbumDeleteMode::DeleteImages => {
                let mut tx = self.pool.begin().await?;
                let rows = sqlx::query_as::<_, ImageRow>(sql_safe(format!(
                    "{IMAGE_SELECT} WHERE i.album_id = $1"
                )))
                .bind(album_id)
                .fetch_all(&mut *tx)
                .await?;
                let removed: Vec<ImageRef> = rows.into_iter().map(row_to_image).collect();
                sqlx::query("DELETE FROM image_refs WHERE album_id = $1")
                    .bind(album_id)
                    .execute(&mut *tx)
                    .await?;
                sqlx::query("DELETE FROM albums WHERE id = $1 AND user_id = $2")
                    .bind(album_id)
                    .bind(user_id)
                    .execute(&mut *tx)
                    .await?;
                prune_orphan_tags_tx(&mut tx, user_id).await?;
                tx.commit().await?;
                Ok(removed)
            }
        }
    }

    /// 重命名标签（若规范化名与已有标签重合，自动合并两者的图片关联），限本人。
    pub async fn rename_tag(
        &self,
        user_id: Uuid,
        tag_id: Uuid,
        new_name: &str,
    ) -> Result<TagSummary> {
        let display = new_name.split_whitespace().collect::<Vec<_>>().join(" ");
        let norm = display.to_lowercase();
        let mut tx = self.pool.begin().await?;
        let exists: bool = sqlx::query_scalar(
            "SELECT EXISTS(SELECT 1 FROM tags WHERE id = $1 AND user_id = $2)",
        )
        .bind(tag_id)
        .bind(user_id)
        .fetch_one(&mut *tx)
        .await?;
        if !exists {
            return Err(StoreError::ImageNotFound);
        }
        let existing_target: Option<(Uuid,)> = sqlx::query_as(
            "SELECT id FROM tags WHERE user_id = $1 AND name_norm = $2 AND id <> $3",
        )
        .bind(user_id)
        .bind(&norm)
        .bind(tag_id)
        .fetch_optional(&mut *tx)
        .await?;

        let final_id = if let Some((target_id,)) = existing_target {
            sqlx::query(
                "INSERT INTO image_tags (image_id, tag_id)
                 SELECT image_id, $2 FROM image_tags WHERE tag_id = $1
                 ON CONFLICT DO NOTHING",
            )
            .bind(tag_id)
            .bind(target_id)
            .execute(&mut *tx)
            .await?;
            sqlx::query("DELETE FROM tags WHERE id = $1")
                .bind(tag_id)
                .execute(&mut *tx)
                .await?;
            sqlx::query("UPDATE tags SET name = $2 WHERE id = $1")
                .bind(target_id)
                .bind(&display)
                .execute(&mut *tx)
                .await?;
            target_id
        } else {
            sqlx::query("UPDATE tags SET name = $2, name_norm = $3 WHERE id = $1")
                .bind(tag_id)
                .bind(&display)
                .bind(&norm)
                .execute(&mut *tx)
                .await?;
            tag_id
        };

        let (name, count): (String, i64) = sqlx::query_as(
            "SELECT t.name, COUNT(it.image_id)
             FROM tags t LEFT JOIN image_tags it ON it.tag_id = t.id
             WHERE t.id = $1 GROUP BY t.id",
        )
        .bind(final_id)
        .fetch_one(&mut *tx)
        .await?;
        tx.commit().await?;
        Ok(TagSummary {
            id: final_id,
            name,
            count: count as u64,
        })
    }

    /// 删除指定标签（级联解除图片关联），限本人。
    pub async fn delete_tag(&self, user_id: Uuid, tag_id: Uuid) -> Result<bool> {
        let n = sqlx::query("DELETE FROM tags WHERE id = $1 AND user_id = $2")
            .bind(tag_id)
            .bind(user_id)
            .execute(&self.pool)
            .await?
            .rows_affected();
        Ok(n > 0)
    }

    /// 公开: 全部标签 (单用户应用), 带使用次数, 按热度降序 + 名称升序排列。
    pub async fn list_tags(&self) -> Result<Vec<TagSummary>> {
        let rows = sqlx::query_as::<_, (Uuid, String, i64)>(
            "SELECT t.id, t.name, COUNT(it.image_id)
             FROM tags t JOIN image_tags it ON it.tag_id = t.id
             GROUP BY t.id
             HAVING COUNT(it.image_id) > 0
             ORDER BY COUNT(it.image_id) DESC, t.name ASC",
        )
        .fetch_all(&self.pool)
        .await?;
        Ok(rows
            .into_iter()
            .map(|r| TagSummary {
                id: r.0,
                name: r.1,
                count: r.2 as u64,
            })
            .collect())
    }

    /// 公开: 已有图片的月份统计 (按 `COALESCE(taken_at, created_at)` UTC 分组，倒序)。
    pub async fn list_image_months(&self, album_id: Option<Uuid>) -> Result<Vec<MonthBucket>> {
        let rows = sqlx::query_as::<_, (String, i64)>(
            "SELECT to_char(COALESCE(i.taken_at, i.created_at) AT TIME ZONE 'UTC', 'YYYY-MM') AS ym,
                    COUNT(*) AS cnt
             FROM image_refs i
             WHERE ($1::uuid IS NULL OR i.album_id = $1)
             GROUP BY ym
             ORDER BY ym DESC",
        )
        .bind(album_id)
        .fetch_all(&self.pool)
        .await?;
        Ok(rows
            .into_iter()
            .map(|(month, cnt)| MonthBucket {
                month,
                count: cnt as u64,
            })
            .collect())
    }

    /// 该用户墙上是否已有此 hash 的图 (任一相册)。
    pub async fn find_image_by_hash(
        &self,
        user_id: Uuid,
        sha256: &str,
    ) -> Result<Option<ImageRef>> {
        let row = sqlx::query_as::<_, ImageRow>(
            sql_safe(format!("{IMAGE_SELECT} WHERE a.user_id = $1 AND i.sha256 = $2 LIMIT 1")),
        )
        .bind(user_id)
        .bind(sha256)
        .fetch_optional(&self.pool)
        .await?;
        Ok(row.map(row_to_image))
    }

    /// 该用户在指定相册里是否已有此 hash 的图。
    pub async fn find_image_in_album(
        &self,
        user_id: Uuid,
        album_id: Uuid,
        sha256: &str,
    ) -> Result<Option<ImageRef>> {
        let row = sqlx::query_as::<_, ImageRow>(
            sql_safe(format!("{IMAGE_SELECT} WHERE a.user_id = $1 AND i.album_id = $2 AND i.sha256 = $3 LIMIT 1")),
        )
        .bind(user_id)
        .bind(album_id)
        .bind(sha256)
        .fetch_optional(&self.pool)
        .await?;
        Ok(row.map(row_to_image))
    }

    /// 校验相册归属 (挂图/改相册前)。
    pub async fn album_owned(&self, user_id: Uuid, album_id: Uuid) -> Result<bool> {
        let (yes,): (bool,) =
            sqlx::query_as("SELECT EXISTS(SELECT 1 FROM albums WHERE id = $1 AND user_id = $2)")
                .bind(album_id)
                .bind(user_id)
                .fetch_one(&self.pool)
                .await?;
        Ok(yes)
    }

    /// 插一条图片指向（默认空标题/空描述/无探测值；保留向后兼容签名）。
    pub async fn insert_image(
        &self,
        album_id: Uuid,
        public_name: &str,
        orig_name: &str,
        sha256: &str,
    ) -> Result<ImageRef> {
        self.insert_image_with_meta(
            album_id,
            public_name,
            orig_name,
            sha256,
            "",
            "",
            None,
            None,
            None,
        )
        .await
    }

    /// 插一条带富元数据与探测尺寸的图片指向。
    #[allow(clippy::too_many_arguments)]
    pub async fn insert_image_with_meta(
        &self,
        album_id: Uuid,
        public_name: &str,
        orig_name: &str,
        sha256: &str,
        title: &str,
        description: &str,
        taken_at: Option<DateTime<Utc>>,
        width: Option<i32>,
        height: Option<i32>,
    ) -> Result<ImageRef> {
        let (id,): (Uuid,) = sqlx::query_as(
            "INSERT INTO image_refs
                (album_id, public_name, orig_name, sha256, title, description, taken_at, width, height)
             VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9)
             RETURNING id",
        )
        .bind(album_id)
        .bind(public_name)
        .bind(orig_name)
        .bind(sha256)
        .bind(title)
        .bind(description)
        .bind(taken_at)
        .bind(width)
        .bind(height)
        .fetch_one(&self.pool)
        .await
        .map_err(|e| {
            if let sqlx::Error::Database(db) = &e
                && db.is_foreign_key_violation()
            {
                return StoreError::BlobNotFound;
            }
            StoreError::Db(e)
        })?;
        Ok(self.get_image(id).await?.expect("刚插入的图必然存在"))
    }

    /// 回填存量图片的宽高与拍摄时间 (仅在原字段为空时填充，不覆盖用户手工修改的 taken_at)。
    pub async fn update_image_probe(
        &self,
        image_id: Uuid,
        width: Option<i32>,
        height: Option<i32>,
        taken_at: Option<DateTime<Utc>>,
    ) -> Result<()> {
        sqlx::query(
            "UPDATE image_refs
             SET width = COALESCE(width, $2),
                 height = COALESCE(height, $3),
                 taken_at = COALESCE(taken_at, $4)
             WHERE id = $1",
        )
        .bind(image_id)
        .bind(width)
        .bind(height)
        .bind(taken_at)
        .execute(&self.pool)
        .await?;
        Ok(())
    }

    /// 全量图片指向的 (public_name, sha256) — 保留旧签名兼容。
    pub async fn list_all_image_refs(&self) -> Result<Vec<(String, String)>> {
        let rows: Vec<(String, String)> =
            sqlx::query_as("SELECT public_name, sha256 FROM image_refs ORDER BY created_at")
                .fetch_all(&self.pool)
                .await?;
        Ok(rows)
    }

    /// 全量图片指向（供 `yukipan thumbs rebuild` 补生成缩略图并回填缺失宽高/EXIF）。
    pub async fn list_all_image_refs_for_rebuild(
        &self,
    ) -> Result<Vec<(Uuid, String, String, Option<i32>, Option<DateTime<Utc>>)>> {
        let rows = sqlx::query_as(
            "SELECT id, public_name, sha256, width, taken_at FROM image_refs ORDER BY created_at",
        )
        .fetch_all(&self.pool)
        .await?;
        Ok(rows)
    }

    /// 按 id 取图 (不限归属, 内部用)。
    pub async fn get_image(&self, image_id: Uuid) -> Result<Option<ImageRef>> {
        let row =
            sqlx::query_as::<_, ImageRow>(sql_safe(format!("{IMAGE_SELECT} WHERE i.id = $1")))
                .bind(image_id)
                .fetch_optional(&self.pool)
                .await?;
        Ok(row.map(row_to_image))
    }

    /// 公开: 兼容旧签名的图片列表查询。
    pub async fn list_images(
        &self,
        album_id: Option<Uuid>,
        tag_norm: Option<&str>,
        page: u32,
        per_page: u32,
    ) -> Result<(Vec<ImageRef>, u64)> {
        let filter = ImageListFilter {
            album_id,
            tag_norms: tag_norm.map(|t| vec![t.to_string()]).unwrap_or_default(),
            ..Default::default()
        };
        self.list_images_filtered(&filter, page, per_page).await
    }

    /// 公开: 多维检索图片墙（相册 / 多标签 AND / 全字段搜索 / 星标 / 画幅 / 月份 / 多排序）。
    pub async fn list_images_filtered(
        &self,
        filter: &ImageListFilter,
        page: u32,
        per_page: u32,
    ) -> Result<(Vec<ImageRef>, u64)> {
        let mut dedup_tags: Vec<String> = Vec::new();
        for t in &filter.tag_norms {
            let norm = normalize_tag_name(t);
            if !norm.is_empty() && !dedup_tags.contains(&norm) {
                dedup_tags.push(norm);
            }
        }
        let q_pattern = filter
            .q
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(|s| format!("%{}%", escape_like(s)));
        let orient = filter.orientation.map(ImageOrientation::as_sql_tag);
        let (month_start, month_end) = match filter.month.as_deref().and_then(parse_month_range) {
            Some((s, e)) => (Some(s), Some(e)),
            None => (None, None),
        };

        const FILTER_SQL: &str = "
            ($1::uuid IS NULL OR i.album_id = $1)
            AND (cardinality($2::text[]) = 0 OR (
                SELECT COUNT(DISTINCT t.name_norm)
                FROM image_tags it JOIN tags t ON t.id = it.tag_id
                WHERE it.image_id = i.id AND t.name_norm = ANY($2)
            ) = cardinality($2::text[]))
            AND ($3::text IS NULL
                 OR i.title ILIKE $3 ESCAPE '\\'
                 OR i.orig_name ILIKE $3 ESCAPE '\\'
                 OR i.description ILIKE $3 ESCAPE '\\'
                 OR a.name ILIKE $3 ESCAPE '\\'
                 OR EXISTS(
                     SELECT 1 FROM image_tags it JOIN tags t ON t.id = it.tag_id
                     WHERE it.image_id = i.id AND t.name ILIKE $3 ESCAPE '\\'
                 ))
            AND ($4::boolean IS NULL OR i.is_favorite = $4)
            AND ($5::text IS NULL
                 OR ($5 = 'landscape' AND i.width IS NOT NULL AND i.height IS NOT NULL AND i.width > i.height)
                 OR ($5 = 'portrait'  AND i.width IS NOT NULL AND i.height IS NOT NULL AND i.height > i.width)
                 OR ($5 = 'square'    AND i.width IS NOT NULL AND i.height IS NOT NULL AND i.width = i.height))
            AND ($6::timestamptz IS NULL
                 OR (COALESCE(i.taken_at, i.created_at) >= $6 AND COALESCE(i.taken_at, i.created_at) < $7))";

        let (total,): (i64,) = sqlx::query_as(sql_safe(format!(
            "SELECT COUNT(*) FROM image_refs i JOIN albums a ON a.id = i.album_id WHERE {FILTER_SQL}"
        )))
        .bind(filter.album_id)
        .bind(&dedup_tags)
        .bind(&q_pattern)
        .bind(filter.favorite)
        .bind(orient)
        .bind(month_start)
        .bind(month_end)
        .fetch_one(&self.pool)
        .await?;

        let order_by = filter.sort.order_by_sql();
        let rows = sqlx::query_as::<_, ImageRow>(sql_safe(format!(
            "{IMAGE_SELECT} WHERE {FILTER_SQL} ORDER BY {order_by} LIMIT $8 OFFSET $9"
        )))
        .bind(filter.album_id)
        .bind(&dedup_tags)
        .bind(&q_pattern)
        .bind(filter.favorite)
        .bind(orient)
        .bind(month_start)
        .bind(month_end)
        .bind(i64::from(per_page))
        .bind(i64::from(page.saturating_sub(1)) * i64::from(per_page))
        .fetch_all(&self.pool)
        .await?;

        Ok((rows.into_iter().map(row_to_image).collect(), total as u64))
    }

    /// 修改单张图片的元数据（标题/说明/拍摄时间/星标/移动相册），限本人。
    pub async fn update_image_meta(
        &self,
        user_id: Uuid,
        image_id: Uuid,
        patch: &ImageMetaPatch,
    ) -> Result<ImageRef> {
        let Some(current) = self.get_image(image_id).await? else {
            return Err(StoreError::ImageNotFound);
        };
        if !self.album_owned(user_id, current.album_id).await? {
            return Err(StoreError::ImageNotFound);
        }
        let target_album_id = match patch.album_id {
            Some(aid) if aid != current.album_id => {
                if !self.album_owned(user_id, aid).await? {
                    return Err(StoreError::AlbumNotFound);
                }
                aid
            }
            _ => current.album_id,
        };
        let next_title = patch
            .title
            .as_deref()
            .map(str::trim)
            .unwrap_or(&current.title);
        let next_desc = patch
            .description
            .as_deref()
            .map(str::trim)
            .unwrap_or(&current.description);
        let next_taken = match patch.taken_at {
            Some(v) => v,
            None => current.taken_at,
        };
        let next_fav = patch.is_favorite.unwrap_or(current.is_favorite);

        sqlx::query(
            "UPDATE image_refs
             SET title = $2,
                 description = $3,
                 taken_at = $4,
                 is_favorite = $5,
                 album_id = $6
             WHERE id = $1",
        )
        .bind(image_id)
        .bind(next_title)
        .bind(next_desc)
        .bind(next_taken)
        .bind(next_fav)
        .bind(target_album_id)
        .execute(&self.pool)
        .await?;

        Ok(self.get_image(image_id).await?.expect("刚更新的图必然存在"))
    }

    /// 批量更新多张图片（星标 / 移相册 / 追加标签 / 加标题前缀），限本人。返回成功更新张数。
    pub async fn batch_update_images(
        &self,
        user_id: Uuid,
        ids: &[Uuid],
        patch: &BatchImagePatch,
    ) -> Result<u64> {
        if ids.is_empty() {
            return Ok(0);
        }
        if let Some(aid) = patch.album_id
            && !self.album_owned(user_id, aid).await?
        {
            return Err(StoreError::AlbumNotFound);
        }

        let owned_ids: Vec<(Uuid, String, String)> = sqlx::query_as(
            "SELECT i.id, i.title, i.orig_name
             FROM image_refs i
             JOIN albums a ON a.id = i.album_id
             WHERE a.user_id = $1 AND i.id = ANY($2)",
        )
        .bind(user_id)
        .bind(ids)
        .fetch_all(&self.pool)
        .await?;

        if owned_ids.is_empty() {
            return Ok(0);
        }
        let target_ids: Vec<Uuid> = owned_ids.iter().map(|r| r.0).collect();

        let mut tx = self.pool.begin().await?;

        if let Some(fav) = patch.is_favorite {
            sqlx::query("UPDATE image_refs SET is_favorite = $2 WHERE id = ANY($1)")
                .bind(&target_ids)
                .bind(fav)
                .execute(&mut *tx)
                .await?;
        }

        if let Some(aid) = patch.album_id {
            sqlx::query("UPDATE image_refs SET album_id = $2 WHERE id = ANY($1)")
                .bind(&target_ids)
                .bind(aid)
                .execute(&mut *tx)
                .await?;
        }

        if let Some(prefix_raw) = &patch.title_prefix {
            let prefix = prefix_raw.trim();
            if !prefix.is_empty() {
                for (id, cur_title, orig_name) in &owned_ids {
                    let base = if cur_title.trim().is_empty() {
                        strip_ext(orig_name)
                    } else {
                        cur_title.trim()
                    };
                    if base.starts_with(prefix) {
                        continue;
                    }
                    let new_title = if base.is_empty() {
                        prefix.to_string()
                    } else {
                        format!("{prefix} {base}")
                    };
                    sqlx::query("UPDATE image_refs SET title = $2 WHERE id = $1")
                        .bind(id)
                        .bind(&new_title)
                        .execute(&mut *tx)
                        .await?;
                }
            }
        }

        if let Some(add_tags) = &patch.add_tags {
            let mut deduped: Vec<(String, String)> = Vec::new();
            for raw in add_tags {
                let display = raw.split_whitespace().collect::<Vec<_>>().join(" ");
                let norm = display.to_lowercase();
                if !norm.is_empty() && !deduped.iter().any(|(_, n)| *n == norm) {
                    deduped.push((display, norm));
                }
            }
            for (display, norm) in deduped {
                let (tag_id,): (Uuid,) = sqlx::query_as(
                    "INSERT INTO tags (user_id, name, name_norm) VALUES ($1, $2, $3)
                     ON CONFLICT (user_id, name_norm) DO UPDATE SET name = EXCLUDED.name
                     RETURNING id",
                )
                .bind(user_id)
                .bind(&display)
                .bind(&norm)
                .fetch_one(&mut *tx)
                .await?;
                sqlx::query(
                    "INSERT INTO image_tags (image_id, tag_id)
                     SELECT unnest($1::uuid[]), $2
                     ON CONFLICT DO NOTHING",
                )
                .bind(&target_ids)
                .bind(tag_id)
                .execute(&mut *tx)
                .await?;
            }
        }

        if let Some(remove_tags) = &patch.remove_tags {
            let norms: Vec<String> = remove_tags
                .iter()
                .map(|s| normalize_tag_name(s))
                .filter(|s| !s.is_empty())
                .collect();
            if !norms.is_empty() {
                sqlx::query(
                    "DELETE FROM image_tags it
                     USING tags t
                     WHERE it.tag_id = t.id
                       AND t.user_id = $1
                       AND t.name_norm = ANY($2)
                       AND it.image_id = ANY($3)",
                )
                .bind(user_id)
                .bind(&norms)
                .bind(&target_ids)
                .execute(&mut *tx)
                .await?;
                prune_orphan_tags_tx(&mut tx, user_id).await?;
            }
        }

        tx.commit().await?;
        Ok(target_ids.len() as u64)
    }

    /// 批量删图片指向 (限本人), 单事务原子执行并清理孤儿标签, 返回被删指向列表。
    pub async fn delete_images_batch(
        &self,
        user_id: Uuid,
        ids: &[Uuid],
    ) -> Result<Vec<ImageRef>> {
        if ids.is_empty() {
            return Ok(Vec::new());
        }
        let mut tx = self.pool.begin().await?;
        let rows = sqlx::query_as::<_, ImageRow>(sql_safe(format!(
            "{IMAGE_SELECT} WHERE a.user_id = $1 AND i.id = ANY($2)"
        )))
        .bind(user_id)
        .bind(ids)
        .fetch_all(&mut *tx)
        .await?;
        let removed: Vec<ImageRef> = rows.into_iter().map(row_to_image).collect();
        if !removed.is_empty() {
            let target_ids: Vec<Uuid> = removed.iter().map(|i| i.id).collect();
            sqlx::query("DELETE FROM image_refs WHERE id = ANY($1)")
                .bind(&target_ids)
                .execute(&mut *tx)
                .await?;
            prune_orphan_tags_tx(&mut tx, user_id).await?;
        }
        tx.commit().await?;
        Ok(removed)
    }

    /// 删图片指向 (限本人), 返回被删的行 (调用方做盘上/账本/blob 收尾)。
    pub async fn delete_image(&self, user_id: Uuid, image_id: Uuid) -> Result<ImageRef> {
        let image = self.get_image(image_id).await?;
        let Some(image) = image else {
            return Err(StoreError::ImageNotFound);
        };
        if !self.album_owned(user_id, image.album_id).await? {
            return Err(StoreError::ImageNotFound);
        }
        let mut tx = self.pool.begin().await?;
        let affected = sqlx::query("DELETE FROM image_refs WHERE id = $1")
            .bind(image_id)
            .execute(&mut *tx)
            .await?
            .rows_affected();
        if affected == 0 {
            return Err(StoreError::ImageNotFound);
        }
        prune_orphan_tags_tx(&mut tx, user_id).await?;
        tx.commit().await?;
        Ok(image)
    }

    /// 全量覆盖一张图的标签 (限本人)。
    pub async fn set_image_tags(
        &self,
        user_id: Uuid,
        image_id: Uuid,
        names: &[String],
    ) -> Result<Vec<String>> {
        let image = self.get_image(image_id).await?;
        let Some(image) = image else {
            return Err(StoreError::ImageNotFound);
        };
        if !self.album_owned(user_id, image.album_id).await? {
            return Err(StoreError::ImageNotFound);
        }

        let mut deduped: Vec<(String, String)> = Vec::new();
        for name in names {
            let display = name.split_whitespace().collect::<Vec<_>>().join(" ");
            let norm = display.to_lowercase();
            if !deduped.iter().any(|(_, n)| *n == norm) {
                deduped.push((display, norm));
            }
        }

        let mut tx = self.pool.begin().await?;
        sqlx::query("DELETE FROM image_tags WHERE image_id = $1")
            .bind(image_id)
            .execute(&mut *tx)
            .await?;
        let mut result = Vec::with_capacity(deduped.len());
        for (display, norm) in deduped {
            let (tag_id,): (Uuid,) = sqlx::query_as(
                "INSERT INTO tags (user_id, name, name_norm) VALUES ($1, $2, $3)
                 ON CONFLICT (user_id, name_norm) DO UPDATE SET name = EXCLUDED.name
                 RETURNING id",
            )
            .bind(user_id)
            .bind(&display)
            .bind(&norm)
            .fetch_one(&mut *tx)
            .await?;
            sqlx::query(
                "INSERT INTO image_tags (image_id, tag_id) VALUES ($1, $2)
                 ON CONFLICT DO NOTHING",
            )
            .bind(image_id)
            .bind(tag_id)
            .execute(&mut *tx)
            .await?;
            result.push(display);
        }
        prune_orphan_tags_tx(&mut tx, user_id).await?;
        tx.commit().await?;
        Ok(result)
    }
}

async fn prune_orphan_tags_tx(
    tx: &mut sqlx::Transaction<'_, sqlx::Postgres>,
    user_id: Uuid,
) -> Result<()> {
    sqlx::query(
        "DELETE FROM tags t
         WHERE t.user_id = $1
           AND NOT EXISTS (SELECT 1 FROM image_tags it WHERE it.tag_id = t.id)",
    )
    .bind(user_id)
    .execute(&mut **tx)
    .await?;
    Ok(())
}

fn strip_ext(name: &str) -> &str {
    match name.rfind('.') {
        Some(idx) if idx > 0 => &name[..idx],
        _ => name,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn tag_name_normalization() {
        assert_eq!(normalize_tag_name("  旅行  2024 "), "旅行 2024");
        assert_eq!(normalize_tag_name("Hello  World"), "hello world");
        assert_eq!(normalize_tag_name("风景"), "风景");
        assert_eq!(normalize_tag_name("\tA\tB\t"), "a b");
        assert_eq!(normalize_tag_name("   "), "");
    }

    #[test]
    fn parse_month_range_handles_year_boundary() {
        let (s, e) = parse_month_range("2025-12").unwrap();
        assert_eq!(s.to_rfc3339(), "2025-12-01T00:00:00+00:00");
        assert_eq!(e.to_rfc3339(), "2026-01-01T00:00:00+00:00");
        assert!(parse_month_range("2025-13").is_none());
        assert!(parse_month_range("bad").is_none());
    }
}
